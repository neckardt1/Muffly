#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
staging=$(mktemp -d .local/build.XXXXXXXX)
trap 'rm -rf "$staging"' EXIT
for name in worker vectors; do
  nice -n 12 clang++ -std=c++20 -O1 -I.local "native/$name.cpp" .local/botan.o -o "$staging/$name"
done
"$staging/vectors" .local/spake2p.vec
nice -n 12 clang++ -std=c++20 -O1 native/bonjour.cpp -o "$staging/bonjour"
mv -f "$staging/vectors" .local/
# A v1 helper must never read or advertise the new profile.
for name in worker bonjour; do mv -f "$staging/$name" ".local/$name-v2"; done
