#!/system/bin/sh
# Bootloop Protector - installer

DATA="${BP_ROOT:-}/data/adb/bootloop-protector"
OLD="${BP_ROOT:-}/data/adb/modules/YetAnotherBootloopProtector"
YABP="${BP_ROOT:-}/data/adb/YABP"

ui_print " "
ui_print "  Bootloop Protector"
ui_print "  boot loop and SystemUI crash protection"
ui_print " "

if [ -d "$OLD" ] && [ ! -f "$OLD/remove" ]; then
  abort "! Yet Another Bootloop Protector is installed. Uninstall it first."
fi
# fork: other bootloop protectors switch off every module, this one too, so Restore has nothing to bring back
for p in "huskydg_bootloopsaver:Magisk Bootloop Protector" "AshLooper:AshReXcue BootLoop Protector" \
    "bootloop_saver:Bootloop Saver" "Boot_Loop_Guardian:Bootloop Guardian"; do
  d="${BP_ROOT:-}/data/adb/modules/${p%%:*}"
  if [ -d "$d" ] && [ ! -f "$d/remove" ]; then
    ui_print "! ${p#*:} is installed: uninstall it, two bootloop protectors fight each other"
  fi
done

mkdir -p "$DATA/state"
for f in config allowed-modules.txt allowed-scripts.txt; do
  if [ ! -f "$DATA/$f" ]; then
    cp "$MODPATH/defaults/$f" "$DATA/$f"
    ui_print "- Created $DATA/$f"
  fi
done

# Settings added in newer versions go into an existing config, values stay as they are
for key in $(grep -o '^[A-Z_]*=' "$MODPATH/defaults/config" | tr -d '='); do
  if ! grep -q "^$key=" "$DATA/config"; then
    echo "" >> "$DATA/config"
    grep -B1 "^$key=" "$MODPATH/defaults/config" >> "$DATA/config"
    ui_print "- New setting: $key"
  fi
done

# Take over the allow lists of the old module, then remove everything it left behind
if [ -d "$YABP" ]; then
  for f in allowed-modules.txt allowed-scripts.txt; do
    [ -f "$YABP/$f" ] || continue
    # a hand-edited list may lack the final newline: appends start a line of their own
    if [ -s "$DATA/$f" ] && [ -n "$(tail -c 1 "$DATA/$f")" ]; then echo >> "$DATA/$f"; fi
    sed -e 's/\r$//' -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$YABP/$f" | grep -v '^$' |
      while IFS= read -r entry; do
        if ! grep -Fxq -e "$entry" "$DATA/$f"; then
          printf '%s\n' "$entry" >> "$DATA/$f"
          ui_print "- Kept old allowed entry: $entry"
        fi
      done
  done
fi
n=0
for f in "$YABP" "${BP_ROOT:-}/data/adb/service.d/.status.sh" "${BP_ROOT:-}/data/adb/systemui.monitor.disable" \
         "${BP_ROOT:-}/data/adb/.tmp.lock" "${BP_ROOT:-}/data/local/tmp/service.log"; do
  if [ -e "$f" ]; then
    rm -rf "$f"
    n=$((n + 1))
  fi
done
[ "$n" -gt 0 ] && ui_print "- Removed $n leftover(s) of Yet Another Bootloop Protector"

set_perm_recursive "$MODPATH" 0 0 0755 0644
for f in "$MODPATH"/*.sh; do set_perm "$f" 0 0 0755; done
set_perm_recursive "$DATA" 0 0 0700 0600

ui_print " "
ui_print "- All data lives in $DATA"
# an update keeps the trusted setup (the module itself is not part of it) and the settings;
# customize.sh is sourced by the installer, so it must not exit
if [ -s "$DATA/state/baseline" ]; then
  ui_print "- Your trusted setup and settings are kept."
else
  ui_print "- After the next boot the module learns your setup."
  tm=$(grep -m1 '^TRUST_MINUTES=' "$DATA/config" | cut -d= -f2- | tr -d '\r\t ')
  case "$tm" in ''|*[!0-9]*) tm=10 ;; esac
  # read like the module reads it (conf_num in common.sh): leading zeros dropped, and 4 or more
  # digits are out of the range 1-120 (and too big for test)
  tm=${tm#"${tm%%[!0]*}"}
  case "$tm" in ''|????*) tm=10 ;; esac
  { [ "$tm" -lt 1 ] || [ "$tm" -gt 120 ]; } && tm=10
  ui_print "  It becomes trusted after $tm minutes without problems."
fi
ui_print " "
