#!/bin/zsh
# Pure Embedded Swift audit, macOS + iOS arm64 compilation, and live conformance test runner for swift-proto.
set -euo pipefail
setopt extendedglob

root=${0:A:h:h}
ws=${root:h}

TC="${SWIFT_TOOLCHAIN:-$HOME/Library/Developer/Toolchains/swift-DEVELOPMENT-SNAPSHOT-2026-08-21-a.xctoolchain/usr}"
swiftc="$TC/bin/swiftc"
clang="$TC/bin/clang"
ld="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/ld"

print "=== 1. Auditing swift-proto sources (zero Apple frameworks, zero unsafe) ==="
apple_imports='^\s*(public\s+|internal\s+|private\s+|fileprivate\s+|package\s+)?import\s+(Foundation|UIKit|AppKit|SwiftUI|CoreGraphics|QuartzCore|Metal|Accelerate|CoreText|CoreFoundation|AVFoundation|Darwin|simd|Combine|Observation|Security|CryptoKit|Dispatch)\b'
if grep -rnE "$apple_imports" "$root/Sources"; then
    print "ERROR: Found forbidden Apple framework import!"
    exit 1
fi
print "Zero Apple framework imports: OK"

if sed 's,//.*,,' "$root"/Sources/**/*.swift | grep -nE '(^|[^a-zA-Z])(unsafe|@safe|@unchecked)([^a-zA-Z]|$)|Unsafe[A-Z][a-zA-Z]*Pointer'; then
    print "ERROR: Found forbidden unsafe construct!"
    exit 1
fi
print "Zero unsafe code: OK"

