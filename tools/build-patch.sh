#!/bin/sh
# Build a patched services.jar from an original one.
# usage: build-patch.sh <original-services.jar> <output-patched.jar>
# Prints the sha256 of the ORIGINAL jar on stdout (last line).
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ORIG=$1
OUT=$2
[ -f "$ORIG" ] || { echo "original jar not found: $ORIG" >&2; exit 1; }
python3 -I "$HERE/dexpatch.py" "$ORIG" "$OUT" \
  'Lcom/android/server/policy/PhoneWindowManager;' isKeyguardSecure ZI 1 >&2
[ -f "$OUT" ] || { echo "patch produced no output" >&2; exit 1; }
sha256sum "$ORIG" | cut -d' ' -f1
