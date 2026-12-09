#!/bin/sh
# appsupport-devicelock installer.
# Enables a working Android device lock inside Jolla's AppSupport so apps that
# require one (car apps, banking apps, ...) stop refusing to run. See README.md.
#
# Run as root from the repo directory:
#   cp config.example config   # optional; edit PIN / INSTANCE / AUTOUNLOCK
#   sudo ./install.sh          # prompts for the PIN if config leaves it blank
set -e

HERE=$(cd "$(dirname "$0")" && pwd)
PREFIX=/opt/appsupport-devicelock
VENDOR=/opt/appsupport/vendor/etc
ROOTFS_JAR=/opt/appsupport/rootfs/system/framework/services.jar
GK_BIN=/system/bin/hw/android.hardware.gatekeeper@1.0-service.software
UNITDIR=/etc/systemd/system
CLS=Lcom/android/server/policy/PhoneWindowManager\;

INSTANCE=defaultuser
AUTOUNLOCK=yes
PIN=
[ -f "$HERE/config" ] && . "$HERE/config"
AUTOUNLOCK=${AUTOUNLOCK:-yes}

[ "$(id -u)" = 0 ] || { echo "Run as root: sudo ./install.sh"; exit 1; }

A=/usr/sbin/appsupport-attach
[ -x "$A" ] || { echo "FAIL: $A not found - AppSupport does not seem to be installed."; exit 1; }

[ -n "$INSTANCE" ] || { echo "INSTANCE must be set in ./config"; exit 1; }
ASVC="appsupport@$INSTANCE.service"
systemctl list-unit-files "$ASVC" >/dev/null 2>&1 || systemctl cat "$ASVC" >/dev/null 2>&1 || {
  echo "FAIL: cannot find $ASVC. Check INSTANCE (try: systemctl list-units '*appsupport@*')"; exit 1; }

wait_boot() {
  i=0
  while [ $i -lt 90 ]; do
    [ "$($A /system/bin/getprop sys.boot_completed 2>/dev/null | tr -d '\r\n')" = "1" ] && { sleep 5; return 0; }
    sleep 2; i=$((i+1))
  done
  return 1
}

# --- PIN and options ---------------------------------------------------------
if [ -z "$PIN" ]; then
  stty -echo 2>/dev/null
  printf 'Android lock PIN (4-16 digits, hidden): '; read PIN;  echo
  printf 'Repeat PIN: ';                             read PIN2; echo
  stty echo 2>/dev/null
  [ "$PIN" = "$PIN2" ] || { echo "PINs do not match"; exit 1; }
fi
case "$PIN" in
  ''|*[!0-9]*) echo "PIN must be digits only"; exit 1;;
esac
[ ${#PIN} -ge 4 ] && [ ${#PIN} -le 16 ] || { echo "PIN must be 4-16 digits"; exit 1; }

# --- compatibility preflight (no system changes yet) -------------------------
echo "==> Checking compatibility"
if grep -q " $ROOTFS_JAR " /proc/self/mountinfo 2>/dev/null; then
  echo "FAIL: a patched services.jar is already bind-mounted (previous install)."
  echo "      Run ./uninstall.sh first, then reinstall."
  exit 1
fi
if [ ! -f "$ROOTFS_JAR" ]; then
  echo "    AppSupport image not mounted; starting $ASVC to inspect it..."
  systemctl start "$ASVC"
  wait_boot || { echo "FAIL: AppSupport did not boot."; exit 1; }
fi
[ -f "$ROOTFS_JAR" ] || { echo "FAIL: services.jar not found at $ROOTFS_JAR."; exit 1; }

ABI=$($A /system/bin/getprop ro.product.cpu.abi 2>/dev/null | tr -d '\r\n')
REL=$($A /system/bin/getprop ro.build.version.release 2>/dev/null | tr -d '\r\n')
SDK=$($A /system/bin/getprop ro.build.version.sdk 2>/dev/null | tr -d '\r\n')
echo "    Android $REL (SDK $SDK), ABI $ABI"
case "$ABI" in
  arm64-v8a) ;;
  *) echo "    WARNING: untested ABI '$ABI' (developed on arm64-v8a).";;
esac

$A /system/bin/sh -c "[ -x '$GK_BIN' ]" || {
  echo "FAIL: AppSupport has no bundled software Gatekeeper ($GK_BIN)."
  echo "      This build cannot store a lock PIN; device not supported."
  exit 1
}
echo "    software Gatekeeper present"

# Trial-patch the live jar in dry mode: proves isKeyguardSecure exists, is
# uniquely matched, and has a patchable body. Writes nothing.
N=$(python3 -I "$HERE/tools/dexpatch.py" "$ROOTFS_JAR" /dev/null \
      "$CLS" isKeyguardSecure ZI 1 --dry 2>/dev/null | sed -n 's/^patched methods: //p')
[ "$N" = 1 ] || {
  echo "FAIL: PhoneWindowManager.isKeyguardSecure not uniquely found in services.jar"
  echo "      (matched '${N:-0}'). This framework build is not supported by the patch."
  exit 1
}
echo "    services.jar is patchable (isKeyguardSecure: 1 match)"
echo "    Compatibility OK."