build_target() {
    local target_os=$1
    local triple sdk
    local -a cpu_flags
    if [[ "$target_os" == "ios" ]]; then
        sdk="/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"
        triple="arm64-apple-ios27.0"
        cpu_flags=(-Xfrontend -target-cpu -Xfrontend apple-a15)
    else
        sdk="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
        triple="arm64-apple-macos27.0"
        cpu_flags=()
    fi

    local out="$root/.build/embedded/$target_os"
    mkdir -p "$out/cexecutors"
    cp "$ws/swift-executors/Sources/CExecutors/include/cexecutors.h" "$out/cexecutors/cexecutors.h"
    cat << 'EOF' > "$out/cexecutors/module.modulemap"
module CExecutors {
    header "cexecutors.h"
    export *
}
EOF

    # Build hardened CSync object (-fbounds-safety -Wlifetime-safety -Wfunction-effects)
    "$clang" -target "$triple" -isysroot "$sdk" -O2 \
        -fbounds-safety -Wlifetime-safety -Wfunction-effects -ftrivial-auto-var-init=zero -Wall -Wextra -Werror \
        -I "$ws/swift-sync/Sources/CSync/include" \
        -c "$ws/swift-sync/Sources/CSync/csync.c" -o "$out/CSync.o"

    # Build CExecutors objects for swift-executors (-DEXEC_EMBEDDED replaces libswift_ConcurrencyDefaultExecutor.a & libswiftEmbeddedPlatformMultiThreadedDarwin.a!)
    for cfile in platform.c runtime.c; do
        local obj="$out/CExecutors_${cfile%.c}.o"
        "$clang" -target "$triple" -isysroot "$sdk" -O2 -DEXEC_EMBEDDED \
            -I "$ws/swift-executors/Sources/CExecutors/include" \
            -c "$ws/swift-executors/Sources/CExecutors/$cfile" -o "$obj"
    done

    local base_flags=(
        -target "$triple"
        "${cpu_flags[@]}"
        -sdk "$sdk"
        -O -wmo
        -swift-version 6
        -enable-experimental-feature Embedded
        -enable-experimental-feature Lifetimes
        -enable-experimental-feature SafeInteropWrappers
        -strict-memory-safety
        -Xfrontend -sil-verify-none
        -I "$out"
        -I "$ws/swift-sync/Sources/CSync/include"
        -I "$ws/swift-simd/Sources/CMatrix"
        -I "$ws/swift-parallel/Sources/CParallel"
        -I "$out/cexecutors"
    )

    local deps=(
        "swift-sync:Sync"
        "swift-simd:SIMDKit"
        "swift-parallel:Parallel"
        "swift-executors:Executors"
        "swift-gpu:GPU"
        "swift-cg:Raster"
        "swift-cg:PackedBits"
        "swift-cg:ByteCodecs"
    )
    for entry in "${deps[@]}"; do
        local pkg="${entry%%:*}"
        local m="${entry#*:}"
        local srcdir="$ws/$pkg/Sources/$m"
        local files=("$srcdir"/**/*.swift)
        local newest=("$srcdir"/**/*.swift(om[1]))
        if [[ -f "$out/$m.o" && "$out/$m.o" -nt "$newest" ]]; then
            continue
        fi
        local mod_extra=()
        if [[ "$m" == "Sync" ]]; then
            mod_extra=(-enable-experimental-feature RawLayout -enable-experimental-feature StaticExclusiveOnly -enable-experimental-feature BuiltinModule -enable-experimental-feature Extern -enable-upcoming-feature InternalImportsByDefault -enable-upcoming-feature NonisolatedNonsendingByDefault)
        fi
        "$swiftc" "${base_flags[@]}" "${mod_extra[@]}" -package-name "${pkg//-/_}" -parse-as-library -suppress-warnings \
            -module-name "$m" -emit-module -emit-module-path "$out/$m.swiftmodule" \
            -emit-object -o "$out/$m.o" "${files[@]}"
        print "$m ($target_os): ok"
    done

    local strict_flags=(
        "${base_flags[@]}"
        -warnings-as-errors
        -enable-upcoming-feature InternalImportsByDefault
        -enable-upcoming-feature NonisolatedNonsendingByDefault
    )

    for m in ProtoWire ProtoRuntime ProtoParallel; do
        local files=("$root/Sources/$m"/*.swift)
        print "=== Building $m ($target_os Embedded Swift) ==="
        "$swiftc" "${strict_flags[@]}" -parse-as-library \
            -module-name "$m" -emit-module -emit-module-path "$out/$m.swiftmodule" \
            -emit-object -o "$out/$m.o" "${files[@]}"
        print "$m ($target_os): ok ($(stat -f %z "$out/$m.o") bytes)"
    done
}

build_target macos

print "=== Building & Running ProtoTests (pure Embedded Swift) ==="
out="$root/.build/embedded/macos"
sdk="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
"$swiftc" \
    -target arm64-apple-macos27.0 -sdk "$sdk" -O -wmo -swift-version 6 \
    -enable-experimental-feature Embedded -enable-experimental-feature Lifetimes -enable-experimental-feature SafeInteropWrappers \
    -strict-memory-safety -warnings-as-errors -Xfrontend -sil-verify-none \
    -enable-upcoming-feature InternalImportsByDefault -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -I "$out" -I "$ws/swift-sync/Sources/CSync/include" -I "$ws/swift-simd/Sources/CMatrix" -I "$ws/swift-parallel/Sources/CParallel" -I "$out/cexecutors" \
    -parse-as-library -module-name ProtoTests \
    -emit-object -o "$out/ProtoTests.o" "$root/Sources/ProtoTests/main.swift"

"$clang" -target arm64-apple-macos27.0 -isysroot "$sdk" -fuse-ld="$ld" \
    "$out"/CSync.o "$out"/Sync.o "$out"/SIMDKit.o "$out"/Parallel.o "$out"/Executors.o "$out"/CExecutors_platform.o "$out"/CExecutors_runtime.o \
    "$out"/GPU.o "$out"/Raster.o "$out"/PackedBits.o "$out"/ByteCodecs.o \
    "$out"/ProtoWire.o "$out"/ProtoRuntime.o "$out"/ProtoParallel.o "$out"/ProtoTests.o \
    "$TC/lib/swift/embedded/arm64-apple-macos/libswift_Concurrency.a" \
    "$TC/lib/swift/embedded/arm64-apple-macos/libswiftUnicodeDataTables.a" \
    -Wl,-dead_strip -Wl,-dead_strip_dylibs -Wl,-x -Wl,-no_exported_symbols \
    -o "$out/ProtoTests"

"$out/ProtoTests"
print "ProtoTests binary size: $(stat -f %z "$out/ProtoTests") bytes"
print "Exported global symbols: $("$TC/bin/llvm-nm" -g --defined-only "$out/ProtoTests" | wc -l | tr -d ' ')"
"$TC/bin/llvm-objdump" --macho --dylibs-used "$out/ProtoTests"

print "=== Building swift-proto (ios arm64-apple-ios27.0 Embedded Swift) ==="
build_target ios

print "=== swift-proto Pure Embedded Swift Audit & Verification Complete ==="
