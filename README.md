# appsupport-devicelock

Enable a working Android **device lock** (screen-lock PIN) inside Jolla Sailfish OS's
Android AppSupport, so Android apps that refuse to run without one start working again —
for example the Volvo Cars app's remote engine start, and many banking apps.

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
   unit. The bind is applied **only if the live jar's sha256 matches the exact version it was
   built from**, so a Sailfish/AppSupport update harmlessly disables the patch (logged via
   `logger`) instead of corrupting anything. Patching is done by `tools/dexpatch.py`, pure
   Python — no Android build tools required.

3. **Auto-unlock.** With a PIN set, the Android user boots into `RUNNING_LOCKED` on every
   start, and there is no lock screen in AppSupport to type the PIN on. A systemd unit enters
   the PIN automatically after boot via `locksettings verify`.

## Requirements

- Sailfish OS with Android AppSupport (Android 15 era), aarch64.
- Root access (`devel-su` or `sudo`).
- `python3` on the device.

## Install

```sh
git clone https://github.com/jussirantala/appsupport-devicelock
cd appsupport-devicelock
sudo ./install.sh          # prompts for the PIN (hidden); nothing else needed
```

Optionally `cp config.example config` first to preset `PIN`, `INSTANCE`
(normally `defaultuser`) and `AUTOUNLOCK`. If `PIN` is left blank the installer
prompts for it (hidden) instead. With `AUTOUNLOCK=yes` the PIN is still saved in the
root-only auto-unlock script; with `AUTOUNLOCK=no` it is not saved anywhere.

`install.sh`:

1. **Runs a compatibility check** (see below) and aborts if the device is unsupported.
   This step changes nothing, except that it may start AppSupport to inspect it.
2. Installs the Gatekeeper files and builds + installs the patched `services.jar`.
3. Installs and enables the systemd unit(s), then restarts AppSupport.
4. **Backs up** the current Android lock state to `/opt/appsupport-devicelock/backup/`
   (root-only, mode 700).
5. Sets the PIN, or checks that the PIN you entered matches one that is already set.
6. Restarts AppSupport again and verifies: the patched jar is bind-mounted, the container
   sees it, Android has a PIN credential, and the Android user is unlocked.

If a step fails partway, run `sudo ./uninstall.sh` to roll back.

After it finishes, open the app and, when it asks for your screen lock, enter the PIN.

### Compatibility check

Before touching anything, the installer confirms: AppSupport is present and its image mounts;
the bundled software Gatekeeper binary exists; the Android ABI (warns if not `arm64-v8a`);
and a **non-destructive trial patch** proving `PhoneWindowManager.isKeyguardSecure` is present
and uniquely patchable in this exact `services.jar`. If any check fails it exits before
modifying the system.

### Auto-unlock vs. manual (`AUTOUNLOCK`)

- `AUTOUNLOCK=yes` (default): the PIN is stored in an on-device script so the Android user
  unlocks automatically at each start. Simplest.
- `AUTOUNLOCK=no`: the PIN is stored nowhere; you enter it in the app's own prompt, and the
  Android user stays "locked" after each AppSupport start until then. Run `sudo ./unlock.sh`
  to unlock manually. More secure — recommended if you set `PIN` to your Sailfish code.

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

While Android still has a PIN, uninstall **keeps the Gatekeeper registration**. Without it,
the PIN could no longer be verified or cleared. Use `--clear-pin` to remove everything.

Backups made by the installer are **kept** on uninstall. `--restore` uses the newest backup if
no file is given. It stops Android's framework, replaces the lock files and restarts
AppSupport. It is best effort, not a guaranteed rollback.

## Security

- With `AUTOUNLOCK=yes` the PIN is stored **in plaintext in a root-only file on the device**
  so the auto-unlock can enter it. The PIN therefore adds **no real security by itself** — your **Sailfish device lock** is what
  actually protects the phone. Keep it enabled.
- Apps that require a device lock will still prompt for this PIN before sensitive actions.
- Making the framework always report a secure keyguard is a deliberate **compatibility
  shim**: it tells Android apps that a lock exists so they stop refusing to run.
- The scripts pass the PIN to Android through stdin, so it never appears in host process
  arguments or shell history.
- The lock-state backups contain data that could be used to brute-force the PIN offline, so
  they are root-only. Don't copy them anywhere.
- Set `AUTOUNLOCK=no` if you want the PIN stored nowhere on disk (at the cost of a manual
  unlock after each AppSupport restart). This is the right choice if you reuse your Sailfish
  device-lock code as the PIN.

## Scope

This is a **device-owner compatibility shim for your own phone**. It enables the device-lock
capability that Android normally provides; it does **not** bypass any individual app's own
authentication, nor any car or account security beyond that.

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
