#!/bin/sh
# Remove appsupport-devicelock. Optionally clears the Android PIN too.
#   sudo ./uninstall.sh            # remove shim, keep the Android PIN
#   sudo ./uninstall.sh --clear-pin PIN   # also clear the PIN
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
PREFIX=/opt/appsupport-devicelock
VENDOR=/opt/appsupport/vendor/etc
UNITDIR=/etc/systemd/system
A=/usr/sbin/appsupport-attach

[ "$(id -u)" = 0 ] || { echo "Run as root: sudo ./uninstall.sh"; exit 1; }

INSTANCE=defaultuser
[ -f "$HERE/config" ] && . "$HERE/config"
ASVC="appsupport@$INSTANCE.service"

CLEARPIN=""
[ "$1" = "--clear-pin" ] && CLEARPIN=$2

echo "==> Disabling systemd units"
systemctl disable --now appsupport-devicelock-patch.service appsupport-devicelock-autounlock.service 2>/dev/null || true
rm -f "$UNITDIR/appsupport-devicelock-patch.service" "$UNITDIR/appsupport-devicelock-autounlock.service"
systemctl daemon-reload

echo "==> Unmounting patched services.jar (if mounted)"
umount /opt/appsupport/rootfs/system/framework/services.jar 2>/dev/null || true

if [ -n "$CLEARPIN" ]; then
  echo "==> Clearing Android PIN"
  $A /system/bin/sh -c "locksettings clear --old $CLEARPIN" 2>&1 || \
    echo "    (could not clear PIN; AppSupport may be stopped)"
fi

echo "==> Removing files"
rm -rf "$PREFIX"
rm -f "$VENDOR/vintf/manifest/gatekeeper.xml" "$VENDOR/init/gatekeeper-software.rc"

echo "==> Restarting AppSupport"
systemctl restart "$ASVC" 2>/dev/null || true

echo "Done. The device-lock shim has been removed."
[ -z "$CLEARPIN" ] && echo "Note: the Android PIN is still set. Clear it with: $A /system/bin/locksettings clear --old <PIN>"
