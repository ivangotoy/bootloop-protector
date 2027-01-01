#!/bin/sh
# Off-device tests for Bootloop Protector.
#   sh tests/run.sh
# Syntax checks of every script, then the real module scripts run against a
# fake /data/adb (BP_ROOT, see common.sh) with stub Android commands.
# BP_TEST_SH picks the shell that runs the module scripts (default: sh).
# tests/module-ci-release.sh runs .forgejo/module-ci.sh (build, test, release) against a fake forge.
# tests/webui.js runs the WebUI script of webroot/index.html under node (skipped without node).
# tests/ is not part of the module zip (.forgejo/module-ci.conf lists what is packed).

REPO=$(cd "$(dirname "$0")/.." && pwd)
SH=${BP_TEST_SH:-sh}
PASS=0
FAIL=0
SKIP=0

# The module reboots through this path: never run where it exists
[ -e /system/bin/reboot ] && { echo "refusing to run: /system/bin/reboot exists"; exit 1; }
command -v timeout >/dev/null 2>&1 || { echo "timeout command is needed"; exit 1; }

W=$(mktemp -d) || exit 1
trap 'rm -rf "$W"' EXIT
trap 'exit 1' INT TERM

ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; }
skip() { SKIP=$((SKIP + 1)); echo "skip $1"; }
check() { _n=$1; shift; if "$@"; then ok "$_n"; else bad "$_n"; fi; }
has() { grep -Fq -e "$2" "$1" 2>/dev/null; }
hasx() { grep -Fxq -e "$2" "$1" 2>/dev/null; }
not() { if "$@"; then return 1; else return 0; fi; }

# ---------- declared checks ----------

for f in "$REPO"/*.sh "$REPO"/META-INF/com/google/android/update-binary; do
  check "syntax ${f#"$REPO"/}" $SH -n "$f"
done
if command -v bash >/dev/null 2>&1; then
  check "syntax .forgejo/module-ci.sh" bash -n "$REPO/.forgejo/module-ci.sh"
else
  skip "syntax .forgejo/module-ci.sh (no bash)"
fi
if command -v python3 >/dev/null 2>&1; then
  for j in update.json .forgejo/update.json; do
    check "json $j" python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$REPO/$j"
  done
  if python3 -I -c 'import yaml' 2>/dev/null; then
    check "yaml .forgejo/workflows/module-release.yml" \
      python3 -I -c 'import yaml,sys; yaml.safe_load(open(sys.argv[1]))' "$REPO/.forgejo/workflows/module-release.yml"
  else
    skip "yaml .forgejo/workflows/module-release.yml (no python3 yaml)"
  fi
else
  skip "json and yaml checks (no python3)"
fi

# ---------- stub Android commands ----------

mkdir -p "$W/bin"
REAL_DATE=$(command -v date)
cat > "$W/bin/date" <<EOF
#!/bin/sh
# while a test keeps \$STUB_R/clock.unset, the log stamp is that of a clock not set yet (1970)
if [ -f "\$STUB_R/clock.unset" ] && [ "\$1" = '+%Y-%m-%d %H:%M:%S' ]; then
  echo "1970-01-01 00:00:07"
  exit 0
fi
# while a test keeps \$STUB_R/save.stamp, every save-log runs in that second (the time in the file name)
if [ -f "\$STUB_R/save.stamp" ] && [ "\$1" = '+%Y%m%d-%H%M%S' ]; then
  cat "\$STUB_R/save.stamp"
  exit 0
fi
# date +%s is a clock that moves STUB_TICK seconds per call
if [ "\$1" = +%s ]; then
  t=\$(( \$(cat "\$STUB_R/clock") + \${STUB_TICK:-1} ))
  echo "\$t" > "\$STUB_R/clock"
  echo "\$t"
  exit 0
fi
exec "$REAL_DATE" "\$@"
EOF
cat > "$W/bin/getprop" <<'EOF'
#!/bin/sh
case "$1" in
  sys.boot_completed) cat "$STUB_R/boot_completed" 2>/dev/null ;;
  sys.shutdown.requested)
    # answers "shutting down" after STUB_SHUTDOWN_AFTER questions, which ends service.sh
    n=$(( $(cat "$STUB_R/shutdown.n" 2>/dev/null || echo 0) + 1 ))
    echo "$n" > "$STUB_R/shutdown.n"
    [ "$n" -gt "${STUB_SHUTDOWN_AFTER:-0}" ] && echo 1
    ;;
  sys.powerctl) cat "$STUB_R/powerctl" 2>/dev/null ;;
  # zygote runs unless a test writes $STUB_R/zygote.svc (an empty file = no answer)
  init.svc.zygote) if [ -f "$STUB_R/zygote.svc" ]; then cat "$STUB_R/zygote.svc"; else echo running; fi ;;
  # boot mode (charger = charging while switched off) from $STUB_R/bootmode, none when it is missing
  ro.bootmode) cat "$STUB_R/bootmode" 2>/dev/null ;;
  # 1 = the owner held Power in charger mode and init went on into the full boot, from
  # $STUB_R/from_charger, none when it is missing
  sys.boot_from_charger_mode) cat "$STUB_R/from_charger" 2>/dev/null ;;
  # build fingerprint from $STUB_R/fingerprint, none when it is missing
  ro.build.fingerprint) cat "$STUB_R/fingerprint" 2>/dev/null ;;
  # which zygotes the phone has (zygote64_32 = two) from $STUB_R/ro.zygote, none when it is missing
  ro.zygote) cat "$STUB_R/ro.zygote" 2>/dev/null ;;
esac
exit 0
EOF
cat > "$W/bin/setprop" <<'EOF'
#!/bin/sh
echo "setprop $*" >> "$STUB_R/calls"
EOF
# no process ever matches unless a test adds $R/pidof, whose pids are above any pid_max
# or belong to processes the test started: nothing else can be signalled
printf '#!/bin/sh\n[ -x "$STUB_R/pidof" ] && exec "$STUB_R/pidof" "$@"\nexit 1\n' > "$W/bin/pidof"
# pgrep finds no process; each call is recorded
printf '#!/bin/sh\necho "pgrep $*" >> "$STUB_R/calls"\nexit 1\n' > "$W/bin/pgrep"
# chmod fails while a test keeps $STUB_R/chmod.fail (a script that cannot be switched off)
REAL_CHMOD=$(command -v chmod)
cat > "$W/bin/chmod" <<EOF
#!/bin/sh
[ -f "\$STUB_R/chmod.fail" ] && exit 1
exec "$REAL_CHMOD" "\$@"
EOF
# touch fails while a test keeps $STUB_R/touch.fail (a module that cannot be switched off)
REAL_TOUCH=$(command -v touch)
cat > "$W/bin/touch" <<EOF
#!/bin/sh
[ -f "\$STUB_R/touch.fail" ] && exit 1
exec "$REAL_TOUCH" "\$@"
EOF
# sleep returns at once; a test sees each one through $STUB_R/sleep. The seconds since the start of
# the phone ($STUB_R/proc/uptime) go on by STUB_TICK in each, as the clock does per date +%s
cat > "$W/bin/sleep" <<'EOF'
#!/bin/sh
if [ -f "$STUB_R/proc/uptime" ]; then
  read -r up idle < "$STUB_R/proc/uptime"
  case "$up" in [0-9]*) echo "$((${up%%.*} + ${STUB_TICK:-$1})).${up#*.} $idle" > "$STUB_R/proc/uptime" ;; esac
fi
[ -x "$STUB_R/sleep" ] && exec "$STUB_R/sleep" "$@"
exit 0
EOF
cat > "$W/bin/sync" <<'EOF'
#!/bin/sh
# help text from $STUB_R/sync.help when a test sets one; every sync is logged,
# a sync of a file with what the file holds at that moment
if [ "$1" = --help ]; then
  if [ -f "$STUB_R/sync.help" ]; then cat "$STUB_R/sync.help"; else echo "Usage: sync [-df] [FILE]..."; fi
  exit 0
fi
c=""; [ $# -gt 0 ] && c=" holds $(cat "$1" 2>/dev/null)"
echo "sync $*$c" >> "$STUB_R/calls"
EOF
# proc_file PID STATE UTIME START [UID [PPID [NAME]]] - the files stat and status of a process below
# $STUB_R/proc (parent 1 and the thread name "main" when not given). Without UID it is the process it
# was: its status stays and only its stat changes
cat > "$W/bin/proc_file" <<'EOF'
#!/bin/sh
d=$STUB_R/proc/$1
mkdir -p "$d"
[ -n "$5" ] && printf 'Name:\t%s\nUmask:\t0077\nState:\t%s\nTgid:\t%s\nPid:\t%s\nPPid:\t%s\nTracerPid:\t0\nUid:\t%s\t%s\t%s\t%s\nGid:\t%s\t%s\t%s\t%s\n' \
  "${7:-main}" "$2" "$1" "$1" "${6:-1}" "$5" "$5" "$5" "$5" "$5" "$5" "$5" "$5" > "$d/status"
while read -r k v; do
  case "$k" in Name:) name=$v ;; PPid:) ppid=$v ;; esac
done < "$d/status"
echo "$1 ($name) $2 $ppid 0 0 0 -1 4194560 9 9 9 9 $3 7 0 0 20 0 99 0 $4 1 1" > "$d/stat"
EOF
chmod 755 "$W/bin"/*

# A shell with sleep built in (mksh) would skip the sleep stub and wait for real: there the
# scripts are sourced by a shell in which sleep is a function that runs the stub ($0 = script)
RUN_SH=$SH
if $SH -c 'type sleep' 2>/dev/null | grep -q builtin; then
  printf '#!/bin/sh\nexec %s -c '"'"'sleep() { "%s/bin/sleep" "$@"; }; . "$0"'"'"' "$@"\n' "$SH" "$W" > "$W/run-sh"
  chmod 755 "$W/run-sh"
  RUN_SH=$W/run-sh
fi

# ---------- fake device ----------

# setup NAME - fresh /data/adb with this module, its data folder and defaults
setup() {
  R="$W/$1"
  ADB="$R/data/adb"
  MOD="$ADB/modules/bootloop-protector"
  DATA="$ADB/bootloop-protector"
  mkdir -p "$MOD" "$DATA/state" "$ADB/service.d" "$R/proc"
  cp "$REPO/module.prop" "$MOD/module.prop"
  cp "$REPO/defaults/config" "$REPO/defaults/allowed-modules.txt" "$REPO/defaults/allowed-scripts.txt" "$DATA/"
  conf VOLKEY_RESCUE 0
  conf SYSTEMUI_MONITOR 0
  echo 1700000000 > "$R/clock"
  echo "15.23 40.10" > "$R/proc/uptime"
  : > "$R/calls"
}

conf() { sed -i "s/^$1=.*/$1=$2/" "$DATA/config"; }
state() { cat "$DATA/state/$1" 2>/dev/null; }

# add_mod ID [VERSION] - an enabled module with a boot script
add_mod() {
  mkdir -p "$ADB/modules/$1"
  printf 'id=%s\nname=Example %s\nversion=%s\nversionCode=1\n' "$1" "$1" "${2:-v1}" > "$ADB/modules/$1/module.prop"
  printf '#!/system/bin/sh\n' > "$ADB/modules/$1/service.sh"
}

add_script() { printf '#!/system/bin/sh\n' > "$ADB/service.d/$1"; chmod 755 "$ADB/service.d/$1"; }

# ran_record - what service.sh records at the start of a boot (state/ran): this boot's id and every
# module and script switched on now (scripts with their checksum); trust - that record, then bp.sh trust-now
ran_record() {
  {
    echo "boot:$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
    for _m in "$ADB"/modules/*/; do
      _m=${_m%/}
      [ -f "$_m/disable" ] || [ -f "$_m/remove" ] || printf '%s\n' "module:${_m##*/}"
    done
    for _s in "$ADB"/service.d/* "$ADB"/service.d/.[!.]* "$ADB"/service.d/..?*; do
      [ -f "$_s" ] && [ -x "$_s" ] && printf '%s\n' "script:$_s $(cksum < "$_s" | cut -d' ' -f1)"
    done
  } > "$DATA/state/ran"
}
trust() { ran_record; run bp.sh trust-now; }

# run SCRIPT [ARGS] - the real script from the repo (from the copy in $FROM when a test sets it), output in $R/out
FROM=""
run() {
  _s=$1
  shift
  (cd "$R" && PATH="$W/bin:$PATH" BP_ROOT="$R" STUB_R="$R" timeout 120 $RUN_SH "${FROM:-$REPO}/$_s" "$@") > "$R/out" 2>&1
  _rc=$?
  # a script stopped by the timeout (124 GNU, 143 busybox) did not reach its own end
  case $_rc in 124|143) bad "$_s in ${R##*/} stopped by the 120 s timeout" ;; esac
  return $_rc
}

# run_nofsz SCRIPT [ARGS] - like run, but every file write of the script fails (a full /data):
# file size limit 0 with SIGXFSZ ignored. Output and exit status come back through a pipe,
# which the limit does not cover; $R/out ends with "exit N"
run_nofsz() {
  _s=$1
  shift
  (cd "$R" && PATH="$W/bin:$PATH" BP_ROOT="$R" STUB_R="$R" \
    sh -c 'trap "" XFSZ; ulimit -f 0; "$@"; echo "exit $?"' sh timeout 120 $SH "$REPO/$_s" "$@") 2>&1 | cat > "$R/out"
}

rebooted() { has "$R/calls" "setprop sys.powerctl reboot"; }
disabled() { [ -f "$ADB/modules/$1/disable" ]; }
executable() { [ -x "$ADB/service.d/$1" ]; }

# ---------- post-fs-data.sh ----------

setup pfd-first
run post-fs-data.sh
check "post-fs-data: first boot counts attempt 1" [ "$(state attempts)" = 1 ]
check "post-fs-data: module card shows booting" has "$MOD/module.prop" "description=⏳ Booting... (attempt 1 of 3 allowed)"
check "post-fs-data: first boot does not reboot" not rebooted

check "post-fs-data: boot counter synced after it is written, that file only" [ "$(grep '^sync' "$R/calls")" = "sync $DATA/state/attempts holds 1" ]

setup pfd-sync-nofile
echo "Usage: sync" > "$R/sync.help"
run post-fs-data.sh
check "post-fs-data: sync without FILE support is not called" not has "$R/calls" "sync"
check "post-fs-data: boot still counted without a one-file sync" [ "$(state attempts)" = 1 ]

# the boot at the limit (attempt 3 of MAX_ATTEMPTS 3) is still allowed: only the boot after it rescues
setup pfd-at-limit
add_mod example_mod
echo 2 > "$DATA/state/attempts"
run post-fs-data.sh
check "post-fs-data: boot at the limit counted, card shows attempt 3 of 3" sh -c '[ "$(cat "$1")" = 3 ] && grep -qx "description=⏳ Booting... (attempt 3 of 3 allowed)" "$2"' sh "$DATA/state/attempts" "$MOD/module.prop"
check "post-fs-data: boot at the limit starts no rescue" sh -c '[ ! -e "$1/modules/example_mod/disable" ] && [ ! -e "$1/bootloop-protector/state/rescue.list" ] && ! grep -q RESCUE "$1/bootloop-protector/bp.log"' sh "$ADB"
check "post-fs-data: boot at the limit: no reboot" not rebooted

# charging while switched off: the boot is not counted, also at the limit, and changes nothing
setup pfd-charger
add_mod example_mod
echo 3 > "$DATA/state/attempts"
echo charger > "$R/bootmode"
run post-fs-data.sh
check "post-fs-data, charger mode: boot not counted" [ "$(state attempts)" = 3 ]
check "post-fs-data, charger mode at the limit: no rescue, no reboot" sh -c '[ ! -e "$1/modules/example_mod/disable" ] && [ ! -e "$1/bootloop-protector/state/rescue.list" ] && ! grep -q "setprop sys.powerctl reboot" "$2"' sh "$ADB" "$R/calls"
check "post-fs-data, charger mode: logged, card and counter file untouched" sh -c 'grep -q "Charger mode (phone switched off) - boot not counted" "$1" && ! grep -q "^description=⏳" "$2" && ! grep -q "^sync" "$3"' sh "$DATA/bp.log" "$MOD/module.prop" "$R/calls"

# only sys.boot_from_charger_mode=1 is a full boot: any other answer is charger mode
for c in 0 true; do
  setup "pfd-charger-from-$c"
  add_mod example_mod
  echo 3 > "$DATA/state/attempts"
  echo charger > "$R/bootmode"
  echo "$c" > "$R/from_charger"
  run post-fs-data.sh
  check "post-fs-data, charger mode, sys.boot_from_charger_mode $c: logged, not counted, no rescue, no reboot" sh -c 'grep -q "Charger mode (phone switched off) - boot not counted" "$1/bootloop-protector/bp.log" && [ "$(cat "$1/bootloop-protector/state/attempts")" = 3 ] && [ ! -e "$1/modules/example_mod/disable" ] && ! grep -q "setprop sys.powerctl reboot" "$2"' sh "$ADB" "$R/calls"
done

# Power held in charger mode: the full boot goes on in the same kernel, ro.bootmode stays charger.
# It is a boot like any other: counted, and rescued at the limit
setup pfd-from-charger
echo charger > "$R/bootmode"
echo 1 > "$R/from_charger"
run post-fs-data.sh
check "post-fs-data, full boot from charger mode: counted as attempt 1" [ "$(state attempts)" = 1 ]
check "post-fs-data, full boot from charger mode: card shows booting, not logged as charger mode" sh -c 'grep -qx "description=⏳ Booting... (attempt 1 of 3 allowed)" "$1" && ! grep -q "Charger mode" "$2"' sh "$MOD/module.prop" "$DATA/bp.log"
setup pfd-from-charger-loop
add_mod example_mod
echo 3 > "$DATA/state/attempts"
echo charger > "$R/bootmode"
echo 1 > "$R/from_charger"
run post-fs-data.sh
check "post-fs-data, full boot from charger mode above the limit: rescue, reboots" sh -c '[ -e "$1" ] && grep -q "setprop sys.powerctl reboot" "$2"' sh "$ADB/modules/example_mod/disable" "$R/calls"

for c in empty zeros nul 08 junk; do
  setup "pfd-state-$c"
  conf MAX_ATTEMPTS 10
  case $c in
    empty) : > "$DATA/state/attempts"; want=1 ;;
    zeros) printf '00' > "$DATA/state/attempts"; want=1 ;;
    nul) printf '\000\000' > "$DATA/state/attempts"; want=1 ;;
    08) echo 08 > "$DATA/state/attempts"; want=9 ;;
    junk) echo 3x > "$DATA/state/attempts"; want=1 ;;
  esac
  run post-fs-data.sh
  check "post-fs-data: attempts file '$c' read as a number, boot counted" [ "$(state attempts)" = "$want" ]
  check "post-fs-data: attempts file '$c' does not stop the boot stage" has "$MOD/module.prop" "Booting"
done

setup pfd-state-level-junk
add_mod example_mod
echo 1x > "$DATA/state/level"
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "boot loop with a damaged level file: rescue still runs" disabled example_mod

setup pfd-level2
add_mod example_mod
add_mod example_keep
add_mod example_meta
ln -s ../modules/example_meta "$ADB/metamodule"
echo example_keep >> "$DATA/allowed-modules.txt"
add_script example.sh
add_script keep.sh
echo keep.sh >> "$DATA/allowed-scripts.txt"
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "boot loop without trusted setup: level 2" [ "$(state level)" = 2 ]
check "level 2: module disabled" disabled example_mod
check "level 2: never-disable module kept" not disabled example_keep
check "level 2: metamodule kept" not disabled example_meta
check "level 2: script disabled" not executable example.sh
check "level 2: never-disable script kept" executable keep.sh
check "level 2: rescue list records the module" hasx "$DATA/state/rescue.list" "module:example_mod"
check "level 2: rescue list records the script" hasx "$DATA/state/rescue.list" "script:$ADB/service.d/example.sh"
check "level 2: attempts reset" [ "$(state attempts)" = 0 ]
check "level 2: reboots" rebooted

setup pfd-log-unwritable
add_mod example_mod
add_script example.sh
mkdir "$DATA/bp.log"
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "log not writable: rescue still disables the module and the script" sh -c '[ -f "$1/modules/example_mod/disable" ] && [ ! -x "$1/service.d/example.sh" ]' sh "$ADB"
check "log not writable: rescue counts what it disabled" hasx "$DATA/state/last-rescue" "count=2"
check "log not writable: reboots instead of giving up" sh -c '[ ! -e "$1" ] && grep -q "setprop sys.powerctl reboot" "$2"' sh "$DATA/state/gaveup" "$R/calls"

setup pfd-disable-fails
add_mod example_mod
echo 3 > "$DATA/state/attempts"
if [ "$(id -u)" = 0 ]; then
  skip "rescue, module folder not writable (root writes any folder)"
else
  chmod 555 "$ADB/modules/example_mod"
  run post-fs-data.sh
  chmod 755 "$ADB/modules/example_mod"
  check "rescue, module cannot be switched off: not counted" hasx "$DATA/state/last-rescue" "count=0"
  check "rescue, module cannot be switched off: no reboot" not rebooted
fi

setup pfd-chmod-fails
add_script example.sh
echo 3 > "$DATA/state/attempts"
touch "$R/chmod.fail"
run post-fs-data.sh
rm -f "$R/chmod.fail"
check "rescue, script cannot be switched off: still executable" executable example.sh
check "rescue, script cannot be switched off: not counted" hasx "$DATA/state/last-rescue" "count=0"
check "rescue, script cannot be switched off: no reboot" not rebooted

setup pfd-dash-name
add_script -x.sh
printf '%s\n' -x.sh >> "$DATA/allowed-scripts.txt"
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "never-disable script named -x.sh kept by a rescue" executable -x.sh

setup pfd-level1
add_mod example_a
add_mod example_b
trust
check "trust-now: trusted setup recorded" [ -s "$DATA/state/baseline" ]
add_mod example_new
add_mod example_b v2
run bp.sh modules
check "modules: unchanged module is trusted" hasx "$R/out" "example_a	Example example_a	v1	trusted	0"
check "modules: updated module is changed" hasx "$R/out" "example_b	Example example_b	v2	changed	0"
check "modules: added module is new" hasx "$R/out" "example_new	Example example_new	v1	new	0"
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "boot loop with trusted setup: level 1" [ "$(state level)" = 1 ]
check "level 1: new module disabled" disabled example_new
check "level 1: updated module disabled" disabled example_b
check "level 1: unchanged module kept" not disabled example_a
check "level 1: reboots" rebooted
run bp.sh restore
check "restore: re-enables what the rescue disabled" hasx "$R/out" "Re-enabled 2 item(s). Reboot to apply."
check "restore: modules enabled again" not disabled example_new
check "restore: rescue list closed" [ ! -f "$DATA/state/rescue.list" ]

setup pfd-empty-baseline
trust
add_mod example_new
add_mod example_other
echo example_other >> "$DATA/allowed-modules.txt"
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "trusted empty setup: level 1 disables the new module" disabled example_new
check "trusted empty setup: level 1" [ "$(state level)" = 1 ]

setup pfd-gaveup
add_mod example_mod
touch "$ADB/modules/example_mod/disable"
echo 2 > "$DATA/state/level"
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "both levels used: gives up" [ -f "$DATA/state/gaveup" ]
check "both levels used: no reboot" not rebooted
check "gave up: module card says so" has "$MOD/module.prop" "description=❌ Gave up"

setup pfd-desc-tmp-fails
mkdir "$MOD/module.prop.tmp"
run post-fs-data.sh
check "module card temp copy not writable: module.prop kept" hasx "$MOD/module.prop" "id=bootloop-protector"

# ---------- service.sh ----------

setup svc-good
add_mod example_mod
conf TRUST_MINUTES 1
echo 1 > "$R/boot_completed"
echo 2 > "$DATA/state/attempts"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=30 run service.sh
check "service: good boot resets attempts" [ "$(state attempts)" = 0 ]
check "service: good boot logged" has "$DATA/bp.log" "Good boot"
check "service: setup trusted after TRUST_MINUTES" has "$DATA/bp.log" "Setup trusted after 1 min without problems"
check "service: trusted setup holds the module" has "$DATA/state/baseline" "module:example_mod "
check "service: no reboot" not rebooted

setup svc-no-candidate
add_mod example_mod
conf TRUST_MINUTES 1
echo 1 > "$R/boot_completed"
# the snapshot of this boot is gone before the trust point (trust-now removes it)
cat > "$R/pidof" <<'EOF'
#!/bin/sh
rm -f "$STUB_R/data/adb/bootloop-protector/state/candidate"
exit 1
EOF
chmod 755 "$R/pidof"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=30 run service.sh
check "service: no snapshot of this boot at the trust point: no trusted setup" [ ! -e "$DATA/state/baseline" ]
check "service: no snapshot of this boot at the trust point: trust not logged" not has "$DATA/bp.log" "Setup trusted after"
check "service: no snapshot of this boot at the trust point: good boot still logged" has "$DATA/bp.log" "Good boot"

setup svc-sysui-after-rescue
add_mod example_mod
touch "$ADB/modules/example_mod/disable"
echo module:example_mod > "$DATA/state/rescue.list"
printf 'time=1600000000\nlevel=1\nreason=example\ncount=1\n' > "$DATA/state/last-rescue"
conf SYSTEMUI_MONITOR 1
conf TRUST_MINUTES 1
echo 1 > "$R/boot_completed"
# SystemUI goes down in the same poll that skips trusting the setup
cat > "$R/pidof" <<'EOF'
#!/bin/sh
[ "$1" = com.android.systemui ] || exit 1
grep -q "Not trusting this setup" "$STUB_R/data/adb/bootloop-protector/bp.log" && exit 1
echo 99999999
EOF
chmod 755 "$R/pidof"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=60 run service.sh
check "service: SystemUI down after the trust check gets its 30 s" has "$DATA/bp.log" "FAILURE: SystemUI not running for 30s"

