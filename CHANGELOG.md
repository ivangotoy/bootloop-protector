## v1.8

- Far less work in the background: after the boot the module remembers the zygote and SystemUI processes and only looks whether those two still run; before, it searched through every process of the phone each time. Measured on a Poco F6 Pro with the screen off: 2.08 % -> 0.06 % of one CPU core
- What counts as a boot problem, how often the module looks (every 5 seconds, every 10 once the setup is trusted) and what a rescue does are the same

## v1.7

- The module card no longer says "Rescued: 0 item(s) disabled" after a rescue that switched nothing off
- A boot that started with a rescue waiting for Restore is not trusted, also when the rescue is restored or closed during it
- Trust setup now (bp.sh trust-now) is refused while a rescue waits for Restore, with a message to restore first
- Trust setup now trusts only what ran in this boot: a module switched on, or a script made executable or changed, since the boot stays new and is named in the answer. Without a record of this boot it asks for a reboot
- A module switched on, or a general script made executable or changed, after the boot started is no longer trusted with that boot
- General scripts whose name starts with two dots (..name) are listed, trusted and switched off like the other scripts
- Restore and Enable all count only what they switched back on
- The module card shows every item that waits for Restore, the same number as the WebUI and the Action button, and names the item when only one waits
- Restore one item: tap an item of the rescue twice in the WebUI, or run bp.sh restore-item module:ID|script:PATH; the rescue stays open until nothing waits
- bp.sh rescue-list with nothing waiting and bp.sh log before the first log rotation exit 0
- A rescue by flashing the zip in recovery writes what it switched off to the log, counts only what it switched off, and shows an item it could not switch off as "! Could not disable"
- The installer's "trusted after N minutes" reads the setting like the module does (leading zeros, too many digits, a second =)
- WebUI: a command that fails or gets no answer in time is shown as an error; a setting that could not be saved shows the saved value again, and a failed settings read keeps the settings shown before
- WebUI: the items of a rescue show only real items, not an error line
- WebUI log: "Volume Up pressed", "Not trusting this setup" and "Rescue closed" lines are amber, and "No more reboots until a good boot." is red
- WebUI settings: + on a value between two steps goes to the next step above it
- WebUI: the Gave up box also names level 2 with nothing left to switch off
- Help: the module badges table also lists REMOVING, NOT EXECUTABLE and PROTECTOR
- Help and README: the log is read with bp.sh log, which also shows the older part kept after a rotation
- README: an "After a rescue" section, the full bp.sh command table, and which limits the WebUI can change
- Help, README and WebUI: from SukiSU-Nova 35189 on, Volume Up × 3 on the first boot logo (before the boot animation) reboots into fastbootd; press it during the boot animation for a rescue

## v1.6

- When a file cannot be written (a full /data), Never disable, set-conf and trust-now report
  it and keep the allow list, the config and the trusted setup as they were; before, an allow
  list or the trusted setup could be emptied and the change shown as done. module.prop is kept
  the same way
- The log says "Setup trusted" only when the trusted setup was really recorded
- A rescue counts what it switched off also when the log cannot be written; before, it counted
  nothing and gave up instead of rebooting. An item it could not switch off is not counted
- Level 1 rescue with an empty trusted setup treats every module and script as new
- Numbers with a leading zero (08, 09) in the config and the state files are read as decimal;
  a damaged state value falls back to its default instead of stopping the boot script
- The boot counter is synced to storage right after it is written, so a hard reset right after
  cannot lose it
- Never disable entries match the way the lists are read (spaces, CR and comments do not count),
  names that start with a dash work, and a script name the list cannot hold is refused
- Appends to hand-edited config and allow-list files start a line of their own; the YABP
  allow-list migration keeps every entry
- Enable all reports how many modules it enabled; before, it said "Enabled 0 module(s)"
- With a rescue waiting for Restore, a SystemUI that is down is no longer failed at once
  ("SystemUI not running for <years>s"): it gets the normal 30 seconds
- bp.sh works when started by its bare name from the module folder
- A reboot started with adb reboot is no longer logged as "SystemUI is not running", and a slow shutdown can no longer be taken for a SystemUI failure
- Help and README: a rescue waiting for Restore is not undone by uninstalling; restore first

## v1.5

- Help: the Log section is in the contents now, so a tap takes you straight to it

## v1.4

- Help: one phone Back leaves the help page. Before, every tap in the contents added a step, and the page's own back arrow only went back to the top of the help page
- Help: every command sits in a box with a COPY button, the tables read well on a phone, and a back-to-top arrow shows once you scroll down

## v1.3

- Fixed an endless reboot loop: a SystemUI or soft reboot loop that starts after the boot and
  is not caused by a module (or is caused by a module set to Never disable) now ends in
  "Gave up" after one rescue, instead of a rescue and a reboot every few minutes
- A level 1 rescue that finds nothing it may switch off goes on with level 2 right away,
  without a reboot that could not change anything
- Level 2 and the recovery rescue keep the active metamodule (KernelSU / SukiSU, for example
  meta-mm). Before, it was switched off too, so modules lost their mounted files and the root
  manager refused to install any module until it was enabled again by hand
- Volume Up rescue now works for the whole boot timeout (it stopped after 150 seconds), and the
  key watcher is fully stopped once the boot completes
- Recovery rescue: the count on the module card shows only the items switched off by that flash
- The installer shows your own "trusted after N minutes" setting

## v1.2

- The WebUI opens fast again on a quick reopen: no more waiting about 8 seconds for the status

## v1.1

- The WebUI opens much faster: status and settings show up first, and the module list
  needs far less work per module
- Log: auto refresh no longer jumps back to the top while you scroll through older lines
- Log: new copy button
- Log: new save button - writes the log with a short report (version, phone, root manager,
  settings, rescue state, modules) to the Download folder, handy for bug reports
- Flashing the zip in recovery now resets the boot counter, so the first boot after it
  does not start another rescue
- A rescue records each item before switching it off, so Restore never misses one

## v1.0

First release.

- Catches boot loops, stuck boots, zygote crash loops, soft reboot loops and SystemUI failures
- Smart rescue: first switches off only the modules and scripts that are new or changed since your trusted setup, everything only if that does not help
- Gives up instead of rebooting forever when the problem is not caused by modules
- Restore brings back exactly what a rescue disabled
- Never disable switch for modules and scripts that must always keep running
- Volume Up × 3 during the boot animation starts a rescue by hand
- Flash the zip in TWRP to switch off all modules when the phone cannot boot at all
- WebUI with Status, Modules, Settings and Log tabs, plus a full help page
- Status on the module card in the root manager
- No internet, all data in one folder: /data/adb/bootloop-protector
- Cleans up the leftovers of Yet Another Bootloop Protector on install
