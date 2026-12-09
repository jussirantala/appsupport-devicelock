#!/bin/sh
# Remove appsupport-devicelock.
#   sudo ./uninstall.sh                  # remove shim, keep the Android PIN
#   sudo ./uninstall.sh --clear-pin      # also clear the PIN (prompts for it)
#   sudo ./uninstall.sh --restore [FILE] # also restore a lock backup (best effort)
# Backups made by install.sh in /opt/appsupport-devicelock/backup/ are PRESERVED.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
PREFIX=/opt/appsupport-devicelock
VENDOR=/opt/appsupport/vendor/etc
UNITDIR=/etc/systemd/system
A=/usr/sbin/appsupport-attach
ROOTFS_JAR=/opt/appsupport/rootfs/system/framework/services.jar

[ "$(id -u)" = 0 ] || { echo "Run as root: sudo ./uninstall.sh"; exit 1; }

INSTANCE=defaultuser
[ -f "$HERE/config" ] && . "$HERE/config"

# L5: validate INSTANCE
case "$INSTANCE" in ''|*[!A-Za-z0-9_.-]*) echo "FAIL: INSTANCE contains invalid characters"; exit 1;; esac
ASVC="appsupport@$INSTANCE.service"

# H2: reject unknown options, --clear-pin takes no argument
DO_CLEARPIN=0; DORESTORE=0; RESTORE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --clear-pin) DO_CLEARPIN=1;;
    --restore)   DORESTORE=1
                 if [ $# -gt 1 ] && [ -f "$2" ]; then RESTORE="$2"; shift; fi;;
    *) echo "unknown option: $1"; exit 1;;
  esac
  shift
done

# M2: pin_cmd helper
PIN=
pin_cmd() {
  case "$1" in
    set-pin) printf '%s\n' "$PIN" | $A /system/bin/sh -c 'read -r p; locksettings set-pin "$p"' ;;
    *)       printf '%s\n' "$PIN" | $A /system/bin/sh -c 'read -r p; locksettings '"$1"' --old "$p"' ;;
  esac; }

wait_boot() {
  i=0
  while [ $i -lt 90 ]; do
    [ "$($A /system/bin/getprop sys.boot_completed 2>/dev/null | tr -d '\r\n')" = "1" ] && { sleep 5; return 0; }
    sleep 2; i=$((i+1))
  done
  return 1
}

# H2: start AppSupport if not running, needed for clear/restore operations
ensure_running() {
  $A /system/bin/getprop sys.boot_completed 2>/dev/null | tr -d '\r\n' | grep -q 1 && return 0
  echo "    AppSupport not running; starting it for clear/restore..."
  systemctl start "$ASVC"
  wait_boot || { echo "FAIL: AppSupport did not boot."; exit 1; }
}

echo "==> Disabling systemd units"
systemctl disable --now appsupport-devicelock-patch.service appsupport-devicelock-autounlock.service 2>/dev/null || true
rm -f "$UNITDIR/appsupport-devicelock-patch.service" "$UNITDIR/appsupport-devicelock-autounlock.service"
systemctl daemon-reload

# --- Clear PIN (H2: fails loudly) or restore (M7: proper in-container sequence) ---
if [ "$DO_CLEARPIN" = 1 ]; then
  ensure_running
  echo "==> Clearing Android PIN"
  # Prompt for PIN (M2: hidden input, not command line)
  trap 'stty echo; echo; exit 130' INT TERM
  stty -echo 2>/dev/null
  printf 'PIN to clear (hidden): '; read PIN; echo
  stty echo 2>/dev/null
  trap - INT TERM
  # L3: validate PIN
  case "$PIN" in
    ''|*[!0-9]*) echo "FAIL: PIN must be digits only"; exit 1;;
  esac
  [ ${#PIN} -ge 4 ] && [ ${#PIN} -le 16 ] || { echo "FAIL: PIN must be 4-16 digits"; exit 1; }
  pin_cmd clear >/dev/null 2>&1 || { echo "FAIL: could not clear PIN (is Gatekeeper running?)"; exit 1; }
  echo "    PIN cleared"
fi

if [ "$DORESTORE" = 1 ]; then
  ensure_running
  [ -n "$RESTORE" ] || RESTORE=$(ls -t "$PREFIX"/backup/lock-*.tar 2>/dev/null | head -1)
  if [ -f "$RESTORE" ]; then
    echo "==> Restoring lock backup $RESTORE (best effort)"
    # M7: stop the framework, replace lock files, then restart the whole
    # container (an in-container start would leave sys.boot_completed=1 stale)
    $A /system/bin/sh -c '
      stop
      rm -f /data/system/locksettings.db* 2>/dev/null
      rm -rf /data/system_de/0/spblob 2>/dev/null
      rm -rf /data/misc/gatekeeper 2>/dev/null
      true
    ' 2>/dev/null || true
    $A /system/bin/sh -c 'tar -xf - -C /data' < "$RESTORE" || echo "    WARNING: extracting the backup failed"
    $A /system/bin/sh -c 'restorecon -R /data/system /data/system_de /data/misc/gatekeeper' 2>/dev/null || true
    systemctl restart "$ASVC"
    wait_boot || { echo "FAIL: AppSupport did not boot after restore."; exit 1; }
    echo "    (restore is best effort; see README)"
  else
    echo "==> No backup found to restore"
  fi
fi

# H2: only remove the Gatekeeper registration when Android positively reports
# no credential; otherwise a set PIN could never be verified or cleared again.
ensure_running
CT=$($A /system/bin/sh -c 'dumpsys lock_settings' 2>/dev/null | grep CredentialType) || true
case "$CT" in
  *NONE*) rm -f "$VENDOR/vintf/manifest/gatekeeper.xml" "$VENDOR/init/gatekeeper-software.rc"
          echo "==> No Android PIN set: removed Gatekeeper registration";;
  *PIN*|*PASSWORD*|*PATTERN*)
          echo "==> Android PIN still set: KEEPING Gatekeeper registration"
          echo "    (run with --clear-pin to remove it completely)";;
  *)      echo "==> Could not read Android lock state: KEEPING Gatekeeper registration to be safe";;
esac

echo "==> Removing installed files (backups are kept)"
rm -f "$PREFIX/services.jar" "$PREFIX/patch-apply.sh" "$PREFIX/autounlock.sh"
rmdir "$PREFIX" 2>/dev/null || true

echo "==> Unmounting patched services.jar (if mounted)"
umount "$ROOTFS_JAR" 2>/dev/null || true

echo "==> Restarting AppSupport"
systemctl restart "$ASVC" 2>/dev/null || true

# L2: warn if the jar bind is still in mountinfo after restart
if grep -q " $ROOTFS_JAR " /proc/self/mountinfo 2>/dev/null; then
  echo "WARNING: patched jar bind mount still present in host mountinfo"
fi

echo "Done. The device-lock shim has been removed."
[ -d "$PREFIX/backup" ] && echo "Backups kept in $PREFIX/backup/"
