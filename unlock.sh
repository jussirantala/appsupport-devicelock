#!/bin/sh
# Manually unlock the Android user in AppSupport (for AUTOUNLOCK=no installs).
# Prompts for the PIN and does not store it.
set -e
A=/usr/sbin/appsupport-attach
[ "$(id -u)" = 0 ] || { echo "Run as root: sudo ./unlock.sh"; exit 1; }
[ -x "$A" ] || { echo "$A not found"; exit 1; }

# M2: pin_cmd helper
PIN=
pin_cmd() {
  case "$1" in
    set-pin) printf '%s\n' "$PIN" | $A /system/bin/sh -c 'read -r p; locksettings set-pin "$p"' ;;
    *)       printf '%s\n' "$PIN" | $A /system/bin/sh -c 'read -r p; locksettings '"$1"' --old "$p"' ;;
  esac; }

# M6: restore terminal echo on interrupt
trap 'stty echo; echo; exit 130' INT TERM
stty -echo 2>/dev/null
printf 'Android lock PIN: '; read PIN; echo
stty echo 2>/dev/null
trap - INT TERM

# L3: validate PIN digits-only 4-16
case "$PIN" in
  ''|*[!0-9]*) echo "FAIL: PIN must be digits only"; exit 1;;
esac
[ ${#PIN} -ge 4 ] && [ ${#PIN} -le 16 ] || { echo "FAIL: PIN must be 4-16 digits"; exit 1; }

pin_cmd verify || { echo "verify failed"; exit 1; }
st=$($A /system/bin/sh -c 'am get-started-user-state 0' 2>/dev/null) || true
echo "User state: $st"