setup svc-sysui-shutdown
conf SYSTEMUI_MONITOR 1
echo 1 > "$R/boot_completed"
# SystemUI runs at first, then stops because of a reboot that only sets sys.powerctl
cat > "$R/pidof" <<'EOF'
#!/bin/sh
[ "$1" = com.android.systemui ] || exit 1
if [ -f "$STUB_R/sysui.seen" ]; then echo reboot > "$STUB_R/powerctl"; exit 1; fi
touch "$STUB_R/sysui.seen"
echo 99999999
EOF
chmod 755 "$R/pidof"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=100 run service.sh
check "service: SystemUI stopped by a reboot is not logged" not has "$DATA/bp.log" "SystemUI is not running"
check "service: SystemUI stopped by a reboot is no failure" not has "$DATA/bp.log" "FAILURE"
check "service: SystemUI stopped by a reboot: no reboot by the module" not rebooted

setup svc-sysui-zygote-stopping
conf SYSTEMUI_MONITOR 1
echo 1 > "$R/boot_completed"
# adb reboot on his phone: no property is readable, init stops zygote, SystemUI goes
cat > "$R/pidof" <<'EOF'
#!/bin/sh
[ "$1" = com.android.systemui ] || exit 1
if [ -f "$STUB_R/sysui.seen" ]; then echo stopping > "$STUB_R/zygote.svc"; exit 1; fi
touch "$STUB_R/sysui.seen"
echo 99999999
EOF
chmod 755 "$R/pidof"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=60 run service.sh
check "service: SystemUI gone while zygote is stopping is not logged" sh -c 'grep -q "Good boot" "$1" && [ -f "$2" ] && ! grep -q "SystemUI is not running" "$1"' sh "$DATA/bp.log" "$R/zygote.svc"
check "service: SystemUI gone while zygote is stopping is no failure" not has "$DATA/bp.log" "FAILURE"
check "service: SystemUI gone while zygote is stopping: no reboot by the module" not rebooted

setup svc-sysui-zygote-restarting
conf SYSTEMUI_MONITOR 1
echo 1 > "$R/boot_completed"
# a crashed zygote shows restarting: SystemUI down still counts
cat > "$R/pidof" <<'EOF'
#!/bin/sh
[ "$1" = com.android.systemui ] || exit 1
if [ -f "$STUB_R/sysui.seen" ]; then echo restarting > "$STUB_R/zygote.svc"; exit 1; fi
touch "$STUB_R/sysui.seen"
echo 99999999
EOF
chmod 755 "$R/pidof"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=60 run service.sh
check "service: SystemUI down while zygote is restarting is logged" has "$DATA/bp.log" "SystemUI is not running"
check "service: SystemUI down while zygote is restarting fails after 30 s" has "$DATA/bp.log" "FAILURE: SystemUI not running for 30s"

setup svc-sysui-zygote-no-answer
conf SYSTEMUI_MONITOR 1
echo 1 > "$R/boot_completed"
# late in a shutdown every command dies at once: pidof and getprop answer nothing
cat > "$R/pidof" <<'EOF'
#!/bin/sh
[ "$1" = com.android.systemui ] || exit 1
if [ -f "$STUB_R/sysui.seen" ]; then : > "$STUB_R/zygote.svc"; exit 1; fi
touch "$STUB_R/sysui.seen"
echo 99999999
EOF
chmod 755 "$R/pidof"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=60 run service.sh
check "service: SystemUI gone while getprop answers nothing is not logged" sh -c 'grep -q "Good boot" "$1" && [ -f "$2" ] && ! grep -q "SystemUI is not running" "$1"' sh "$DATA/bp.log" "$R/zygote.svc"
check "service: SystemUI gone while getprop answers nothing is no failure" not has "$DATA/bp.log" "FAILURE"

setup svc-sysui-one-poll
conf SYSTEMUI_MONITOR 1
echo 1 > "$R/boot_completed"
# SystemUI missing in one poll only (a shutdown ends the script before the next): not logged
cat > "$R/pidof" <<'EOF'
#!/bin/sh
[ "$1" = com.android.systemui ] || exit 1
n=$(( $(cat "$STUB_R/sysui.n" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_R/sysui.n"
[ "$n" = 3 ] && exit 1
echo 99999999
EOF
chmod 755 "$R/pidof"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=60 run service.sh
check "service: SystemUI missing in one poll only is not logged" sh -c 'grep -q "Good boot" "$1" && [ "$(cat "$2")" -gt 3 ] && ! grep -q "SystemUI is not running" "$1"' sh "$DATA/bp.log" "$R/sysui.n"
check "service: SystemUI missing in one poll only is no failure" not has "$DATA/bp.log" "FAILURE"

setup svc-sysui-ignore-epoch
conf SYSTEMUI_MONITOR 1
echo 1 > "$R/boot_completed"
echo 1800000000 > "$DATA/state/sysui-ignore"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=30 run service.sh
check "service: a 10-digit sysui-ignore time keeps SystemUI ignored" sh -c 'grep -q "Good boot" "$1" && ! grep -q "FAILURE" "$1"' sh "$DATA/bp.log"

setup svc-timeout
conf BOOT_TIMEOUT 60
STUB_TICK=10 STUB_SHUTDOWN_AFTER=100 run service.sh
check "service: stuck boot is rebooted" rebooted
check "service: stuck boot logged" has "$DATA/bp.log" "Boot did not complete in 60s"

# first boot after a system update: a fingerprint other than the one of the last good boot gives
# the first attempt 900 s; a second attempt, no recorded fingerprint or the same one keep BOOT_TIMEOUT
for c in update update-cut second-attempt no-record same; do
  setup "svc-fp-$c"
  conf BOOT_TIMEOUT 60
  echo example/build/b > "$R/fingerprint"
  echo example/build/a > "$DATA/state/fingerprint"
  echo 1 > "$DATA/state/attempts"
  n=100
  case $c in
    update-cut) n=60 ;;
    second-attempt) echo 2 > "$DATA/state/attempts" ;;
    no-record) rm "$DATA/state/fingerprint" ;;
    same) echo example/build/b > "$DATA/state/fingerprint" ;;
  esac
  STUB_TICK=10 STUB_SHUTDOWN_AFTER=$n run service.sh
  case $c in
    update)
      check "service, system update: first attempt logged with 900 s" has "$DATA/bp.log" "System update detected - boot timeout 900s for this boot"
      check "service, system update: stuck first attempt rebooted after 900 s, not 60 s" sh -c 'grep -q "Boot did not complete in 900s" "$1" && ! grep -q "Boot did not complete in 60s" "$1" && grep -q "setprop sys.powerctl reboot" "$2"' sh "$DATA/bp.log" "$R/calls"
      check "service, system update: a failed boot records no fingerprint" [ "$(state fingerprint)" = example/build/a ] ;;
    update-cut)
      check "service, system update: not rebooted at 600 s of the first attempt" sh -c '! grep -q "Boot did not complete" "$1" && ! grep -q "setprop sys.powerctl reboot" "$2"' sh "$DATA/bp.log" "$R/calls" ;;
    *)
      check "service, fingerprint $c: normal boot timeout" sh -c 'grep -q "Boot did not complete in 60s" "$1" && ! grep -q "System update detected" "$1" && grep -q "setprop sys.powerctl reboot" "$2"' sh "$DATA/bp.log" "$R/calls" ;;
  esac
done

# the long limit is given once per build: after a stuck first attempt a rescue sets the counter
# back (attempt 1 again, still no good boot), and that boot keeps BOOT_TIMEOUT
setup svc-fp-after-rescue
conf BOOT_TIMEOUT 60
echo example/build/b > "$R/fingerprint"
echo example/build/a > "$DATA/state/fingerprint"
echo 1 > "$DATA/state/attempts"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=100 run service.sh
echo 1 > "$DATA/state/attempts"
: > "$R/calls"; : > "$R/shutdown.n"; mv "$DATA/bp.log" "$R/bp.log.first"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=100 run service.sh
check "service, system update: the first attempt got 900 s" has "$R/bp.log.first" "Boot did not complete in 900s"
check "service, system update: attempt 1 again after a rescue keeps the normal boot timeout" sh -c 'grep -q "Boot did not complete in 60s" "$1" && ! grep -q "System update detected" "$1" && grep -q "setprop sys.powerctl reboot" "$2"' sh "$DATA/bp.log" "$R/calls"

setup svc-fp-good
echo 1 > "$R/boot_completed"
echo example/build/b > "$R/fingerprint"
echo example/build/a > "$DATA/state/fingerprint"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=20 run service.sh
check "service: a good boot records the build fingerprint" sh -c 'grep -q "Good boot" "$1" && [ "$(cat "$2")" = example/build/b ]' sh "$DATA/bp.log" "$DATA/state/fingerprint"

# a Boot timeout of 900 s already is the longest one: a new build gets no update line and no
# fp-grace record
setup svc-fp-timeout-900
conf BOOT_TIMEOUT 900
echo 1 > "$R/boot_completed"
echo example/build/b > "$R/fingerprint"
echo example/build/a > "$DATA/state/fingerprint"
echo 1 > "$DATA/state/attempts"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=20 run service.sh
check "service, system update with Boot timeout 900: no update line and no fp-grace" sh -c 'grep -q "Good boot" "$1" && ! grep -q "System update detected" "$1" && [ ! -e "$2" ]' sh "$DATA/bp.log" "$DATA/state/fp-grace"

# a good boot where getprop answers no build keeps the build recorded before (an empty record
# would give the next system update no longer boot)
setup svc-fp-good-no-answer
echo 1 > "$R/boot_completed"
rm -f "$R/fingerprint"
echo example/build/a > "$DATA/state/fingerprint"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=20 run service.sh
check "service: a good boot with no build answer keeps the recorded fingerprint" sh -c 'grep -q "Good boot" "$1" && [ "$(cat "$2")" = example/build/a ]' sh "$DATA/bp.log" "$DATA/state/fingerprint"

# a boot that does not complete while getprop answers no build (after an earlier update got its long
# boot): no system update is told from that (normal boot timeout, no update line, fp-grace kept)
setup svc-fp-no-answer
conf BOOT_TIMEOUT 60
rm -f "$R/fingerprint"
echo example/build/a > "$DATA/state/fingerprint"
echo example/build/a > "$DATA/state/fp-grace"
echo 1 > "$DATA/state/attempts"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=100 run service.sh
check "service, no build answer: normal boot timeout, no update line, fp-grace kept" sh -c 'grep -q "Boot did not complete in 60s" "$1" && ! grep -q "System update detected" "$1" && [ "$(cat "$2")" = example/build/a ] && grep -q "setprop sys.powerctl reboot" "$3"' sh "$DATA/bp.log" "$DATA/state/fp-grace" "$R/calls"

setup svc-charger
conf BOOT_TIMEOUT 60
echo charger > "$R/bootmode"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=100 run service.sh
check "service, charger mode: a boot that never completes is not rebooted" not rebooted
check "service, charger mode: no boot wait, logged" sh -c '! grep -q "Boot did not complete" "$1" && grep -q "Charger mode (phone switched off) - not watching this boot" "$1"' sh "$DATA/bp.log"

setup svc-conf-zero
conf TRUST_MINUTES 08
echo 1 > "$R/boot_completed"
STUB_TICK=60 STUB_SHUTDOWN_AFTER=40 run service.sh
check "config 08: read as 8, service keeps running to the trust point" has "$DATA/bp.log" "Setup trusted after 8 min without problems"

setup svc-conf-long
conf BOOT_TIMEOUT 99999999999999999999
STUB_TICK=10 STUB_SHUTDOWN_AFTER=100 run service.sh
check "config with 20 digits: default boot timeout applies" has "$DATA/bp.log" "Boot did not complete in 180s"

# the log is rotated once it is above 512 KB (BP_LOG_MAX): at exactly 524288 bytes it grows, one byte
# more and the next line moves it to bp.log.old (replacing the older one) and starts a new bp.log
setup log-rotate
head -c 524288 /dev/zero | tr '\0' x > "$DATA/bp.log"
echo "example oldest part" > "$DATA/bp.log.old"
run bp.sh set-conf MAX_ATTEMPTS 4
check "log at 512 KB: not rotated, the line is added" sh -c '[ "$(wc -c < "$1")" -gt 524288 ] && tail -n 1 "$1" | grep -q "Setting MAX_ATTEMPTS=4$" && grep -qx "example oldest part" "$2"' sh "$DATA/bp.log" "$DATA/bp.log.old"
cp "$DATA/bp.log" "$R/log.before"
run bp.sh set-conf MAX_ATTEMPTS 5
check "log above 512 KB: moved to bp.log.old, replacing the older part" cmp -s "$R/log.before" "$DATA/bp.log.old"
check "log above 512 KB: the new log holds only the new line" sh -c '[ "$(grep -c . "$1")" = 1 ] && grep -q "Setting MAX_ATTEMPTS=5$" "$1"' sh "$DATA/bp.log"

# a rescue in post-fs-data before the clock is set: its log lines say "(clock not set)" and its time is
# the early clock; service.sh gives it the real time once the boot completed, and the module card
# shows that time
setup svc-early-rescue
add_mod example_mod
echo 3 > "$DATA/state/attempts"
echo 5 > "$R/clock"
touch "$R/clock.unset"
run post-fs-data.sh
check "rescue before the clock is set: log lines say (clock not set)" grep -q "^(clock not set)     \[post-fs-data\] RESCUE level 2" "$DATA/bp.log"
check "rescue before the clock is set: early time recorded" grep -qx "time=6" "$DATA/state/last-rescue"
rm -f "$R/clock.unset"
echo 1700000000 > "$R/clock"
echo 1 > "$R/boot_completed"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=3 run service.sh
rt=$(sed -n 's/^time=//p' "$DATA/state/last-rescue")
check "service: early rescue time replaced by the real time" sh -c '[ "$1" -gt 1700000000 ] && [ "$1" -lt 1700001000 ]' sh "${rt:-0}"
check "service: module card shows the real rescue time" has "$MOD/module.prop" "description=⚠️ Rescued $(date -d "@${rt:-0}" '+%d.%m %H:%M'): example_mod disabled (level 2)."
check "service: early rescue, the rest of the record kept" sh -c 'grep -qx level=2 "$1" && grep -qx count=1 "$1"' sh "$DATA/state/last-rescue"
setup svc-rescue-time-kept
printf 'time=1600000000\nlevel=1\nreason=example\ncount=1\n' > "$DATA/state/last-rescue"
echo module:example_mod > "$DATA/state/rescue.list"
echo 1 > "$R/boot_completed"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=3 run service.sh
check "service: a rescue with a real time keeps it" grep -qx "time=1600000000" "$DATA/state/last-rescue"

# ---------- uninstall.sh ----------

setup uninstall-rescued
add_mod example_mod
touch "$ADB/modules/example_mod/disable"
add_script example.sh
chmod 644 "$ADB/service.d/example.sh"
printf 'module:example_mod\nscript:%s\n' "$ADB/service.d/example.sh" > "$DATA/state/rescue.list"
run uninstall.sh
check "uninstall: exits 0" [ $? = 0 ]
check "uninstall: module disabled by the rescue stays disabled" disabled example_mod
check "uninstall: script disabled by the rescue stays off" not executable example.sh
check "uninstall: data folder removed" [ ! -e "$DATA" ]
check "uninstall: no reboot" not rebooted

setup uninstall-no-data
rm -rf "$DATA"
run uninstall.sh
check "uninstall without a data folder: exits 0" [ $? = 0 ]
check "uninstall without a data folder: none created" [ ! -e "$DATA" ]

# ---------- bp.sh ----------

setup cli-bare-name
cp "$REPO/bp.sh" "$REPO/common.sh" "$MOD/"
(cd "$MOD" && PATH="$W/bin:$PATH" BP_ROOT="$R" STUB_R="$R" timeout 60 $SH bp.sh status) > "$R/out" 2>&1
check "bp.sh started without a path: exits 0" [ $? = 0 ]
check "bp.sh started without a path: prints the version" grep -q "^version=" "$R/out"

setup cli
run bp.sh set-conf BOOT_TIMEOUT 240
check "set-conf: valid value saved" hasx "$DATA/config" "BOOT_TIMEOUT=240"
run bp.sh set-conf BOOT_TIMEOUT 5
check "set-conf: out of range refused" hasx "$R/out" "Out of range"
run bp.sh set-conf BOOT_TIMEOUT '1;x'
check "set-conf: non-number refused" hasx "$R/out" "Bad value"
run bp.sh set-conf PATH 1
check "set-conf: unknown key refused" hasx "$R/out" "Unknown setting"
check "set-conf: refused values change nothing" hasx "$DATA/config" "BOOT_TIMEOUT=240"
run bp.sh set-conf BOOT_TIMEOUT 0300
check "set-conf: leading zero refused" hasx "$R/out" "Bad value"
run bp.sh set-conf BOOT_TIMEOUT 99999999999999999999
check "set-conf: 20 digits refused" hasx "$R/out" "Out of range"
check "set-conf: refused numerals change nothing" hasx "$DATA/config" "BOOT_TIMEOUT=240"
conf TRUST_MINUTES 010
run bp.sh conf
check "conf: 010 is read as 10" hasx "$R/out" "TRUST_MINUTES=10"
run bp.sh allow-module '../example' 1
check "allow-module: path in id refused" hasx "$R/out" "Bad module id"
run bp.sh allow-script 'a/b.sh' 1
check "allow-script: path refused" hasx "$R/out" "Bad script name"
echo keep.sh >> "$DATA/allowed-scripts.txt"
run bp.sh allow-script -x.sh 1
check "allow-script: name starting with - added" hasx "$DATA/allowed-scripts.txt" "-x.sh"
run bp.sh allow-script -x.sh 0
check "allow-script: name starting with - removed" not hasx "$DATA/allowed-scripts.txt" "-x.sh"
check "allow-script: other entries kept" hasx "$DATA/allowed-scripts.txt" "keep.sh"
run bp.sh allow-script 'a#b.sh' 1
check "allow-script: name with # refused" hasx "$R/out" "Bad script name"
check "allow-script: refused name not written" not has "$DATA/allowed-scripts.txt" "a#b.sh"
run bp.sh allow-script ' a.sh' 1
check "allow-script: name with a leading space refused" hasx "$R/out" "Bad script name"
run bp.sh allow-module example_mod 1
check "allow-module: added" hasx "$DATA/allowed-modules.txt" "example_mod"
run bp.sh allow-module example_mod 0
check "allow-module: removed" not hasx "$DATA/allowed-modules.txt" "example_mod"
check "allow-module: comments kept" has "$DATA/allowed-modules.txt" "# Allowed modules"

# this module's own id: Never disable on is what it has already (ok), off cannot be had (said so,
# exit 1); the list is not touched either way
setup fork-cli-allow-self
cp "$DATA/allowed-modules.txt" "$R/list.before"
run bp.sh allow-module bootloop-protector 1
rc=$?
check "allow-module of this module, on: ok, exit 0, list not touched" sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = ok ] && cmp -s "$3" "$4"' sh "$rc" "$R/out" "$R/list.before" "$DATA/allowed-modules.txt"
run bp.sh allow-module bootloop-protector 0
rc=$?
check "allow-module of this module, off: says it is never disabled, exit 1, list not touched" sh -c '[ "$1" = 1 ] && [ "$(cat "$2")" = "Bootloop Protector is never disabled" ] && cmp -s "$3" "$4"' sh "$rc" "$R/out" "$R/list.before" "$DATA/allowed-modules.txt"

setup cli-hand-edited
printf 'example_crlf\r\n  example_sp  \nexample_cmt # a note\nexample_keep\n' >> "$DATA/allowed-modules.txt"
run bp.sh allow-module example_crlf 1
check "allow-module: entry with CR not added twice" [ "$(grep -c example_crlf "$DATA/allowed-modules.txt")" = 1 ]
for id in example_crlf example_sp example_cmt; do
  run bp.sh allow-module "$id" 0
  check "allow-module: hand-edited $id removed" not has "$DATA/allowed-modules.txt" "$id"
done
check "allow-module: hand-edited list keeps other entries" hasx "$DATA/allowed-modules.txt" "example_keep"
run bp.sh allow-script -n 1
check "allow-script: name -n added" hasx "$DATA/allowed-scripts.txt" "-n"

setup cli-no-final-newline
printf 'example_keep' >> "$DATA/allowed-modules.txt"
run bp.sh allow-module example_mod 1
check "allow-module: list without final newline keeps its last entry" hasx "$DATA/allowed-modules.txt" "example_keep"
check "allow-module: list without final newline gets the new entry" hasx "$DATA/allowed-modules.txt" "example_mod"
grep -v '^VOLKEY_RESCUE=' "$DATA/config" | grep -v '^MAX_ATTEMPTS=' > "$R/config"
printf 'VOLKEY_RESCUE=0' >> "$R/config"
cp "$R/config" "$DATA/config"
run bp.sh set-conf MAX_ATTEMPTS 5
run bp.sh conf
check "set-conf: config without final newline gets the new setting" hasx "$R/out" "MAX_ATTEMPTS=5"
check "set-conf: config without final newline keeps its last setting" hasx "$DATA/config" "VOLKEY_RESCUE=0"

# the module card while armed, from the setting and the trusted setup (refresh_desc in common.sh)
setup fork-cli-card-armed
run bp.sh set-conf SYSTEMUI_MONITOR 1
check "module card armed, SystemUI watched, no trusted setup yet" hasx "$MOD/module.prop" "description=🛡️ Armed | Boot 🟢 | SystemUI 🟢 | Learning setup 🟡"
add_mod example_mod
trust
run bp.sh set-conf SYSTEMUI_MONITOR 0
check "module card armed, SystemUI not watched, setup trusted" hasx "$MOD/module.prop" "description=🛡️ Armed | Boot 🟢 | SystemUI ⚪ off | Setup trusted 🟢"

setup cli-list-tmp-fails
echo example_keep >> "$DATA/allowed-modules.txt"
mkdir "$DATA/allowed-modules.txt.tmp"
run bp.sh allow-module example_other 0
check "allow-module: temp copy not writable keeps the list" hasx "$DATA/allowed-modules.txt" "example_keep"
check "allow-module: temp copy not writable is reported" not hasx "$R/out" "ok"

setup cli-list-write-fails
printf 'example_keep\nexample_other\n' >> "$DATA/allowed-modules.txt"
cp "$DATA/allowed-modules.txt" "$R/list.before"
run_nofsz bp.sh allow-module example_other 0
check "allow-module, list copy cannot be written: list unchanged" cmp -s "$R/list.before" "$DATA/allowed-modules.txt"
check "allow-module, list copy cannot be written: no temp copy left" [ ! -e "$DATA/allowed-modules.txt.tmp" ]
check "allow-module, list copy cannot be written: failure reported" sh -c 'grep -qx "Could not write allowed-modules.txt" "$1" && grep -qx "exit 1" "$1"' sh "$R/out"

setup cli-list-unreadable
printf 'example_keep\nexample_other\n' >> "$DATA/allowed-modules.txt"
cp "$DATA/allowed-modules.txt" "$R/list.before"
if [ "$(id -u)" = 0 ]; then
  skip "allow-module, list cannot be read (root reads any file)"
else
  chmod 200 "$DATA/allowed-modules.txt"
  run bp.sh allow-module example_other 0
  chmod 644 "$DATA/allowed-modules.txt"
  check "allow-module, list cannot be read: list unchanged" cmp -s "$R/list.before" "$DATA/allowed-modules.txt"
  check "allow-module, list cannot be read: failure reported, no ok" sh -c 'grep -qx "Could not write allowed-modules.txt" "$1" && ! grep -qx ok "$1"' sh "$R/out"
fi

setup cli-conf-write-fails
cp "$DATA/config" "$R/config.before"
run_nofsz bp.sh set-conf BOOT_TIMEOUT 240
check "set-conf, config cannot be written: config unchanged" cmp -s "$R/config.before" "$DATA/config"
check "set-conf, config cannot be written: failure reported, no ok" sh -c 'grep -qx "Could not write config" "$1" && grep -qx "exit 1" "$1" && ! grep -qx ok "$1"' sh "$R/out"
grep -v '^MAX_ATTEMPTS=' "$DATA/config" > "$R/config.before"
cp "$R/config.before" "$DATA/config"
run_nofsz bp.sh set-conf MAX_ATTEMPTS 5
check "set-conf, new setting cannot be appended: config unchanged" cmp -s "$R/config.before" "$DATA/config"
check "set-conf, new setting cannot be appended: failure reported, no ok" sh -c 'grep -qx "Could not write config" "$1" && grep -qx "exit 1" "$1" && ! grep -qx ok "$1"' sh "$R/out"

setup cli-trust-write-fails
add_mod example_a
trust
cp "$DATA/state/baseline" "$R/baseline.before"
add_mod example_new
ran_record
run_nofsz bp.sh trust-now
check "trust-now, snapshot cannot be written: trusted setup unchanged" cmp -s "$R/baseline.before" "$DATA/state/baseline"
check "trust-now, snapshot cannot be written: no temp copy left" [ ! -e "$DATA/state/baseline.tmp" ]
check "trust-now, snapshot cannot be written: failure reported" sh -c 'grep -qx "Could not write the trusted setup" "$1" && grep -qx "exit 1" "$1" && ! grep -q "now trusted" "$1"' sh "$R/out"

setup cli-enable-all
add_mod example_a
add_mod example_b
touch "$ADB/modules/example_a/disable" "$ADB/modules/example_b/disable"
run bp.sh enable-all
check "enable-all: reports the modules it enabled" hasx "$R/out" "Enabled 2 module(s). Reboot to apply."
check "enable-all: modules enabled" not disabled example_a

# restore counts what it switched on: a script that runs already (switched on by hand, or listed
# twice after a switch-off that failed) or one that cannot be switched on is not counted
setup cli-restore-counts
add_script example.sh
add_script example_hand.sh
touch "$R/chmod.fail"
run bp.sh disable-all
rm -f "$R/chmod.fail"
run bp.sh disable-all
chmod 755 "$ADB/service.d/example_hand.sh"
run bp.sh restore
check "restore: counts only the script it switched on" hasx "$R/out" "Re-enabled 1 item(s). Reboot to apply."
check "restore: script listed twice is logged once" [ "$(grep -c "restored script $ADB/service.d/example.sh$" "$DATA/bp.log")" = 1 ]
check "restore: script switched on by hand is not logged as restored" not has "$DATA/bp.log" "restored script $ADB/service.d/example_hand.sh"
check "restore: the switched-off script runs again" executable example.sh
add_script example.sh
chmod 644 "$ADB/service.d/example.sh"
echo "script:$ADB/service.d/example.sh" > "$DATA/state/rescue.list"
touch "$R/chmod.fail"
run bp.sh restore
rm -f "$R/chmod.fail"
check "restore, script cannot be switched on: not counted" hasx "$R/out" "Re-enabled 0 item(s). Reboot to apply."

