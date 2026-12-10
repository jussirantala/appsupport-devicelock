# appsupport-devicelock

An Android AppSupport compatibility shim for Sailfish OS, **not an Android lock screen**.
It lets you set an Android PIN, provides a way to unlock the Android user after boot, and
makes the framework report a secure keyguard. That may satisfy some apps' device-lock
checks, but does not guarantee that any particular app or feature will work.

## The problem

Sailfish's AppSupport (an Android 15 container) ships a Gatekeeper HAL binary but never
registers it, and it has no `KeyguardService` / lock screen at all. Two things follow:

1. Android has no lock credential, and `locksettings set-pin` fails with an
   `IllegalStateException` from `gatekeeperd` — there is no Gatekeeper backend to store a PIN.
2. Even apps that only call `KeyguardManager.isKeyguardSecure()` are told "no lock",
   because `PhoneWindowManager.isKeyguardSecure()` in the framework always returns `false`.

Affected apps show messages like *"Activate screen lock in Android settings"* and block
their secure features (remote start, unlock, payments, …).

## How it works

Three small, reversible pieces:

1. **Gatekeeper.** AppSupport already contains
   `/system/bin/hw/android.hardware.gatekeeper@1.0-service.software`; it just isn't
   registered because it is missing from the VINTF manifest. We add two static files into
   the persistent host directory `/opt/appsupport/vendor/etc/`:
   a manifest fragment (`vintf/manifest/gatekeeper.xml`) and an init script
   (`init/gatekeeper-software.rc`) that starts the service. After this,
   `locksettings set-pin` works and the PIN survives restarts (the software Gatekeeper uses
   a stable key).

2. **services.jar patch.** Because AppSupport has no `KeyguardService`,
   `PhoneWindowManager.isKeyguardSecure()` always returns `false`. We patch that one method
   in `services.jar` to return `true`. The original jar is read-only (squashfs) and is **not**
   modified — a patched copy is bind-mounted over it at each AppSupport start by a systemd
   unit. If the underlying jar's SHA-256 differs from the original used to build the patch,
   the unit logs the mismatch and skips the mount. This can happen after an AppSupport
   update. Patching is done by `tools/dexpatch.py`, pure Python — no Android build tools
   required.

3. **Auto-unlock.** With a PIN set, the Android user boots into `RUNNING_LOCKED` on every
   start, and there is no lock screen in AppSupport to type the PIN on. A systemd unit enters
   the PIN automatically after boot via `locksettings verify`.

## Requirements

- Sailfish OS with Android AppSupport (Android 15 era), aarch64.
- Root access (`devel-su` or `sudo`).
- `python3` on the device.

## Install

**Before you install:** Auto-unlock is enabled by default and stores the Android PIN in
plaintext on the phone. Use a separate PIN, not your Sailfish device-lock code. For manual
unlock, copy `config.example` to `config`, set `AUTOUNLOCK=no`, and leave `PIN` blank so
the installer prompts for it.

```sh
git clone https://github.com/jussirantala/appsupport-devicelock
cd appsupport-devicelock
# If using manual unlock, create and edit config here before running the installer.
sudo ./install.sh
```

The optional `config` file also lets you override `INSTANCE` (normally `defaultuser`).
If you put a `PIN` in `config`, it stays there in plaintext regardless of `AUTOUNLOCK`.
Otherwise the installer prompts for the PIN with terminal echo disabled.

`install.sh`:

1. **Runs a compatibility check** (see below) and aborts if the device is unsupported.
   This step changes nothing, except that it may start AppSupport to inspect it.
2. Installs the Gatekeeper files and builds + installs the patched `services.jar`.
3. Installs and enables the systemd unit(s), then restarts AppSupport.
4. **Attempts to back up** the current Android lock state to
   `/opt/appsupport-devicelock/backup/` (root-only directory, mode 700). A saved archive
   may be incomplete.
5. Sets the PIN, or checks that the PIN you entered matches one that is already set.
6. Restarts AppSupport again and verifies: the patched jar is bind-mounted, the container
   sees it, Android has a PIN credential, and the Android user is unlocked.

