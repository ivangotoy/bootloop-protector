## v1.8

- Far less work in the background: after the boot the module remembers the zygote and SystemUI processes and only looks whether those two still run; before, it searched through every process of the phone each time. Measured on a Poco F6 Pro with the screen off: 2.08 % -> 0.06 % of one CPU core
- What counts as a boot problem, how often the module looks (every 5 seconds, every 10 once the setup is trusted) and what a rescue does are the same

### Fork changes after v1.7-ci26

- The background watch of v1.8 could miss a loop of soft reboots on a phone with a 64-bit and a 32-bit zygote
  (SystemUI monitor off), and a SystemUI that stays down when another program got its old process number;
  both end in a rescue here
- The lighter background watch of v1.8 also works when a full check finds more than one SystemUI process (a
  second user of the phone has one of its own); upstream then does the full check every time. In both, a
  SystemUI process that starts later is watched only from the next full check on
- An app can give a process of its own the name of SystemUI or of the zygote: such a process that ended and came
  again a few times led to a rescue, and it hid a SystemUI that was down; the watch, bp.sh status and
  restart-systemui now take only processes that run under the uid of SystemUI or, for the zygote, as root
- Holding Power while the phone charges switched off goes on into the full boot on some phones; that boot
  is now counted, watched and rescued like any other; before, it was taken for charger mode
- The boot timeout and the 60 seconds after the boot are measured with the time since the start of the
  phone; before, a clock that was set during the boot could reboot a healthy phone or count the boot as
  good too soon
- Releases (fork build): the command that ends what the build left running was refused by the kill of the
  build image and the error was hidden; it works now, and a kill that fails stops the release
- A boot script or module whose name holds the two characters \t or \n is switched off by a rescue and comes
  back with Restore also when the shell is mksh (the sh of Android), also after a rescue from recovery; before,
  such a script kept running
- WebUI Modules, bp.sh modules and scripts: a tab, line feed, \t or markup in a name no longer forges the state
  of an item or runs as part of the page; a tab or line feed in a folder or file name is shown as a space
- save-log: the file name ends in 8 random hex digits (bootloop-protector-DATE-TIME-RANDOM.log) and only a new
  file is written; before, an app could make the file first and read the report, or a folder of that name
  got the answer "Saved" with nothing saved
- Releases (fork build): a zip that was changed after the build step, and a commit older than the last
  release (a failed run started again), stop the release; before, both were published

## v1.7

- Help, README and WebUI: from SukiSU-Nova 35189 on, Volume Up × 3 on the first boot logo (before the boot animation) reboots into fastbootd; press it during the boot animation for a rescue

### Fork changes after v1.7-ci25

- bp.sh allow-module bootloop-protector answers "ok" for 1 (the module is never disabled anyway) and
  "Bootloop Protector is never disabled" with exit 1 for 0; before, it printed nothing and exited 0
  either way
- WebUI Settings: the note on where all data lives also names the state/ folder (boot counter, trusted
  setup, rescue records), like the help page and README; before, it left it out

### Fork changes after v1.7-ci24

- Install: when another bootloop protector (Magisk Bootloop Protector, AshReXcue, Bootloop Saver or
  Bootloop Guardian) is installed and not marked for removal, the installer names it and says to
  uninstall it, then installs as usual; before, only Yet Another Bootloop Protector was checked

### Fork changes after v1.7-ci23

- Releases (fork build): when the forge took the update.json push but its reply was lost, the redo
  found main already naming the release and stopped with a failed empty commit and no error line;
  it now ends there as done
- Releases (fork build): a fetch of main that fails while update.json is committed after the release was
  published stops with an error line saying the release is published and update.json may not name it;
  before, the run ended with git's own message only
- Help, Log: the EVENTS text named only failures, rescues, good boots, system update and charger mode
  lines; it now says EVENTS keeps every red, amber and green line (also restarts, warnings, restores and
  a trusted setup) and leaves out the rest, like the line that starts a normal boot and the name of each
  item a rescue switches off