setup cli-restore-rm-fails
add_mod example_mod
touch "$ADB/modules/example_mod/disable"
echo module:example_mod > "$DATA/state/rescue.list"
if [ "$(id -u)" = 0 ]; then
  skip "restore and enable-all, module folder not writable (root writes any folder)"
else
  chmod 555 "$ADB/modules/example_mod"
  run bp.sh restore
  check "restore, module cannot be switched on: not counted" hasx "$R/out" "Re-enabled 0 item(s). Reboot to apply."
  run bp.sh enable-all
  check "enable-all, module cannot be switched on: not counted" hasx "$R/out" "Enabled 0 module(s). Reboot to apply."
  chmod 755 "$ADB/modules/example_mod"
fi

# the read commands the WebUI parses: status (key=value lines), log (older file first) and rescue-list
setup cli-status
add_mod example_mod
add_mod example_other
trust
conf MAX_ATTEMPTS 4
echo 2 > "$DATA/state/attempts"
echo 1 > "$DATA/state/level"
touch "$ADB/modules/example_mod/disable" "$ADB/modules/example_other/disable" "$DATA/state/gaveup"
printf 'module:example_mod\nmodule:example_other\n' > "$DATA/state/rescue.list"
printf 'time=1700000000\nlevel=1\nreason=example\ncount=2\n' > "$DATA/state/last-rescue"
printf 'example older line\n' > "$DATA/bp.log.old"
printf 'example newer line\n' > "$DATA/bp.log"
run bp.sh status
check "status: every key the WebUI reads, in order" sh -c '[ "$(cut -d= -f1 "$1" | tr "\n" " ")" = "now uptime version attempts max_attempts level gaveup trusted trusted_time trust_minutes boot_completed systemui_monitor volkey systemui_pid zygote_pid rescue_time rescue_level rescue_reason rescue_count rescue_items log_size " ]' sh "$R/out"
check "status: counter, limit and level" sh -c 'grep -qx attempts=2 "$1" && grep -qx max_attempts=4 "$1" && grep -qx level=1 "$1"' sh "$R/out"
check "status: gave up, trusted, trust time and minutes" sh -c 'grep -qx gaveup=1 "$1" && grep -qx trusted=1 "$1" && grep -q "^trusted_time=[0-9][0-9]*$" "$1" && grep -qx trust_minutes=10 "$1"' sh "$R/out"
check "status: watcher settings" sh -c 'grep -qx systemui_monitor=0 "$1" && grep -qx volkey=0 "$1"' sh "$R/out"
check "status: the waiting rescue" sh -c 'grep -qx rescue_time=1700000000 "$1" && grep -qx rescue_level=1 "$1" && grep -qx rescue_reason=example "$1" && grep -qx rescue_items=2 "$1"' sh "$R/out"
check "status: log size of both log files" grep -qx "log_size=$(cat "$DATA/bp.log.old" "$DATA/bp.log" | wc -c)" "$R/out"
run bp.sh rescue-list
check "rescue-list: the waiting items as recorded" cmp -s "$R/out" "$DATA/state/rescue.list"
run bp.sh log
check "log: the older file first, then the current one" sh -c '[ "$(cat "$1")" = "$(printf "example older line\nexample newer line")" ]' sh "$R/out"
run bp.sh restore
run bp.sh status
check "status without a rescue: only rescue_items=0 of the rescue lines, not gave up" sh -c '[ "$(grep "^rescue_" "$1")" = rescue_items=0 ] && grep -qx gaveup=0 "$1"' sh "$R/out"
run bp.sh rescue-list
rc=$?
check "rescue-list without a rescue: prints nothing" [ ! -s "$R/out" ]
check "rescue-list without a rescue: exits 0" [ "$rc" = 0 ]
rm -f "$DATA/bp.log.old"
run bp.sh log
rc=$?
check "log before a rotation (no bp.log.old): the log, exits 0" sh -c '[ "$1" = 0 ] && [ -s "$2" ] && cmp -s "$2" "$3"' sh "$rc" "$R/out" "$DATA/bp.log"

# every state bp.sh modules and scripts print (column 4, the WebUI badge) and the Never disable flag
# (column 5): learning before a trusted setup, then self, trusted, changed, new, pending, removing,
# disabled by hand and by a rescue; scripts trusted, changed, new, not executable and rescued
setup cli-states
add_mod example_kept
add_mod example_hand
add_script example.sh
run bp.sh modules
check "modules without a trusted setup: learning" hasx "$R/out" "example_kept	Example example_kept	v1	learning	0"
run bp.sh scripts
check "scripts without a trusted setup: learning" hasx "$R/out" "service.d	example.sh	$ADB/service.d/example.sh	learning	0"
add_mod example_pend
add_mod example_upd
add_mod example_rm
add_mod example_resc
add_mod example_chg
add_script example_chg.sh
add_script example_off.sh
add_script example_resc.sh
add_script example_keep.sh
trust
echo example_kept >> "$DATA/allowed-modules.txt"
echo example_keep.sh >> "$DATA/allowed-scripts.txt"
add_mod example_new
add_mod example_chg v2
mkdir -p "$ADB/modules_update/example_pend"
touch "$ADB/modules/example_upd/update" "$ADB/modules/example_rm/remove" \
  "$ADB/modules/example_hand/disable" "$ADB/modules/example_resc/disable"
echo "# changed" >> "$ADB/service.d/example_chg.sh"
add_script example_new.sh
chmod 644 "$ADB/service.d/example_off.sh" "$ADB/service.d/example_resc.sh"
printf 'module:example_resc\nscript:%s\n' "$ADB/service.d/example_resc.sh" > "$DATA/state/rescue.list"
run bp.sh modules
check "modules: this module is self" grep -q "^bootloop-protector	Bootloop Protector	[^	]*	self	0$" "$R/out"
check "modules: trusted module with Never disable" hasx "$R/out" "example_kept	Example example_kept	v1	trusted	1"
check "modules: in modules_update is pending" hasx "$R/out" "example_pend	Example example_pend	v1	pending	0"
check "modules: with an update file is pending" hasx "$R/out" "example_upd	Example example_upd	v1	pending	0"
check "modules: marked for removal is removing" hasx "$R/out" "example_rm	Example example_rm	v1	removing	0"
check "modules: switched off by hand is disabled" hasx "$R/out" "example_hand	Example example_hand	v1	disabled	0"
check "modules: switched off by a rescue is rescued" hasx "$R/out" "example_resc	Example example_resc	v1	rescued	0"
check "modules: updated is changed, added is new" sh -c 'grep -qx "example_chg	Example example_chg	v2	changed	0" "$1" && grep -qx "example_new	Example example_new	v1	new	0" "$1"' sh "$R/out"
check "modules: one line per module folder" [ "$(grep -c . "$R/out")" = 9 ]
run bp.sh scripts
check "scripts: trusted script with Never disable" hasx "$R/out" "service.d	example_keep.sh	$ADB/service.d/example_keep.sh	trusted	1"
check "scripts: unchanged is trusted" hasx "$R/out" "service.d	example.sh	$ADB/service.d/example.sh	trusted	0"
check "scripts: changed is changed" hasx "$R/out" "service.d	example_chg.sh	$ADB/service.d/example_chg.sh	changed	0"
check "scripts: added is new" hasx "$R/out" "service.d	example_new.sh	$ADB/service.d/example_new.sh	new	0"
check "scripts: not executable is off" hasx "$R/out" "service.d	example_off.sh	$ADB/service.d/example_off.sh	off	0"
check "scripts: switched off by a rescue is rescued" hasx "$R/out" "service.d	example_resc.sh	$ADB/service.d/example_resc.sh	rescued	0"

# what a name holds does not change the list: one line of five columns for each item, an ordinary name
# as it stands in module.prop or in the folder
TAB=$(printf '\t')
LF='
'
# mod_named FOLDER NAME [VERSION] - a module with these two in its module.prop; an empty NAME is no name line
mod_named() {
  mkdir -p "$ADB/modules/$1"
  { [ -z "$2" ] || printf 'name=%s\n' "$2"; printf 'version=%s\n' "${3:-v1}"; } > "$ADB/modules/$1/module.prop"
}
# names_setup NAME - a trusted setup that holds none of the items: each one is new
names_setup() {
  setup "$1"
  echo "module:example_old 1" > "$DATA/state/baseline"
}
# listed FILE - $R/out without the line of this module is FILE, byte for byte
listed() { grep -v '^bootloop-protector	' "$R/out" | cmp -s - "$1"; }
# own_rows FIRST3 STATE... - $R/out without the line of this module has one line for each STATE and no other:
# three columns that match FIRST3, the state, 0
own_rows() {
  _p=$1
  shift
  [ "$(grep -v '^bootloop-protector	' "$R/out" | sed "s/^$_p	\([a-z]*\)	0\$/\1/" | sort)" = "$(printf '%s\n' "$@" | sort)" ]
}
# own_rows_any FIRST3 END... - the same with the three columns as they stand, and END = state and switch
own_rows_any() {
  _p=$1
  shift
  [ "$(grep -v '^bootloop-protector	' "$R/out" | sort)" = "$(for _e; do printf '%s\t%s\n' "$_p" "$_e"; done | sort)" ]
}
MOD_COLS='[^	]*	[^	]*	v1'
SCR_COLS='service\.d	[^	]*	[^	]*'

names_setup cli-names
i=0
while IFS= read -r n; do
  i=$((i + 1))
  mod_named "example_$i" "$n"
  add_script "$i $n"
  printf 'example_%s\t%s\tv1\tnew\t0\n' "$i" "$n" >> "$R/want.modules"
  printf 'service.d\t%s\t%s\tnew\t0\n' "$i $n" "$ADB/service.d/$i $n" >> "$R/want.scripts"
  printf '  example_%s  v1  new\n' "$i" >> "$R/want.report"
  printf '  service.d/%s  new  never-disable\n' "$i $n" >> "$R/want.report"
done <<'EOF'
Example  two  spaces
Übergröße Пример
Example 🛡️ 🎉
"Example" it's `quoted`
100% %s %d %%
back\slash
$HOME & * ;
<b>Example &amp; <i>
EOF
run bp.sh modules
check "modules: ordinary names (spaces, umlauts, emoji, quotes, %, backslash, markup) as they stand" listed "$R/want.modules"
run bp.sh scripts
check "scripts: ordinary names (spaces, umlauts, emoji, quotes, %, backslash, markup) as they stand" listed "$R/want.scripts"
# the name column is the name allow-script takes: each script is switched by what the list shows
cut -f2 "$R/out" > "$R/keys"
while IFS= read -r n; do run bp.sh allow-script "$n" 1 < /dev/null; done < "$R/keys"
sed 's/0$/1/' "$R/want.scripts" > "$R/want.allowed"
run bp.sh scripts
check "scripts: allow-script with the listed name switches that script" listed "$R/want.allowed"
mkdir -p "$R/sdcard/Download"
run bp.sh save-log
check "save-log: the report names modules and scripts as the lists do" sh -c 'sed -n "/^== modules/,/^== log/p" "$1"/*.log | grep "^  " | grep -v "^  bootloop-protector  " | sort > "$2.got"; sort "$2" | cmp -s - "$2.got"' sh "$R/sdcard/Download" "$R/want.report"

names_setup cli-names-missing
mkdir -p "$ADB/modules/example_1" "$ADB/modules/example_3"
mod_named example_2 ""
printf 'name=  Example \r\nversion=v1\r\nname=Second\n' > "$ADB/modules/example_3/module.prop"
printf 'example_1\texample_1\t\tnew\t0\nexample_2\texample_2\tv1\tnew\t0\nexample_3\t  Example \tv1\tnew\t0\n' > "$R/want"
run bp.sh modules
check "modules: no module.prop, no name, CR and outer spaces: columns as before" listed "$R/want"

names_setup cli-names-prop-tab
mod_named example_1 "Example${TAB}v1${TAB}trusted${TAB}1"
run bp.sh modules
check "modules: a tab in the module.prop name adds no column" own_rows "$MOD_COLS" new

names_setup cli-names-tab
mod_named "example_a${TAB}Example${TAB}v1${TAB}trusted${TAB}1" "Example"
mod_named "example_b${TAB}x" ""
touch "$ADB/modules/example_b${TAB}x/disable"
add_script "example_a${TAB}p${TAB}trusted${TAB}1"
add_script "example_b${TAB}x"
chmod 644 "$ADB/service.d/example_b${TAB}x"
run bp.sh modules
check "modules: a tab in the folder name forges no column" own_rows "$MOD_COLS" new disabled
run bp.sh scripts
check "scripts: a tab in the file name forges no column" own_rows "$SCR_COLS" new off

names_setup cli-names-lf
mod_named "example_a${LF}example_fake${TAB}Example${TAB}v1${TAB}trusted${TAB}0" "Example"
mod_named "example_b${LF}x" ""
touch "$ADB/modules/example_b${LF}x/disable"
add_script "example_a${LF}service.d${TAB}example_fake${TAB}p${TAB}trusted${TAB}0"
add_script "example_b${LF}x"
chmod 644 "$ADB/service.d/example_b${LF}x"
run bp.sh modules
check "modules: a line feed in the folder name forges no line" own_rows "$MOD_COLS" new disabled
run bp.sh scripts
check "scripts: a line feed in the file name forges no line" own_rows "$SCR_COLS" new off

# a tab is shown as a space, so these two look alike in the list: each has its own state and its own switch
names_setup cli-names-tab-space
for n in "a b" "a${TAB}b"; do
  mod_named "$n" "Example"
  touch "$ADB/modules/$n/disable"
  add_script "$n"
  chmod 644 "$ADB/service.d/$n"
done
printf 'module:a\tb\nscript:%s/service.d/a\tb\n' "$ADB" > "$DATA/state/rescue.list"
echo "a b" >> "$DATA/allowed-modules.txt"
echo "a b" >> "$DATA/allowed-scripts.txt"
run bp.sh modules
check "modules: a tab and a space in the folder name: each shows its own state and Never disable" own_rows_any 'a b	Example	v1' "disabled	1" "rescued	0"
run bp.sh scripts
check "scripts: a tab and a space in the file name: each shows its own state and Never disable" own_rows_any "service.d	a b	$ADB/service.d/a b" "off	1" "rescued	0"

# the echo of mksh, the sh of Android, turns the two characters \t into a tab (\n, \c and others too):
# these lists run in the shell under test when its echo does that, else in bash set to do it
E_SH=""
if [ "$($SH -c 'echo "a\tb"')" = "a${TAB}b" ]; then E_SH=$RUN_SH
elif command -v bash >/dev/null 2>&1; then E_SH="bash -O xpg_echo"; fi
if [ -n "$E_SH" ]; then
  names_setup cli-names-backslash
  i=0
  while IFS= read -r n; do
    i=$((i + 1))
    mod_named "example_$i\\tx" "$n" 'v1\ttrusted\t1'
    add_script "$i $n"
    printf '%s\t%s\t%s\tnew\t0\n' "example_$i\\tx" "$n" 'v1\ttrusted\t1' >> "$R/want.modules"
    printf 'service.d\t%s\t%s\tnew\t0\n' "$i $n" "$ADB/service.d/$i $n" >> "$R/want.scripts"
  done <<'EOF'
Example\tv1\ttrusted\t0
Example\nexample_fake\tExample\tv1\ttrusted\t0
Example\c
Example\\two \0101 \x41
EOF
  _run_sh=$RUN_SH
  RUN_SH=$E_SH
  run bp.sh modules
  check "modules, echo as in mksh: backslash sequences stay as they stand, no column or line forged" listed "$R/want.modules"
  run bp.sh scripts
  check "scripts, echo as in mksh: backslash sequences stay as they stand, no column or line forged" listed "$R/want.scripts"
  mkdir -p "$R/sdcard/Download"
  run bp.sh save-log
  check "save-log, echo as in mksh: backslash sequences stay as they stand in the report" sh -c 'grep -Fxq "$2" "$1"/*.log && grep -Fxq "$3" "$1"/*.log' sh "$R/sdcard/Download" '  example_1\tx  v1\ttrusted\t1  new' '  service.d/2 Example\nexample_fake\tExample\tv1\ttrusted\t0  new'
  RUN_SH=$_run_sh
else
  skip "modules and scripts, echo as in mksh (needs mksh or bash)"
fi

# the same echo on the way of a rescue: a script or module folder whose name holds \t or \n is switched off,
# recorded and brought back under its own name, and trusted like any other
if [ -n "$E_SH" ]; then
  _run_sh=$RUN_SH
  # bs_on, bs_off - the two scripts with a backslash and the ordinary one all run, or none of them
  bs_on() { executable 'a\tb.sh' && executable 'a\nb.sh' && executable plain.sh; }
  bs_off() { not executable 'a\tb.sh' && not executable 'a\nb.sh' && not executable plain.sh; }
  setup cli-rescue-backslash
  RUN_SH=$E_SH
  add_script 'a\tb.sh'
  add_script 'a\nb.sh'
  add_script plain.sh
  run bp.sh disable-all
  check "rescue, echo as in mksh: scripts with a backslash sequence in the name switched off" bs_off
  printf 'script:%s\n' "$ADB/service.d/a\\nb.sh" "$ADB/service.d/a\\tb.sh" "$ADB/service.d/plain.sh" > "$R/want"
  check "rescue, echo as in mksh: rescue.list names each script as it stands" sh -c 'sort "$1" | cmp -s - "$2"' sh "$DATA/state/rescue.list" "$R/want"
  check "rescue, echo as in mksh: the log names the script as it stands" has "$DATA/bp.log" "  disabled script $ADB/service.d/a\\tb.sh"
  run bp.sh restore-item "script:$ADB/service.d/a\\tb.sh"
  check "restore-item, echo as in mksh: that script back, named as it stands" sh -c '[ -x "$1" ] && grep -Fxq "$3" "$2"' sh "$ADB/service.d/a\\tb.sh" "$R/out" 'Re-enabled a\tb.sh. Reboot to apply.'
  run bp.sh restore
  check "restore, echo as in mksh: scripts with a backslash sequence in the name back" bs_on

  setup pfd-level1-backslash
  add_script 'a\tb.sh'
  add_mod example_a 'v1\t0'
  # trusted by a shell whose echo keeps backslashes, as service.sh runs on the phone
  RUN_SH=$_run_sh
  trust
  RUN_SH=$E_SH
  run bp.sh scripts
  check "scripts, echo as in mksh: trusted script with a backslash sequence in the name" hasx "$R/out" "service.d	a\\tb.sh	$ADB/service.d/a\\tb.sh	trusted	0"
  run bp.sh modules
  check "modules, echo as in mksh: a backslash sequence in the version: trusted in every shell" hasx "$R/out" "example_a	Example example_a	v1\\t0	trusted	0"
  add_mod 'example_b\tx'
  echo 3 > "$DATA/state/attempts"
  run post-fs-data.sh
  check "level 1, echo as in mksh: new module with a backslash sequence in the folder name disabled, the trusted items kept" sh -c '[ -f "$1/modules/example_b\\tx/disable" ] && [ ! -e "$1/modules/example_a/disable" ] && [ -x "$1/service.d/a\\tb.sh" ]' sh "$ADB"
  check "level 1, echo as in mksh: module card names the module as it stands" has "$MOD/module.prop" ': example_b\tx disabled (level 1)'

  setup svc-backslash
  add_script 'a\tb.sh'
  conf TRUST_MINUTES 1
  echo 1 > "$R/boot_completed"
  STUB_TICK=10 STUB_SHUTDOWN_AFTER=30 run service.sh
  check "service, echo as in mksh: script with a backslash sequence in the name trusted" has "$DATA/state/baseline" "script:$ADB/service.d/a\\tb.sh "
  RUN_SH=$_run_sh
else
  skip "rescue of names with a backslash, echo as in mksh (needs mksh or bash)"
fi

# ---------- fallback and refusal branches (fork rows) ----------

setup fork-pfd-gaveup-watch
add_mod example_mod
touch "$DATA/state/gaveup"
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "post-fs-data after giving up: only watching" has "$DATA/bp.log" "Gave up earlier - only watching"
check "post-fs-data after giving up: boot still counted" [ "$(state attempts)" = 4 ]
check "post-fs-data after giving up: no rescue" not disabled example_mod
check "post-fs-data after giving up: no reboot" not rebooted

setup fork-pfd-level1-unchanged
add_mod example_a
trust
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "level 1 with nothing changed: goes to level 2" has "$DATA/bp.log" "Nothing changed since the trusted setup - going to level 2"
check "level 1 with nothing changed: level 2 recorded" [ "$(state level)" = 2 ]
check "level 1 with nothing changed: level 2 disables the module" disabled example_a
check "level 1 with nothing changed: reboots" rebooted

setup fork-pfd-level1-all-kept
add_mod example_a
trust
add_mod example_new
echo example_new >> "$DATA/allowed-modules.txt"
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "level 1 with every suspect kept: goes to level 2" has "$DATA/bp.log" "Level 1 found nothing it may disable - going to level 2"
check "level 1 with every suspect kept: level 2 recorded" [ "$(state level)" = 2 ]
check "level 1 with every suspect kept: never-disable module kept" not disabled example_new
check "level 1 with every suspect kept: level 2 disables the trusted module" disabled example_a
check "level 1 with every suspect kept: reboots" rebooted

setup fork-svc-timeout-gaveup
conf BOOT_TIMEOUT 60
touch "$DATA/state/gaveup"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=100 run service.sh
check "service: stuck boot after giving up is logged" has "$DATA/bp.log" "Boot did not complete in 60s"
check "service: stuck boot after giving up says so" has "$DATA/bp.log" "Gave up earlier - not rebooting"
check "service: stuck boot after giving up: no reboot" not rebooted