If installation fails partway, `sudo ./uninstall.sh` can remove the shim but does not undo
any PIN change. See [Uninstall](#uninstall) before clearing or restoring lock state.

The install checks above do not test individual apps. Try the feature you need after
Android is unlocked; any additional authentication is app-specific.

### Compatibility check

Before installing files, the installer checks that AppSupport is present, expects an
unpatched `services.jar`, and may start AppSupport to access the image. It checks for
an executable software Gatekeeper binary and runs a dry-run patch that must match
`PhoneWindowManager.isKeyguardSecure` exactly once. It reports the Android version and
warns on ABIs other than `arm64-v8a`; neither is a runtime compatibility guarantee.

### Auto-unlock vs. manual (`AUTOUNLOCK`)

- `AUTOUNLOCK=yes` (default): the PIN is stored in an on-device script so the Android user
  unlocks automatically at each start. Simplest.
- `AUTOUNLOCK=no`: no auto-unlock script is installed. The installer unlocks Android once
  for the current session. After each subsequent AppSupport start, run `sudo ./unlock.sh`
  and enter the Android PIN. Do not rely on an app prompt to unlock the Android user.

## After a Sailfish / AppSupport update

If `services.jar` changed, the patch auto-disables itself (apps may complain again). Rebuild
it against the new framework, entering the **same PIN** as before:

```sh
sudo ./uninstall.sh   # keeps the PIN and the Gatekeeper registration
sudo ./install.sh
```

## Uninstall

```sh
sudo ./uninstall.sh                    # remove the shim, keep the Android PIN
sudo ./uninstall.sh --clear-pin        # also clear the PIN (prompts for it)
sudo ./uninstall.sh --restore [FILE]   # also restore a lock backup (best effort)
```

Uninstall **keeps the Gatekeeper registration** if Android reports a credential or the
lock state cannot be determined. It removes the registration only when Android reports no
credential. Use `--clear-pin` if you also want to remove the Android PIN.

Backups made by the installer are **kept** on uninstall. `--restore` uses the newest backup if
no file is given. It stops Android's framework, replaces the lock files and restarts
AppSupport. It is best effort, not a guaranteed rollback.

## Security

- Keep your **Sailfish device lock** enabled. This shim does not lock the phone or add an
  Android lock screen. Its framework patch reports a secure keyguard even if no PIN is set.
- With `AUTOUNLOCK=yes`, the installed auto-unlock script stores the PIN in plaintext and is
  set to mode 700. During installation, the PIN also appears in a host `sed` process argument
  while that script is generated. The stdin handoff to AppSupport does not prevent this.
- To avoid saving a plaintext PIN in the repo config or installed script, leave `PIN` blank
  in `config` and set `AUTOUNLOCK=no`. Android still stores credential data. Use a PIN
  distinct from your Sailfish device-lock code in either mode.
- Lock-state backups contain credential data that could be used to guess the PIN offline.
  Keep them private.

## Scope

This shim is for your own phone. It changes what Android reports about the keyguard;
it does not implement a lock screen or change any app's own authentication.

Do **not** commit Jolla's `services.jar` — it is Jolla's copyrighted framework. This repo
ships only the patch tool; each user patches their own copy. (`.gitignore` excludes `*.jar`
and your `config`.)

## Layout

| Path | Purpose |
|------|---------|
| `install.sh` / `uninstall.sh` | Installer / remover |
| `config.example` | Optional; copy to `config` to preset `PIN`, `INSTANCE`, `AUTOUNLOCK` |
| `files/gatekeeper.xml` | VINTF manifest fragment registering the Gatekeeper HAL |
| `files/gatekeeper-software.rc` | init script starting the software Gatekeeper |
| `tools/dexpatch.py` | Patches `isKeyguardSecure` in a dex inside a jar |
| `tools/build-patch.sh` | Builds a patched `services.jar`, prints the original's sha256 |
| `tools/patch-apply.sh.in` | Per-start bind-mount script (templated) |
| `tools/autounlock.sh.in` | Per-start PIN-entry script (templated) |
| `unlock.sh` | Manually unlock the Android user (for `AUTOUNLOCK=no`) |
| `systemd/*.service.in` | systemd unit templates |

Installed files live under `/opt/appsupport-devicelock/` and `/opt/appsupport/vendor/etc/`;
systemd units in `/etc/systemd/system/`.

## License

MIT — see [LICENSE](LICENSE).
