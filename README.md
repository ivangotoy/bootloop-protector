<p align="center">
  <img src="bootloop-protector.png" alt="Bootloop Protector" width="100%">
</p>

<h1 align="center">Bootloop Protector</h1>

<p align="center">
  A root module that watches every boot and switches off the module that breaks it,
  so you get a working phone back without a computer or a recovery.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/KernelSU-supported-2dd4bf">
  <img src="https://img.shields.io/badge/SukiSU%20Ultra-supported-2dd4bf">
  <img src="https://img.shields.io/badge/APatch-supported-2dd4bf">
  <img src="https://img.shields.io/badge/Magisk-supported-2dd4bf">
  <img src="https://img.shields.io/badge/license-MIT-7ecb35">
</p>

---

## What it does

When a module or a general script stops the phone from starting, crashes the system again
and again, or breaks SystemUI, Bootloop Protector switches off the cause and reboots.
It works on its own - there is nothing to press.

It does not switch off everything at once. It remembers your **trusted setup** and first
switches off only what is **new or changed** - the module you just flashed or updated.
Everything else keeps running.

It needs no internet, no other module and no build tools. It is pure shell plus a WebUI.

## What it detects

| Problem | How it is caught |
|---|---|
| **Boot loop** | The phone restarts before the boot finishes. After 3 failed boots in a row the next boot starts a rescue. |
| **Stuck boot** | The boot animation never ends. After 180 s the phone is rebooted and the boot counts as failed. The first boot after a system update (a new Android build) may take much longer: its first attempt gets 900 s on its own. |
| **Zygote crash loop** | The boot animation starts over without a real reboot. 4 zygote restarts during boot start a rescue at once. |
| **Soft reboot loop** | After the boot, zygote restarts 4 times within 5 minutes. A single soft reboot is normal and ignored. |
| **SystemUI failure** | SystemUI restarts 3 times within 60 s, or stays down for 30 s. Can be switched off. |

Failed boots, boot timeout and zygote restarts (also for the soft reboot loop) can be changed in the WebUI, and the
SystemUI monitor can be switched off; the 5-minute soft reboot window and the SystemUI limits are fixed.

Charging while the phone is switched off starts a short boot on some phones that never completes. Such a
charger-mode boot is not counted as a failed boot and is not watched.

## Smart rescue

1. After a good boot the protector records every enabled module and executable general script
   with a fingerprint (version, boot scripts, `system.prop`, `sepolicy.rule` and the files it adds
   to the system). After 10 minutes without problems this becomes the **trusted setup**.
2. **Level 1** switches off only what is new or changed since the trusted setup.
3. If the problem comes back, **level 2** switches off every module and general script, except the
   ones set to **Never disable** and the active metamodule (KernelSU / SukiSU). When level 1 finds
   nothing it may switch off, level 2 runs right away, without an extra reboot.
4. If even that does not help, or level 2 has nothing left to switch off, the problem is not caused
   by modules. The protector **gives up** and stops rebooting, so it can never become the reason for
   a loop itself - also for SystemUI and soft reboot loops that start after the boot.

The protector never switches itself off and remembers exactly what each rescue disabled, so
**Restore** brings back only those items - not the modules you turned off yourself.

## Rescue by hand

- **Volume Up × 3** during the boot animation starts a rescue. Wait for the boot animation: from
  SukiSU-Nova 35189 on, Volume Up × 3 on the first boot logo (before the animation) reboots into
  fastbootd instead. Volume Down is left alone on purpose: KernelSU and SukiSU use Volume Down × 3
  for their own safe mode.
- **Disable all** in the WebUI works like a level 2 rescue.
- **Flash the module zip in TWRP** (or another custom recovery) when the phone cannot boot far
  enough to run the protector. It installs nothing there - it switches off all modules and
  general scripts (except Never disable and the metamodule) and records them, so Restore works
  after the boot.

## After a rescue

The Status tab of the WebUI shows a red **Rescue happened** section with the time, the reason
and everything that was switched off, and the module card says `⚠️ Rescued ...` with how many
items wait for Restore (or the name, when it is one). Then:

- **Restore all** switches everything back on. Use it after you removed or fixed the bad
  module, or to test again. The **Action** button on the module card does the same.
- **One item**: tap an item in the list twice (or `bp.sh restore-item`) to switch only it
  back on, and reboot. A boot loop it causes is caught again; the rescue stays open until
  nothing waits.
- **Keep disabled** closes the rescue; the items stay off until you switch them on in the
  root manager.

While a rescue waits, the setup is not trusted and **Trust setup now** is refused: restore first.
What Restore switches back on runs after the next reboot. **Gave up** (both levels used, or nothing
left to switch off) clears at the next good boot, or with Restore all, one item, Keep disabled,
Enable all or a recovery flash.

## WebUI

<img width="300" alt="bootloop-protector WebUI" src="https://raw.githubusercontent.com/nikakvo/bootloop-protector/refs/heads/main/bootloop-protector.jpg" />

Open it from the module card in your root manager (in Magisk, with a WebUI app such as KsuWebUI).

- **Status** - protection state, rescue details with Restore / Keep disabled, watchers, actions
- **Modules** - every module and general script with its state (trusted, new, updated,
  disabled by rescue, reboot pending) and a **Never disable** switch
- **Settings** - failed boots, boot timeout, zygote limit, trust time, SystemUI monitor,
  Volume Up rescue
- **Log** - everything the protector did, newest first, with copy and save to `Download`
  (the saved file starts with a short report for bug reports)