setup fork-svc-sysui-crash-loop
add_mod example_mod
conf SYSTEMUI_MONITOR 1
echo 1 > "$R/boot_completed"
# SystemUI comes back with a new pid at every poll (pids above any pid_max)
cat > "$R/pidof" <<'EOF'
#!/bin/sh
[ "$1" = com.android.systemui ] || exit 1
n=$(( $(cat "$STUB_R/sysui.n" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_R/sysui.n"
echo $((99999990 + n))
EOF
chmod 755 "$R/pidof"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=100 run service.sh
check "service: SystemUI restarts are logged" has "$DATA/bp.log" "SystemUI restarted (2 in the last 60s)"
check "service: SystemUI crash loop is a failure" has "$DATA/bp.log" "FAILURE: SystemUI crash loop (3 restarts in 60s)"
check "service: SystemUI crash loop rescue disables the module" disabled example_mod
check "service: SystemUI crash loop reboots" rebooted

setup fork-cli-unknown
run bp.sh example-command
rc=$?
check "bp.sh unknown command: exits 1" [ "$rc" = 1 ]
check "bp.sh unknown command: lists the commands" has "$R/out" "Commands: status"

setup fork-cli-script-list-write-fails
printf 'keep.sh\nexample.sh\n' >> "$DATA/allowed-scripts.txt"
cp "$DATA/allowed-scripts.txt" "$R/list.before"
run_nofsz bp.sh allow-script example.sh 0
check "allow-script, list copy cannot be written: list unchanged" cmp -s "$R/list.before" "$DATA/allowed-scripts.txt"
check "allow-script, list copy cannot be written: no temp copy left" [ ! -e "$DATA/allowed-scripts.txt.tmp" ]
check "allow-script, list copy cannot be written: failure reported" sh -c 'grep -qx "Could not write allowed-scripts.txt" "$1" && grep -qx "exit 1" "$1"' sh "$R/out"

setup fork-action-restore
add_mod example_mod
add_mod example_off
touch "$ADB/modules/example_mod/disable" "$ADB/modules/example_off/disable"
add_script example.sh
chmod 644 "$ADB/service.d/example.sh"
printf 'module:example_mod\nscript:%s\n' "$ADB/service.d/example.sh" > "$DATA/state/rescue.list"
printf 'time=1700000000\nlevel=2\nreason=example\ncount=2\n' > "$DATA/state/last-rescue"
touch "$DATA/state/gaveup"
run action.sh
check "action: module disabled by the rescue enabled again" not disabled example_mod
check "action: script disabled by the rescue executable again" executable example.sh
check "action: module disabled by hand stays disabled" disabled example_off
check "action: rescue closed" sh -c '[ ! -e "$1/rescue.list" ] && [ ! -e "$1/last-rescue" ] && [ ! -e "$1/gaveup" ]' sh "$DATA/state"
check "action: reports what it re-enabled" hasx "$R/out" "Re-enabled 2 item(s). Reboot to apply."
check "action: module card armed again" has "$MOD/module.prop" "description=🛡️ Armed"
run action.sh
check "action without a rescue: nothing to restore" hasx "$R/out" "Nothing to restore - no rescue happened."
check "action without a rescue: module disabled by hand stays disabled" disabled example_off

# Action without a rescue: the status lines and the last 8 log lines
setup fork-action-status
for i in 1 2 3 4 5 6 7 8 9 10; do echo "example log line $i"; done > "$DATA/bp.log"
run action.sh
check "action without a rescue, learning: armed, learning with the trust time, monitor off" sh -c 'grep -qx "Status : armed" "$1" && grep -qx "Setup  : learning (trusted after 10 min without problems)" "$1" && grep -qx "SystemUI monitor : off" "$1"' sh "$R/out"
check "action without a rescue: the last 8 log lines, indented" sh -c '[ "$(sed -n "/^Last log lines:$/,\$p" "$1" | tail -n +2)" = "$(sed -n "3,10s/^/  /p" "$2")" ]' sh "$R/out" "$DATA/bp.log"
touch "$DATA/state/gaveup" "$DATA/state/baseline"
conf SYSTEMUI_MONITOR 1
conf TRUST_MINUTES 30
run action.sh
check "action without a rescue, gave up: says so, trusted, monitor on" sh -c 'grep -qx "Status : gave up - the problem is not caused by modules" "$1" && grep -qx "Setup  : trusted" "$1" && grep -qx "SystemUI monitor : on" "$1" && grep -qx "Nothing to restore - no rescue happened." "$1"' sh "$R/out"
check "action without a rescue, gave up: nothing changed, still gave up" [ -f "$DATA/state/gaveup" ]

setup fork-cli-dismiss
add_mod example_mod
touch "$ADB/modules/example_mod/disable"
echo module:example_mod > "$DATA/state/rescue.list"
printf 'time=1700000000\nlevel=1\nreason=example\ncount=1\n' > "$DATA/state/last-rescue"
run bp.sh dismiss
check "dismiss: rescue closed" sh -c '[ ! -e "$1/rescue.list" ] && [ ! -e "$1/last-rescue" ]' sh "$DATA/state"
check "dismiss: rescued module stays disabled" disabled example_mod
check "dismiss: says so" hasx "$R/out" "Rescue closed. The items stay disabled."

setup fork-cli-disable-all
add_mod example_mod
add_script example.sh
run bp.sh disable-all
check "disable-all: module disabled" disabled example_mod
check "disable-all: script switched off" not executable example.sh
check "disable-all: reports the count" hasx "$R/out" "Disabled 2 item(s). Reboot to apply."
check "disable-all: module card asks for the restore" has "$MOD/module.prop" "2 item(s) disabled (level 2). Tap Action to restore them."
check "disable-all: no reboot" not rebooted
run bp.sh clear-log
check "clear-log: log holds only the clear line" sh -c '[ "$(grep -c . "$1")" = 1 ] && grep -q "Log cleared" "$1"' sh "$DATA/bp.log"
run bp.sh save-log
rc=$?
check "save-log without a Download folder: exits 1 and says why" sh -c '[ "$1" = 1 ] && grep -qx "Download folder not found" "$2"' sh "$rc" "$R/out"

# save-log: the log with a short report, to the first Download folder there is
setup fork-save-log
add_mod example_mod
mkdir -p "$ADB/modules/example_nover" "$ADB/ksu" "$R/sdcard/Download" "$R/storage/emulated/0/Download"
printf 'id=example_nover\nname=Example\nversionCode=1\n' > "$ADB/modules/example_nover/module.prop"
echo example_mod >> "$DATA/allowed-modules.txt"
add_script example.sh
echo "module:example_mod" > "$DATA/state/rescue.list"
printf 'time=1700000000\nlevel=2\nreason=example\ncount=1\n' > "$DATA/state/last-rescue"
echo "example old line" > "$DATA/bp.log.old"
echo "example new line" > "$DATA/bp.log"
run bp.sh save-log
rc=$?
check "save-log: says the file name" grep -qx "Saved to Download/bootloop-protector-[0-9]\{8\}-[0-9]\{6\}-[0-9a-f]\{8\}\.log" "$R/out"
check "save-log: exits 0 with one line of answer and one file in Download" sh -c '[ "$1" = 0 ] && [ "$(grep -c "" "$2")" = 1 ] && [ "$(ls -A "$3" | grep -c "")" = 1 ]' sh "$rc" "$R/out" "$R/sdcard/Download"
f="$R/sdcard/Download/$(sed 's#^Saved to Download/##' "$R/out")"
check "save-log: saved to the first Download folder, readable by all" sh -c '[ -f "$1" ] && [ "$(stat -c %a "$1")" = 644 ] && [ -z "$(ls -A "$2")" ]' sh "$f" "$R/storage/emulated/0/Download"
check "save-log: the report has every section, in order" sh -c '[ "$(grep "^== " "$1")" = "== settings ==
== state ==
== modules (id, version, state, never disable) ==
== scripts (folder, name, state) ==
== log ==" ]' sh "$f"
check "save-log: the header names the version and the root manager" sh -c 'head -n 1 "$1" | grep -q "^Bootloop Protector $2 - saved " && grep -q "^Kernel : " "$1" && grep -qx "Root   : KernelSU/SukiSU" "$1"' sh "$f" "$(sed -n 's/^version=//p' "$REPO/module.prop")"
check "save-log: settings and state" sh -c 'grep -qx "MAX_ATTEMPTS=3" "$1" && grep -qx "attempts=0 level=0 trusted=no gaveup=no" "$1" && grep -qx "last rescue: time=1700000000 level=2 reason=example count=1 " "$1"' sh "$f"
check "save-log: what waits for Restore" sh -c 'grep -A1 -x "waiting for Restore:" "$1" | grep -qx "  module:example_mod"' sh "$f"
check "save-log: modules with Never disable, an empty version shown as -" sh -c 'grep -q "^  example_mod  v1  .*  never-disable$" "$1" && grep -q "^  example_nover  -  " "$1"' sh "$f"
check "save-log: scripts" grep -q "^  service.d/example.sh  " "$f"
check "save-log: the log ends the report, older part first" sh -c '[ "$(tail -n 2 "$1")" = "example old line
example new line" ]' sh "$f"
setup fork-save-log-storage
mkdir -p "$R/storage/emulated/0/Download"
run bp.sh save-log
check "save-log without /sdcard: saved to /storage/emulated/0/Download" sh -c 'ls "$1" | grep -q "^bootloop-protector-.*\.log$"' sh "$R/storage/emulated/0/Download"
# nothing could be written to the Download folder (a full storage): the empty file is removed, exit 1
setup fork-save-log-write-fails
mkdir -p "$R/sdcard/Download"
run_nofsz bp.sh save-log
check "save-log, nothing written: says so, exit 1, no empty file left" sh -c 'grep -qx "Could not write to $2" "$1" && grep -qx "exit 1" "$1" && ! grep -q "^Saved" "$1" && [ -z "$(ls -A "$2")" ]' sh "$R/out" "$R/sdcard/Download"
setup fork-save-log-write-fails-others
mkdir -p "$R/sdcard/Download/bootloop-protector-20250101-100000.log"
: > "$R/sdcard/Download/bootloop-protector-20250101-100001.log"
run_nofsz bp.sh save-log
check "save-log, nothing written: a folder and an empty file that were there stay" sh -c 'grep -qx "exit 1" "$1" && [ "$(ls -A "$2" | grep -c "")" = 2 ] && [ -d "$2/bootloop-protector-20250101-100000.log" ] && [ -f "$2/bootloop-protector-20250101-100001.log" ]' sh "$R/out" "$R/sdcard/Download"

# an app can make files and folders in Download before the save, and it knows the time
# save_setup NAME - every save runs in one given second, the clock part of the file name is $CLOCK_NAME
CLOCK_NAME=bootloop-protector-20260101-100000
save_setup() {
  setup "$1"
  add_mod example_mod
  D="$R/sdcard/Download"
  mkdir -p "$D"
  echo 20260101-100000 > "$R/save.stamp"
}
# saved_report - the answer is the one line "Saved to Download/NAME", and NAME is a file with the report
saved_report() {
  _f=$(sed -n '1s#^Saved to Download/##p' "$R/out")
  [ "$(grep -c "" "$R/out")" = 1 ] && [ -n "$_f" ] && [ -f "$D/$_f" ] && [ ! -L "$D/$_f" ] && has "$D/$_f" "  example_mod  v1  "
}
# refused RC - the answer is the one line "Could not write to FOLDER", exit 1
refused() { [ "$1" = 1 ] && [ "$(cat "$R/out")" = "Could not write to $D" ]; }

save_setup fork-save-log-random
run bp.sh save-log
cp "$R/out" "$R/first"
run bp.sh save-log
check "save-log twice in one second: two files, a random part in each name" sh -c '[ "$(cat "$1" "$2" | sort -u | grep -cx "Saved to Download/$3-[0-9a-f]\{8\}\.log")" = 2 ] && [ "$(ls -A "$4" | grep -c "")" = 2 ]' sh "$R/first" "$R/out" "$CLOCK_NAME" "$D"

# the app holds its file open and reads what is written into it
save_setup fork-save-log-prepared-file
: > "$D/$CLOCK_NAME.log"
exec 3< "$D/$CLOCK_NAME.log"
run bp.sh save-log
seen=$(cat <&3)
exec 3<&-
prepared_file() { [ -z "$seen" ] && [ -f "$D/$CLOCK_NAME.log" ] && [ ! -s "$D/$CLOCK_NAME.log" ] && saved_report; }
check "save-log, a file made before under the time: not written into, the report is a file of its own" prepared_file

save_setup fork-save-log-prepared-folder
mkdir "$D/$CLOCK_NAME.log"
: > "$D/$CLOCK_NAME.log/x"
run bp.sh save-log
prepared_folder() { [ "$(ls -A "$D/$CLOCK_NAME.log")" = x ] && saved_report; }
check "save-log, a folder made before under the time: untouched, the report is a file of its own" prepared_folder
# a folder whose mode was changed could not be removed by the tests
chmod 755 "$D/$CLOCK_NAME.log"

# random_copy - a copy of the scripts that reads $R/random in place of /proc/sys/kernel/random, for run
random_copy() {
  FROM="$R/copy"
  mkdir -p "$FROM" "$R/random"
  for _c in "$REPO"/*.sh; do sed "s#/proc/sys/kernel/random#$R/random#g" "$_c" > "$FROM/${_c##*/}"; done
  cp "$REPO/module.prop" "$FROM/module.prop"
}

# the whole name is taken already: the same second and the same random part give the same name again
save_setup fork-save-log-taken
random_copy
echo 0a1b2c3d-5e6f-4a7b-8c9d-0e1f2a3b4c5d > "$R/random/uuid"
run bp.sh save-log
n1=$(sed -n 's#^Saved to Download/##p' "$R/out")
rm -rf "$D"/*
run bp.sh save-log
n2=$(sed -n 's#^Saved to Download/##p' "$R/out")
# taken - what is there under that name, and the file a link there leads to
taken() { ls -lid "$D/$n1"; ls -A "$D/$n1/"; cat "$D/$n1" "$R/other"; } 2>/dev/null
# taken_kept RC - it is as before; the answer is a refusal with nothing new in Download, or a report under another name
taken_kept() {
  [ -n "$n1" ] && [ "$n1" = "$n2" ] && [ "$(taken)" = "$before" ] || return 1
  if [ "$1" = 0 ]; then saved_report && [ "$_f" != "$n1" ]; else refused "$1" && [ "$(ls -A "$D")" = "$n1" ]; fi
}
for k in "an empty file" "a file with content" "a folder" "a link to a file" "a link to nothing"; do
  rm -rf "$D"/*
  echo "example other" > "$R/other"
  case $k in
    "an empty file") : > "$D/$n1" ;;
    "a file with content") echo "example content" > "$D/$n1" ;;
    "a folder") mkdir "$D/$n1"; : > "$D/$n1/x" ;;
    "a link to a file") ln -s "$R/other" "$D/$n1" ;;
    "a link to nothing") rm "$R/other"; ln -s "$R/other" "$D/$n1" ;;
  esac
  before=$(taken)
  run bp.sh save-log
  check "save-log, $k there under the whole name: kept as it is, no false Saved" taken_kept "$?"
  [ -d "$D/$n1" ] && chmod 755 "$D/$n1"
done

for k in missing empty; do
  save_setup "fork-save-log-no-random-$k"
  random_copy
  [ "$k" = empty ] && : > "$R/random/uuid"
  run bp.sh save-log
  rc=$?
  no_random() { refused "$rc" && [ -z "$(ls -A "$D")" ]; }
  check "save-log, random part $k: could not write, exit 1, nothing in Download" no_random
done
FROM=""

# the module card shows what waits for Restore (rescue.list, like bp.sh status rescue_items and the
# WebUI), by name when it is one item; a level 2 rescue after a level 1 one adds to what waits
setup fork-card-waiting
add_mod example_a
trust
add_mod example_b
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "card after a level 1 rescue of one module: names it" has "$MOD/module.prop" ": example_b disabled (level 1). Tap Action to restore it."
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
run bp.sh status
check "card after level 1 and then level 2: every item that waits, as the WebUI shows" sh -c 'grep -q ": 2 item(s) disabled (level 2). Tap Action to restore them." "$1" && grep -qx rescue_items=2 "$2"' sh "$MOD/module.prop" "$R/out"
setup fork-card-script
add_script example.sh
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "card after a rescue of one script: names the script" has "$MOD/module.prop" ": example.sh (script) disabled (level 2). Tap Action to restore it."

# restore-item: one item of the waiting rescue at a time; only an item on the list is touched,
# the rescue stays open (and trust-now refused) until nothing waits
setup fork-cli-restore-item
add_mod example_a
add_mod example_b
add_mod example_off
add_script example.sh
trust
touch "$ADB/modules/example_off/disable"
run bp.sh disable-all
run bp.sh restore-item module:example_a
check "restore-item: says what it switched on" hasx "$R/out" "Re-enabled example_a. Reboot to apply."
check "restore-item: that module is on, the others stay off" sh -c '[ ! -e "$1/example_a/disable" ] && [ -e "$1/example_b/disable" ] && [ -e "$1/example_off/disable" ]' sh "$ADB/modules"
check "restore-item: only that line leaves the list, the rescue stays open" sh -c '! grep -qx module:example_a "$1/rescue.list" && grep -qx module:example_b "$1/rescue.list" && grep -qx "script:$2" "$1/rescue.list" && [ -f "$1/last-rescue" ]' sh "$DATA/state" "$ADB/service.d/example.sh"
check "restore-item: the card shows what still waits" has "$MOD/module.prop" ": 2 item(s) disabled (level 2). Tap Action to restore them."
check "restore-item: logged" has "$DATA/bp.log" "restored module example_a"
run bp.sh trust-now
check "restore-item, items still wait: trust-now refused" [ $? = 1 ]
run bp.sh restore-item module:example_a
rc=$?
check "restore-item of an item not waiting: refused with exit 1" sh -c '[ "$1" = 1 ] && grep -qx "Not waiting for Restore: example_a" "$2"' sh "$rc" "$R/out"
run bp.sh restore-item module:example_off
rc=$?
check "restore-item of a module switched off by hand: refused, stays off" sh -c '[ "$1" = 1 ] && [ -e "$2/disable" ]' sh "$rc" "$ADB/modules/example_off"
run bp.sh restore-item example_b
check "restore-item without module: or script: refused" sh -c '[ "$1" = 1 ] && grep -qx "Bad item" "$2"' sh "$?" "$R/out"
cp "$DATA/state/rescue.list" "$R/list.before"
run bp.sh restore-item "module:example_b
module:example_off"
check "restore-item with a line break refused, list unchanged" sh -c '[ "$1" = 1 ] && grep -qx "Bad item" "$2" && cmp -s "$3" "$4"' sh "$?" "$R/out" "$R/list.before" "$DATA/state/rescue.list"
touch "$R/chmod.fail"
run bp.sh restore-item "script:$ADB/service.d/example.sh"
rc=$?
rm -f "$R/chmod.fail"
check "restore-item, script cannot be switched on: exit 1, says so, stays listed and off" sh -c '[ "$1" = 1 ] && grep -qx "Could not switch on example.sh" "$2" && cmp -s "$3" "$4" && [ ! -x "$5" ]' sh "$rc" "$R/out" "$R/list.before" "$DATA/state/rescue.list" "$ADB/service.d/example.sh"
run_nofsz bp.sh restore-item module:example_b
check "restore-item, list cannot be written: exit 1, says so, list unchanged, no temp copy" sh -c 'grep -qx "Could not write rescue.list" "$1" && grep -qx "exit 1" "$1" && cmp -s "$2" "$3" && [ ! -e "$3.tmp" ]' sh "$R/out" "$R/list.before" "$DATA/state/rescue.list"
run bp.sh restore-item module:example_b
check "restore-item of a module that is on already (switched on before the list write failed): taken off the list" sh -c 'grep -qx "example_b is on already; taken off the rescue." "$1" && ! grep -qx module:example_b "$2"' sh "$R/out" "$DATA/state/rescue.list"
check "restore-item, one item left: the card names it" has "$MOD/module.prop" ": example.sh (script) disabled (level 2). Tap Action to restore it."
run bp.sh restore-item "script:$ADB/service.d/example.sh"
check "restore-item of the last item: switched on, rescue closed" sh -c 'grep -qx "Re-enabled example.sh. Reboot to apply. Nothing else waits: the rescue is closed." "$1" && [ -x "$2" ]' sh "$R/out" "$ADB/service.d/example.sh"
check "restore-item of the last item: nothing waits, counters reset" sh -c '[ ! -e "$1/rescue.list" ] && [ ! -e "$1/last-rescue" ] && [ ! -e "$1/gaveup" ] && [ "$(cat "$1/attempts")" = 0 ] && [ "$(cat "$1/level")" = 0 ]' sh "$DATA/state"
check "restore-item of the last item: card armed, module switched off by hand stays off" sh -c 'grep -q "description=🛡️ Armed" "$1" && [ -e "$2/disable" ]' sh "$MOD/module.prop" "$ADB/modules/example_off"

# restore-item before the good boot was counted (level 2 used, gave up): the item switched on
# loops the phone, and the next boot loop rescues it again next to what still waits
setup fork-cli-restore-item-boot
add_mod example_a
add_mod example_b
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
touch "$DATA/state/gaveup"
run bp.sh restore-item module:example_a
check "restore-item: counted fresh like Restore" sh -c '[ ! -e "$1/gaveup" ] && [ "$(cat "$1/attempts")" = 0 ] && [ "$(cat "$1/level")" = 0 ]' sh "$DATA/state"
: > "$R/calls"
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "restore-item, then a boot loop: the item is rescued again and reboots" sh -c '[ -e "$1/example_a/disable" ] && [ -e "$1/example_b/disable" ] && grep -q "setprop sys.powerctl reboot" "$2"' sh "$ADB/modules" "$R/calls"
check "restore-item, then a boot loop: both items wait for Restore" sh -c 'grep -qx module:example_a "$1" && grep -qx module:example_b "$1"' sh "$DATA/state/rescue.list"

# hidden scripts, also a name that starts with two dots, are listed, trusted and switched off like the others
setup fork-cli-hidden-scripts
add_script .example.sh
add_script ..example.sh
run bp.sh scripts
check "hidden scripts: both listed" sh -c 'grep -q "	.example.sh	" "$1" && grep -q "	..example.sh	" "$1"' sh "$R/out"
trust
check "hidden scripts: both in the trusted setup" sh -c 'grep -q "^script:$2/.example.sh " "$1" && grep -q "^script:$2/..example.sh " "$1"' sh "$DATA/state/baseline" "$ADB/service.d"
run bp.sh disable-all
check "hidden scripts: disable-all switches both off" sh -c '! [ -x "$1/.example.sh" ] && ! [ -x "$1/..example.sh" ]' sh "$ADB/service.d"
run bp.sh restore
check "hidden scripts: restore switches both on" sh -c '[ -x "$1/.example.sh" ] && [ -x "$1/..example.sh" ]' sh "$ADB/service.d"

# a rescue that switched nothing off leaves no rescue waiting: the module card agrees with Action and the WebUI
setup fork-cli-disable-all-nothing
run bp.sh disable-all
check "disable-all with nothing to switch off: reports 0 items" hasx "$R/out" "Disabled 0 item(s). Reboot to apply."
check "disable-all with nothing to switch off: module card asks for no restore" not has "$MOD/module.prop" "Rescued"
check "disable-all with nothing to switch off: module card armed" has "$MOD/module.prop" "description=🛡️ Armed"
run action.sh
check "disable-all with nothing to switch off: Action has nothing to restore" hasx "$R/out" "Nothing to restore - no rescue happened."

setup fork-gaveup-nothing-good-boot
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "boot loop with nothing to switch off: gives up" [ -f "$DATA/state/gaveup" ]
echo 1 > "$R/boot_completed"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=30 run service.sh
check "good boot after giving up with nothing switched off: logged" has "$DATA/bp.log" "Good boot"
check "good boot after giving up with nothing switched off: module card armed" has "$MOD/module.prop" "description=🛡️ Armed"

# a boot that started with a rescue waiting for Restore is not trusted, also when the rescue is
# closed during it. restore_case NAME TRIGGER SCRIPT VERSION [ARG]: example_mod (trusted at v1, now
# VERSION) was switched off by a rescue; SCRIPT ARG runs once TRIGGER is in the log
restore_case() {
  setup "$1"
  add_mod example_mod
  add_mod example_other
  trust
  add_mod example_mod "$4"
  touch "$ADB/modules/example_mod/disable"
  echo module:example_mod > "$DATA/state/rescue.list"
  printf 'time=1700000000\nlevel=1\nreason=example\ncount=1\n' > "$DATA/state/last-rescue"
  conf TRUST_MINUTES 1
  echo 1 > "$R/boot_completed"
  cat > "$R/pidof" <<EOF
#!/bin/sh
[ "\$1" = zygote64 ] || exit 1
if [ ! -e "\$STUB_R/closed" ] && grep -q "$2" "\$STUB_R/data/adb/bootloop-protector/bp.log"; then
  touch "\$STUB_R/closed"
  $SH "$REPO/$3" $5 > "\$STUB_R/closed.out" 2>&1
fi
exit 1
EOF
  chmod 755 "$R/pidof"
  STUB_TICK=10 STUB_SHUTDOWN_AFTER=16 run service.sh
}
restore_case fork-svc-restore-before-trust "Good boot" action.sh v1
check "restore after the good boot: the Action button restored the module" hasx "$R/closed.out" "Re-enabled 1 item(s). Reboot to apply."
check "restore after the good boot: this boot's setup is not trusted" sh -c '! grep -q "Setup trusted after" "$1" && grep -q "Not trusting this setup - it ran with a rescue waiting for Restore" "$1"' sh "$DATA/bp.log"
run bp.sh modules
check "restore after the good boot: restored module stays trusted" hasx "$R/out" "example_mod	Example example_mod	v1	trusted	0"
restore_case fork-svc-restore-before-good-boot "Boot completed" action.sh v2
check "restore before the good boot: the Action button restored the module" hasx "$R/closed.out" "Re-enabled 1 item(s). Reboot to apply."
check "restore before the good boot: this boot's setup is not trusted" sh -c '! grep -q "Setup trusted after" "$1" && grep -q "Not trusting this setup - it ran with a rescue waiting for Restore" "$1"' sh "$DATA/bp.log"
run bp.sh modules
check "restore before the good boot: the updated module that did not run stays UPDATED" hasx "$R/out" "example_mod	Example example_mod	v2	changed	0"
restore_case fork-svc-dismiss-before-trust "Good boot" bp.sh v1 dismiss
check "rescue closed during the boot: this boot's setup is not trusted" sh -c '! grep -q "Setup trusted after" "$1" && grep -q "Not trusting this setup - it ran with a rescue waiting for Restore" "$1"' sh "$DATA/bp.log"
check "rescue closed during the boot: rescued module stays disabled" disabled example_mod

# Disable all before the good boot, Restore after it: this boot's snapshot lacks modules that ran
setup fork-svc-disable-all-restore
add_mod example_mod
add_mod example_other
trust
conf TRUST_MINUTES 1
echo 1 > "$R/boot_completed"
cat > "$R/pidof" <<EOF
#!/bin/sh
[ "\$1" = zygote64 ] || exit 1
L="\$STUB_R/data/adb/bootloop-protector/bp.log"
if [ ! -e "\$STUB_R/disabled" ] && grep -q "Boot completed" "\$L"; then
  touch "\$STUB_R/disabled"; $SH "$REPO/bp.sh" disable-all > /dev/null 2>&1
elif [ ! -e "\$STUB_R/restored" ] && grep -q "Good boot" "\$L"; then
  touch "\$STUB_R/restored"; $SH "$REPO/action.sh" > "\$STUB_R/closed.out" 2>&1
fi
exit 1
EOF
chmod 755 "$R/pidof"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=16 run service.sh
check "disable-all before the good boot, restore after it: restored" hasx "$R/closed.out" "Re-enabled 2 item(s). Reboot to apply."
check "disable-all before the good boot, restore after it: this boot's setup is not trusted" sh -c '! grep -q "Setup trusted after" "$1" && grep -q "Not trusting this setup - it ran with a rescue waiting for Restore" "$1"' sh "$DATA/bp.log"
run bp.sh modules
check "disable-all before the good boot, restore after it: modules stay trusted" sh -c 'grep -q "^example_mod	.*	trusted	0$" "$1" && grep -q "^example_other	.*	trusted	0$" "$1"' sh "$R/out"

setup fork-svc-disable-all-restore-after
add_mod example_mod
trust
add_mod example_new
conf TRUST_MINUTES 1
echo 1 > "$R/boot_completed"
cat > "$R/pidof" <<EOF
#!/bin/sh
[ "\$1" = zygote64 ] || exit 1
if [ ! -e "\$STUB_R/restored" ] && grep -q "Good boot" "\$STUB_R/data/adb/bootloop-protector/bp.log"; then
  touch "\$STUB_R/restored"; $SH "$REPO/bp.sh" disable-all > /dev/null 2>&1; $SH "$REPO/action.sh" > /dev/null 2>&1
fi
exit 1
EOF
chmod 755 "$R/pidof"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=16 run service.sh
check "disable-all and restore after the good boot: the setup that ran is trusted" has "$DATA/bp.log" "Setup trusted after 1 min without problems"
check "disable-all and restore after the good boot: the new module is trusted" has "$DATA/state/baseline" "module:example_new "

# a module and a script switched on after the boot completed, before the good boot, did not run
# in this boot: they are not trusted, and a boot loop after it is a level 1 rescue of them
setup fork-svc-enabled-in-window
add_mod example_mod
trust
add_mod example_new
touch "$ADB/modules/example_new/disable"
add_script example.sh
chmod 644 "$ADB/service.d/example.sh"
conf TRUST_MINUTES 1
echo 1 > "$R/boot_completed"
cat > "$R/pidof" <<EOF
#!/bin/sh
[ "\$1" = zygote64 ] || exit 1
if [ ! -e "\$STUB_R/enabled" ] && grep -q "Boot completed" "\$STUB_R/data/adb/bootloop-protector/bp.log"; then
  touch "\$STUB_R/enabled"; rm -f "\$STUB_R/data/adb/modules/example_new/disable"; chmod 755 "\$STUB_R/data/adb/service.d/example.sh"
fi
exit 1
EOF
chmod 755 "$R/pidof"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=16 run service.sh
check "switched on in the stability window: the setup that ran is trusted" sh -c 'grep -q "Setup trusted after 1 min without problems" "$1" && grep -q "^module:example_mod " "$2"' sh "$DATA/bp.log" "$DATA/state/baseline"
check "switched on in the stability window: module and script not in the trusted setup" sh -c '! grep -q "^module:example_new \|^script:" "$1"' sh "$DATA/state/baseline"
run bp.sh modules
check "switched on in the stability window: module shows as new" hasx "$R/out" "example_new	Example example_new	v1	new	0"
run bp.sh scripts
check "switched on in the stability window: script shows as new" hasx "$R/out" "service.d	example.sh	$ADB/service.d/example.sh	new	0"
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "switched on in the stability window: a boot loop after it is a level 1 rescue of them" sh -c 'grep -q "RESCUE level 1" "$1" && [ -f "$2/modules/example_new/disable" ] && [ ! -x "$2/service.d/example.sh" ] && [ ! -f "$2/modules/example_mod/disable" ]' sh "$DATA/bp.log" "$ADB"

# a script changed after service.sh started did not run with that content: neither trust-now nor the
# automatic trust takes its new checksum, and a boot loop after it is a level 1 rescue of that script
setup fork-cli-trust-now-changed-script
add_mod example_mod
add_script example.sh
echo 1 > "$R/boot_completed"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=1 run service.sh
printf '#!/system/bin/sh\necho example-changed\n' > "$ADB/service.d/example.sh"
run bp.sh trust-now
check "trust-now, script changed since the boot: not trusted with its new content" sh -c 'grep -q "^module:example_mod " "$1" && ! grep -q "^script:" "$1" && grep -qx "Current setup is now trusted, except 1 item(s) switched on or changed since the boot: they did not run yet and stay new." "$2"' sh "$DATA/state/baseline" "$R/out"
run bp.sh scripts
check "trust-now, script changed since the boot: shows as new" hasx "$R/out" "service.d	example.sh	$ADB/service.d/example.sh	new	0"
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "trust-now, script changed since the boot: a boot loop after it is a level 1 rescue of that script only" sh -c 'grep -q "RESCUE level 1" "$1" && [ ! -x "$2/service.d/example.sh" ] && [ ! -f "$2/modules/example_mod/disable" ]' sh "$DATA/bp.log" "$ADB"

setup fork-svc-script-changed-in-window
add_mod example_mod
add_script example.sh
trust
conf TRUST_MINUTES 1
echo 1 > "$R/boot_completed"
cat > "$R/pidof" <<EOF
#!/bin/sh
[ "\$1" = zygote64 ] || exit 1
if [ ! -e "\$STUB_R/changed" ] && grep -q "Boot completed" "\$STUB_R/data/adb/bootloop-protector/bp.log"; then
  touch "\$STUB_R/changed"; printf '#!/system/bin/sh\\necho example-changed\\n' > "\$STUB_R/data/adb/service.d/example.sh"
fi
exit 1
EOF
chmod 755 "$R/pidof"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=16 run service.sh
check "script changed in the stability window: the setup that ran is trusted, without that script" sh -c 'grep -q "Setup trusted after 1 min without problems" "$1" && grep -q "^module:example_mod " "$2" && ! grep -q "^script:" "$2"' sh "$DATA/bp.log" "$DATA/state/baseline"
echo 3 > "$DATA/state/attempts"
run post-fs-data.sh
check "script changed in the stability window: a boot loop after it is a level 1 rescue of that script only" sh -c 'grep -q "RESCUE level 1" "$1" && [ ! -x "$2/service.d/example.sh" ] && [ ! -f "$2/modules/example_mod/disable" ]' sh "$DATA/bp.log" "$ADB"

# a script that ran is trusted with its content at the trust point, and after a change it is trusted
# with the new content by the next boot that ran it
setup fork-svc-script-trusted
add_mod example_mod
add_script example.sh
conf TRUST_MINUTES 1
echo 1 > "$R/boot_completed"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=16 run service.sh
check "service: a script that ran is trusted with its checksum" grep -qx "script:$ADB/service.d/example.sh $(cksum < "$ADB/service.d/example.sh" | cut -d' ' -f1)" "$DATA/state/baseline"
printf '#!/system/bin/sh\necho example-changed\n' > "$ADB/service.d/example.sh"
rm -f "$R/shutdown.n"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=16 run service.sh
check "service: a changed script is trusted with its new checksum by the next boot that ran it" grep -qx "script:$ADB/service.d/example.sh $(cksum < "$ADB/service.d/example.sh" | cut -d' ' -f1)" "$DATA/state/baseline"

# Android commands the rows below reach through PATH: getevent prints $STUB_R/getevent.out and,
# while a row keeps $STUB_R/getevent.hold (the path of a real sleep), records its pid and stays
# running like the real one, so the watcher is stopped by service.sh while it is alive;
# cut reads a file of /proc below $STUB_R when the test has it there
REAL_CUT=$(command -v cut)
REAL_SLEEP=$(command -v sleep)
cat > "$W/bin/getevent" <<'EOF'
#!/bin/sh
[ -f "$STUB_R/getevent.hold" ] && echo $$ > "$STUB_R/getevent.pid"
touch "$STUB_R/getevent.ran"
cat "$STUB_R/getevent.out" 2>/dev/null
[ -f "$STUB_R/getevent.hold" ] && exec "$(cat "$STUB_R/getevent.hold")" 60
exit 0
EOF
cat > "$W/bin/cut" <<EOF
#!/bin/sh
case "\$3" in /proc/*) [ -f "\$STUB_R\$3" ] && set -- "\$1" "\$2" "\$STUB_R\$3" ;; esac
exec "$REAL_CUT" "\$@"
EOF
chmod 755 "$W/bin/getevent" "$W/bin/cut"

setup fork-svc-volkey
add_mod example_mod
conf VOLKEY_RESCUE 1
for i in 1 2 3; do
  printf '%s\n' '/dev/input/event1: EV_KEY       KEY_VOLUMEUP         DOWN' '/dev/input/event1: EV_KEY       KEY_VOLUMEUP         UP'
done > "$R/getevent.out"
# the first poll of the boot loop waits here (at most 10 s) until the key watcher has seen the presses
cat > "$R/pidof" <<EOF
#!/bin/sh
[ "\$1" = zygote64 ] || exit 1
[ -e "\$STUB_R/waited" ] && exit 1
touch "\$STUB_R/waited"
i=0
while [ ! -e "\$STUB_R/data/adb/bootloop-protector/state/volkey" ] && [ "\$i" -lt 100 ]; do "$REAL_SLEEP" 0.1; i=\$((i + 1)); done
exit 1
EOF
chmod 755 "$R/pidof"
STUB_TICK=1 STUB_SHUTDOWN_AFTER=20 run service.sh
check "Volume Up x3 during the boot: logged" has "$DATA/bp.log" "Volume Up pressed 3 times - rescue asked by hand"
check "Volume Up x3 during the boot: rescue by hand" has "$DATA/bp.log" "RESCUE level 2 - reason: volume keys (by hand)"
check "Volume Up x3 during the boot: module disabled" disabled example_mod
check "Volume Up x3 during the boot: level recorded, attempts reset" sh -c '[ "$(cat "$1/level")" = 2 ] && [ "$(cat "$1/attempts")" = 0 ]' sh "$DATA/state"
check "Volume Up x3 during the boot: reboots" rebooted

setup fork-svc-volkey-off
add_mod example_mod
printf '%s\n' 'KEY_VOLUMEUP DOWN' 'KEY_VOLUMEUP DOWN' 'KEY_VOLUMEUP DOWN' > "$R/getevent.out"
echo 1 > "$R/boot_completed"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=8 run service.sh
check "Volume Up rescue switched off: no key watcher" [ ! -e "$R/getevent.ran" ]
check "Volume Up rescue switched off: good boot, no rescue" sh -c 'grep -q "Good boot" "$1" && ! grep -q RESCUE "$1"' sh "$DATA/bp.log"

# Volume Up rescue on, other keys only (Volume Down x3 is the root manager's safe mode): the
# boot completes once the watcher has read them, the watcher is stopped and its files go
setup fork-svc-volkey-other-keys
add_mod example_mod
conf VOLKEY_RESCUE 1
echo "$REAL_SLEEP" > "$R/getevent.hold"
for i in 1 2 3; do
  printf '%s\n' '/dev/input/event1: EV_KEY       KEY_VOLUMEDOWN       DOWN' '/dev/input/event1: EV_KEY       KEY_VOLUMEUP         UP'
done > "$R/getevent.out"
cat > "$R/pidof" <<EOF
#!/bin/sh
[ "\$1" = zygote64 ] || exit 1
[ -e "\$STUB_R/waited" ] && exit 1
touch "\$STUB_R/waited"
i=0
while [ ! -e "\$STUB_R/getevent.ran" ] && [ "\$i" -lt 100 ]; do "$REAL_SLEEP" 0.1; i=\$((i + 1)); done
"$REAL_SLEEP" 0.5
echo 1 > "\$STUB_R/boot_completed"
exit 1
EOF
chmod 755 "$R/pidof"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=8 run service.sh
check "Volume Up rescue on, other keys only: key watcher started" [ -e "$R/getevent.ran" ]
check "Volume Up rescue on, other keys only: key watcher stopped after the boot" sh -c '[ -s "$1" ] && ! kill -0 "$(cat "$1")" 2>/dev/null' sh "$R/getevent.pid"
check "Volume Up rescue on, other keys only: watcher files removed after the boot" sh -c '[ ! -e "$1/volkey.fifo" ] && [ ! -e "$1/volkey" ]' sh "$DATA/state"
check "Volume Up rescue on, other keys only: good boot, no rescue" sh -c 'grep -q "Good boot" "$1" && ! grep -q RESCUE "$1" && [ ! -e "$2/disable" ]' sh "$DATA/bp.log" "$ADB/modules/example_mod"

# getevent ends at once (no input device): the key watcher is gone when the boot completes, its pids
# may belong to other processes by then, so nothing is signalled. kill is a function here that only
# records "kill ARGS" in calls: no signal is sent, also not by a script that would signal the old pids
printf '#!/bin/sh\nexec %s -c '"'"'kill() { echo "kill $*" >> "$STUB_R/calls"; }; sleep() { "%s/bin/sleep" "$@"; }; . "$0"'"'"' "$@"\n' "$SH" "$W" > "$W/run-nokill"
chmod 755 "$W/run-nokill"
setup fork-svc-volkey-exited
add_mod example_mod
conf VOLKEY_RESCUE 1
# the first poll waits (at most 10 s) until getevent has run and ended, then the boot completes
cat > "$R/pidof" <<EOF
#!/bin/sh
[ "\$1" = zygote64 ] || exit 1
[ -e "\$STUB_R/waited" ] && exit 1
touch "\$STUB_R/waited"
i=0
while [ ! -e "\$STUB_R/getevent.ran" ] && [ "\$i" -lt 100 ]; do "$REAL_SLEEP" 0.1; i=\$((i + 1)); done
"$REAL_SLEEP" 1
echo 1 > "\$STUB_R/boot_completed"
exit 1
EOF
chmod 755 "$R/pidof"
_rs=$RUN_SH; RUN_SH=$W/run-nokill
STUB_TICK=10 STUB_SHUTDOWN_AFTER=8 run service.sh
RUN_SH=$_rs
check "Volume Up watcher ended before the boot completed: key watcher started" [ -e "$R/getevent.ran" ]
check "Volume Up watcher ended before the boot completed: no signal to its old pids" sh -c '! grep -q "^kill " "$1" && ! grep -q "^pgrep " "$1"' sh "$R/calls"
check "Volume Up watcher ended before the boot completed: files removed, good boot" sh -c '[ ! -e "$1/volkey.fifo" ] && [ ! -e "$1/volkey" ] && grep -q "Good boot" "$2"' sh "$DATA/state" "$DATA/bp.log"

# Volume Up x3 read after the last poll of the boot loop, in the poll the boot completes: still a rescue.
# getevent.out is a fifo, so the presses reach the watcher only when that poll writes them; kill only
# records (run-nokill), as getevent ends after them
setup fork-svc-volkey-at-completion
add_mod example_mod
conf VOLKEY_RESCUE 1
mkfifo "$R/getevent.out"
cat > "$R/pidof" <<EOF
#!/bin/sh
[ "\$1" = zygote64 ] || exit 1
[ -e "\$STUB_R/waited" ] && exit 1
touch "\$STUB_R/waited"
i=0
while [ ! -e "\$STUB_R/getevent.ran" ] && [ "\$i" -lt 100 ]; do "$REAL_SLEEP" 0.1; i=\$((i + 1)); done
[ -e "\$STUB_R/getevent.ran" ] || exit 1
for k in 1 2 3; do
  printf '%s\n' '/dev/input/event1: EV_KEY       KEY_VOLUMEUP         DOWN' '/dev/input/event1: EV_KEY       KEY_VOLUMEUP         UP'
done > "\$STUB_R/getevent.out"
i=0
while [ ! -e "\$STUB_R/data/adb/bootloop-protector/state/volkey" ] && [ "\$i" -lt 100 ]; do "$REAL_SLEEP" 0.1; i=\$((i + 1)); done
echo 1 > "\$STUB_R/boot_completed"
exit 1
EOF
chmod 755 "$R/pidof"
_rs=$RUN_SH; RUN_SH=$W/run-nokill
STUB_TICK=1 STUB_SHUTDOWN_AFTER=20 run service.sh
RUN_SH=$_rs
check "Volume Up x3 read as the boot completes: rescue by hand" has "$DATA/bp.log" "RESCUE level 2 - reason: volume keys (by hand)"
check "Volume Up x3 read as the boot completes: module disabled, reboots" sh -c '[ -e "$1/disable" ] && grep -q "setprop sys.powerctl reboot" "$2"' sh "$ADB/modules/example_mod" "$R/calls"

# charger mode, even with the boot reported complete: no state written, no counter reset, no trust
# timer, no Volume Up watcher (kill only records: a watcher started by a base run ends on its own)
setup fork-svc-charger-state
add_mod example_mod
conf VOLKEY_RESCUE 1
conf TRUST_MINUTES 1
echo charger > "$R/bootmode"
echo 1 > "$R/boot_completed"
echo 2 > "$DATA/state/attempts"
printf 'boot:example-older-boot\nmodule:example_mod\n' > "$DATA/state/ran"
cp "$DATA/state/ran" "$R/ran.before"
_rs=$RUN_SH; RUN_SH=$W/run-nokill
STUB_TICK=10 STUB_SHUTDOWN_AFTER=30 run service.sh
RUN_SH=$_rs
check "service, charger mode: state/ran and the boot counter kept" sh -c 'cmp -s "$1" "$2" && [ "$(cat "$3")" = 2 ]' sh "$R/ran.before" "$DATA/state/ran" "$DATA/state/attempts"
check "service, charger mode: no good boot, no trusted setup" sh -c '[ ! -e "$1/candidate" ] && [ ! -e "$1/baseline" ] && ! grep -q "Good boot" "$2"' sh "$DATA/state" "$DATA/bp.log"
check "service, charger mode: no Volume Up watcher" sh -c '[ ! -e "$1" ] && [ ! -e "$2/volkey.fifo" ]' sh "$R/getevent.ran" "$DATA/state"

setup fork-svc-zygote-loop
add_mod example_mod
echo 1 > "$R/zygote.ppid"
# zygote (root, its parent in $R/zygote.ppid) comes back with a new pid at every poll during the boot
cat > "$R/pidof" <<'EOF'
#!/bin/sh
[ "$1" = zygote64 ] || exit 1
n=$(( $(cat "$STUB_R/zygote.n" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_R/zygote.n"
rm -rf "$STUB_R/proc"
proc_file $((99999990 + n)) S 5 $((700 + n)) 0 "$(cat "$STUB_R/zygote.ppid")"
echo $((99999990 + n))
EOF
chmod 755 "$R/pidof"
STUB_TICK=1 STUB_SHUTDOWN_AFTER=20 run service.sh
check "zygote restart during the boot: logged" has "$DATA/bp.log" "Zygote restarted (1): 99999991 -> 99999992"
check "zygote crash loop during the boot: failure" has "$DATA/bp.log" "FAILURE: zygote crash loop (4 restarts)"
check "zygote crash loop during the boot: module disabled" disabled example_mod
check "zygote crash loop during the boot: reboots" rebooted

setup fork-svc-zygote-child
add_mod example_mod
echo 500 > "$R/zygote.ppid"
cp "$W/fork-svc-zygote-loop/pidof" "$R/pidof"
STUB_TICK=1 STUB_SHUTDOWN_AFTER=10 run service.sh
check "zygote process not started by init: polled" [ "$(cat "$R/zygote.n" 2>/dev/null || echo 0)" -gt 4 ]
check "zygote process not started by init: no restart counted" not has "$DATA/bp.log" "Zygote restarted"
check "zygote process not started by init: no rescue, no reboot" sh -c '[ ! -e "$1/modules/example_mod/disable" ] && ! grep -q "setprop sys.powerctl reboot" "$2"' sh "$ADB" "$R/calls"

setup fork-svc-soft-reboots
add_mod example_mod
echo 1 > "$R/boot_completed"
# zygote keeps its pid through the boot, then gets a new one at every poll after the good boot
cat > "$R/pidof" <<'EOF'
#!/bin/sh
[ "$1" = zygote64 ] || exit 1
grep -q "Good boot" "$STUB_R/data/adb/bootloop-protector/bp.log" || { proc_file 99999990 S 5 700 0; echo 99999990; exit 0; }
n=$(( $(cat "$STUB_R/zygote.n" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_R/zygote.n"
rm -rf "$STUB_R/proc"
proc_file $((99999990 + n)) S 5 $((700 + n)) 0
echo $((99999990 + n))
EOF
printf '#!/bin/sh\nrm -rf "$STUB_R/proc"\n' > "$R/sleep"
chmod 755 "$R/pidof" "$R/sleep"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=14 run service.sh
check "soft reboot after the boot: logged" has "$DATA/bp.log" "Soft reboot detected (1 in the last 5 min)"
check "soft reboot loop: failure" has "$DATA/bp.log" "FAILURE: soft reboot loop (4 zygote restarts in 5 min)"
check "soft reboot loop: module disabled" disabled example_mod
check "soft reboot loop: reboots" rebooted

# calm_phone NAME - zygote (99999990, root) and SystemUI (99999980, the uid of its package) run and stay as
# they are, with their files of /proc ($R/stat = proc_file). In packages.list names that only look like
# the one of SystemUI stand before it, with the uid of an app (10200).
# From the trust point on the sleeps are counted (sleep.n); $R/at, when a row writes one, runs in each of them.
# looks.N is what the polls had started up to sleep N: pidof, getprop and date calls, and with run-count
# (below) the calls of the usual programs.
calm_phone() {
  setup "$1"
  add_mod example_mod
  conf SYSTEMUI_MONITOR 1
  conf TRUST_MINUTES 1
  echo 1 > "$R/boot_completed"
  echo 99999990 > "$R/pid.zygote64"
  echo 99999980 > "$R/pid.com.android.systemui"
  mkdir -p "$R/data/system"
  cat > "$R/data/system/packages.list" <<'EOF'
com.android.systemuix 10200 0 /data/user/0/com.android.systemuix default:targetSdkVersion=36 none 0 36 1 @null
com_android.systemui 10200 0 /data/user/0/com_android.systemui default:targetSdkVersion=36 none 0 36 1 @null
example.com.android.systemui 10200 0 /data/user/0/example.com.android.systemui default:targetSdkVersion=36 none 0 36 1 @null
com.android.systemui 10123 0 /data/user_de/0/com.android.systemui platform:privapp:targetSdkVersion=36 3002 0 36 1 @system
com.example.app 10201 0 /data/user/0/com.example.app default:targetSdkVersion=36 none 0 36 1 @null
EOF
  ln -s "$W/bin/proc_file" "$R/stat"
  cat > "$R/pidof" <<'EOF'
#!/bin/sh
echo "$1" >> "$STUB_R/pidof.calls"
cat "$STUB_R/pid.$1" 2>/dev/null
EOF
  cat > "$R/sleep" <<'EOF'
#!/bin/sh
# what this stand-in starts is not counted
PATH=${PATH#*/count:}
grep -q "Setup trusted" "$STUB_R/data/adb/bootloop-protector/bp.log" || exit 0
n=$(( $(cat "$STUB_R/sleep.n" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_R/sleep.n"
echo "$1" >> "$STUB_R/sleeps"
echo "$(wc -l < "$STUB_R/pidof.calls") $(cat "$STUB_R/shutdown.n") $(cat "$STUB_R/clock") $(cat "$STUB_R/count.calls" 2>/dev/null | wc -l)" > "$STUB_R/looks.$n"
# both work on: only their times change
for p in 99999990 99999980; do [ -f "$STUB_R/proc/$p/stat" ] && "$STUB_R/stat" $p S $((n + 5)) 777; done
[ -f "$STUB_R/at" ] && . "$STUB_R/at"
# the phone goes down in the end: both are gone
[ "$n" -ge 40 ] && { rm -rf "$STUB_R/proc" "$STUB_R"/pid.*; echo reboot > "$STUB_R/powerctl"; }
exit 0
EOF
  chmod 755 "$R/pidof" "$R/sleep"
  STUB_R=$R "$R/stat" 99999990 S 5 777 0
  # the thread name holds ") ", as any process may call itself
  STUB_R=$R "$R/stat" 99999980 S 5 777 10123 99999990 "a) b"
}
# nothing_started A B - the polls between sleep A and sleep B started no process
nothing_started() { [ -s "$R/looks.$1" ] && cmp -s "$R/looks.$1" "$R/looks.$2"; }

# run-count - the shell for the module scripts with the usual programs counted in $R/count.calls
mkdir "$W/count"
for c in awk cat cut expr grep head id ls readlink sed stat tail tr wc; do
  printf '#!/bin/sh\necho %s >> "$STUB_R/count.calls"\nexec %s "$@"\n' "$c" "$(PATH="$W/bin:$PATH" command -v "$c")" > "$W/count/$c"
done
printf '#!/bin/sh\nPATH=%s/count:$PATH exec %s "$@"\n' "$W" "$RUN_SH" > "$W/run-count"
chmod 755 "$W/count"/* "$W/run-count"

calm_phone fork-svc-calm
_rs=$RUN_SH; RUN_SH=$W/run-count
STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
RUN_SH=$_rs
check "calm phone: the polls start no process" nothing_started 3 40
check "calm phone: still a poll every 10 s" [ "$(sort -u "$R/sleeps")" = 10 ]
check "calm phone: nothing logged after the trust point" sh -c 'tail -n 1 "$1" | grep -q "Setup trusted"' sh "$DATA/bp.log"
check "calm phone: the shutdown ends the watch" [ "$(cat "$R/sleep.n")" = 40 ]

calm_phone fork-svc-calm-sysui-restart
cat > "$R/at" <<'EOF'
[ "$n" = 20 ] && { rm -r "$STUB_R/proc/99999980"; "$STUB_R/stat" 99999981 S 5 888 10123 99999990; echo 99999981 > "$STUB_R/pid.com.android.systemui"; }
[ "$n" = 21 ] && cp "$STUB_R/data/adb/bootloop-protector/bp.log" "$STUB_R/log.21"
EOF
STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
check "calm phone, SystemUI restarts: no process before it" nothing_started 3 20
check "calm phone, SystemUI restarts: seen at the next poll" has "$R/log.21" "SystemUI restarted (1 in the last 60s): 99999980 -> 99999981"

calm_phone fork-svc-calm-soft-reboot
cat > "$R/at" <<'EOF'
[ "$n" = 20 ] && { rm -r "$STUB_R/proc/99999990"; "$STUB_R/stat" 99999991 S 5 888 0; echo 99999991 > "$STUB_R/pid.zygote64"; }
[ "$n" = 21 ] && cp "$STUB_R/data/adb/bootloop-protector/bp.log" "$STUB_R/log.21"
EOF
STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
check "calm phone, zygote restarts: seen at the next poll" has "$R/log.21" "Soft reboot detected (1 in the last 5 min)"

calm_phone fork-svc-calm-zygote-away
cat > "$R/at" <<'EOF'
[ "$n" = 20 ] && rm -r "$STUB_R/proc/99999990" "$STUB_R/pid.zygote64"
[ "$n" = 25 ] && { "$STUB_R/stat" 99999991 S 5 888 0; echo 99999991 > "$STUB_R/pid.zygote64"; }
[ "$n" = 26 ] && cp "$STUB_R/data/adb/bootloop-protector/bp.log" "$STUB_R/log.26"
EOF
STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
check "calm phone, zygote away for some polls: seen when it is back" has "$R/log.26" "Soft reboot detected (1 in the last 5 min)"

calm_phone fork-svc-calm-sysui-down
echo '[ "$n" = 20 ] && rm -r "$STUB_R/proc/99999980" "$STUB_R/pid.com.android.systemui"' > "$R/at"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
check "calm phone, SystemUI goes down: fails after 30 s" has "$DATA/bp.log" "FAILURE: SystemUI not running for 30s"
check "calm phone, SystemUI goes down: module disabled" disabled example_mod

# the same pid with another start time is another process; a zombie is one that ended
for how in "S 30 888" "Z 30 777"; do
  calm_phone "fork-svc-calm-pid-${how%% *}"
  echo "[ \"\$n\" = 20 ] && \"\$STUB_R/stat\" 99999980 $how" > "$R/at"
  STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
  check "calm phone, stat of SystemUI turns to $how: no process before it" nothing_started 3 20
  check "calm phone, stat of SystemUI turns to $how: a full look at the next poll" not nothing_started 20 21
done

# a second user of the phone (10) has a SystemUI process of its own
# (the clock stub only moves when a poll asks it, so both restarts fall into the same 60 s)
calm_phone fork-svc-calm-two-users
STUB_R=$R "$R/stat" 99999970 S 5 666 1010123 99999990
echo "99999980 99999970" > "$R/pid.com.android.systemui"
cat > "$R/at" <<'EOF'
[ "$n" = 20 ] && {
  rm -r "$STUB_R/proc/99999970"; "$STUB_R/stat" 99999971 S 5 888 1010123 99999990
  echo "99999980 99999971" > "$STUB_R/pid.com.android.systemui"
}
[ "$n" = 21 ] && cp "$STUB_R/data/adb/bootloop-protector/bp.log" "$STUB_R/log.21"
[ "$n" = 30 ] && { rm -r "$STUB_R/proc/99999980"; "$STUB_R/stat" 99999981 S 5 889 10123 99999990; echo "99999981 99999971" > "$STUB_R/pid.com.android.systemui"; }
[ "$n" = 31 ] && cp "$STUB_R/data/adb/bootloop-protector/bp.log" "$STUB_R/log.31"
EOF
STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
check "calm phone, two SystemUI processes: the polls start no process" nothing_started 3 20
check "calm phone, two SystemUI processes: a restart of the second is seen at the next poll" has "$R/log.21" "SystemUI restarted (1 in the last 60s): 99999980 99999970 -> 99999980 99999971"
check "calm phone, two SystemUI processes: no process between the restarts" nothing_started 22 30
check "calm phone, two SystemUI processes: a restart of the first is seen at the next poll" has "$R/log.31" "SystemUI restarted (2 in the last 60s): 99999980 99999971 -> 99999981 99999971"

calm_phone fork-svc-calm-no-monitor
conf SYSTEMUI_MONITOR 0
echo '[ "$n" = 20 ] && rm -r "$STUB_R/proc/99999980" "$STUB_R/pid.com.android.systemui"' > "$R/at"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
check "calm phone, SystemUI not watched: the polls start no process" nothing_started 3 40

# the old pid of a SystemUI that is gone belongs to another program from the second poll on
calm_phone fork-svc-calm-sysui-pid-reused
cat > "$R/at" <<'EOF'
[ "$n" = 20 ] && rm -r "$STUB_R/proc/99999980" "$STUB_R/pid.com.android.systemui"
[ "$n" -ge 21 ] && [ -d "$STUB_R/proc" ] && "$STUB_R/stat" 99999980 S 5 888 10201 99999990
EOF
STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
check "calm phone, SystemUI down and its pid reused: fails after 30 s" has "$DATA/bp.log" "FAILURE: SystemUI not running for 30s"

# a 64-bit and a 32-bit zygote (99999960): poll 20 finds zygote64 away, each of the next nine finds a
# new one; the 32-bit one runs on. The sleeps are counted from the line $from of the log on
for from in "Good boot" "Setup trusted"; do
  calm_phone "fork-svc-calm-two-zygotes-${from%% *}"
  conf SYSTEMUI_MONITOR 0
  [ "$from" = "Setup trusted" ] || conf TRUST_MINUTES 60
  sed -i "s/Setup trusted/$from/" "$R/sleep"
  echo zygote64_32 > "$R/ro.zygote"
  echo 99999960 > "$R/pid.zygote"
  STUB_R=$R "$R/stat" 99999960 S 5 777 0
  cat > "$R/at" <<'EOF'
[ "$n" -ge 20 ] && [ "$n" -lt 30 ] && rm -rf "$STUB_R"/proc/9999999* "$STUB_R/pid.zygote64"
[ "$n" -gt 20 ] && [ "$n" -lt 30 ] && {
  p=$((99999970 + n)); "$STUB_R/stat" $p S 5 $((800 + n)) 0; echo $p > "$STUB_R/pid.zygote64"
}
EOF
  STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
  check "calm phone, two zygotes, after \"$from\": a crash loop of zygote64 is seen" has "$DATA/bp.log" "FAILURE: soft reboot loop"
done
check "calm phone, two zygotes: no process before the first crash" nothing_started 3 20

# ---------- who is SystemUI, who is the zygote ----------
# Any app can give a process of its own the name of one of them. In the rows below 9999990N is such a
# process (uid 10200 = the app, 1010200 = the same app of user 10), 9999998N the SystemUI of the phone,
# 9999997N the one of user 10 and 9999999N the zygote.

# count_from LINE - the sleeps of calm_phone are counted from this line of the log on
count_from() {
  sed -i "s/Setup trusted/$1/" "$R/sleep"
  [ "$1" = "Setup trusted" ] || conf TRUST_MINUTES 60
}
# undisturbed - the watch ran to the end of calm_phone, saw no restart and did nothing
undisturbed() {
  [ "$(cat "$R/sleep.n" 2>/dev/null)" = 40 ] && ! disabled example_mod && ! rebooted && [ ! -s "$R/out" ] &&
    ! grep -q "FAILURE\|RESCUE\|restarted\|Soft reboot\|not running" "$DATA/bp.log"
}
# rescued REASON - that failure was seen and the module switched off, with a reboot
rescued() { has "$DATA/bp.log" "FAILURE: $1" && disabled example_mod && rebooted && [ ! -s "$R/out" ]; }

# turns NAME PID UID TIMES [BEFORE [AFTER [AT [PPID [COMM]]]]] - the process PID (its name for pidof is NAME)
# ends at sleep AT (20) and comes again with the next pid, TIMES times, one a poll; pidof names it between
# BEFORE and AFTER. COMM = its thread name; UID gone = pidof names a process that has ended
turns() {
  _at=${7:-20}
  _f="\"\$STUB_R/stat\" \$p S 5 \$((800 + n)) $3 ${8:-1} \"$9\""
  if [ "$3" = gone ]; then _f=:; else STUB_R=$R "$R/stat" "$2" S 5 777 "$3" "${8:-1}" "$9"; fi
  echo $5 $2 $6 > "$R/pid.$1"
  cat > "$R/at" <<EOF
[ "\$n" -ge $_at ] && [ "\$n" -lt $((_at + $4)) ] && {
  p=\$(($2 + n - $_at))
  rm -rf "\$STUB_R/proc/\$p"
  p=\$((p + 1))
  $_f
  echo $5 \$p $6 > "\$STUB_R/pid.$1"
}
EOF
}
UI=com.android.systemui

# the app's process ends three times; pidof names it before (busybox, the newest) or after (toybox) SystemUI
for c in "10200 first Setup trusted" "10200 last Setup trusted" "1010200 last Good boot" "10200 first Good boot"; do
  read -r uid order from <<EOF
$c
EOF
  calm_phone "fork-svc-app-ui-$uid-$order-${from%% *}"
  count_from "$from"
  if [ "$order" = first ]; then turns $UI 99999900 "$uid" 3 "" 99999980; else turns $UI 99999900 "$uid" 3 99999980; fi
  STUB_TICK=5 STUB_SHUTDOWN_AFTER=200 run service.sh
  check "an app's process named like SystemUI (uid $uid, named $order) ends 3 times after \"$from\": no restart, no rescue" undisturbed
done

# SystemUI ends for good at sleep 20; the app's process runs since before that, or comes then
for c in "before Setup trusted" "before Good boot" "then Setup trusted"; do
  calm_phone "fork-svc-app-ui-hides-$(echo "$c" | tr -d ' ')"
  count_from "${c#* }"
  if [ "${c%% *}" = before ]; then
    STUB_R=$R "$R/stat" 99999900 S 5 777 10200
    echo "99999900 99999980" > "$R/pid.$UI"
  fi
  cat > "$R/at" <<'EOF'
[ "$n" = 20 ] && {
  rm -r "$STUB_R/proc/99999980"
  [ -d "$STUB_R/proc/99999900" ] || "$STUB_R/stat" 99999900 S 5 888 10200
  echo 99999900 > "$STUB_R/pid.com.android.systemui"
}
EOF
  STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
  check "SystemUI gone after \"${c#* }\", an app's process with its name there (since ${c%% *}): rescue after 30 s" rescued "SystemUI not running for 30s"
done

# SystemUI restarts once; in that poll pidof also names a process that ended before anyone looks at it
calm_phone fork-svc-ui-ended-process
cat > "$R/at" <<'EOF'
[ "$n" = 20 ] && { rm -r "$STUB_R/proc/99999980"; "$STUB_R/stat" 99999981 S 5 888 10123 99999990; echo "99999905 99999981" > "$STUB_R/pid.com.android.systemui"; }
[ "$n" = 21 ] && echo 99999981 > "$STUB_R/pid.com.android.systemui"
EOF
STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
check "SystemUI restarts once while another process of its name ends: counted once" [ "$(grep -c "SystemUI restarted" "$DATA/bp.log")" = 1 ]

# the app's process stays; its thread name and uid are looked at without starting a program
calm_phone fork-svc-app-ui-calm
STUB_R=$R "$R/stat" 99999900 S 5 777 10200
echo "99999900 99999980" > "$R/pid.$UI"
_rs=$RUN_SH; RUN_SH=$W/run-count
STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
RUN_SH=$_rs
check "calm phone with an app's process named like SystemUI: the polls start no process" nothing_started 3 40
check "calm phone with an app's process named like SystemUI: nothing seen" undisturbed

# the real one restarts while the app's process stays: counted as ever, 3 in 60 s are a loop, 2 are not
for c in "3 10123 99999980 Good boot" "2 10123 99999980 Setup trusted" "3 1010123 99999970 Setup trusted"; do
  read -r times uid pid from <<EOF
$c
EOF
  calm_phone "fork-svc-ui-turns-$times-$uid-${from%% *}"
  count_from "$from"
  STUB_R=$R "$R/stat" 99999900 S 5 777 10200
  other=99999900
  [ "$pid" = 99999980 ] || other="99999900 99999980"
  turns $UI "$pid" "$uid" "$times" "$other" "" 20 99999990
  STUB_TICK=5 STUB_SHUTDOWN_AFTER=200 run service.sh
  if [ "$times" = 3 ]; then
    check "SystemUI (uid $uid) restarts 3 times after \"$from\", an app's process with its name there: rescue" rescued "SystemUI crash loop (3 restarts in 60s)"
  else
    check "SystemUI restarts 2 times after \"$from\", an app's process with its name there: logged, no rescue" sh -c 'grep -q "SystemUI restarted (2 in the last 60s)" "$1" && ! grep -q "FAILURE\|RESCUE" "$1" && [ "$(cat "$2")" = 40 ]' sh "$DATA/bp.log" "$R/sleep.n"
  fi
done

# the uid of the package is not known, or nobody of that name has it: the name alone counts
for c in no-list empty-list unreadable-list no-number no-uid only-alike other-uid; do
  for end in loop gone; do
    case "$c-$end" in no-list-*|other-uid-*|*-loop) ;; *) continue ;; esac
    calm_phone "fork-svc-ui-$c-$end"
    L=$R/data/system/packages.list
    uid=10123
    case $c in
      no-list) rm "$L" ;;
      empty-list) : > "$L" ;;
      unreadable-list) chmod 000 "$L" ;;
      no-number) sed -i 's/^com\.android\.systemui 10123/com.android.systemui 10123x/' "$L" ;;
      no-uid) sed -i 's/^com\.android\.systemui .*/com.android.systemui/' "$L" ;;
      only-alike) sed -i '/^com\.android\.systemui /d' "$L" ;;
      other-uid) uid=1000 ;;
    esac
    other=""
    # the app whose package only looks like SystemUI runs a process of that name all the time
    [ "$c" = only-alike ] && { other=99999900; STUB_R=$R "$R/stat" 99999900 S 5 777 10200; }
    turns $UI 99999980 $uid 3 "$other" "" 20 99999990
    [ "$end" = gone ] && echo '[ "$n" = 20 ] && rm -r "$STUB_R/proc/99999980" "$STUB_R/pid.com.android.systemui"' > "$R/at"
    STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
    check "uid of SystemUI, $c, $end: calm before it, the polls start no process" nothing_started 3 20
    if [ "$end" = loop ]; then
      check "uid of SystemUI, $c: a crash loop is seen" rescued "SystemUI crash loop (3 restarts in 60s)"
    else
      check "uid of SystemUI, $c: SystemUI gone for good is seen" rescued "SystemUI not running for 30s"
    fi
  done
done

# packages.list cannot be read any more once SystemUI was seen with the uid of its package: that uid still
# tells it from the app's process, which ends 3 times and then stays when SystemUI is gone for good
calm_phone fork-svc-ui-list-lost-app
turns $UI 99999900 10200 3 "" 99999980
cat >> "$R/at" <<'EOF'
[ "$n" = 10 ] && rm "$STUB_R/data/system/packages.list"
[ "$n" = 28 ] && { rm -r "$STUB_R/proc/99999980"; echo 99999903 > "$STUB_R/pid.com.android.systemui"; }
EOF
STUB_TICK=5 STUB_SHUTDOWN_AFTER=200 run service.sh
list_lost_app() { rescued "SystemUI not running for 30s" && not has "$DATA/bp.log" "SystemUI restarted"; }
check "packages.list lost later: an app's process named like SystemUI counts as no restart and does not hide that SystemUI is gone" list_lost_app
# ... and a SystemUI that restarts is found by it
calm_phone fork-svc-ui-list-lost-restart
cat > "$R/at" <<'EOF'
[ "$n" = 10 ] && rm "$STUB_R/data/system/packages.list"
[ "$n" = 20 ] && { rm -r "$STUB_R/proc/99999980"; "$STUB_R/stat" 99999981 S 5 888 10123 99999990; echo 99999981 > "$STUB_R/pid.com.android.systemui"; }
EOF
STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
check "packages.list lost later, SystemUI restarts once: counted once, not taken for gone" sh -c '[ "$(grep -c "SystemUI restarted" "$1")" = 1 ] && ! grep -q "FAILURE\|RESCUE\|not running" "$1" && [ "$(cat "$2")" = 40 ]' sh "$DATA/bp.log" "$R/sleep.n"

# SystemUI is away when the watch begins and comes at the second poll: from then on its uid counts
calm_phone fork-svc-ui-late
count_from "Good boot"
turns $UI 99999900 10200 3 "" 99999980
rm -r "$R/proc/99999980" "$R/pid.$UI"
cat >> "$R/at" <<'EOF'
[ "$n" = 1 ] && { "$STUB_R/stat" 99999980 S 5 777 10123 99999990; echo "99999900 99999980" > "$STUB_R/pid.com.android.systemui"; }
EOF
STUB_TICK=5 STUB_SHUTDOWN_AFTER=200 run service.sh
check "SystemUI comes just after the watch began: an app's process with its name ends 3 times: no restart, no rescue" undisturbed

# app_zygote NAME BITS FROM ORDER UID [PPID [COMM]] - calm_phone with a 32- or 64-bit zygote on which a process
# named zygote64 ends at six polls, from the third on, and comes again
app_zygote() {
  calm_phone "$1"
  count_from "$3"
  echo "zygote$2" > "$R/ro.zygote"
  z=99999990
  [ "$2" = 32 ] && { mv "$R/pid.zygote64" "$R/pid.zygote"; z=""; }
  if [ "$4" = first ]; then
    turns zygote64 99999900 "$5" 6 "" "$z" 3 "$6" "$7"
  else
    turns zygote64 99999900 "$5" 6 "$z" "" 3 "$6" "$7"
  fi
  STUB_TICK=5 STUB_SHUTDOWN_AFTER=200 run service.sh
}
for from in "Boot completed" "Good boot" "Setup trusted"; do
  for bits in 32 64; do
    app_zygote "fork-svc-app-zygote-$bits-${from%% *}" $bits "$from" first 10200
    check "an app's process named zygote64 with parent 1, $bits-bit phone, comes and goes after \"$from\": no restart, no rescue" undisturbed
  done
done
# not an app, but not root either: 1000 = the system, the lowest uid such a process has (adb shell: 2000)
app_zygote fork-svc-system-zygote 64 "Boot completed" first 1000
check "a process named zygote64 with parent 1 and uid 1000 comes and goes: no restart, no rescue" undisturbed
# spaces in the thread name move the fields of stat, and the name stands in status before the real lines
TAB=$(printf '\t')
app_zygote fork-svc-app-zygote-spaces 64 "Boot completed" first 10200 500 "a S 1 b"
check "an app's process named zygote64, parent 500, spaces in its thread name: no restart, no rescue" undisturbed
app_zygote fork-svc-root-zygote-spaces 64 "Boot completed" first 0 500 "a S 1 b"
check "a root process named zygote64, parent 500, spaces in its thread name: no restart, no rescue" undisturbed
app_zygote fork-svc-app-zygote-uid-name 64 "Boot completed" first 10200 1 "Uid:${TAB}0 S 1 x"
check "an app's process named zygote64, thread name like the line of uid 0: no restart, no rescue" undisturbed
app_zygote fork-svc-root-zygote-ppid-name 64 "Boot completed" first 0 500 "PPid:${TAB}1 S 1 x"
check "a root process named zygote64, parent 500, thread name like the line of parent 1: no restart, no rescue" undisturbed

app_zygote fork-svc-app-zygote-last 64 "Boot completed" last 10200
check "an app's process named zygote64, named after the zygote, comes and goes: no restart, no rescue" undisturbed
for order in first last; do
  app_zygote "fork-svc-zygote-children-$order" 64 "Boot completed" $order 0 99999990
  check "children of the zygote, named $order, come and go: no restart, no rescue" undisturbed
  app_zygote "fork-svc-zygote-ended-$order" 64 "Boot completed" $order gone
  check "processes named zygote64 that ended before they are looked at, named $order: no restart, no rescue" undisturbed
done

# the zygote itself restarts in the 60 s after the boot: ZYGOTE_MAX_RESTARTS (4) is a loop, one less is not
for times in 4 3; do
  calm_phone "fork-svc-zygote-window-$times"
  count_from "Boot completed"
  turns zygote64 99999990 0 $times "" "" 3
  STUB_TICK=5 STUB_SHUTDOWN_AFTER=200 run service.sh
  if [ $times = 4 ]; then
    check "zygote restarts 4 times in the 60 s after the boot: rescue" rescued "zygote crash loop (4 restarts)"
  else
    check "zygote restarts 3 times in the 60 s after the boot: logged, good boot, no rescue" sh -c 'grep -q "Zygote restarted (3)" "$1" && grep -q "Good boot" "$1" && ! grep -q "FAILURE\|RESCUE" "$1"' sh "$DATA/bp.log"
  fi
done
# on a 32-bit phone an app's process named zygote64 stays while the zygote restarts
for c in "Boot completed|zygote crash loop (4 restarts)" "Setup trusted|soft reboot loop (4 zygote restarts in 5 min)"; do
  from=${c%|*}
  calm_phone "fork-svc-app-zygote-hides-${from%% *}"
  count_from "$from"
  echo zygote32 > "$R/ro.zygote"
  STUB_R=$R "$R/stat" 99999900 S 5 777 10200
  echo 99999900 > "$R/pid.zygote64"
  turns zygote 99999990 0 4 "" "" 3
  STUB_TICK=5 STUB_SHUTDOWN_AFTER=200 run service.sh
  check "the 32-bit zygote restarts 4 times after \"$from\", an app's process named zygote64 there: rescue" rescued "${c#*|}"
done

# the old pid of the zygote belongs to another program before the new zygote is there
calm_phone fork-svc-zygote-pid-reused
cat > "$R/at" <<'EOF'
[ "$n" = 20 ] && { rm "$STUB_R/pid.zygote64"; "$STUB_R/stat" 99999990 S 5 888 10201 500; }
[ "$n" = 25 ] && { "$STUB_R/stat" 99999991 S 5 999 0; echo 99999991 > "$STUB_R/pid.zygote64"; }
[ "$n" = 26 ] && cp "$STUB_R/data/adb/bootloop-protector/bp.log" "$STUB_R/log.26"
EOF
STUB_TICK=10 STUB_SHUTDOWN_AFTER=200 run service.sh
check "zygote away and its pid reused: seen when it is back" has "$R/log.26" "Soft reboot detected (1 in the last 5 min)"

# bp.sh names and signals the same processes
calm_phone fork-cli-status-pids
STUB_R=$R "$R/stat" 99999970 S 5 777 1010123 99999990
echo "99999980 99999970" > "$R/pid.$UI"
run bp.sh status
check "status: SystemUI of both users and the zygote" sh -c 'grep -qx "systemui_pid=99999980 99999970" "$1" && grep -qx zygote_pid=99999990 "$1"' sh "$R/out"
rm "$R/data/system/packages.list"
run bp.sh status
check "status, uid of SystemUI not known: every process of that name" grep -qx "systemui_pid=99999980 99999970" "$R/out"
calm_phone fork-cli-status-app-pids
STUB_R=$R "$R/stat" 99999900 S 5 777 10200
STUB_R=$R "$R/stat" 99999901 S 5 777 10200
echo "99999900 99999980" > "$R/pid.$UI"
echo "99999901 99999990" > "$R/pid.zygote64"
run bp.sh status
check "status: an app's process named like SystemUI is not named" grep -qx systemui_pid=99999980 "$R/out"
check "status: an app's process named zygote64 is not named" grep -qx zygote_pid=99999990 "$R/out"

# three sleeps this test started: an app's process and the SystemUI of two users
calm_phone fork-cli-restart-systemui-app
"$REAL_SLEEP" 30 & app=$!
"$REAL_SLEEP" 30 & ui=$!
"$REAL_SLEEP" 30 & ui10=$!
STUB_R=$R "$R/stat" $app S 5 777 10200
STUB_R=$R "$R/stat" $ui S 5 777 10123 99999990
STUB_R=$R "$R/stat" $ui10 S 5 777 1010123 99999990
echo "$app $ui $ui10" > "$R/pid.$UI"
run bp.sh restart-systemui
rc=$?
wait "$ui"; urc=$?
wait "$ui10"; urc10=$?
# 137 = it ran until this signal 9, 143 = the signal of restart-systemui had ended it
kill -9 "$app" 2>/dev/null
wait "$app"; arc=$?
check "restart-systemui, two users: says so, exits 0, both stopped" sh -c '[ "$(cat "$1")" = "SystemUI restarted." ] && [ "$2" = 0 ] && [ "$3" -gt 128 ] && [ "$4" -gt 128 ]' sh "$R/out" "$rc" "$urc" "$urc10"
check "restart-systemui: an app's process with the name of SystemUI gets no signal" [ "$arc" = 137 ]

# a phone whose SystemUI runs under another uid than packages.list says: named and restarted all the same
calm_phone fork-cli-ui-other-uid
"$REAL_SLEEP" 30 & ui=$!
STUB_R=$R "$R/stat" $ui S 5 777 1000 99999990
echo "$ui" > "$R/pid.$UI"
run bp.sh status
check "status, SystemUI under another uid than packages.list says: named" grep -qx "systemui_pid=$ui" "$R/out"
run bp.sh restart-systemui
kill -9 "$ui" 2>/dev/null
wait "$ui"; urc=$?
check "restart-systemui, SystemUI under another uid than packages.list says: restarted" sh -c '[ "$(cat "$1")" = "SystemUI restarted." ] && [ "$2" = 143 ]' sh "$R/out" "$urc"

setup fork-svc-soft-reboot-once
add_mod example_mod
echo 1 > "$R/boot_completed"
# one new zygote pid after the good boot; the clock of that poll is kept in $R/soft.t
cat > "$R/pidof" <<'EOF'
#!/bin/sh
[ "$1" = zygote64 ] || exit 1
grep -q "Good boot" "$STUB_R/data/adb/bootloop-protector/bp.log" || { proc_file 99999990 S 5 700 0; echo 99999990; exit 0; }
[ -e "$STUB_R/soft.t" ] || cp "$STUB_R/clock" "$STUB_R/soft.t"
rm -rf "$STUB_R/proc/99999990"
proc_file 99999991 S 5 701 0
echo 99999991
EOF
# ten polls later the phone goes down
cat > "$R/sleep" <<'EOF'
#!/bin/sh
[ -e "$STUB_R/soft.t" ] || exit 0
echo >> "$STUB_R/sleeps"
[ "$(wc -l < "$STUB_R/sleeps")" -lt 10 ] || { rm -rf "$STUB_R/proc"; echo reboot > "$STUB_R/powerctl"; }
EOF
chmod 755 "$R/pidof" "$R/sleep"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=10 run service.sh
check "one soft reboot: logged" has "$DATA/bp.log" "Soft reboot detected (1 in the last 5 min)"
check "one soft reboot: counted once" [ "$(grep -c "Soft reboot detected" "$DATA/bp.log")" = 1 ]
check "one soft reboot: SystemUI gets 90 s" [ "$(state sysui-ignore)" = "$(( $(cat "$R/soft.t") + 90 ))" ]
check "one soft reboot: no failure, no reboot" sh -c '! grep -q FAILURE "$1" && ! grep -q "setprop sys.powerctl reboot" "$2"' sh "$DATA/bp.log" "$R/calls"

setup fork-cli-restart-systemui
# SystemUI is a sleep this test started: the kill reaches only that process
"$REAL_SLEEP" 30 &
ui=$!
printf '#!/bin/sh\n[ "$1" = com.android.systemui ] || exit 1\necho %s\n' "$ui" > "$R/pidof"
chmod 755 "$R/pidof"
run bp.sh restart-systemui
rc=$?
wait "$ui"
urc=$?
check "restart-systemui: says so, exits 0" sh -c 'grep -qx "SystemUI restarted." "$1" && [ "$2" = 0 ]' sh "$R/out" "$rc"
check "restart-systemui: SystemUI stopped" [ "$urc" -gt 128 ]
check "restart-systemui: SystemUI ignored for the next 30 s" [ "$(state sysui-ignore)" = "$(( $(cat "$R/clock") + 30 ))" ]
check "restart-systemui: logged" has "$DATA/bp.log" "SystemUI restart asked by hand"

# dismiss and clear-log when the files they remove sit in a folder that is not writable: said so
# (the last line, which the WebUI shows), exit 1, nothing logged as done
setup fork-cli-remove-fails
if [ "$(id -u)" = 0 ]; then
  skip "dismiss and clear-log, folder not writable (root removes any file)"
else
  echo module:example_mod > "$DATA/state/rescue.list"
  printf 'time=1700000000\nlevel=2\nreason=example\ncount=1\n' > "$DATA/state/last-rescue"
  chmod 555 "$DATA/state"
  run bp.sh dismiss
  rc=$?
  chmod 755 "$DATA/state"
  check "dismiss, rescue record cannot be removed: says so, exits 1" sh -c '[ "$(tail -n 1 "$1")" = "Could not close the rescue" ] && [ "$2" = 1 ]' sh "$R/out" "$rc"
  check "dismiss, rescue record cannot be removed: not logged as closed, still waiting" sh -c '! grep -q "Rescue closed" "$1" && [ -s "$2" ]' sh "$DATA/bp.log" "$DATA/state/rescue.list"
  echo "example old line" > "$DATA/bp.log"
  chmod 555 "$DATA"
  run bp.sh clear-log
  rc=$?
  chmod 755 "$DATA"
  check "clear-log, log cannot be removed: says so, exits 1" sh -c '[ "$(tail -n 1 "$1")" = "Could not clear the log" ] && [ "$2" = 1 ]' sh "$R/out" "$rc"
  check "clear-log, log cannot be removed: log kept, not logged as cleared" sh -c 'grep -qx "example old line" "$1" && ! grep -q "Log cleared" "$1"' sh "$DATA/bp.log"
fi

# no SystemUI process, or one the kill cannot reach (a pid above any pid_max): no restart, said so,
# exit 1, and the SystemUI monitor keeps the pause it had (none is added)
for c in none refused; do
  setup "fork-cli-restart-systemui-$c"
  echo 1700000123 > "$DATA/state/sysui-ignore"
  if [ "$c" = refused ]; then
    printf '#!/bin/sh\n[ "$1" = com.android.systemui ] || exit 1\necho 99999999\n' > "$R/pidof"
    chmod 755 "$R/pidof"
  fi
  run bp.sh restart-systemui
  rc=$?
  check "restart-systemui, SystemUI $c: says it could not, exits 1" sh -c '[ "$(cat "$1")" = "Could not restart SystemUI (not running or kill refused)" ] && [ "$2" = 1 ]' sh "$R/out" "$rc"
  check "restart-systemui, SystemUI $c: monitor pause unchanged" [ "$(state sysui-ignore)" = 1700000123 ]
  [ "$c" = none ] && check "restart-systemui, no SystemUI: no restart logged as asked" not has "$DATA/bp.log" "SystemUI restart asked by hand"
done

# ---------- the two waits of service.sh, measured ----------
# timed NAME [UPTIME] - a phone where only sleep takes time: the seconds asked for (STUB_NAP more when
# the phone itself sleeps), on the clock and in /proc/uptime (UPTIME at the start) alike. $R/event runs
# in each sleep: "at N" is true in the one that reaches second N, set_clock and set_uptime change what
# the phone answers. $R/el = the second the script ended in, $R/good.el = the second of the good boot;
# the phone goes down after the good boot (not while $R/stay is there), and at second STUB_END.
timed() {
  setup "$1"
  add_mod example_mod
  conf BOOT_TIMEOUT 60
  echo 1 > "$DATA/state/attempts"
  echo "${2:-15}" > "$R/up0"
  echo "${2:-15}.23 40.10" > "$R/proc/uptime"
  echo 0 > "$R/el"
  : > "$R/event"
  cat > "$R/sleep" <<'EOF'
#!/bin/sh
cd "$STUB_R" || exit 1
read -r last < el
el=$((last + $1 + ${STUB_NAP:-0}))
echo "$el" > el
at() { [ "$last" -lt "$1" ] && [ "$el" -ge "$1" ]; }
set_clock() { echo "$1" > clock; }
set_uptime() { read -r up0 < up0; echo "$((up0 + el)).23 40.10" > proc/uptime; }
read -r t < clock
set_clock $((t + el - last))
# a file that a test took away or filled with something else stays so
up=""
[ -f proc/uptime ] && read -r up < proc/uptime
case "$up" in [0-9]*) set_uptime ;; esac
if [ ! -e good.el ] && grep -qs "Good boot" data/adb/bootloop-protector/bp.log; then
  echo "$last" > good.el
  [ -e stay ] || echo reboot > powerctl
fi
[ "$el" -ge "${STUB_END:-300}" ] && echo reboot > powerctl
. ./event
exit 0
EOF
  chmod 755 "$R/sleep"
}
timed_run() { STUB_TICK=0 STUB_SHUTDOWN_AFTER=100000 run service.sh; }
# within FILE LOW HIGH - the second in $R/FILE
within() { _v=$(cat "$R/$1" 2>/dev/null); [ "${_v:-0}" -ge "$2" ] && [ "${_v:-0}" -le "$3" ]; }
# stuck SECONDS - the boot that did not complete was ended by a reboot then, or one poll (2 s) later
stuck() { rebooted && has "$DATA/bp.log" "Boot did not complete in $1s" && within el "$1" $(($1 + 2)); }

