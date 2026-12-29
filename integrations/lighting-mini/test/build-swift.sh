#!/bin/bash
# Run from the package root with a disposable build path and optionally Muffly's Lighting source folder.
set -euo pipefail
root="$PWD"
mkdir -p "$1"
cd "$1"
if [[ ! -f ffi.zip ]]; then
  curl -fsSL https://github.com/n0-computer/iroh-ffi/releases/download/v2.0.0/IrohLib.xcframework.zip -o ffi.zip
fi
echo '7efda4522c6a8b527a3a9f98520b0dedadde132f601947aa9c7d2bf16acf17ad  ffi.zip' | shasum -a 256 -c -
unzip -oq ffi.zip '*/macos-arm64/*'
if [[ ! -f iroh-ffi-2.0.0/IrohLib/Sources/IrohLib/IrohLib.swift ]]; then
  curl -fsSL https://codeload.github.com/n0-computer/iroh-ffi/tar.gz/refs/tags/v2.0.0 | tar xz --include '*/IrohLib/Sources/IrohLib/*'
fi
flags=(-swift-version 5 -target arm64-apple-macosx14.5 -parse-as-library -j 1 -module-cache-path "$PWD/cache" -I Iroh.xcframework/macos-arm64/Headers)
link=(Iroh.xcframework/macos-arm64/libiroh_ffi.a -framework SystemConfiguration -framework Network -framework CoreWLAN -lresolv)
nice -n 12 swiftc "${flags[@]}" -emit-module -emit-object -module-name IrohLib \
  iroh-ffi-2.0.0/IrohLib/Sources/IrohLib/IrohLib.swift -o IrohLib.o
sources=("$root/test/SwiftProbe.swift")
if [[ -n "${2:-}" ]]; then
  probe="$root/test/MufflyProbe.swift"
  if [[ "${3:-}" == remote ]]; then probe="$root/test/RemoteProbe.swift"; fi
  sources=("$2/LightingSchedule.swift" "$2/LightingPeer.swift" "$probe")
  if [[ -f "$2/LightingEnrollment.swift" ]]; then
    client="$2/../../LightingPAKE/Sources/LightingPAKE"
    mkdir -p module
    cp "$client/include/LightingPAKE.h" module/
    echo 'module LightingPAKE { header "LightingPAKE.h" export * }' > module/module.modulemap
    for src in Botan/botan_all LightingPAKE; do
      nice -n 12 clang++ -target arm64-apple-macosx14.5 -std=c++20 -I"$client/include" -O1 -c "$client/$src.cpp" -o "${src##*/}.o"
    done
    sources+=("$root/test/Discover.swift" "$2/LightingEnrollment.swift" LightingPAKE.o botan_all.o -lc++)
    flags+=(-I module -D ENROLLMENT)
    if grep -Fq 'let observation: Observation?' "$2/LightingSchedule.swift"; then
      flags+=(-D MANUAL)
    fi
  fi
fi
nice -n 12 swiftc "${flags[@]}" -I . IrohLib.o "${sources[@]}" "${link[@]}" -o swift-probe
