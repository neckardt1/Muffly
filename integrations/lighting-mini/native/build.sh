#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
here="$PWD"
mkdir -p .local
# Build in a path without spaces (Botan's generated makefile uses bare paths).
build=$(mktemp -d /private/tmp/muffly-botan.XXXXXXXX)
trap 'rm -rf "$build"' EXIT
cd "$build"
curl --retry 2 -fsSL https://botan.randombit.net/releases/Botan-3.14.1.tar.xz -o botan.tar.xz
echo '5b85cba0f014d344eb8e9919aee0a3bdc31e16acb05816410025be9bee1e0930  botan.tar.xz' | shasum -a 256 -c -
tar xf botan.tar.xz
cd Botan-3.14.1
python3 configure.py --cc=clang --minimized-build --enable-modules=spake2p,system_rng,pcurves_secp256r1,hex \
  --disable-shared-library --without-documentation --build-targets=static --amalgamation
nice -n 12 clang++ -std=c++20 -O1 -DNDEBUG -I. -c botan_all.cpp -o botan.o
cd "$here"
cp "$build/Botan-3.14.1/"{botan.o,botan_all.h,license.txt} .local/
cp "$build/Botan-3.14.1/src/tests/data/pake/spake2p.vec" .local/
# Only links local bridge and public test executables. No global installation.
bash native/link.sh