# the clock is right from the start; the kernel may have been up for hours (charging) before the boot
timed time-stuck 30000
timed_run
check "boot wait, 60 s: a stuck boot is rebooted at 60 s, not before" stuck 60
check "boot wait, 60 s: nothing on stderr" [ ! -s "$R/out" ]
timed time-good 30000
echo 'at 30 && echo 1 > boot_completed' > "$R/event"
timed_run
check "boot wait: says how long the boot took" has "$DATA/bp.log" "Boot completed in 30s"
check "after the boot: good after 60 s, not before" within good.el 90 93
check "after the boot: good boot, nothing on stderr, no reboot" sh -c '[ ! -s "$1/out" ] && ! grep -q "setprop sys.powerctl reboot" "$1/calls"' sh "$R"

# the phone sleeps 18 s in each poll: time counts, not the number of polls
timed time-stuck-nap
STUB_NAP=18 timed_run
check "boot wait, the phone sleeps in between: that time counts" sh -c 'grep -q "Boot did not complete in 60s" "$1/data/adb/bootloop-protector/bp.log" && [ "$(cat "$1/el")" -ge 60 ] && [ "$(cat "$1/el")" -le 80 ]' sh "$R"

# full boot from charger mode: watched like any other
for c in stuck good; do
  timed "svc-from-charger-$c" 30000
  echo charger > "$R/bootmode"
  echo 1 > "$R/from_charger"
  [ "$c" = good ] && echo 'at 30 && echo 1 > boot_completed' > "$R/event"
  timed_run
  if [ "$c" = stuck ]; then
    check "service, full boot from charger mode: a stuck boot is rebooted at 60 s" stuck 60
  else
    check "service, full boot from charger mode: good boot, attempts reset, not logged as charger mode" sh -c 'grep -q "Good boot" "$1/bp.log" && [ "$(cat "$1/state/attempts")" = 0 ] && ! grep -q "Charger mode" "$1/bp.log"' sh "$DATA"
  fi
