#!/bin/sh
# Build a patched services.jar from an original one.
# usage: build-patch.sh <original-services.jar> <output-patched.jar>
# Prints the sha256 of the ORIGINAL jar on stdout. Fails unless exactly one
# method was patched and the output jar passes a zip CRC check.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ORIG=$1
OUT=$2
[ -f "$ORIG" ] || { echo "original jar not found: $ORIG" >&2; exit 1; }
LOG=$(python3 -I "$HERE/dexpatch.py" "$ORIG" "$OUT" \
  'Lcom/android/server/policy/PhoneWindowManager;' isKeyguardSecure ZI 1 2>&1) || {
  echo "$LOG" >&2; echo "dexpatch failed" >&2; rm -f "$OUT"; exit 1; }
echo "$LOG" >&2
echo "$LOG" | grep -qx 'patched methods: 1' || { echo "expected exactly 1 patched method" >&2; rm -f "$OUT"; exit 1; }
echo "$LOG" | grep -qx 'zip CRC check ok'   || { echo "zip CRC check did not pass" >&2; rm -f "$OUT"; exit 1; }
sha256sum "$ORIG" | cut -d' ' -f1