- Help, Log: the list of what the saved log's report holds left out the kernel version; it names it now

### Fork changes after v1.7-ci22

- WebUI Log: the lines for the first boot after a system update (longer boot timeout) and for a boot
  in charger mode are shown in amber and stay visible under EVENTS; before, they had no colour and
  EVENTS hid them

### Fork changes after v1.7-ci21

- A boot in charger mode (charging while the phone is switched off), which on some phones runs the
  module's boot scripts and never completes, is no longer counted as a failed boot and is not watched;
  before, charging a switched-off phone a few times could start a rescue on the next real boot
- The first boot after a system update (an Android build other than the one of the last good boot) may
  take much longer: its first attempt gets a boot timeout of 900 s on its own, once per build; a later
  attempt (also after a rescue), and a boot with the same build, keep the Boot timeout setting. The
  build is recorded at every good boot
- Installing an update over a trusted setup says "Your trusted setup and settings are kept." instead of
  "After the next boot the module learns your setup.", which read as if protection started over

### Fork changes

- Help and README: on Magisk, Magisk's own Safe Mode switches every module off (this one too) after two boots
  in a row that did not finish, before the boot-loop rescue runs; switch the protector back on afterwards
- README: the zip is on the Releases page of this repository, and later updates show up in the root manager
- Help: the Commands box lists rescue-list and restore-item, to bring back one item from a root terminal
- The Volume Up watcher is stopped at the end of the boot only while it still runs: when getevent
  ended early (no input device), its old process ids, which may belong to other processes by then,
  are no longer signalled
- Volume Up × 3 read in the last moments of the boot (after the last check, before the boot completed)
  starts the rescue; before, it was dropped when the watcher stopped
- Restart SystemUI (WebUI, bp.sh restart-systemui) says "Could not restart SystemUI (not running or kill
  refused)" and exits 1 when no SystemUI process was found or the kill failed, and the WebUI shows it
  as an error; before, it said "SystemUI restarted." and paused the SystemUI monitor for 30 s anyway
- Help and README Limits: after Magisk's Safe Mode the count of failed boots is kept, so with "Failed boots
  before a rescue" at 2 the first boot after switching the protector back on can start a rescue
- Keep disabled (bp.sh dismiss) and Clear log (bp.sh clear-log) say "Could not close the rescue" or "Could not
  clear the log" and exit 1 when the files cannot be removed; before, they said the rescue was closed or the
  log cleared, and the WebUI showed it as done
- Releases (fork build): the build and the off-device tests, which run as the unprivileged build user, can
  no longer set the environment or the PATH of the later release steps through the runner's step files; a
  build or test run that writes them stops the release
- Releases (fork build): when another commit lands on main while a release publishes, the release commits
  its update.json on top of it (up to 5 tries) instead of stopping with update.json still naming the
  release before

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

### Fork fixes

- The module card no longer says "Rescued: 0 item(s) disabled. Tap Action to restore them" after a rescue
  that switched nothing off; it shows the rescue only while items wait for Restore, like the Action button and the WebUI
- A boot that started with a rescue waiting for Restore is not trusted, also when the rescue is restored or closed
  during it; before, a Restore before the trust point could make the restored modules show as new, or an updated
  module behind the rescue as trusted. The next boot is trusted as usual
- Trust setup now (and bp.sh trust-now) is refused while a rescue waits for Restore, with a message to restore first;
  before, it trusted a setup without the rescued items, which then looked new after the restore
- A module switched on in the root manager, or a general script made executable, in the minute between
  "Boot completed" and "Good boot" did not run in that boot and is no longer trusted with it; before, it became
  trusted, and a boot loop it caused found nothing new for level 1 and switched off everything at level 2
- General scripts whose name starts with two dots (..name) are listed, trusted and switched off by level 2 and
  Disable all like the other scripts; before, they were skipped and kept running
- WebUI: a command that fails or gets no answer in time is shown as an error; before, an action showed nothing,
  a Never disable or setting switch stayed on a value that was not saved, and a failed first read stopped the
  page from refreshing. A setting step that could not be saved shows the saved value again