# --- from here on we modify the system ---------------------------------------
echo "==> Installing Gatekeeper HAL registration"
install -d "$VENDOR/vintf/manifest" "$VENDOR/init"
install -m 644 "$HERE/files/gatekeeper.xml"         "$VENDOR/vintf/manifest/gatekeeper.xml"
install -m 644 "$HERE/files/gatekeeper-software.rc" "$VENDOR/init/gatekeeper-software.rc"

echo "==> Building patched services.jar"
install -d "$PREFIX"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cp "$ROOTFS_JAR" "$TMP/orig.jar"
ORIGSHA=$(sh "$HERE/tools/build-patch.sh" "$TMP/orig.jar" "$PREFIX/services.jar")
echo "    original services.jar sha256: $ORIGSHA"

echo "==> Installing runtime scripts"
sed "s/@ORIGSHA@/$ORIGSHA/" "$HERE/tools/patch-apply.sh.in" > "$PREFIX/patch-apply.sh"
chmod 700 "$PREFIX/patch-apply.sh"
chmod 644 "$PREFIX/services.jar"
if [ "$AUTOUNLOCK" = yes ]; then
  sed "s/@PIN@/$PIN/" "$HERE/tools/autounlock.sh.in" > "$PREFIX/autounlock.sh"
  chmod 700 "$PREFIX/autounlock.sh"
else
  echo "    AUTOUNLOCK=no: the PIN will NOT be stored on disk"
fi

echo "==> Installing systemd units (instance: $INSTANCE)"
sed "s/@INSTANCE@/$INSTANCE/g" "$HERE/systemd/appsupport-devicelock-patch.service.in" \
  > "$UNITDIR/appsupport-devicelock-patch.service"
systemctl daemon-reload
systemctl enable appsupport-devicelock-patch.service
if [ "$AUTOUNLOCK" = yes ]; then
  sed "s/@INSTANCE@/$INSTANCE/g" "$HERE/systemd/appsupport-devicelock-autounlock.service.in" \
    > "$UNITDIR/appsupport-devicelock-autounlock.service"
  systemctl daemon-reload
  systemctl enable appsupport-devicelock-autounlock.service
else
  rm -f "$UNITDIR/appsupport-devicelock-autounlock.service"
  systemctl daemon-reload
fi

echo "==> Restarting AppSupport to load Gatekeeper + patch"
systemctl stop "$ASVC" 2>/dev/null || true
systemctl stop appsupport-devicelock-patch.service 2>/dev/null || true
systemctl start "$ASVC"
wait_boot || { echo "AppSupport did not boot after restart; check 'journalctl -u $ASVC'"; exit 1; }

echo "==> Backing up Android lock state"
install -d "$PREFIX/backup"
BK="$PREFIX/backup/lock-$(date +%Y%m%d-%H%M%S).tar"
$A /system/bin/sh -c 'cd /data && tar -cf - system/locksettings.db* system_de/0/spblob system/gatekeeper misc/gatekeeper 2>/dev/null' > "$BK" 2>/dev/null || true
if [ -s "$BK" ]; then echo "    saved $BK"; else echo "    (nothing to back up)"; rm -f "$BK"; fi

echo "==> Setting Android lock PIN"
CT=$($A /system/bin/sh -c 'dumpsys lock_settings | grep CredentialType' 2>/dev/null)
case "$CT" in
  *PIN*) echo "    a PIN is already set; leaving it. Change with: $A /system/bin/locksettings set-pin --old <old> <new>";;
  *)     echo "    $($A /system/bin/sh -c "locksettings set-pin $PIN" 2>&1)";;
esac

echo "==> Restarting AppSupport to verify"
systemctl restart "$ASVC"
wait_boot || { echo "AppSupport did not boot; check journal"; exit 1; }
if [ "$AUTOUNLOCK" = yes ]; then
  systemctl start appsupport-devicelock-autounlock.service || true
  sleep 3
else
  # one-time unlock for this session only; PIN is not stored
  $A /system/bin/sh -c "locksettings verify --old $PIN" >/dev/null 2>&1 || true
fi
STATE=$($A /system/bin/sh -c 'am get-started-user-state 0' 2>/dev/null)
SECURE=$($A /system/bin/sh -c 'dumpsys window policy | grep "secure="' 2>/dev/null | tr -d ' ')
echo
echo "Result: user state = $STATE, keyguard $SECURE"
case "$SECURE" in
  *secure=true*) echo "Install OK. Apps requiring a device lock should now work.";;
  *) echo "Keyguard not reported secure; see README and 'journalctl -t appsupport-devicelock'";;
esac
if [ "$AUTOUNLOCK" != yes ]; then
  echo
  echo "AUTOUNLOCK=no: after each AppSupport restart the Android user starts 'locked'"
  echo "until you enter the PIN in an app prompt (or run: sudo ./unlock.sh)."
fi
