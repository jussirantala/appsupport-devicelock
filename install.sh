#!/bin/sh
# appsupport-devicelock installer.
# Enables a working Android device lock inside Jolla's AppSupport so apps that
# require one (car apps, banking apps, ...) stop refusing to run. See README.md.
#
# Run as root from the repo directory:
#   cp config.example config   # optional; edit PIN / INSTANCE / AUTOUNLOCK
#   sudo ./install.sh          # prompts for the PIN if config leaves it blank
set -e
umask 077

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

# L5: validate INSTANCE
case "$INSTANCE" in ''|*[!A-Za-z0-9_.-]*) echo "FAIL: INSTANCE contains invalid characters"; exit 1;; esac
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

# M2: pin_cmd helper — passes PIN via stdin so it doesn't appear in host /proc
pin_cmd() {
  case "$1" in
    set-pin) printf '%s\n' "$PIN" | $A /system/bin/sh -c 'read -r p; locksettings set-pin "$p"' ;;
    *)       printf '%s\n' "$PIN" | $A /system/bin/sh -c 'read -r p; locksettings '"$1"' --old "$p"' ;;
  esac; }

# --- PIN prompt --------------------------------------------------------------
if [ -z "$PIN" ]; then
  # M6: restore terminal echo on interrupt
  trap 'stty echo; echo; exit 130' INT TERM
  stty -echo 2>/dev/null
  printf 'Android lock PIN (4-16 digits, hidden): '; read PIN;  echo
  printf 'Repeat PIN: ';                             read PIN2; echo
  stty echo 2>/dev/null
  trap - INT TERM
  [ "$PIN" = "$PIN2" ] || { echo "PINs do not match"; exit 1; }
fi
case "$PIN" in
  ''|*[!0-9]*) echo "PIN must be digits only"; exit 1;;
esac
[ ${#PIN} -ge 4 ] && [ ${#PIN} -le 16 ] || { echo "PIN must be 4-16 digits"; exit 1; }

# --- compatibility preflight (no system changes yet) -------------------------
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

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

# M3: || true on command-substitution assignments that can fail
ABI=$($A /system/bin/getprop ro.product.cpu.abi 2>/dev/null | tr -d '\r\n') || true
REL=$($A /system/bin/getprop ro.build.version.release 2>/dev/null | tr -d '\r\n') || true
SDK=$($A /system/bin/getprop ro.build.version.sdk 2>/dev/null | tr -d '\r\n') || true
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

# L4: capture dexpatch stderr for diagnostics on failure
python3 -I "$HERE/tools/dexpatch.py" "$ROOTFS_JAR" /dev/null \
  "$CLS" isKeyguardSecure ZI 1 --dry 2>"$TMP/dex-err" >"$TMP/dex-out" || true
N=$(sed -n 's/^patched methods: //p' "$TMP/dex-out") || true
[ "$N" = 1 ] || {
  echo "FAIL: PhoneWindowManager.isKeyguardSecure not uniquely found in services.jar"
  echo "      (matched '${N:-0}'). This framework build is not supported by the patch."
  if [ -s "$TMP/dex-err" ]; then
    echo "    dexpatch stderr:"
    tail -5 "$TMP/dex-err" | sed 's/^/      /'
  fi
  exit 1
}
rm -f "$TMP/dex-out" "$TMP/dex-err"
echo "    services.jar is patchable (isKeyguardSecure: 1 match)"
echo "    Compatibility OK."

# --- from here on we modify the system ---------------------------------------
# M6: upgrade EXIT trap to guide user on partial install
trap 'rc=$?; rm -rf "$TMP"; if [ $rc -ne 0 ]; then echo "Install failed midway; run ./uninstall.sh to roll back."; fi; exit $rc' EXIT

echo "==> Installing Gatekeeper HAL registration"
install -d "$VENDOR/vintf/manifest" "$VENDOR/init"
install -m 644 "$HERE/files/gatekeeper.xml"         "$VENDOR/vintf/manifest/gatekeeper.xml"
install -m 644 "$HERE/files/gatekeeper-software.rc" "$VENDOR/init/gatekeeper-software.rc"

echo "==> Building patched services.jar"
install -d "$PREFIX"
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
chmod 644 "$UNITDIR/appsupport-devicelock-patch.service"
systemctl daemon-reload
systemctl enable appsupport-devicelock-patch.service
if [ "$AUTOUNLOCK" = yes ]; then
  sed "s/@INSTANCE@/$INSTANCE/g" "$HERE/systemd/appsupport-devicelock-autounlock.service.in" \
    > "$UNITDIR/appsupport-devicelock-autounlock.service"
  chmod 644 "$UNITDIR/appsupport-devicelock-autounlock.service"
  systemctl daemon-reload
  systemctl enable appsupport-devicelock-autounlock.service
else
  # M5: remove remnants of a previous AUTOUNLOCK=yes install
  systemctl disable appsupport-devicelock-autounlock.service 2>/dev/null || true
  rm -f "$PREFIX/autounlock.sh" "$UNITDIR/appsupport-devicelock-autounlock.service"
  systemctl daemon-reload
fi

echo "==> Restarting AppSupport to load Gatekeeper + patch"
systemctl stop "$ASVC" 2>/dev/null || true
systemctl stop appsupport-devicelock-patch.service 2>/dev/null || true
systemctl start "$ASVC"
wait_boot || { echo "AppSupport did not boot after restart; check 'journalctl -u $ASVC'"; exit 1; }

echo "==> Backing up Android lock state"
install -d -m 700 "$PREFIX/backup"
BK="$PREFIX/backup/lock-$(date +%Y%m%d-%H%M%S).tar"
$A /system/bin/sh -c 'cd /data && tar -cf - system/locksettings.db* system_de/0/spblob system/gatekeeper misc/gatekeeper 2>/dev/null' > "$BK" 2>/dev/null || true
if [ -s "$BK" ]; then echo "    saved $BK"; else echo "    (nothing to back up)"; rm -f "$BK"; fi

echo "==> Setting Android lock PIN"
# M3: || true
CT=$($A /system/bin/sh -c 'dumpsys lock_settings | grep CredentialType' 2>/dev/null) || true
case "$CT" in
  *PIN*)
    # M4: verify that the entered PIN matches the existing one
    pin_cmd verify >/dev/null 2>&1 || { echo "FAIL: entered PIN does not match the existing Android PIN"; exit 1; }
    echo "    existing PIN verified"
    ;;
  *)
    # M1: never echo set-pin output; fail loudly
    pin_cmd set-pin >/dev/null 2>&1 || { echo "FAIL: could not set PIN (is Gatekeeper running?)"; exit 1; }
    echo "    PIN set"
    ;;