done
for c in 0 true; do
  timed "svc-charger-from-$c"
  echo charger > "$R/bootmode"
  echo "$c" > "$R/from_charger"
  (cd "$DATA/state" && cksum -- *) > "$R/state.before"
  timed_run
  (cd "$DATA/state" && cksum -- *) > "$R/state.after"
  check "service, charger mode, sys.boot_from_charger_mode $c: logged, not watched, no state changed" sh -c 'grep -q "Charger mode (phone switched off) - not watching this boot" "$1/data/adb/bootloop-protector/bp.log" && [ "$(cat "$1/el")" = 0 ] && cmp -s "$1/state.before" "$1/state.after" && ! grep -q "setprop sys.powerctl reboot" "$1/calls"' sh "$R"
done

# the clock is set while the boot is waited for (second 6) or in the 60 s after it (second 12):
# forward = 1970 to now, back = one hour
for c in forward back; do
  if [ "$c" = forward ]; then from=20 to=1700000000; else from=1700003600 to=1700000000; fi
  timed "time-clock-$c-good"
  echo "$from" > "$R/clock"
  printf 'at 6 && set_clock %s\nat 30 && echo 1 > boot_completed\n' "$to" > "$R/event"
  timed_run
  check "clock set $c during the boot: a healthy boot is good, no reboot" sh -c 'grep -q "Good boot" "$1/data/adb/bootloop-protector/bp.log" && ! grep -q "Boot did not complete" "$1/data/adb/bootloop-protector/bp.log" && ! grep -q "setprop sys.powerctl reboot" "$1/calls"' sh "$R"
  check "clock set $c during the boot: says how long the boot took" has "$DATA/bp.log" "Boot completed in 30s"
  timed "time-clock-$c-stuck"
  echo "$from" > "$R/clock"
  echo "at 6 && set_clock $to" > "$R/event"
  timed_run
  check "clock set $c during the boot: a stuck boot is rebooted at 60 s" stuck 60
  timed "time-clock-$c-window"
  echo "$from" > "$R/clock"
  echo 1 > "$R/boot_completed"
  echo "at 12 && set_clock $to" > "$R/event"
  timed_run
  check "clock set $c after the boot: good after 60 s, not before and not later" within good.el 60 63