The module card in the root manager also shows the state at a glance:
`🛡️ Armed | Boot 🟢 | SystemUI 🟢 | Setup trusted 🟢`.

## Install

1. Uninstall any other bootloop protector first (two of them would fight each other).
   Leftovers of Yet Another Bootloop Protector are cleaned up automatically.
2. Flash the zip in KernelSU, SukiSU Ultra, APatch or Magisk and reboot. The zip is on the
   [Releases](https://git.digtvbg.com/ivangotoy/bootloop-protector/releases) page of this
   repository; later updates show up in the root manager.
3. Use the phone normally for 10 minutes - the setup becomes trusted.

## Files

Everything lives in one folder, `/data/adb/bootloop-protector`, and survives module updates.
Uninstalling the module removes it. A rescue waiting for Restore is not undone by the
uninstall: tap Restore first, or the rescued modules and scripts stay off.

| File | Content |
|---|---|
| `config` | settings |
| `allowed-modules.txt` | modules set to Never disable |
| `allowed-scripts.txt` | scripts set to Never disable |
| `bp.log` | log, rotated at 512 KB |
| `state/` | boot counter, trusted setup, rescue records, Android build of the last good boot |

## Commands

Everything the WebUI does also works from a root terminal:

```sh
# status
su -c 'sh /data/adb/modules/bootloop-protector/bp.sh status'

# modules with their state
su -c 'sh /data/adb/modules/bootloop-protector/bp.sh modules'

# bring back what the last rescue disabled
su -c 'sh /data/adb/modules/bootloop-protector/bp.sh restore'

# bring back one item of it, as bp.sh rescue-list prints it (the rescue stays open while others wait)
su -c 'sh /data/adb/modules/bootloop-protector/bp.sh restore-item module:example_mod'

# trust what ran in this boot right away; what was switched on (or a script changed) since the boot stays new
# (refused while a rescue waits for Restore: restore first)
su -c 'sh /data/adb/modules/bootloop-protector/bp.sh trust-now'

# read the log (older part first, also after a rotation)
su -c 'sh /data/adb/modules/bootloop-protector/bp.sh log'

# save the log with a short report to Download
su -c 'sh /data/adb/modules/bootloop-protector/bp.sh save-log'
```

All commands of `bp.sh` (without arguments it prints this list and exits 1):

| Command | What it does | Prints |
|---|---|---|
| `status` | protection state | `key=value` lines: attempts, level, trust, watchers, rescue, log size |
| `modules` | every module with its state | id, name, version, state, Never disable (0/1), tab-separated |
| `scripts` | every general script with its state | folder, name, path, state, Never disable (0/1), tab-separated |
| `conf` | the settings as they are used | `KEY=value` lines |
| `set-conf KEY VALUE` | changes a setting, range checked | `ok`, or why not |
| `allow-module ID 0\|1` | sets Never disable for a module | `ok`, or why not |
| `allow-script NAME 0\|1` | sets Never disable for a general script | `ok`, or why not |
| `rescue-list` | what waits for Restore | `module:ID` and `script:PATH` lines |
| `restore` | switches on everything that waits, closes the rescue | how many items it re-enabled |
| `restore-item module:ID\|script:PATH` | switches on one item that waits; the rescue stays open while others wait | what it re-enabled, or why not |
| `dismiss` | closes the rescue, the items stay off | a confirmation, or why not (exit 1) |
| `disable-all` | switches off every module and general script like a level 2 rescue | how many items it disabled |
| `enable-all` | switches on every module and what a rescue switched off | how many modules it enabled |
| `trust-now` | trusts what ran in this boot (refused while a rescue waits) | what stays new, or why not |
| `restart-systemui` | restarts SystemUI, not counted as a crash | a confirmation, or why not (exit 1) |
| `log` | the log, older part first | the log |
| `save-log` | saves the log with a short report to Download | the name of the saved file |
| `clear-log` | empties the log | a confirmation, or why not (exit 1) |

## Limits

- A module that breaks the phone before the root manager runs any script (a broken kernel or
  boot image) cannot be caught - flash the zip in recovery.
- A hard boot loop needs the failed boots to happen first, because the phone restarts before
  anything can react. Lower *Failed boots before a rescue* for a faster reaction.
- On Magisk: Magisk documents its own Safe Mode. After two boots in a row that did not finish, it
  switches every module off, this one too, before any module script runs, so the boot-loop rescue
  does not run there. Switch Bootloop Protector back on in Magisk afterwards. Zygote crash loops,
  Volume Up × 3 and SystemUI crash loops are caught inside the boot and come first.
- After Magisk's Safe Mode switches every module off, the count of failed boots is kept: with
  *Failed boots before a rescue* at 2, the first boot after Bootloop Protector is switched back on can
  start a rescue.
- Changes made directly to the system partition, outside of modules, are not undone.

## Tests

Off-device tests for the module scripts (run from the repo folder):

```
BP_TEST_SH=mksh sh tests/run.sh
```

They need mksh, bash or busybox ash; dash cannot run the module scripts.

## Credits

The idea of counting failed boots comes from
[Yet Another Bootloop Protector](https://github.com/Magisk-Modules-Alt-Repo/YetAnotherBootloopProtector)
by rhythmcache. Bootloop Protector is a new implementation written from scratch.

## License

[MIT](LICENSE) © Tears Burn (nikakvo)

## More KernelSU modules

Check out my other great KernelSU modules here: https://git.digtvbg.com/explore/repos?q=kernelsu-module&topic=1
