#!/system/bin/sh
# Bootloop Protector - late boot stage
#   1. waits for the boot to complete, watching zygote for a crash loop
#      and for Volume Up pressed 3 times during the boot animation
#   2. a boot counts as good after 60 more stable seconds
#   3. after TRUST_MINUTES without problems the current setup becomes trusted
#   4. keeps watching for soft reboot loops and (when enabled) SystemUI crashes

MODDIR=${0%/*}
BP_STAGE=service
. "$MODDIR/common.sh"

# a charger-mode boot (charging while switched off) is not watched and changes no state
if charger_boot; then
  bp_log "Charger mode (phone switched off) - not watching this boot"
  exit 0
fi

timeout=$(conf_num BOOT_TIMEOUT 180 60 900)
zmax=$(conf_num ZYGOTE_MAX_RESTARTS 4 2 20)
monitor=$(conf_num SYSTEMUI_MONITOR 1 0 1)
trust_min=$(conf_num TRUST_MINUTES 10 1 120)
volkey=$(conf_num VOLKEY_RESCUE 1 0 1)
# the first boot after a system update (a new build fingerprint since the last good boot) may
# take much longer: its first attempt gets the longest boot timeout, once per build (a rescue
# sets the counter back, so the build it was given for is kept in fp-grace); a later attempt
# and the first boot with no fingerprint recorded yet keep the normal one
build_fp=$(getprop ro.build.fingerprint 2>/dev/null)
fp_was=$(state_get fingerprint "")
if [ -n "$build_fp" ] && [ -n "$fp_was" ] && [ "$build_fp" != "$fp_was" ] &&
  [ "$(state_get fp-grace "")" != "$build_fp" ] &&
  [ "$(state_num attempts 0)" -le 1 ] && [ "$timeout" -lt 900 ]; then
  timeout=900
  state_set fp-grace "$build_fp"
  bp_log "System update detected - boot timeout ${timeout}s for this boot"
fi
# a boot that started with a rescue waiting for Restore ran without the rescued items:
# its setup is not trusted, also when the rescue is closed during the boot
rescue_waiting=0
[ -s "$BP_STATE/rescue.list" ] && rescue_waiting=1
# what runs in this boot: a module or script switched on later (in the stability window)
# did not run, so it is left out of this boot's snapshot and is not trusted; a script is kept
# with its checksum (as in take_snapshot): one changed since this start did not run either
ran=$NL
for m in "$MODULES_DIR"/*/; do
  m="${m%/}"
  [ -d "$m" ] || continue
  [ -f "$m/disable" ] || [ -f "$m/remove" ] || ran="${ran}module:${m##*/}$NL"
done
ran="$ran$(list_scripts | while IFS= read -r s; do printf '%s\n' "script:$s $(cksum < "$s" | cut -d' ' -f1)"; done)$NL"
# kept for bp.sh trust-now under this boot's id (a record of an older boot does not count);
# a record that cannot be written is removed, so trust-now refuses instead of guessing
{ echo "boot:$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"; printf '%s' "$ran" | grep -v '^$'; } | cat > "$BP_STATE/ran.tmp" &&
  mv -f "$BP_STATE/ran.tmp" "$BP_STATE/ran" || rm -f "$BP_STATE/ran" "$BP_STATE/ran.tmp"

# sys.shutdown.requested is set by a reboot from the power menu; a reboot that goes
# straight to init (adb reboot, setprop sys.powerctl) only sets sys.powerctl
shutting_down() { [ -n "$(getprop sys.shutdown.requested)" ] || [ -n "$(getprop sys.powerctl)" ]; }

failure() {
  bp_log "FAILURE: $1"
  escalate "$1" && do_reboot
  exit 0
}

# ---------- Volume Up x3 = rescue by hand ----------
# Volume Down x3 is left alone on purpose: KernelSU/SukiSU use it for safe mode.

VK_FLAG="$BP_STATE/volkey"
VK_FIFO="$BP_STATE/volkey.fifo"
rm -f "$VK_FLAG" "$VK_FIFO"
VK_PID=""
VK_GE=""
if [ "$volkey" = 1 ] && command -v getevent >/dev/null 2>&1 && mkfifo "$VK_FIFO" 2>/dev/null; then
  # getevent runs on its own (pid kept) so it can be stopped right after the boot
  timeout "$timeout" getevent -lq > "$VK_FIFO" 2>/dev/null &
  VK_GE=$!
  (
    n=0
    while IFS= read -r line; do
      case "$line" in
        *KEY_VOLUMEUP*DOWN*)
          n=$((n + 1))
          if [ "$n" -ge 3 ]; then
            touch "$VK_FLAG"
            break
          fi
          ;;
      esac
    done < "$VK_FIFO"
  ) &
  VK_PID=$!