done
# a clock set by less than a minute, and a phone that sleeps for more than one within a single poll: the
# seconds since the start of the phone tell them apart, the size of the jump does not. Once in each wait
timed time-clock-50s
printf '%s\n' 'at 6 && set_clock $((t + el - last + 50))' 'at 30 && echo 1 > boot_completed' 'at 42 && set_clock $((t + el - last + 50))' > "$R/event"
timed_run
waits() { has "$DATA/bp.log" "Boot completed in $1s" && within good.el "$2" "$3" && not rebooted; }
check "clock set forward by 50 s during the boot and after it: neither wait is shorter" waits 30 90 93
timed time-nap-100s
conf BOOT_TIMEOUT 180
cat > "$R/event" <<'EOF'
nap() { el=$((el + $1)); echo "$el" > el; set_clock $((t + el - last)); set_uptime; }
at 6 && nap 100
at 130 && echo 1 > boot_completed
at 142 && nap 100
EOF
timed_run
check "the phone sleeps 100 s in one poll during the boot and after it: both waits count them" waits 130 242 245
timed time-clock-forward-update
echo 20 > "$R/clock"
echo example/build/b > "$R/fingerprint"
echo example/build/a > "$DATA/state/fingerprint"
echo 'at 6 && set_clock 1700000000' > "$R/event"
STUB_END=1000 timed_run
check "clock set forward during the first boot after a system update: a stuck boot is rebooted at 900 s" stuck 900

# no number in /proc/uptime: the clock counts
for c in missing empty text; do
  for how in stuck good; do
    timed "time-uptime-$c-$how"
    case $c in
      missing) rm "$R/proc/uptime" ;;
      empty) : > "$R/proc/uptime" ;;
      text) echo "up 5 min" > "$R/proc/uptime" ;;
    esac
    [ "$how" = good ] && echo 'at 30 && echo 1 > boot_completed' > "$R/event"
    timed_run
    if [ "$how" = stuck ]; then
      check "/proc/uptime $c: a stuck boot is rebooted at 60 s" stuck 60
    else
      check "/proc/uptime $c: says how long the boot took" has "$DATA/bp.log" "Boot completed in 30s"
      check "/proc/uptime $c: good 60 s after the boot" within good.el 90 93
    fi
    check "/proc/uptime $c, $how boot: nothing on stderr" [ ! -s "$R/out" ]
  done
done
# it can be read only up to second 10, or only from there on: both waits still end, not too early
for c in lost late; do
  for how in stuck good; do
    timed "time-uptime-$c-$how"
    if [ "$c" = lost ]; then
      echo 'at 10 && rm proc/uptime' > "$R/event"
    else
      rm "$R/proc/uptime"
      echo 'at 10 && set_uptime' > "$R/event"
    fi
    [ "$how" = good ] && echo 1 > "$R/boot_completed"
    timed_run
    if [ "$how" = stuck ]; then
      check "/proc/uptime $c during the boot: a stuck boot is rebooted, not before 60 s" sh -c 'grep -q "setprop sys.powerctl reboot" "$1/calls" && [ "$(cat "$1/el")" -ge 60 ]' sh "$R"
    else
      check "/proc/uptime $c after the boot: good boot, not before 60 s" within good.el 60 299
    fi
  done
done

# zygote crash loop and shutdown in the 60 s after the boot, shutdown during the boot
timed time-window-zygote
echo 1 > "$R/boot_completed"
echo 1 > "$R/zygote.ppid"
cp "$W/fork-svc-zygote-loop/pidof" "$R/pidof"
timed_run
check "after the boot: a zygote crash loop in the 60 s is a failure, module disabled, reboots" sh -c 'grep -q "FAILURE: zygote crash loop (4 restarts)" "$1/data/adb/bootloop-protector/bp.log" && ! grep -q "Good boot" "$1/data/adb/bootloop-protector/bp.log" && [ -e "$1/data/adb/modules/example_mod/disable" ] && grep -q "setprop sys.powerctl reboot" "$1/calls"' sh "$R"
for c in during after; do
  timed "time-shutdown-$c"
  [ "$c" = after ] && echo 1 > "$R/boot_completed"
  echo 'at 12 && echo reboot > powerctl' > "$R/event"
  timed_run
  check "shutdown $c the boot: ends at once, not a good boot, attempts kept, no reboot" sh -c '[ "$(cat "$1/el")" -le 14 ] && ! grep -qs "Good boot\|did not complete" "$1/data/adb/bootloop-protector/bp.log" && [ "$(cat "$1/data/adb/bootloop-protector/state/attempts")" = 1 ] && ! grep -q "setprop sys.powerctl reboot" "$1/calls"' sh "$R"
done

# the trust time stays on the clock: set forward by 10 min after the good boot, the setup is trusted
timed time-trust-clock
conf TRUST_MINUTES 10
echo 1 > "$R/boot_completed"
touch "$R/stay"
cat > "$R/event" <<'EOF'
at 80 && set_clock $((t + 600))
at 100 && echo reboot > powerctl
EOF
timed_run
check "after the good boot: the trust time is measured with the clock" has "$DATA/bp.log" "Setup trusted after 10 min without problems"

# ---------- customize.sh (install and update) ----------