- Help: the module badges table also lists REMOVING, NOT EXECUTABLE and PROTECTOR
- Trust setup now (bp.sh trust-now) trusts only what ran in this boot: a module switched on or a script made
  executable since the boot stays new and is named in the answer; before, it was trusted without having run.
  Without a record of this boot (written at its start) it refuses and asks for a reboot
- A general script changed after the boot started is no longer trusted with its new content, by Trust setup now
  or by the trust after the boot; it stays new until a later boot trusts it. Before, it was trusted without having run,
  and a boot loop it caused found nothing new for level 1 and switched off everything at level 2
- WebUI log: "Volume Up pressed", "Not trusting this setup" and "Rescue closed" lines show amber instead of red like a
  rescue, and "No more reboots until a good boot." shows red instead of green like a good boot
- Restore and Enable all count only what they switched back on; before, a script that already ran again (switched
  on by hand, or listed twice) or an item that could not be switched on was counted, and a script listed twice was
  logged twice
- The module card shows every item that waits for Restore, the same number as the WebUI and the Action button, and names
  the item when only one waits; before, it showed only what the last rescue switched off, so after a level 1 and a level 2
  rescue it said fewer items than Restore brings back
- Restore one item: tap an item of the rescue twice in the WebUI, or bp.sh restore-item module:ID|script:PATH, to switch
  only it back on; the rescue stays open (and the setup untrusted) until nothing waits, and a boot loop it causes is
  rescued again
- Releases (fork build) run the off-device tests on the built tree first, as the unprivileged build user; a failing
  test stops the release
- Releases (fork build) no longer merge upstream changes on their own: a release stops when upstream has commits
  that are not in the fork yet, so only upstream code merged (and reviewed) in the fork is released
- WebUI: Restore all, Keep disabled, Restart SystemUI, Disable all and Enable all show an answer that is not
  their own (a shell error, no answer) as an error; before, any answer showed as done
- bp.sh rescue-list with nothing waiting and bp.sh log before the log was first rotated exit 0; before, they exited 1
  for a good answer
- Help and README: the command to read the log is bp.sh log, which also shows the older part kept after a
  rotation; before, it was cat bp.log, which missed it
- A rescue by flashing the zip in recovery writes what it switched off and how many items to the log, like a rescue
  at boot; before, the log held one line without the items
- A rescue by flashing the zip in recovery counts only what it switched off, and shows an item it could not switch off
  as such ("! Could not disable"); before, such an item was shown as disabled and counted
- WebUI: clearing the log shows an answer that is not bp.sh's own (a shell error, no answer) as an error; before, it
  always said "Log cleared"
- WebUI: a settings read that gets no settings back (a shell error, no answer) is shown as an error and keeps the
  settings shown before; before, the settings showed "undefined" and a step started from the lowest value
- WebUI: the items of a rescue show only real items; before, an error line in the answer was drawn as an item to
  restore
- README: names the limits that can be changed in the WebUI; before, it said all of them can, also the fixed soft
  reboot window and SystemUI limits
- README: an "After a rescue" section (Restore all and the Action button, one item, Keep disabled, trust and Gave up
  while a rescue waits); before, only the help page said what to do after a rescue
- The installer's "trusted after N minutes" reads the setting like the module does; before, it showed a value with
  leading zeros as written (010) and a value of 10 or more digits instead of the default 10, with two shell errors,
  and a value with a second = (5=3) as its first part instead of the default 10
- WebUI settings: + on a value between two steps (set by hand, for example 7 failed boots) goes to the next step
  above it; before, it skipped that step (7 went to 10)
- WebUI: the Gave up box also names the other way to give up, level 2 with nothing left to switch off; before, it
  always said both rescue levels were used
- README: Gave up also clears with one item, Keep disabled, Enable all and a recovery flash; before, it named only a
  good boot and Restore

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

### Fork build (Forgejo)

- Updates come from the Forgejo build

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
