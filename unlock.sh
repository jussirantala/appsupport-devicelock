#!/bin/sh
# Manually unlock the Android user in AppSupport (for AUTOUNLOCK=no installs).
# Prompts for the PIN and does not store it.
set -e
A=/usr/sbin/appsupport-attach
[ "$(id -u)" = 0 ] || { echo "Run as root: sudo ./unlock.sh"; exit 1; }
[ -x "$A" ] || { echo "$A not found"; exit 1; }
stty -echo 2>/dev/null
printf 'Android lock PIN: '; read PIN; echo
stty echo 2>/dev/null
$A /system/bin/sh -c "locksettings verify --old $PIN" || { echo "verify failed"; exit 1; }
echo "User state: $($A /system/bin/sh -c 'am get-started-user-state 0' 2>/dev/null)"