fi

volkey_check() {
  [ -f "$VK_FLAG" ] || return 0
  rm -f "$VK_FLAG"
  bp_log "Volume Up pressed 3 times - rescue asked by hand"
  rescue 1 "volume keys (by hand)"
  state_set level "$RESCUE_LEVEL"
  state_set attempts 0
  refresh_desc
  do_reboot
  exit 0
}

# vk_child PID - PID is still a running child of this script. A watcher that ended (getevent
# without an input device) may be reaped already and its pid given to another process, which
# must not be signalled; stat is read after the last ")", as the name may hold spaces
vk_child() {
  _st=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  _st=${_st##*") "}
  set -- $_st
  [ "$1" != Z ] && [ "$2" = "$$" ]
}

volkey_stop() {
  if [ -n "$VK_GE" ] && vk_child "$VK_GE"; then
    # timeout may not pass the signal on, so stop getevent itself as well
    for p in $(pgrep -P "$VK_GE" 2>/dev/null); do kill "$p" 2>/dev/null; done
    kill "$VK_GE" 2>/dev/null
  fi
  [ -n "$VK_PID" ] && vk_child "$VK_PID" && kill "$VK_PID" 2>/dev/null
  VK_PID=""
  VK_GE=""
  rm -f "$VK_FLAG" "$VK_FIFO"
}

zlast=""
zchanges=0
zygote_check() {
  z=$(zygote_pid)
  [ -n "$z" ] || return 0
  if [ -n "$zlast" ] && [ "$z" != "$zlast" ]; then
    zchanges=$((zchanges + 1))
    bp_log "Zygote restarted ($zchanges): $zlast -> $z"
    [ "$zchanges" -ge "$zmax" ] && failure "zygote crash loop ($zchanges restarts)"
  fi
  zlast=$z
}

# uptime_get - UP = seconds since the start of the phone: they go on while it sleeps, and setting
# the clock does not move them; empty when /proc/uptime holds no number
uptime_get() {
  UP=""
  read -r UP _r 2>/dev/null < "${BP_ROOT:-}/proc/uptime"
  UP=${UP%%.*}
  case "$UP" in *[!0-9]*) UP="" ;; esac
}

# wait_start, waited - begin a wait, print the seconds since then. The clock counts only when
# /proc/uptime gave no number at the start or gives none now
wait_start() {
  uptime_get
  up_start=$UP
  start=$(now)
}
waited() {
  uptime_get
  if [ -n "$up_start" ] && [ -n "$UP" ]; then echo $((UP - up_start)); else echo $(( $(now) - start )); fi
}

# ---------- 1. wait for the boot ----------

wait_start
while [ "$(getprop sys.boot_completed)" != 1 ]; do
  shutting_down && exit 0
  volkey_check
  zygote_check
  if [ "$(waited)" -ge "$timeout" ]; then
    bp_log "Boot did not complete in ${timeout}s"
    if [ -f "$BP_STATE/gaveup" ]; then
      bp_log "Gave up earlier - not rebooting"
      exit 0
    fi
    # The next post-fs-data counts this as a failed attempt
    do_reboot
    exit 0
  fi
  sleep 2
done
# three presses the watcher read after the last poll (the boot completed in between) still count
volkey_check
volkey_stop
bp_log "Boot completed in $(waited)s"

