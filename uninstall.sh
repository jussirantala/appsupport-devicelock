#!/bin/sh
# Remove appsupport-devicelock.
#   sudo ./uninstall.sh                  # remove shim, keep the Android PIN
#   sudo ./uninstall.sh --clear-pin PIN  # also clear the PIN
#   sudo ./uninstall.sh --restore [FILE] # also restore a lock backup (best effort)
# Backups made by install.sh in /opt/appsupport-devicelock/backup/ are PRESERVED.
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

CLEARPIN=""; RESTORE=""; DORESTORE=0
case "$1" in
  --clear-pin) CLEARPIN=$2;;
  --restore)   DORESTORE=1; RESTORE=$2;;
esac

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

if [ "$DORESTORE" = 1 ]; then
  [ -n "$RESTORE" ] || RESTORE=$(ls -t "$PREFIX"/backup/lock-*.tar 2>/dev/null | head -1)
  if [ -f "$RESTORE" ]; then
    echo "==> Restoring lock backup $RESTORE (best effort)"
    $A /system/bin/sh -c 'cd /data && tar -xf -' < "$RESTORE" 2>&1 || \
      echo "    (restore failed; AppSupport may be stopped)"
  else
    echo "==> No backup found to restore"
  fi
fi

echo "==> Removing files (backups are kept)"
rm -f "$PREFIX/services.jar" "$PREFIX/patch-apply.sh" "$PREFIX/autounlock.sh"
rmdir "$PREFIX" 2>/dev/null || true   # only if empty; backup/ keeps it otherwise
rm -f "$VENDOR/vintf/manifest/gatekeeper.xml" "$VENDOR/init/gatekeeper-software.rc"

echo "==> Restarting AppSupport"
systemctl restart "$ASVC" 2>/dev/null || true

echo "Done. The device-lock shim has been removed."
[ -d "$PREFIX/backup" ] && echo "Backups kept in $PREFIX/backup/"
[ -z "$CLEARPIN" ] && [ "$DORESTORE" != 1 ] && \
  echo "Note: the Android PIN is still set. Clear it with: $A /system/bin/locksettings clear --old <PIN>"
