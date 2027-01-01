#!/system/bin/sh
# Bootloop Protector - command line used by the WebUI and the Action button
# Usage: su -c 'sh /data/adb/modules/bootloop-protector/bp.sh <command>'

case $0 in */*) MODDIR=${0%/*} ;; *) MODDIR=${BP_ROOT:-}/data/adb/modules/bootloop-protector ;; esac
BP_STAGE=cli
. "$MODDIR/common.sh"

T="$(printf '\t')"

valid_id() {
  case "$1" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  return 0
}

# list_set FILE ENTRY 0|1 - add or remove one entry, comments stay.
# Lines match the way list_clean reads them: CR, spaces and a trailing comment do not count.
list_set() {
  touch "$1"
  if [ "$3" = 1 ]; then
    list_clean "$1" | grep -Fxq -e "$2" || { end_line "$1"; printf '%s\n' "$2" >> "$1"; }
  else
    # the list is opened by this shell: a list that cannot be read fails here, before a temp copy exists
    { while IFS= read -r l || [ -n "$l" ]; do
      c=$(printf '%s\n' "$l" | sed -e 's/\r$//' -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
      [ "$c" = "$2" ] || printf '%s\n' "$l"
    done | cat > "$1.tmp"; } < "$1" || { rm -f "$1.tmp"; return 1; }
    # the list is only overwritten when the temp copy was written (cat reports a failed write)
    cat "$1.tmp" > "$1"
    rm -f "$1.tmp"
  fi
}

# load_lists - allow lists, rescue list and trusted setup in variables,
# one entry per line with a newline on both ends for exact matching
load_lists() {
  ALLOWED_M="$NL$(list_clean "$BP_DATA/allowed-modules.txt")$NL"
  ALLOWED_S="$NL$(list_clean "$BP_DATA/allowed-scripts.txt")$NL"
  RESCUED="$NL$(cat "$BP_STATE/rescue.list" 2>/dev/null)$NL"
  if [ -f "$BP_STATE/baseline" ]; then
    HAVE_BASE=1
    BASE="$NL$(cat "$BP_STATE/baseline")$NL"
  else
    HAVE_BASE=0
    BASE=""
  fi
}

cmd_modules() {
  # id <tab> name <tab> version <tab> state <tab> never-disable
  # Lists are read once here, not once per module - this is what the WebUI waits for
  load_lists
  for m in "$MODULES_DIR"/*/; do
    m="${m%/}"
    [ -d "$m" ] || continue
    id="${m##*/}"
    read_props "$m"
    name=${P_NAME//$T/ }
    ver=${P_VERSION//$T/ }
    allow=0
    if [ "$id" = "$BP_ID" ]; then
      state=self
    else
      case "$ALLOWED_M" in *"$NL$id$NL"*) allow=1 ;; esac
      if [ -f "$m/remove" ]; then
        state=removing
      elif [ -f "$m/disable" ]; then
        case "$RESCUED" in *"${NL}module:$id$NL"*) state=rescued ;; *) state=disabled ;; esac
      elif [ -d "$ADB/modules_update/$id" ] || [ -f "$m/update" ]; then
        state=pending
      elif [ "$HAVE_BASE" = 0 ]; then
        state=learning
      else
        fp=$(mod_fp "$m")
        case "$BASE" in
          *"${NL}module:$id $fp$NL"*) state=trusted ;;
          *"${NL}module:$id "*) state=changed ;;
          *) state=new ;;
        esac
      fi
    fi
    # one line of five columns: a tab or line feed in a folder name is shown as a space (the state is that of the real name)
    id=${id//$T/ }
    id=${id//$NL/ }
    printf '%s\n' "$id$T${name:-$id}$T$ver$T$state$T$allow"
  done
}

cmd_scripts() {
  # folder <tab> name <tab> path <tab> state <tab> never-disable
  load_lists
  for d in $SCRIPT_DIRS; do
    [ -d "$d" ] || continue
    for s in "$d"/* "$d"/.[!.]* "$d"/..?*; do
      [ -f "$s" ] || continue
      n="${s##*/}"
      allow=0
      case "$ALLOWED_S" in *"$NL$n$NL"*) allow=1 ;; esac
      if [ ! -x "$s" ]; then
        case "$RESCUED" in *"${NL}script:$s$NL"*) state=rescued ;; *) state=off ;; esac
      elif [ "$HAVE_BASE" = 0 ]; then
        state=learning
      else
        ck=$(cksum < "$s")
        ck=${ck%% *}
        case "$BASE" in
          *"${NL}script:$s $ck$NL"*) state=trusted ;;
          *"${NL}script:$s "*) state=changed ;;
          *) state=new ;;
        esac
      fi
      # as in cmd_modules
      n=${n//$T/ }
      n=${n//$NL/ }
      s=${s//$T/ }
      s=${s//$NL/ }
      printf '%s\n' "${d##*/}$T$n$T$s$T$state$T$allow"
    done
  done
}

cmd_conf() {
  echo "MAX_ATTEMPTS=$(conf_num MAX_ATTEMPTS 3 2 10)"
  echo "BOOT_TIMEOUT=$(conf_num BOOT_TIMEOUT 180 60 900)"
  echo "ZYGOTE_MAX_RESTARTS=$(conf_num ZYGOTE_MAX_RESTARTS 4 2 20)"
  echo "SYSTEMUI_MONITOR=$(conf_num SYSTEMUI_MONITOR 1 0 1)"
  echo "TRUST_MINUTES=$(conf_num TRUST_MINUTES 10 1 120)"
  echo "VOLKEY_RESCUE=$(conf_num VOLKEY_RESCUE 1 0 1)"
}

case "$1" in
  status)
    echo "now=$(now)"
    echo "uptime=$(cut -d. -f1 /proc/uptime)"
    echo "version=$(prop_get "$MODDIR" version)"
    echo "attempts=$(state_get attempts 0)"
    echo "max_attempts=$(conf_num MAX_ATTEMPTS 3 2 10)"
    echo "level=$(state_get level 0)"
    [ -f "$BP_STATE/gaveup" ] && echo "gaveup=1" || echo "gaveup=0"
    [ -f "$BP_STATE/baseline" ] && echo "trusted=1" || echo "trusted=0"
    echo "trusted_time=$(stat -c %Y "$BP_STATE/baseline" 2>/dev/null)"
    echo "trust_minutes=$(conf_num TRUST_MINUTES 10 1 120)"
    echo "boot_completed=$(getprop sys.boot_completed)"
    echo "systemui_monitor=$(conf_num SYSTEMUI_MONITOR 1 0 1)"
    echo "volkey=$(conf_num VOLKEY_RESCUE 1 0 1)"
    ui_pids
    echo "systemui_pid=$UI_PIDS"
    echo "zygote_pid=$(zygote_pid)"
    if [ -f "$BP_STATE/last-rescue" ]; then
      sed 's/^/rescue_/' "$BP_STATE/last-rescue"
    fi
    if [ -s "$BP_STATE/rescue.list" ]; then
      echo "rescue_items=$(grep -c . "$BP_STATE/rescue.list")"
    else
      echo "rescue_items=0"
    fi
    echo "log_size=$(cat "$BP_LOG" "$BP_LOG.old" 2>/dev/null | wc -c)"
    ;;

  modules)
    cmd_modules
    ;;

  scripts)
    cmd_scripts
    ;;

  allow-module)
    valid_id "$2" || { echo "Bad module id"; exit 1; }
    # this module is never disabled: Never disable on is what it has already, off cannot be had
    if [ "$2" = "$BP_ID" ]; then
      [ "$3" = 1 ] && { echo "ok"; exit 0; }
      echo "Bootloop Protector is never disabled"
      exit 1
    fi
    list_set "$BP_DATA/allowed-modules.txt" "$2" "$3" || { echo "Could not write allowed-modules.txt"; exit 1; }
    bp_log "Never disable $2: $([ "$3" = 1 ] && echo on || echo off)"
    echo "ok"
    ;;

  allow-script)
    # The list cannot hold a name with # or spaces at its ends: list_clean reads it as another name
    case "$2" in ''|*/*|*'#'*|' '*|*' ') echo "Bad script name"; exit 1 ;; esac
    list_set "$BP_DATA/allowed-scripts.txt" "$2" "$3" || { echo "Could not write allowed-scripts.txt"; exit 1; }
    bp_log "Never disable script $2: $([ "$3" = 1 ] && echo on || echo off)"
    echo "ok"
    ;;

  conf)
    cmd_conf
    ;;

  set-conf)
    case "$2" in
      MAX_ATTEMPTS) lo=2; hi=10 ;;
      BOOT_TIMEOUT) lo=60; hi=900 ;;
      ZYGOTE_MAX_RESTARTS) lo=2; hi=20 ;;
      SYSTEMUI_MONITOR|VOLKEY_RESCUE) lo=0; hi=1 ;;
      TRUST_MINUTES) lo=1; hi=120 ;;
      *) echo "Unknown setting"; exit 1 ;;
    esac
    case "$3" in ''|*[!0-9]*|0?*) echo "Bad value"; exit 1 ;; esac
    if [ "${#3}" -gt 9 ] || [ "$3" -lt "$lo" ] || [ "$3" -gt "$hi" ]; then echo "Out of range"; exit 1; fi
    conf_set "$2" "$3" || { echo "Could not write config"; exit 1; }
    bp_log "Setting $2=$3"
    refresh_desc
    echo "ok"
    ;;

  rescue-list)
    # nothing waits: no lines, and still a good answer (exit 0)
    if [ -e "$BP_STATE/rescue.list" ]; then cat "$BP_STATE/rescue.list"; fi
    ;;

  restore)
    restore
    refresh_desc
    echo "Re-enabled $RESTORE_COUNT item(s). Reboot to apply."
    ;;

  restore-item)
    # one item of the waiting rescue, as rescue-list prints it: switched on and taken off the list;
    # the rescue stays open while other items wait. Only an item on the list is touched
    item=$2
    # one list line: a line break would match several lines
    case "$item" in *"$NL"*) echo "Bad item"; exit 1 ;; module:?*|script:/?*) ;; *) echo "Bad item"; exit 1 ;; esac
    if [ ! -s "$BP_STATE/rescue.list" ] || ! grep -Fxq -e "$item" "$BP_STATE/rescue.list"; then
      printf '%s\n' "Not waiting for Restore: ${item#*:}"
      exit 1
    fi
    on=0
    case "$item" in
      module:*)
        name=${item#module:}
        if [ -f "$MODULES_DIR/$name/disable" ]; then
          rm -f "$MODULES_DIR/$name/disable" || { printf '%s\n' "Could not switch on $name"; exit 1; }
          on=1
        fi
        ;;
      script:*)
        s=${item#script:}
        name=${s##*/}
        if [ -f "$s" ] && [ ! -x "$s" ]; then
          chmod 755 "$s" || { printf '%s\n' "Could not switch on $name"; exit 1; }
          on=1
        fi
        ;;
    esac
    [ "$on" = 1 ] && bp_log "  restored ${item%%:*} ${item#*:}"
    # grep exits 1 when no line is left; a copy cut short by a full /data is caught by its line count
    # (busybox grep does not report a failed write in its exit status)
    keep=$(( $(grep -c . "$BP_STATE/rescue.list") - $(grep -Fxc -e "$item" "$BP_STATE/rescue.list") ))
    grep -Fxv -e "$item" "$BP_STATE/rescue.list" > "$BP_STATE/rescue.list.tmp"
    if [ "$?" -gt 1 ] || [ "$(grep -c . "$BP_STATE/rescue.list.tmp")" != "$keep" ] ||
      ! mv -f "$BP_STATE/rescue.list.tmp" "$BP_STATE/rescue.list"; then
      rm -f "$BP_STATE/rescue.list.tmp"
      echo "Could not write rescue.list"
      exit 1
    fi
    if [ "$on" = 1 ]; then msg="Re-enabled $name. Reboot to apply."; else msg="$name is on already; taken off the rescue."; fi
    # like Restore: counted fresh, so a boot loop from the item switched on rescues it again
    rm -f "$BP_STATE/gaveup"
    state_set attempts 0
    state_set level 0
    if [ ! -s "$BP_STATE/rescue.list" ]; then
      # nothing else waits: closed like a Restore
      rm -f "$BP_STATE/rescue.list" "$BP_STATE/last-rescue"
      msg="$msg Nothing else waits: the rescue is closed."
    fi
    bp_log "Restore of one item: $item ($on re-enabled)"
    refresh_desc
    printf '%s\n' "$msg"
    ;;

  dismiss)
    # Keep the rescued items disabled, just close the rescue
    rm -f "$BP_STATE/rescue.list" "$BP_STATE/last-rescue" "$BP_STATE/gaveup" || { echo "Could not close the rescue"; exit 1; }
    bp_log "Rescue closed - disabled items stay disabled"
    refresh_desc
    echo "Rescue closed. The items stay disabled."
    ;;

  disable-all)
    rescue 2 "by hand (disable all)"
    refresh_desc
    echo "Disabled $RESCUE_COUNT item(s). Reboot to apply."
    ;;

  enable-all)
    # en, not n: restore sets n to its own count
    en=0
    for m in "$MODULES_DIR"/*/; do
      m="${m%/}"
      if [ -f "$m/disable" ] && rm -f "$m/disable"; then en=$((en + 1)); fi
    done
    restore >/dev/null
    bp_log "Enabled all modules ($en)"
    refresh_desc
    echo "Enabled $en module(s). Reboot to apply."
    ;;

  trust-now)
    # the items a rescue switched off are not in the snapshot: they would look new after the restore
    if [ -s "$BP_STATE/rescue.list" ]; then
      echo "A rescue is waiting for Restore. Restore first, then trust the setup."
      exit 1
    fi
    # only what ran in this boot: service.sh records it at the start of every boot (state/ran,
    # scripts with their checksum);
    # without a record of this boot nothing is trusted
    # (an unreadable boot id cannot tell this boot from an older one: no record either)
    bid=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
    if [ -z "$bid" ] || [ "$(head -n 1 "$BP_STATE/ran" 2>/dev/null)" != "boot:$bid" ]; then
      echo "No record of what runs in this boot. Reboot, then trust the setup."
      exit 1
    fi
    RAN="$NL$(cat "$BP_STATE/ran")$NL"
    take_snapshot "$BP_STATE/trust" || { echo "Could not write the trusted setup"; exit 1; }
    while IFS= read -r line; do
      case "$line" in script:*) k=$line ;; *) k=${line% *} ;; esac
      case "$RAN" in *"$NL$k$NL"*) printf '%s\n' "$line" ;; esac
    done < "$BP_STATE/trust" | cat > "$BP_STATE/baseline.tmp" &&
      late=$(( $(wc -l < "$BP_STATE/trust") - $(wc -l < "$BP_STATE/baseline.tmp") )) &&
      mv -f "$BP_STATE/baseline.tmp" "$BP_STATE/baseline" ||
      { rm -f "$BP_STATE/baseline.tmp" "$BP_STATE/trust"; echo "Could not write the trusted setup"; exit 1; }
    rm -f "$BP_STATE/trust" "$BP_STATE/candidate"
    bp_log "Current setup marked as trusted by hand ($late item(s) switched on or changed since the boot left out)"
    refresh_desc
    if [ "$late" = 0 ]; then
      echo "Current setup is now trusted."
    else
      echo "Current setup is now trusted, except $late item(s) switched on or changed since the boot: they did not run yet and stay new."
    fi
    ;;

  restart-systemui)
    # no SystemUI, or a kill refused: said so (exit 1), and the monitor keeps watching as before
    ui_pids
    pids=$UI_PIDS
    if [ -z "$pids" ]; then
      echo "Could not restart SystemUI (not running or kill refused)"
      exit 1
    fi
    old=$(state_num sysui-ignore 0)
    state_set sysui-ignore $(( $(now) + 30 ))
    bp_log "SystemUI restart asked by hand"
    # unquoted: pidof may name several processes
    if ! kill $pids 2>/dev/null; then
      state_set sysui-ignore "$old"
      echo "Could not restart SystemUI (not running or kill refused)"
      exit 1
    fi
    echo "SystemUI restarted."
    ;;

  log)
    # the older part only exists after a rotation: a missing file is no failure
    for f in "$BP_LOG.old" "$BP_LOG"; do
      if [ -e "$f" ]; then cat "$f" || exit 1; fi
    done
    ;;

  save-log)
    # Log plus a short report (version, device, Android, kernel, root manager, settings, rescue, modules, scripts) for bug reports
    dir=""
    for d in "${BP_ROOT:-}/sdcard/Download" "${BP_ROOT:-}/storage/emulated/0/Download"; do
      [ -d "$d" ] && { dir=$d; break; }
    done
    [ -n "$dir" ] || { echo "Download folder not found"; exit 1; }
    # a random part: an app knows the time and could make the file before, to own it and read the report
    rnd=$(cut -c 1-8 /proc/sys/kernel/random/uuid 2>/dev/null)
    [ -n "$rnd" ] || { echo "Could not write to $dir"; exit 1; }
    f="$dir/bootloop-protector-$(date '+%Y%m%d-%H%M%S')-$rnd.log"
    root=""
    [ -d "$ADB/ksu" ] && root="$root KernelSU/SukiSU"
    [ -d "$ADB/ap" ] && root="$root APatch"
    [ -d "$ADB/magisk" ] && root="$root Magisk"
    umask 022
    # only a new file is written (set -C), made stays 0 when the name is taken
    set -C
    made=0
    {
      made=1
      echo "Bootloop Protector $(prop_get "$MODDIR" version) - saved $(date '+%Y-%m-%d %H:%M:%S')"
      echo "Device : $(getprop ro.product.manufacturer) $(getprop ro.product.model)"
      echo "Android: $(getprop ro.build.version.release) (SDK $(getprop ro.build.version.sdk))"
      echo "Kernel : $(uname -r)"
      echo "Root   :${root:- unknown}"
      echo ""
      echo "== settings =="
      cmd_conf
      echo ""
      echo "== state =="
      echo "attempts=$(state_get attempts 0) level=$(state_get level 0)" \
        "trusted=$([ -f "$BP_STATE/baseline" ] && echo yes || echo no)" \
        "gaveup=$([ -f "$BP_STATE/gaveup" ] && echo yes || echo no)"
      if [ -f "$BP_STATE/last-rescue" ]; then
        echo "last rescue: $(tr '\n' ' ' < "$BP_STATE/last-rescue")"
      fi
      if [ -s "$BP_STATE/rescue.list" ]; then
        echo "waiting for Restore:"
        sed 's/^/  /' "$BP_STATE/rescue.list"
      fi
      echo ""
      echo "== modules (id, version, state, never disable) =="
      # empty fields become "-" so read does not merge the tabs
      cmd_modules | sed -e "s/$T$T/$T-$T/g" -e "s/$T$T/$T-$T/g" | while IFS="$T" read -r id name ver st al; do
        printf '%s\n' "  $id  $ver  $st$([ "$al" = 1 ] && echo '  never-disable')"
      done
      echo ""
      echo "== scripts (folder, name, state) =="
      cmd_scripts | sed -e "s/$T$T/$T-$T/g" -e "s/$T$T/$T-$T/g" | while IFS="$T" read -r fo n p st al; do
        printf '%s\n' "  $fo/$n  $st$([ "$al" = 1 ] && echo '  never-disable')"
      done
      echo ""
      echo "== log =="
      cat "$BP_LOG.old" "$BP_LOG" 2>/dev/null
    } 2>/dev/null > "$f"
    [ "$made" = 1 ] || { echo "Could not write to $dir"; exit 1; }
    [ -s "$f" ] || { rm -f "$f" 2>/dev/null; echo "Could not write to $dir"; exit 1; }
    chmod 644 "$f" 2>/dev/null
    echo "Saved to Download/${f##*/}"
    ;;

  clear-log)
    rm -f "$BP_LOG" "$BP_LOG.old" || { echo "Could not clear the log"; exit 1; }
    bp_log "Log cleared"
    echo "Log cleared."
    ;;

  *)
    echo "Commands: status, modules, scripts, conf, set-conf KEY VALUE,"
    echo "          allow-module ID 0|1, allow-script NAME 0|1, rescue-list,"
    echo "          restore, restore-item module:ID|script:PATH, dismiss, disable-all,"
    echo "          enable-all, trust-now, restart-systemui, log, save-log, clear-log"
    exit 1
    ;;
esac