# A rescue in post-fs-data runs before the clock is set - give it the real time now
if [ -f "$BP_STATE/last-rescue" ]; then
  rt=$(grep '^time=' "$BP_STATE/last-rescue" | cut -d= -f2)
  if [ "${rt:-0}" -lt 1000000000 ]; then
    sed -i "s/^time=.*/time=$(now)/" "$BP_STATE/last-rescue"
    refresh_desc
  fi
fi

# ---------- 2. stability window ----------

wait_start
while [ "$(waited)" -lt 60 ]; do
  shutting_down && exit 0
  zygote_check
  sleep 3
done

state_set attempts 0
state_set level 0
rm -f "$BP_STATE/gaveup"
# the build this good boot ran (the next system update is told by it)
[ -n "$build_fp" ] && state_set fingerprint "$build_fp"
# a rescue made during this boot also counts: the snapshot lacks what it switched off
[ -s "$BP_STATE/rescue.list" ] && rescue_waiting=1
take_snapshot "$BP_STATE/candidate"
# only what ran in this boot (see ran above)
if [ -f "$BP_STATE/candidate" ]; then
  while IFS= read -r line; do
    case "$line" in script:*) k=$line ;; *) k=${line% *} ;; esac
    case "$ran" in *"$NL$k$NL"*) printf '%s\n' "$line" ;; esac
  done < "$BP_STATE/candidate" | cat > "$BP_STATE/candidate.tmp" &&
    mv -f "$BP_STATE/candidate.tmp" "$BP_STATE/candidate" || rm -f "$BP_STATE/candidate" "$BP_STATE/candidate.tmp"
fi
bp_log "Good boot"
refresh_desc

# ---------- 3 + 4. trust the setup, watch soft reboots and SystemUI ----------

# proc_start PID - PS = when this process started (field 22 of its stat), without running any
# program; fails when it is gone or a zombie, or when PID is not one single pid
proc_start() {
  PS=""
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  read -r _ps 2>/dev/null < "${BP_ROOT:-}/proc/$1/stat" || return 1
  _ps=${_ps##*) }
  case "$_ps" in [ZX]*) return 1 ;; esac
  # shellcheck disable=SC2086 # split into fields; the first one is field 3 (state)
  set -- $_ps
  PS=${20}
  [ -n "$PS" ]
}

# ui_start - US = the start time of each SystemUI process in pid_last (every user of the phone that
# is switched to has one of its own); fails when one of them is gone
ui_start() {
  US=""
  for _p in $pid_last; do
    proc_start "$_p" || { US=""; return 1; }
    US="$US$PS "
  done
  [ -n "$US" ]
}

# steady - the zygote and the SystemUI of the last full check still run. Pid and start time
# together name one process, so a pid that Android gave to another program does not match.
steady() {
  proc_start "$zlast" && [ "$PS" = "$zstart" ] || return 1
  [ "$monitor" != 1 ] || { ui_start && [ "$US" = "$ustart" ]; }
}

zygotes=$(getprop ro.zygote)
good_at=$(now)
trusted=0
zstart=""
ustart=""
pid_last=""
[ "$monitor" != 1 ] || { ui_pids; pid_last=$UI_PIDS; }
down_since=0
down_logged=0
restarts=""
softs=""

