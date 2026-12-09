#!/bin/sh
# appsupport-devicelock installer.
# Enables a working Android device lock inside Jolla's AppSupport so apps that
# require one (car apps, banking apps, ...) stop refusing to run. See README.md.
#
# Run as root from the repo directory, after copying config.example to config:
#   sudo ./install.sh
set -e

HERE=$(cd "$(dirname "$0")" && pwd)
PREFIX=/opt/appsupport-devicelock
VENDOR=/opt/appsupport/vendor/etc
ROOTFS_JAR=/opt/appsupport/rootfs/system/framework/services.jar
UNITDIR=/etc/systemd/system

[ "$(id -u)" = 0 ] || { echo "Run as root: sudo ./install.sh"; exit 1; }
[ -f "$HERE/config" ] || { echo "No config file. Copy config.example to config and edit it."; exit 1; }
. "$HERE/config"

# --- validate config ---------------------------------------------------------
case "$PIN" in
  ''|*[!0-9]*) echo "PIN must be digits only (set it in ./config)"; exit 1;;
esac
[ ${#PIN} -ge 4 ] && [ ${#PIN} -le 16 ] || { echo "PIN must be 4-16 digits"; exit 1; }
[ -n "$INSTANCE" ] || { echo "INSTANCE must be set in ./config"; exit 1; }
ASVC="appsupport@$INSTANCE.service"
systemctl list-unit-files "$ASVC" >/dev/null 2>&1 || \
  systemctl cat "$ASVC" >/dev/null 2>&1 || {
    echo "Cannot find $ASVC. Check INSTANCE in ./config (try: systemctl list-units '*appsupport@*')"; exit 1; }

A=/usr/sbin/appsupport-attach
[ -x "$A" ] || { echo "$A not found - is AppSupport installed?"; exit 1; }

wait_boot() {
  i=0
  while [ $i -lt 90 ]; do
    [ "$($A /system/bin/getprop sys.boot_completed 2>/dev/null | tr -d '\r\n')" = "1" ] && { sleep 5; return 0; }
    sleep 2; i=$((i+1))
  done
  return 1
}

echo "==> Installing Gatekeeper HAL registration"
install -d "$VENDOR/vintf/manifest" "$VENDOR/init"
install -m 644 "$HERE/files/gatekeeper.xml" "$VENDOR/vintf/manifest/gatekeeper.xml"
install -m 644 "$HERE/files/gatekeeper-software.rc" "$VENDOR/init/gatekeeper-software.rc"

echo "==> Building patched services.jar"
if grep -q " $ROOTFS_JAR " /proc/self/mountinfo 2>/dev/null; then
  echo "    A patched services.jar is already bind-mounted (previous install)."
  echo "    Run ./uninstall.sh first so the ORIGINAL jar can be read, then reinstall."
  exit 1
fi
if [ ! -f "$ROOTFS_JAR" ]; then
  echo "    AppSupport image not mounted; starting $ASVC first..."
  systemctl start "$ASVC"
  wait_boot || { echo "AppSupport did not boot; aborting"; exit 1; }
fi
[ -f "$ROOTFS_JAR" ] || { echo "services.jar not found at $ROOTFS_JAR; aborting"; exit 1; }
install -d "$PREFIX"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cp "$ROOTFS_JAR" "$TMP/orig.jar"
ORIGSHA=$(sh "$HERE/tools/build-patch.sh" "$TMP/orig.jar" "$PREFIX/services.jar")
echo "    original services.jar sha256: $ORIGSHA"

echo "==> Installing runtime scripts"
sed "s/@ORIGSHA@/$ORIGSHA/" "$HERE/tools/patch-apply.sh.in" > "$PREFIX/patch-apply.sh"
sed "s/@PIN@/$PIN/"         "$HERE/tools/autounlock.sh.in"  > "$PREFIX/autounlock.sh"
chmod 700 "$PREFIX/patch-apply.sh" "$PREFIX/autounlock.sh"
chmod 644 "$PREFIX/services.jar"

echo "==> Installing systemd units (instance: $INSTANCE)"
sed "s/@INSTANCE@/$INSTANCE/g" "$HERE/systemd/appsupport-devicelock-patch.service.in" \
  > "$UNITDIR/appsupport-devicelock-patch.service"
sed "s/@INSTANCE@/$INSTANCE/g" "$HERE/systemd/appsupport-devicelock-autounlock.service.in" \
  > "$UNITDIR/appsupport-devicelock-autounlock.service"
systemctl daemon-reload
systemctl enable appsupport-devicelock-patch.service appsupport-devicelock-autounlock.service

echo "==> Restarting AppSupport to load Gatekeeper + patch"
systemctl stop "$ASVC" 2>/dev/null || true
systemctl stop appsupport-devicelock-patch.service 2>/dev/null || true
systemctl start "$ASVC"
wait_boot || { echo "AppSupport did not boot after restart; check 'journalctl -u $ASVC'"; exit 1; }

echo "==> Setting Android lock PIN"
CT=$($A /system/bin/sh -c 'dumpsys lock_settings | grep CredentialType' 2>/dev/null)
case "$CT" in
  *PIN*) echo "    a PIN is already set; leaving it. To change: $A /system/bin/locksettings set-pin --old <old> $PIN";;
  *)     OUT=$($A /system/bin/sh -c "locksettings set-pin $PIN" 2>&1)
         echo "    $OUT";;
esac

echo "==> Restarting AppSupport to verify auto-unlock"
systemctl restart "$ASVC"
wait_boot || { echo "AppSupport did not boot; check journal"; exit 1; }
systemctl start appsupport-devicelock-autounlock.service || true
sleep 3
STATE=$($A /system/bin/sh -c 'am get-started-user-state 0' 2>/dev/null)
SECURE=$($A /system/bin/sh -c 'dumpsys window policy | grep "secure="' 2>/dev/null | tr -d ' ')
echo
echo "Result: user state = $STATE, keyguard $SECURE"
case "$STATE$SECURE" in
  *RUNNING_UNLOCKED*secure=true*) echo "Install OK. Apps requiring a device lock should now work. PIN = $PIN";;
  *) echo "Something is off; see README troubleshooting and 'journalctl -t appsupport-devicelock'";;
esac
