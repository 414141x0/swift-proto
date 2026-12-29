#!/bin/zsh
# Builds and runs live Apple Silicon Metal GPU verification & benchmarks for swift-gpu + swift-proto!
set -euo pipefail
setopt extendedglob

root=${0:A:h:h}
ws=${root:h}

XCTC="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr"
swiftc="$XCTC/bin/swiftc"
clang="$XCTC/bin/clang"
ld="$XCTC/bin/ld"
sdk="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"

out="$root/.build/gpu-bench"
mkdir -p "$out/cexecutors"
cp "$ws/swift-executors/Sources/CExecutors/include/cexecutors.h" "$out/cexecutors/cexecutors.h"
cat << 'EOF' > "$out/cexecutors/module.modulemap"
module CExecutors {
    header "cexecutors.h"
    export *
}
EOF

for cfile in platform.c runtime.c; do
    "$clang" -target arm64-apple-macos27.0 -isysroot "$sdk" -O2 \
        -I "$ws/swift-executors/Sources/CExecutors/include" \
        -c "$ws/swift-executors/Sources/CExecutors/$cfile" -o "$out/CExecutors_${cfile%.c}.o"
done

flags=(
    -target arm64-apple-macos27.0
    -sdk "$sdk"
    -O -wmo
    -swift-version 6
    -enable-experimental-feature Lifetimes
    -enable-experimental-feature SafeInteropWrappers
    -strict-memory-safety
    -I "$out"
    -I "$ws/swift-simd/Sources/CMatrix"
    -I "$ws/swift-parallel/Sources/CParallel"
    -I "$ws/swift-gpu/Sources/CMetalBytes"
    -I "$out/cexecutors"
)

deps=(
    "swift-simd:SIMDKit"
    "swift-simd:MatrixKit"
    "swift-parallel:Parallel"
    "swift-executors:Executors"
    "swift-gpu:GPU"
    "swift-gpu:GPUMetal"
    "swift-cg:Raster"
    "swift-cg:PackedBits"
    "swift-cg:ByteCodecs"
)

for entry in "${deps[@]}"; do
    pkg="${entry%%:*}"
    m="${entry#*:}"
    srcdir="$ws/$pkg/Sources/$m"
    files=("$srcdir"/**/*.swift)
    newest=("$srcdir"/**/*.swift(om[1]))
    if [[ -f "$out/$m.o" && "$out/$m.o" -nt "$newest" ]]; then
        continue
    fi
    "$swiftc" "${flags[@]}" -package-name "${pkg//-/_}" -parse-as-library -suppress-warnings \
        -module-name "$m" -emit-module -emit-module-path "$out/$m.swiftmodule" \
        -emit-object -o "$out/$m.o" "${files[@]}"
done

own_flags=(
    "${flags[@]}"
    -enable-upcoming-feature InternalImportsByDefault
    -enable-upcoming-feature NonisolatedNonsendingByDefault
)

for m in ProtoWire ProtoRuntime ProtoParallel; do
    "$swiftc" "${own_flags[@]}" -parse-as-library \
        -module-name "$m" -emit-module -emit-module-path "$out/$m.swiftmodule" \
        -emit-object -o "$out/$m.o" "$root/Sources/$m"/*.swift
done

"$swiftc" "${own_flags[@]}" -module-name ProtoGPUBench \
    -emit-object -o "$out/ProtoGPUBench.o" "$root/Sources/ProtoGPUBench/main.swift"

"$clang" -target arm64-apple-macos27.0 -isysroot "$sdk" -fuse-ld="$ld" \
    "$out"/*.o \
    -L "$sdk/usr/lib/swift" \
    -L "$XCTC/lib/swift/macosx" \
    -Wl,-dead_strip -Wl,-dead_strip_dylibs \
    -framework Metal -framework Foundation \
    -o "$out/ProtoGPUBench"

"$out/ProtoGPUBench"