while :; do
  # Nothing restarted: done. pidof looks through every process of the phone, so the full check
  # below only runs when one of the two is gone, or when the setup is due to be trusted.
  if steady && { [ "$trusted" = 1 ] || [ $(( $(now) - good_at )) -lt $((trust_min * 60)) ]; }; then
    down_since=0
    down_logged=0
    if [ "$trusted" = 1 ]; then sleep 10; else sleep 5; fi
    continue
  fi

  shutting_down && exit 0
  t=$(now)

  if [ "$trusted" = 0 ] && [ $((t - good_at)) -ge $((trust_min * 60)) ]; then
    if [ -s "$BP_STATE/rescue.list" ]; then
      # Modules are switched off by a rescue - this is not the real setup
      rm -f "$BP_STATE/candidate"
      bp_log "Not trusting this setup - a rescue is waiting for Restore"
    elif [ "$rescue_waiting" = 1 ]; then
      rm -f "$BP_STATE/candidate"
      bp_log "Not trusting this setup - it ran with a rescue waiting for Restore"
    else
      mv -f "$BP_STATE/candidate" "$BP_STATE/baseline" &&
      bp_log "Setup trusted after $trust_min min without problems"
    fi
    trusted=1
    refresh_desc
  fi

  # Soft reboot = zygote restarts without a kernel reboot. One is normal
  # (done by hand or by an app), several in a short time is a loop.
  z=$(zygote_pid)
  if [ -n "$z" ] && [ -n "$zlast" ] && [ "$z" != "$zlast" ]; then
    keep=""
    n=0
    for s in $softs $t; do
      if [ $((t - s)) -lt 300 ]; then keep="$keep $s"; n=$((n + 1)); fi
    done
    softs=$keep
    bp_log "Soft reboot detected ($n in the last 5 min)"
    [ "$n" -ge "$zmax" ] && failure "soft reboot loop ($n zygote restarts in 5 min)"
    # SystemUI comes back on its own after a soft reboot - give it time
    state_set sysui-ignore $((t + 90))
  fi
  [ -n "$z" ] && zlast=$z

  if [ "$monitor" = 1 ]; then
    ui_pids
    pid=$UI_PIDS
    if [ "$t" -lt "$(state_num sysui-ignore 0)" ]; then
      # Soft reboot or a restart asked from the WebUI
      pid_last=$pid
      down_since=0
      down_logged=0
      restarts=""
    elif [ -n "$pid" ]; then
      down_since=0
      down_logged=0
      if [ -n "$pid_last" ] && [ "$pid" != "$pid_last" ]; then
        keep=""
        n=0
        for r in $restarts $t; do
          if [ $((t - r)) -lt 60 ]; then keep="$keep $r"; n=$((n + 1)); fi
        done
        restarts=$keep
        bp_log "SystemUI restarted ($n in the last 60s): $pid_last -> $pid"
        [ "$n" -ge 3 ] && failure "SystemUI crash loop ($n restarts in 60s)"
      fi
      pid_last=$pid
    else
      # SystemUI stops early in a shutdown: not a failure, just exit
      shutting_down && exit 0
      # adb reboot sets no property that root can read here, but init stops zygote
      # (and SystemUI with it) at once, and a few seconds later every command this
      # script starts dies at once, so getprop answers nothing. A missing SystemUI
      # only counts while zygote is running or restarting (a crashed zygote shows
      # "restarting", so crash loops still count). Stopping, stopped or no answer
      # means the phone is going down: skip this poll.
      zs=$(getprop init.svc.zygote)
      case "$zs" in
        running|restarting)
          if [ "$down_since" = 0 ]; then
            # Logged from the next poll on: a shutdown ends this script before that
            down_since=$t
          elif [ $((t - down_since)) -ge 30 ]; then
            failure "SystemUI not running for $((t - down_since))s"
          elif [ "$down_logged" = 0 ]; then
            down_logged=1
            bp_log "SystemUI is not running ($((t - down_since))s, zygote $zs)"
          fi
          ;;
        *)
          down_since=0
          down_logged=0
          ;;
      esac
    fi
  fi

  # Remember only what this check found: the old pid of a process that is gone may belong to another
  # program by now. And while zygote64 is away, zygote_pid names the 32-bit zygote, which runs on
  # through every crash of zygote64. With nothing remembered the next poll is a full check again.
  case "$zygotes" in
    zygote64*) case " $(pidof zygote64) " in *" $z "*) ;; *) z="" ;; esac ;;
  esac
  proc_start "$z"; zstart=$PS
  US=""
  [ -z "$pid" ] || ui_start
  ustart=$US
  if [ "$trusted" = 1 ]; then sleep 10; else sleep 5; fi
done
