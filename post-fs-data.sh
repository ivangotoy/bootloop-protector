#!/system/bin/sh
# Bootloop Protector - early boot stage
# Counts boot attempts. The counter goes back to 0 only after a good boot
# (service.sh), so it keeps growing while the phone fails to boot - also when
# it never reaches service.sh at all.

MODDIR=${0%/*}
BP_STAGE=post-fs-data
. "$MODDIR/common.sh"

# Charging while switched off can run this stage on some phones, and such a boot never
# completes: it is neither a failed nor a good boot, so it is not counted
if charger_boot; then
  bp_log "Charger mode (phone switched off) - boot not counted"
  exit 0
fi

attempts=$(( $(state_num attempts 0) + 1 ))
state_set attempts "$attempts"
# Write the counter through to storage, so a hard reset right after cannot lose it:
# only this one file, and only when sync says it takes FILE arguments (a sync that
# ignored them would flush everything)
case "$(sync --help 2>&1)" in *FILE*) sync "$BP_STATE/attempts" 2>/dev/null ;; esac
max=$(conf_num MAX_ATTEMPTS 3 2 10)

if [ "$attempts" -eq 1 ]; then
  bp_log "---------- boot started ----------"
else
  bp_log "---------- boot started (attempt $attempts, previous boot did not finish) ----------"
fi

if [ -f "$BP_STATE/gaveup" ]; then
  bp_log "Gave up earlier - only watching"
  exit 0
fi

if [ "$attempts" -gt "$max" ]; then
  bp_log "Boot loop: $((attempts - 1)) failed boots in a row"
  escalate "boot loop ($((attempts - 1)) failed boots)" && do_reboot
  exit 0
fi

set_desc "⏳ Booting... (attempt $attempts of $max allowed)"