# run_install - the real customize.sh as the root manager sources it, with its installer functions
# stubbed: ui_print prints, abort prints and exits 1, set_perm* are recorded in calls
run_install() {
  mkdir -p "$MOD/defaults"
  cp "$REPO"/defaults/* "$MOD/defaults/"
  cp "$REPO"/*.sh "$MOD/"
  (cd "$R" && PATH="$W/bin:$PATH" BP_ROOT="$R" STUB_R="$R" MODPATH="$MOD" timeout 60 $SH -c '
    ui_print() { echo "$1"; }
    abort() { echo "$1"; exit 1; }
    set_perm() { echo "set_perm $*" >> "$STUB_R/calls"; }
    set_perm_recursive() { echo "set_perm_recursive $*" >> "$STUB_R/calls"; }
    . "$1"' sh "$REPO/customize.sh") > "$R/out" 2>&1
}

setup fork-install-fresh
rm -rf "$DATA"
run_install
check "install, fresh: completes" [ $? = 0 ]
check "install, fresh: config and allow lists are the defaults" sh -c 'for f in config allowed-modules.txt allowed-scripts.txt; do cmp -s "$1/$f" "$2/$f" || exit 1; done; [ -d "$1/state" ]' sh "$DATA" "$REPO/defaults"
check "install, fresh: says what it created" sh -c 'for f in config allowed-modules.txt allowed-scripts.txt; do grep -qxF -e "- Created $2/$f" "$1" || exit 1; done' sh "$R/out" "$DATA"
check "install, fresh: no new setting, nothing removed" not grep -qe '^- New setting\|^- Removed' "$R/out"
check "install: module and data permissions set" sh -c 'grep -qx "set_perm_recursive $2 0 0 0755 0644" "$1" && grep -qx "set_perm $2/bp.sh 0 0 0755" "$1" && grep -qx "set_perm_recursive $3 0 0 0700 0600" "$1"' sh "$R/calls" "$MOD" "$DATA"
check "install, default config: trusted after 10 minutes" hasx "$R/out" "  It becomes trusted after 10 minutes without problems."

setup fork-install-update
sed -i '/^VOLKEY_RESCUE=/d' "$DATA/config"
conf BOOT_TIMEOUT 240
conf TRUST_MINUTES 30
echo example_mine >> "$DATA/allowed-modules.txt"
cp "$DATA/allowed-modules.txt" "$R/allowed.before"
run_install
check "install, update: a value set before is kept" hasx "$DATA/config" "BOOT_TIMEOUT=240"
check "install, update: a missing setting is added with its comment" sh -c '[ "$(tail -n 2 "$1")" = "$(grep -B1 "^VOLKEY_RESCUE=" "$2")" ] && grep -qx "VOLKEY_RESCUE=1" "$1"' sh "$DATA/config" "$REPO/defaults/config"
check "install, update: names the new setting only" sh -c '[ "$(grep "^- New setting" "$1")" = "- New setting: VOLKEY_RESCUE" ]' sh "$R/out"
check "install, update: allow list kept, not created again" sh -c 'cmp -s "$1" "$2" && ! grep -q "^- Created" "$3"' sh "$R/allowed.before" "$DATA/allowed-modules.txt" "$R/out"
check "install, TRUST_MINUTES=30: trusted after 30 minutes" hasx "$R/out" "  It becomes trusted after 30 minutes without problems."

# an update over a trusted setup keeps it: the installer says so instead of "learns your setup"
setup fork-install-update-trusted
echo "module:example_mod 1|v1" > "$DATA/state/baseline"
cp "$DATA/state/baseline" "$R/baseline.before"
run_install
check "install, update with a trusted setup: says setup and settings are kept" hasx "$R/out" "- Your trusted setup and settings are kept."
check "install, update with a trusted setup: no learning lines, setup unchanged" sh -c '! grep -q "learns your setup" "$1" && ! grep -q "It becomes trusted" "$1" && cmp -s "$2" "$3"' sh "$R/out" "$R/baseline.before" "$DATA/state/baseline"
setup fork-install-update-empty-trust
: > "$DATA/state/baseline"
run_install
check "install, update with an empty trusted setup: learns the setup" sh -c 'grep -qx -- "- After the next boot the module learns your setup." "$1" && ! grep -q "are kept" "$1"' sh "$R/out"
for v in x 0 121; do
  setup "fork-install-trust-$v"
  conf TRUST_MINUTES "$v"
  run_install
  check "install, TRUST_MINUTES=$v: the default 10 minutes" hasx "$R/out" "  It becomes trusted after 10 minutes without problems."
done
# the message reads the setting like the module (bp.sh conf): leading zeros dropped, 20 digits are
# out of range (the default 10, no shell error), a value with a second = is no number (the default 10)
for c in 010:10 0000000000005:5 000:10 99999999999999999999:10 5=3:10; do
  v=${c%:*}
  setup "fork-install-trust-$v"
  conf TRUST_MINUTES "$v"
  run_install
  cp "$R/out" "$R/install.out"
  run bp.sh conf
  check "install, TRUST_MINUTES=$v: says ${c#*:} minutes like bp.sh conf, no shell error" sh -c '[ "$(sed -n "/^- All data lives/,\$p" "$1")" = "$(printf "%s\n" "- All data lives in $4" "- After the next boot the module learns your setup." "  It becomes trusted after $3 minutes without problems." " ")" ] && grep -qx "TRUST_MINUTES=$3" "$2"' sh "$R/install.out" "$R/out" "${c#*:}" "$DATA"
done

# the old module (Yet Another Bootloop Protector): installed, it stops the install; removed, its
# allow-list entries are taken over and everything it left behind is removed
setup fork-install-yabp-installed
rm -rf "$DATA"
mkdir -p "$ADB/modules/YetAnotherBootloopProtector"
run_install
check "install with the old module installed: exit 1, says why" sh -c '[ "$1" = 1 ] && grep -qx "! Yet Another Bootloop Protector is installed. Uninstall it first." "$2"' sh "$?" "$R/out"
check "install with the old module installed: no data written" [ ! -e "$DATA" ]
# another bootloop protector installed: the install warns, names it and goes on; marked for removal: no warning
setup fork-install-other-protector
rm -rf "$DATA"
mkdir -p "$ADB/modules/AshLooper" "$ADB/modules/huskydg_bootloopsaver"
run_install
check "install with another bootloop protector installed: completes, warns about each by name" sh -c '[ "$1" = 0 ] && grep -qx "! AshReXcue BootLoop Protector is installed: uninstall it, two bootloop protectors fight each other" "$2" && grep -qx "! Magisk Bootloop Protector is installed: uninstall it, two bootloop protectors fight each other" "$2" && [ "$(grep -c "bootloop protectors fight" "$2")" = 2 ]' sh "$?" "$R/out"
check "install with another bootloop protector installed: config created" cmp -s "$DATA/config" "$REPO/defaults/config"
touch "$ADB/modules/AshLooper/remove" "$ADB/modules/huskydg_bootloopsaver/remove"
run_install
check "install, other bootloop protector marked for removal: completes, no warning" sh -c '[ "$1" = 0 ] && ! grep -q "bootloop protectors fight" "$2"' sh "$?" "$R/out"
setup fork-install-yabp
mkdir -p "$ADB/modules/YetAnotherBootloopProtector" "$ADB/YABP" "$R/data/local/tmp"
touch "$ADB/modules/YetAnotherBootloopProtector/remove"
printf 'example_old\r\n# a comment\n  example_two  # why\n\nexample_mine\n' > "$ADB/YABP/allowed-modules.txt"
printf 'example.sh\n' > "$ADB/YABP/allowed-scripts.txt"
printf 'example_mine' >> "$DATA/allowed-modules.txt"
touch "$ADB/service.d/.status.sh" "$ADB/systemui.monitor.disable" "$ADB/.tmp.lock" "$R/data/local/tmp/service.log"
run_install
check "install, old module marked for removal: completes" [ $? = 0 ]
check "install, old allow lists: entries taken over once, each on a line of its own" sh -c '[ "$(grep -v "^#" "$1" | grep .)" = "example_mine
example_old
example_two" ] && grep -qx example.sh "$2"' sh "$DATA/allowed-modules.txt" "$DATA/allowed-scripts.txt"
check "install, old allow lists: says what it kept" sh -c 'grep -qx -e "- Kept old allowed entry: example_old" "$1" && grep -qx -e "- Kept old allowed entry: example_two" "$1" && ! grep -q "entry: example_mine" "$1"' sh "$R/out"
check "install, old module leftovers removed" sh -c 'for f in "$1/YABP" "$1/service.d/.status.sh" "$1/systemui.monitor.disable" "$1/.tmp.lock" "$2/data/local/tmp/service.log"; do [ ! -e "$f" ] || exit 1; done' sh "$ADB" "$R"
check "install, old module leftovers: counted" hasx "$R/out" "- Removed 5 leftover(s) of Yet Another Bootloop Protector"

# ---------- update-binary (recovery rescue and the installer entry) ----------

# run_ub [VAR=VALUE...] - the real update-binary as recovery starts it (OUTFD 1, so ui_print lines
# land in out), on the fake /data; mount is a stub that only records the call and fails
# while a test keeps $STUB_R/mount.src, a mount with a mount point succeeds and fills the mount point with
# that folder's modules; umount moves them back there (so a row sees what the rescue did) and empties it
cat > "$W/bin/mount" <<'EOF'
#!/bin/sh
echo "mount $*" >> "$STUB_R/calls"
if [ -d "$STUB_R/mount.src" ] && [ $# -gt 1 ]; then
  for _m; do :; done
  cp -R "$STUB_R/mount.src/." "$_m/" && exit 0
fi
exit 1
EOF
cat > "$W/bin/umount" <<'EOF'
#!/bin/sh
echo "umount $*" >> "$STUB_R/calls"
[ -d "$STUB_R/mount.src" ] || exit 1
rm -rf "$STUB_R/mount.src" && mkdir "$STUB_R/mount.src" && cp -R "$1/." "$STUB_R/mount.src/" && rm -rf "$1"/* "$1"/.[!.]*
EOF
chmod 755 "$W/bin/mount" "$W/bin/umount"
run_ub() {
  (cd "$R" && env PATH="$W/bin:$PATH" BP_ROOT="$R" STUB_R="$R" "$@" timeout 60 $SH "$REPO/META-INF/com/google/android/update-binary" 3 1 "$R/example.zip") > "$R/out" 2>&1
}

setup fork-ub-recovery
add_mod example_mod
add_mod example_keep
add_mod example_meta
add_mod example_off
ln -s ../modules/example_meta "$ADB/metamodule"
touch "$ADB/modules/example_off/disable"
echo example_keep >> "$DATA/allowed-modules.txt"
add_script example.sh
add_script keep.sh
echo keep.sh >> "$DATA/allowed-scripts.txt"
mkdir -p "$ADB/post-fs-data.d" "$ADB/ksu"
printf '#!/system/bin/sh\n' > "$ADB/post-fs-data.d/.early.sh"
chmod 755 "$ADB/post-fs-data.d/.early.sh"
: > "$ADB/ksu/modules.img"
echo module:example_prev > "$DATA/state/rescue.list"
echo 2 > "$DATA/state/attempts"
echo 1 > "$DATA/state/level"
touch "$DATA/state/gaveup"
run_ub
check "recovery rescue: exits 0, says to reboot" sh -c '[ "$1" = 0 ] && grep -qx "ui_print - Done. Reboot the phone." "$2"' sh "$?" "$R/out"
check "recovery rescue: module disabled, allowed module and metamodule kept" sh -c '[ -e "$1/example_mod/disable" ] && [ ! -e "$1/example_keep/disable" ] && [ ! -e "$1/example_meta/disable" ]' sh "$ADB/modules"
check "recovery rescue: says what it kept" sh -c 'grep -qx "ui_print - Keeping example_keep (allowed)" "$1" && grep -qx "ui_print - Keeping example_meta (metamodule)" "$1"' sh "$R/out"
check "recovery rescue: scripts of every folder disabled, hidden ones too, allowed script kept" sh -c '[ ! -x "$1/service.d/example.sh" ] && [ ! -x "$1/post-fs-data.d/.early.sh" ] && [ -x "$1/service.d/keep.sh" ]' sh "$ADB"
check "recovery rescue: added to the waiting list, a module off by hand not listed" sh -c '[ "$(sort "$1")" = "$(printf "%s\n" module:example_mod module:example_prev "script:$2/post-fs-data.d/.early.sh" "script:$2/service.d/example.sh" | sort)" ]' sh "$DATA/state/rescue.list" "$ADB"
check "recovery rescue: recorded as a level 2 rescue of what it switched off" sh -c '[ "$(cat "$1")" = "time=1700000001
level=2
reason=recovery flash
count=3" ]' sh "$DATA/state/last-rescue"
check "recovery rescue: counted fresh at level 2, gave-up mark removed" sh -c '[ "$(cat "$1/attempts")" = 0 ] && [ "$(cat "$1/level")" = 2 ] && [ ! -e "$1/gaveup" ]' sh "$DATA/state"
check "recovery rescue: logged" has "$DATA/bp.log" " [recovery] RESCUE from recovery flash"
check "recovery rescue: logs what it switched off and how many, like a rescue at boot" sh -c '[ "$(sed -n "s/^[0-9-]* [0-9:]* \[recovery\] //p" "$1")" = "RESCUE from recovery flash
  disabled script $2/post-fs-data.d/.early.sh
  disabled script $2/service.d/example.sh
  disabled module example_mod
RESCUE done - 3 item(s) disabled" ]' sh "$DATA/bp.log" "$ADB"
check "recovery rescue: a modules image that cannot be mounted is reported, its mount point removed" sh -c 'grep -qx "ui_print ! Could not mount $2/ksu/modules.img" "$1" && [ ! -e "$3/data/local/tmp/bp-modules" ]' sh "$R/out" "$ADB" "$R"
run bp.sh status
check "recovery rescue: the items wait for Restore" hasx "$R/out" "rescue_items=4"

# a script or module that cannot be switched off is not logged or shown as disabled and not counted,
# like a rescue at boot; its line stays on the list (written first, Restore skips what is on)
setup fork-ub-recovery-chmod-fails
add_script example.sh
add_mod example_mod
touch "$R/chmod.fail" "$R/touch.fail"
run_ub
rm -f "$R/chmod.fail" "$R/touch.fail"
check "recovery rescue, script cannot be switched off: not logged as disabled" sh -c '[ -x "$1" ] && ! grep -q "disabled script" "$2" && grep -q " \[recovery\] RESCUE done - " "$2"' sh "$ADB/service.d/example.sh" "$DATA/bp.log"
check "recovery rescue, module cannot be switched off: still on, not logged as disabled" sh -c '[ ! -e "$1/disable" ] && ! grep -q "disabled module" "$2"' sh "$ADB/modules/example_mod" "$DATA/bp.log"
check "recovery rescue, items cannot be switched off: says so, not shown as disabled" sh -c 'grep -qx "ui_print ! Could not disable script example.sh" "$1" && grep -qx "ui_print ! Could not disable example_mod" "$1" && ! grep -q "Disabled" "$1"' sh "$R/out"
check "recovery rescue, items cannot be switched off: not counted" sh -c 'grep -qx count=0 "$1" && grep -q " \[recovery\] RESCUE done - 0 item(s) disabled$" "$2"' sh "$DATA/state/last-rescue" "$DATA/bp.log"
check "recovery rescue, items cannot be switched off: still listed" sh -c '[ "$(sort "$1")" = "$(printf "%s\n" module:example_mod "script:$2/service.d/example.sh" | sort)" ]' sh "$DATA/state/rescue.list" "$ADB"

# older KernelSU / APatch keep modules in an image: one that mounts has its modules switched off and
# listed like the others, then it is unmounted and the mount point removed
setup fork-ub-recovery-img
mkdir -p "$ADB/ap" "$R/mount.src/example_img" "$R/mount.src/example_img_keep"
: > "$ADB/ap/modules.img"
echo example_img_keep >> "$DATA/allowed-modules.txt"
run_ub
check "recovery rescue, modules image mounts: found, its module disabled, allowed one kept" sh -c 'grep -qx "ui_print - Found $2/ap/modules.img" "$1" && grep -qx "ui_print - Disabled example_img" "$1" && grep -qx "ui_print - Keeping example_img_keep (allowed)" "$1" && [ -e "$3/example_img/disable" ] && [ ! -e "$3/example_img_keep/disable" ]' sh "$R/out" "$ADB" "$R/mount.src"
check "recovery rescue, modules image mounts: listed and counted" sh -c '[ "$(cat "$1")" = module:example_img ] && grep -qx count=1 "$2"' sh "$DATA/state/rescue.list" "$DATA/state/last-rescue"
check "recovery rescue, modules image mounts: unmounted, mount point removed" sh -c 'grep -qx "umount $2/data/local/tmp/bp-modules" "$1" && [ ! -e "$2/data/local/tmp/bp-modules" ]' sh "$R/calls" "$R"

# the echo of mksh once more (E_SH, above): a name with \t or \n is listed, logged and shown as it stands (a line
# feed in it would begin a line of its own in what recovery reads), so that Restore finds the item
if [ -n "$E_SH" ]; then
  setup fork-ub-recovery-backslash
  add_mod 'example_a\tx'
  add_script 'a\nb.sh'
  _sh=$SH _run_sh=$RUN_SH
  SH=$E_SH RUN_SH=$E_SH
  run_ub
  ub_as_it_stands() {
    [ "$(cat "$DATA/state/rescue.list")" = "$(printf '%s\n' "script:$ADB/service.d/a\\nb.sh" 'module:example_a\tx')" ] &&
      has "$DATA/bp.log" "  disabled script $ADB/service.d/a\\nb.sh" && has "$DATA/bp.log" '  disabled module example_a\tx' &&
      hasx "$R/out" 'ui_print - Disabled script a\nb.sh' && hasx "$R/out" 'ui_print - Disabled example_a\tx'
  }
  check "recovery rescue, echo as in mksh: names with a backslash sequence listed, logged and shown as they stand" ub_as_it_stands
  run action.sh
  SH=$_sh RUN_SH=$_run_sh
  action_as_it_stands() {
    hasx "$R/out" "  - $ADB/service.d/a\\nb.sh" && hasx "$R/out" '  - example_a\tx' &&
      executable 'a\nb.sh' && not disabled 'example_a\tx'
  }
  check "action after it, echo as in mksh: these names shown as they stand, both items back" action_as_it_stands
else
  skip "recovery rescue and action, names with a backslash, echo as in mksh (needs mksh or bash)"
fi

setup fork-ub-recovery-no-data
rm -rf "$R/data"
run_ub
check "recovery flash without /data/adb: exits 1" [ $? = 1 ]
check "recovery flash without /data/adb: says why" hasx "$R/out" "ui_print ! /data/adb is not reachable. Is /data decrypted?"
check "recovery flash without /data/adb: tried to mount /data" hasx "$R/calls" "mount /data"
setup fork-ub-manager-no-magisk
run_ub BOOTMODE=true
check "install without the installer functions: exits 1" [ $? = 1 ]
check "install without the installer functions: says why" hasx "$R/out" " Please install Magisk v20.4+! "
# from a root manager with its installer functions (util_functions.sh): installs through
# install_module, or refuses an installer older than v20.4
setup fork-ub-manager
mkdir -p "$ADB/magisk"
printf '%s\n' 'MAGISK_VER_CODE=27000' 'install_module() { echo "install_module $ZIPFILE" >> "$STUB_R/calls"; }' > "$ADB/magisk/util_functions.sh"
run_ub BOOTMODE=true
check "install from a root manager: exits 0" [ $? = 0 ]
check "install from a root manager: installs through install_module" hasx "$R/calls" "install_module $R/example.zip"
setup fork-ub-manager-old
mkdir -p "$ADB/magisk"
printf '%s\n' 'MAGISK_VER_CODE=20300' 'install_module() { echo "install_module $ZIPFILE" >> "$STUB_R/calls"; }' > "$ADB/magisk/util_functions.sh"
run_ub BOOTMODE=true
check "install from a root manager older than v20.4: exits 1" [ $? = 1 ]
check "install from a root manager older than v20.4: says why, installs nothing" sh -c 'grep -qx " Please install Magisk v20.4+! " "$1" && ! grep -q install_module "$2"' sh "$R/out" "$R/calls"

# trust-now while a rescue waits for Restore: the rescued items are off and would look new after
# the restore, so it refuses and keeps the trusted setup
setup fork-cli-trust-now-rescue-waiting
add_mod example_mod
add_mod example_other
trust
cp "$DATA/state/baseline" "$R/baseline.before"
touch "$ADB/modules/example_mod/disable"
echo module:example_mod > "$DATA/state/rescue.list"
add_mod example_new
run bp.sh trust-now
rc=$?
check "trust-now while a rescue waits: refused with exit 1" [ "$rc" = 1 ]
check "trust-now while a rescue waits: tells to restore first" hasx "$R/out" "A rescue is waiting for Restore. Restore first, then trust the setup."
check "trust-now while a rescue waits: trusted setup unchanged, no temp copy" sh -c 'cmp -s "$1" "$2" && [ ! -e "$2.tmp" ]' sh "$R/baseline.before" "$DATA/state/baseline"
run bp.sh restore
run bp.sh modules
check "trust-now while a rescue waits: restored module still trusted" hasx "$R/out" "example_mod	Example example_mod	v1	trusted	0"
trust
rc=$?
check "trust-now with nothing waiting: trusts the setup" sh -c '[ "$1" = 0 ] && grep -qx "Current setup is now trusted." "$2" && grep -q "^module:example_new " "$3"' sh "$rc" "$R/out" "$DATA/state/baseline"

# trust-now trusts only what ran in this boot: service.sh records it at its start (state/ran)
setup fork-cli-trust-now-ran
add_mod example_mod
add_mod example_new
touch "$ADB/modules/example_new/disable"
add_script example.sh
add_script late.sh
chmod 644 "$ADB/service.d/late.sh"
echo 1 > "$R/boot_completed"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=1 run service.sh
check "service.sh start: records this boot and what runs" sh -c '[ "$(head -n 1 "$1")" = "boot:$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" ] && grep -qx "module:example_mod" "$1" && grep -qx "script:$2/example.sh $3" "$1" && ! grep -q "example_new\|late.sh" "$1"' sh "$DATA/state/ran" "$ADB/service.d" "$(cksum < "$ADB/service.d/example.sh" | cut -d' ' -f1)"
check "service.sh start: no temp copy of the record left" [ ! -e "$DATA/state/ran.tmp" ]
rm -f "$ADB/modules/example_new/disable"
chmod 755 "$ADB/service.d/late.sh"
run bp.sh trust-now
rc=$?
check "trust-now: the module and script that ran are trusted" sh -c '[ "$1" = 0 ] && grep -q "^module:example_mod " "$2" && grep -q "^script:$3/example.sh " "$2"' sh "$rc" "$DATA/state/baseline" "$ADB/service.d"
check "trust-now: module and script switched on since the boot are not trusted" sh -c '! grep -q "^module:example_new \|^script:$2/late.sh " "$1"' sh "$DATA/state/baseline" "$ADB/service.d"
check "trust-now: says what it left out" hasx "$R/out" "Current setup is now trusted, except 2 item(s) switched on or changed since the boot: they did not run yet and stay new."
check "trust-now: no temp copies left" sh -c '[ ! -e "$1/baseline.tmp" ] && [ ! -e "$1/trust" ] && [ ! -e "$1/trust.tmp" ]' sh "$DATA/state"
run bp.sh modules
check "trust-now: module switched on since the boot shows as new" hasx "$R/out" "example_new	Example example_new	v1	new	0"
cp "$DATA/state/baseline" "$R/baseline.before"
for c in missing empty other-boot; do
  case $c in
    missing) rm -f "$DATA/state/ran" ;;
    empty) : > "$DATA/state/ran" ;;
    other-boot) printf 'boot:example-older-boot\nmodule:example_mod\nmodule:example_new\n' > "$DATA/state/ran" ;;
  esac
  run bp.sh trust-now
  rc=$?
  check "trust-now, record of this boot $c: refused, trusted setup unchanged" sh -c '[ "$1" = 1 ] && grep -qx "No record of what runs in this boot. Reboot, then trust the setup." "$2" && cmp -s "$3" "$4" && [ ! -e "$4.tmp" ]' sh "$rc" "$R/out" "$R/baseline.before" "$DATA/state/baseline"
done
# an unreadable boot id cannot tell this boot's record from an older one: refused
REAL_CAT=$(command -v cat)
cat > "$W/bin/cat" <<EOF
#!/bin/sh
[ -f "\$STUB_R/no-boot-id" ] && [ "\$1" = /proc/sys/kernel/random/boot_id ] && exit 1
exec "$REAL_CAT" "\$@"
EOF
chmod 755 "$W/bin/cat"
printf 'boot:\nmodule:example_mod\nmodule:example_new\n' > "$DATA/state/ran"
touch "$R/no-boot-id"
run bp.sh trust-now
check "trust-now, boot id unreadable: refused, trusted setup unchanged" sh -c '[ "$1" = 1 ] && grep -qx "No record of what runs in this boot. Reboot, then trust the setup." "$2" && cmp -s "$3" "$4"' sh "$?" "$R/out" "$R/baseline.before" "$DATA/state/baseline"
rm -f "$R/no-boot-id"
# the record cannot be written (temp copy blocked): no stale or partial record stays, trust-now refuses
printf 'boot:%s\nmodule:example_new\n' "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" > "$DATA/state/ran"
mkdir "$DATA/state/ran.tmp"
STUB_TICK=10 STUB_SHUTDOWN_AFTER=1 run service.sh
check "service.sh start, record cannot be written: no record left" [ ! -e "$DATA/state/ran" ]
run bp.sh trust-now
check "service.sh start, record cannot be written: trust-now refuses" sh -c '[ "$1" = 1 ] && cmp -s "$2" "$3"' sh "$?" "$R/baseline.before" "$DATA/state/baseline"

# ---------- the watch loop with real processes ----------
# zygote and SystemUI are real processes here (their pids in $R/zygote.pid and $R/sysui.pid), so
# the loop can see by itself that they still run. SystemUI has its real files of /proc and its package
# the uid of these tests; no process of a test is root with the parent 1, so the zygote has files that
# say so, with its real start time, until it is stopped. The uptime in $R/proc goes on with the sleeps.
# $R/sleep runs at every sleep of service.sh and calls $R/event with the number of sleeps since the
# good boot; pidof counts its calls.
real_procs() {
  setup "$1"
  add_mod example_mod
  conf SYSTEMUI_MONITOR 1
  conf TRUST_MINUTES 1
  echo 1 > "$R/boot_completed"
  mkdir -p "$R/proc" "$R/data/system"
  echo "com.android.systemui $(($(id -u) % 100000)) 0 /data/user_de/0/com.android.systemui platform:privapp:targetSdkVersion=36 3002 0 36 1 @system" > "$R/data/system/packages.list"
  cat > "$R/start" <<EOF
#!/bin/sh
"$REAL_SLEEP" 120 > /dev/null 2>&1 &
p=\$!
echo \$p > "\$STUB_R/\$1.pid"
echo \$p >> "\$STUB_R/started"
[ "\$1" = zygote ] || { ln -s /proc/\$p "\$STUB_R/proc/\$p"; exit 0; }
s=\$(cat /proc/\$p/stat)
set -- \${s##*") "}
"$W/bin/proc_file" \$p S 5 "\${20}" 0
EOF
  cat > "$R/stop" <<'EOF'
#!/bin/sh
p=$(cat "$STUB_R/$1.pid")
kill "$p"
[ "$1" = zygote ] && rm -r "$STUB_R/proc/$p"
rm -f "$STUB_R/$1.pid"
EOF
  cat > "$R/pidof" <<'EOF'
#!/bin/sh
echo "$1" >> "$STUB_R/pidof.calls"
case "$1" in
  zygote64) cat "$STUB_R/zygote.pid" 2>/dev/null ;;
  com.android.systemui) cat "$STUB_R/sysui.pid" 2>/dev/null ;;
  *) exit 1 ;;
esac
EOF
  cat > "$R/sleep" <<'EOF'
#!/bin/sh
grep -q "Good boot" "$STUB_R/data/adb/bootloop-protector/bp.log" || exit 0
n=$(( $(cat "$STUB_R/sleep.n" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_R/sleep.n"
wc -l < "$STUB_R/pidof.calls" > "$STUB_R/pidof.at.$n"
# a loop that never ends would hang the tests
[ "$n" -gt 200 ] && kill "$PPID"
. "$STUB_R/event"
EOF
  cat > "$R/event"
  chmod 755 "$R/start" "$R/stop" "$R/pidof" "$R/sleep"
  STUB_R=$R "$R/start" zygote
  STUB_R=$R "$R/start" sysui
}
real_end() { while read -r p; do kill "$p" 2>/dev/null; done < "$R/started"; }

real_procs svc-steady <<'EOF'
[ "$n" = 60 ] && "$STUB_R/stop" sysui
true
EOF
STUB_TICK=10 STUB_SHUTDOWN_AFTER=100 run service.sh
real_end
check "watch: nothing restarted: pidof is not run again" sh -c '[ "$(cat "$1/pidof.at.2")" = "$(cat "$1/pidof.at.4")" ] && [ "$(cat "$1/pidof.at.20")" = "$(cat "$1/pidof.at.60")" ]' sh "$R"
check "watch: nothing restarted: the setup is trusted in time" has "$DATA/bp.log" "Setup trusted after 1 min without problems"
check "watch: SystemUI gone later: logged" has "$DATA/bp.log" "SystemUI is not running"
check "watch: SystemUI gone later: fails after 30 s" has "$DATA/bp.log" "FAILURE: SystemUI not running for 30s"
check "watch: SystemUI gone later: module disabled" disabled example_mod

real_procs svc-steady-sysui-loop <<'EOF'
[ "$n" -ge 40 ] && [ "$n" -le 42 ] && { "$STUB_R/stop" sysui; "$STUB_R/start" sysui; }
true
EOF
STUB_TICK=5 STUB_SHUTDOWN_AFTER=100 run service.sh
real_end
check "watch: SystemUI restarted 3 times: each one logged" sh -c '[ "$(grep -c "SystemUI restarted" "$1")" = 3 ]' sh "$DATA/bp.log"
check "watch: SystemUI restarted 3 times: failure" has "$DATA/bp.log" "FAILURE: SystemUI crash loop (3 restarts in 60s)"

real_procs svc-steady-soft-loop <<'EOF'
[ "$n" -ge 40 ] && [ "$n" -le 43 ] && { "$STUB_R/stop" zygote; "$STUB_R/start" zygote; }
true
EOF
STUB_TICK=5 STUB_SHUTDOWN_AFTER=100 run service.sh
real_end
check "watch: zygote restarted once: logged" has "$DATA/bp.log" "Soft reboot detected (1 in the last 5 min)"
check "watch: zygote restarted 4 times: failure" has "$DATA/bp.log" "FAILURE: soft reboot loop (4 zygote restarts in 5 min)"

real_procs svc-steady-off <<'EOF'
[ "$n" = 40 ] && "$STUB_R/stop" sysui
[ "$n" = 60 ] && { echo reboot > "$STUB_R/powerctl"; "$STUB_R/stop" zygote; }
true
EOF
conf SYSTEMUI_MONITOR 0
STUB_TICK=10 STUB_SHUTDOWN_AFTER=100 run service.sh
real_end
check "watch: SystemUI monitor off: SystemUI is not looked at" sh -c '! grep -q systemui "$1/pidof.calls" || [ "$(grep -c systemui "$1/pidof.calls")" = 1 ]' sh "$R"
check "watch: SystemUI monitor off, then a reboot: no failure" not has "$DATA/bp.log" "FAILURE"
check "watch: zygote gone in a reboot: the loop ends at once" [ "$(cat "$R/sleep.n")" = 60 ]

# the pid of an ended process can belong to another program: pid and start time must both match
"$REAL_SLEEP" 60 & p=$!
{ sed -n '/^proc_start() {/,/^}/p; /^steady() {/,/^}/p' "$REPO/service.sh"
  cat <<'EOF'
monitor=0; zlast=$1
proc_start "$1" || exit 1
zstart=$PS; steady || exit 2
zstart=$((PS - 1)); steady && exit 3
zstart=""; steady && exit 4
zlast=99999999; steady && exit 5
zlast="$1 $1"; proc_start "$zlast" && exit 6
zlast=""; proc_start "$zlast" && exit 7
exit 0
EOF
} > "$W/steady.sh"
check "watch: a process counts as the same one only with its pid and start time" $SH "$W/steady.sh" "$p"
kill "$p"

# ---------- .forgejo/module-ci.sh release, offline ----------

if command -v bash >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 &&
   command -v git >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 &&
   command -v zip >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1; then
  bash "$REPO/tests/module-ci-release.sh" > "$W/mci.out" 2>&1
  mrc=$?
  while IFS= read -r l; do
    case "$l" in
      "ok   "*) ok "module-ci ${l#ok   }" ;;
      "FAIL "*) bad "module-ci ${l#FAIL }" ;;
      "     "*) echo "$l" ;;
    esac
  done < "$W/mci.out"
  if [ "$mrc" != 0 ]; then bad "module-ci release harness exited $mrc"; tail -n 5 "$W/mci.out"; fi
else
  skip "module-ci release harness (needs bash, python3, git, curl, zip and unzip)"
fi

# ---------- WebUI script under node ----------

if command -v node >/dev/null 2>&1; then
  node "$REPO/tests/webui.js" "$REPO/webroot/index.html" > "$W/webui.out" 2>&1
  wrc=$?
  while IFS= read -r l; do
    case "$l" in
      "ok   "*) ok "${l#ok   }" ;;
      "FAIL "*) bad "${l#FAIL }" ;;
    esac
  done < "$W/webui.out"
  if [ "$wrc" != 0 ] && ! grep -q '^FAIL ' "$W/webui.out"; then bad "WebUI checks exited $wrc"; tail -n 5 "$W/webui.out"; fi
else
  skip "WebUI checks (no node)"
fi

# ---------- workflow ----------
# every curl in the release workflow has connect and transfer timeouts
wf_curl_bounded() {
  _wf="$REPO/.forgejo/workflows/module-release.yml"
  grep 'curl ' "$_wf" | grep -v '^ *#' | grep -v -e '--connect-timeout' | grep -q . && return 1
  grep 'curl ' "$_wf" | grep -v '^ *#' | grep -v -e '--max-time' | grep -q . && return 1
  return 0
}
check "workflow: every curl has --connect-timeout and --max-time" wf_curl_bounded
# every step that runs git clone or git fetch (before module-ci.sh sets them) has the low-speed bound
wf_git_bounded() {
  python3 -I - "$REPO/.forgejo/workflows/module-release.yml" <<'PY'
import re, sys, yaml
n = 0
for job in yaml.safe_load(open(sys.argv[1]))["jobs"].values():
    for st in job.get("steps", []):
        lines = [l for l in str(st.get("run", "")).splitlines() if not l.strip().startswith("#")]
        if any(re.search(r"\bgit (clone|fetch)\b", l) for l in lines):
            n += 1
            env = st.get("env") or {}
            if not all(str(env.get(k, "")).strip() for k in ("GIT_HTTP_LOW_SPEED_LIMIT", "GIT_HTTP_LOW_SPEED_TIME")):
                sys.exit("step without the git low-speed bound: " + st.get("name", "?"))
sys.exit(0 if n else "no git clone found")
PY
}
if command -v python3 >/dev/null 2>&1 && python3 -I -c 'import yaml' 2>/dev/null; then
  check "workflow: every step with git clone or fetch sets GIT_HTTP_LOW_SPEED_LIMIT and _TIME" wf_git_bounded
else
  skip "workflow git low-speed check (no python3 yaml)"
fi

# the job builds and tests the dispatched commit even when main has moved since: the steps whose run
# text clones or calls `module-ci.sh build` or `module-ci-root.sh test` (root's copy taken at checkout,
# in that order) run against a local bare repo whose main has a commit after
# BASE_SHA. The fixture's .forgejo/module-ci.sh is a marker script that records which commit's copy
# ran; the real pipeline is never reachable from here. Run blocks are read without PyYAML.
wf_dispatched() {
  _wf=$W/workflow
  mkdir -p "$_wf/job" "$_wf/forge/owner" "$_wf/seed/.forgejo" || return 1
  git init -q --bare "$_wf/forge/owner/repo.git" && git init -q "$_wf/seed" || return 1
  for _c in dispatched later-on-main; do
    printf '#!/bin/sh\necho "%s $*" >> "$MARKER_LOG"\n' "$_c" > "$_wf/seed/.forgejo/module-ci.sh"
    (cd "$_wf/seed" && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm "$_c") || return 1
    [ "$_c" = dispatched ] && _base=$(git -C "$_wf/seed" rev-parse HEAD)
  done
  git -C "$_wf/seed" push -q "$_wf/forge/owner/repo.git" HEAD:refs/heads/main || return 1
  python3 -I - "$REPO/.forgejo/workflows/module-release.yml" > "$_wf/steps.sh" <<'PY'
import re, sys
steps, cur = [], None
for l in open(sys.argv[1]).read().split("\n"):
    if re.match(r"^      - name:", l):
        cur = {"run": [], "in": False}; steps.append(cur); continue
    if cur is None:
        continue
    if re.match(r"^        run: \|\s*$", l):
        cur["in"] = True; continue
    m = re.match(r"^        run: (.+)$", l)
    if m:
        cur["run"].append(m.group(1)); continue
    if cur["in"]:
        if l.startswith("          ") or not l.strip():
            cur["run"].append(l[10:])
        else:
            cur["in"] = False
for st in steps:
    text = "\n".join(st["run"])
    if "git clone" in text or "module-ci.sh build" in text or "module-ci-root.sh test" in text:
        print("(\n" + text + "\n)")
PY
  : > "$_wf/marker.log"
  (cd "$_wf/job" && env SERVER_URL="file://$_wf/forge" REPOSITORY=owner/repo BASE_SHA="$_base" \
    MARKER_LOG="$_wf/marker.log" sh "$_wf/steps.sh") > "$_wf/out.log" 2>&1 || { tail -n 2 "$_wf/out.log"; return 1; }
  [ "$(git -C "$_wf/job/src" rev-parse HEAD)" = "$_base" ] && [ "$(cat "$_wf/marker.log")" = "dispatched build src
dispatched test src" ] \
    || { echo "     ran: $(tr '\n' ';' < "$_wf/marker.log")"; return 1; }
}
if command -v python3 >/dev/null 2>&1 && command -v git >/dev/null 2>&1; then
  check "workflow: checkout, build and test use the dispatched commit after main moved" wf_dispatched
else
  skip "workflow dispatched-commit check (needs python3 and git)"
fi

echo ""
echo "passed $PASS, failed $FAIL, skipped $SKIP (module scripts run with: $SH)"
[ "$FAIL" = 0 ]
