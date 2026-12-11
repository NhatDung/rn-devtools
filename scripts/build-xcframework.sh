#!/usr/bin/env bash
# Builds the Rust FFI crate, generates Swift bindings, and packages an XCFramework for macOS.
# Targets: every installed macOS Rust target (aarch64 / x86_64); universal (lipo) when both exist, otherwise single-arch.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
MIN_MACOS=14.0   # keep in sync with Package.swift platforms
# Do not export MACOSX_DEPLOYMENT_TARGET: it makes host proc-macro dylibs fail to dlopen on recent macOS.

LIB=librndt_ffi
OUT=swift
GEN=generated
rm -rf "$GEN" "$OUT/RndtFFI.xcframework" "$OUT/Sources/RndtCore/rndt_ffi.swift"
mkdir -p "$GEN" build/headers

# Rust objects (including prebuilt std) are stamped with the host SDK's macOS version, which makes ld warn
# against the package's deployment target. Patch the min version of every object to MIN_MACOS.
lower_minos() {
  local lib="$1" dir; dir="$(mktemp -d "$PWD/build/objs.XXXXXX")"
  (cd "$dir" && ar x "$lib" && python3 "$ROOT/scripts/lower-minos.py" "$MIN_MACOS" *.o && libtool -static -o "$lib.tmp" *.o 2>/dev/null)
  mv "$lib.tmp" "$lib"; rm -rf "$dir"
}

sysroot="$(rustc --print sysroot)"
targets=()
for t in aarch64-apple-darwin x86_64-apple-darwin; do
  [ -d "$sysroot/lib/rustlib/$t/lib" ] && targets+=("$t")
done
if [ ${#targets[@]} -eq 0 ]; then echo "No macOS Rust target installed" >&2; exit 1; fi
mkdir -p build
libs=()
for t in "${targets[@]}"; do
  cargo build -p rndt-ffi --release --target "$t"
  cp "target/$t/release/$LIB.a" "build/$LIB-$t.a"
  lower_minos "$PWD/build/$LIB-$t.a"
  libs+=("build/$LIB-$t.a")
done
dylib="target/${targets[0]}/release/$LIB.dylib"
echo "Architectures: ${targets[*]}"

if [ ${#libs[@]} -gt 1 ]; then lipo -create "${libs[@]}" -output build/$LIB.a; else cp "${libs[0]}" build/$LIB.a; fi

cargo run -q -p rndt-ffi --bin uniffi-bindgen -- generate --library "$dylib" --language swift --out-dir "$GEN"

cp "$GEN/rndt_ffiFFI.h" build/headers/
cp "$GEN/rndt_ffiFFI.modulemap" build/headers/module.modulemap
cp "$GEN/rndt_ffi.swift" "$OUT/Sources/RndtCore/rndt_ffi.swift"

xcodebuild -create-xcframework -library build/$LIB.a -headers build/headers -output "$OUT/RndtFFI.xcframework"
echo "Built $OUT/RndtFFI.xcframework"
