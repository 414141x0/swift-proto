#!/bin/zsh
# Compiles every module as Embedded Swift with strict memory safety and warnings as errors, checks that none of them says `unsafe`, and runs the
# test program without the standard runtime. Usage: Tools/audit.sh [path to swiftc] [ios]
set -eo pipefail
root=${0:A:h:h} swiftc=${1:-swiftc} out=$(mktemp -d) target=arm64-apple-macosx27.0 sdk=macosx
trap "rm -rf '$out'" EXIT
[[ $2 == ios ]] && target=arm64-apple-ios27.0 sdk=iphoneos
export SDKROOT=$(xcrun --sdk $sdk --show-sdk-path)
executors=$root/.build/checkouts/swift-executors libs=$(cd ${swiftc:A:h}/../lib/swift/embedded/arm64-apple-macos && pwd)
# From Swift 6.5 on the toolchain has a concurrency library with threads for Embedded Swift. For the versions before, swift-executors builds one.
threads=$libs/libswiftEmbeddedPlatformMultiThreadedDarwin.a
if [[ -f $threads ]]; then runtime=${libs:h} libraries=($libs/libswift_Concurrency.a $threads)
else runtime=$($executors/Tools/runtime.sh $swiftc $root/.build/runtime) libraries=($runtime/libswift_Concurrency.a); fi
flags=(-O -wmo -target $target -parse-as-library -swift-version 6 -enable-experimental-feature Embedded -enable-experimental-feature Lifetimes
       -enable-experimental-feature SafeInteropWrappers -strict-memory-safety -warnings-as-errors -I $out -I $runtime -package-name proto
       -I $root/.build/checkouts/swift-parallel/Sources/CParallel -I $executors/Sources/CExecutors/include
       -enable-upcoming-feature InternalImportsByDefault -enable-upcoming-feature NonisolatedNonsendingByDefault)
print 'module CExecutors { header "cexecutors.h" }' > $out/module.modulemap
cp $executors/Sources/CExecutors/include/cexecutors.h $out
for f in platform runtime; do xcrun clang -target $target -O2 -DEXEC_EMBEDDED -I $out -c $executors/Sources/CExecutors/$f.c -o $out/$f.o; done
failed=0
for m in SIMDKit JSON Parallel Raster PackedBits ByteCodecs Executors ProtoWire ProtoRuntime ProtoParallel ProtoTests; do
    sources=($root/Sources/$m(N) $root/.build/checkouts/*/Sources/$m(N))
    if $swiftc $flags -module-name $m -emit-module -emit-module-path $out/$m.swiftmodule -emit-object -o $out/$m.o $sources[1]/**/*.swift 2> $out/log; then
        print "$m: ok ($(stat -f %z $out/$m.o) bytes)"
    else
        print "$m: FAILED"; grep -E "error:|warning:|Stack dump" -A3 $out/log | head -90 || tail -20 $out/log; failed=1
    fi
    # Comments may use the word.
    if sed 's,//.*,,' $sources[1]/**/*.swift | grep -nE '(^|[^a-zA-Z])(unsafe|@safe|@unchecked)([^a-zA-Z]|$)|Unsafe[A-Z][a-zA-Z]*Pointer'; then
        print "$m: contains unsafe code"; failed=1
    fi
done
if [[ $failed == 0 && $sdk == macosx ]]; then
    xcrun clang -target $target $out/*.o $libs/libswiftUnicodeDataTables.a $libraries -lc++ -Wl,-dead_strip,-w -o $out/tests && $out/tests | tail -1 || failed=1
fi
exit $failed