esac

echo "==> Restarting AppSupport to verify"
systemctl restart "$ASVC"
wait_boot || { echo "AppSupport did not boot; check journal"; exit 1; }

# L8: no explicit systemctl start of autounlock + sleep 3; the unit fires via Wants.
# Poll for the autounlock unit to finish (max ~60s).
if [ "$AUTOUNLOCK" = yes ]; then
  i=0
  while [ $i -lt 60 ]; do
    s=$(systemctl is-active appsupport-devicelock-autounlock.service 2>/dev/null) || true
    [ "$s" != "activating" ] && break
    sleep 1; i=$((i+1))
  done
else
  # one-time unlock for this session only; PIN is not stored
  pin_cmd verify >/dev/null 2>&1 || true
fi

# give the unlock a few seconds to take effect
i=0
while [ $i -lt 10 ]; do
  STATE=$($A /system/bin/sh -c 'am get-started-user-state 0' 2>/dev/null) || true
  case "$STATE" in *RUNNING_UNLOCKED*) break;; esac
  sleep 2; i=$((i+1))
done

# H1: verification — check what we actually control
OK=1
grep -q " $ROOTFS_JAR " /proc/self/mountinfo || { echo "FAIL: patch NOT mounted"; OK=0; }
PSHA=$(sha256sum "$PREFIX/services.jar" | cut -d' ' -f1)
CSHA=$($A /system/bin/sh -c 'sha256sum /system/framework/services.jar' 2>/dev/null | cut -d' ' -f1) || true
[ "$CSHA" = "$PSHA" ] || { echo "FAIL: container does not see patched jar"; OK=0; }
$A /system/bin/sh -c 'dumpsys lock_settings' 2>/dev/null | grep -q 'CredentialType.*PIN' || { echo "FAIL: no PIN credential set"; OK=0; }
case "$STATE" in *RUNNING_UNLOCKED*) ;; *) echo "FAIL: user 0 not unlocked (state: ${STATE:-unknown})"; OK=0;; esac
if [ "$OK" = 1 ]; then
  echo
  echo "Install OK. Apps requiring a device lock should now work."
else
  echo
  echo "Install completed but verification failed (see above)."
  exit 1
fi

if [ "$AUTOUNLOCK" != yes ]; then
  echo
  echo "AUTOUNLOCK=no: after each AppSupport restart the Android user starts 'locked'"
  echo "until you enter the PIN in an app prompt (or run: sudo ./unlock.sh)."
fi
