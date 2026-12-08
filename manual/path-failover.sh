#!/usr/bin/env bash
# path-failover.sh — GUIDED manual test for check M01 (doc 5d).
#
# Offlines ONE path of ONE multipath map on ONE node, proves I/O continues on the
# remaining path, restores the path, and proves it comes back.
#
#   manual/path-failover.sh --out <report dir> --node <node> --map <mpath name> [--max-wait 90]
#
# Use the test LUN (hc.sh --phases functional --keep; map name is in the F04 result).
# Every state change asks for 'yes'. Ctrl-C at any point restores the path.
#
# If the session drops while the path is offline, restore by hand:
#   oc debug node/NODE -- chroot /host bash -c 'echo running > /sys/block/sdX/device/state'
set -o pipefail
HC_DIR=$(cd "$(dirname "$0")/.." && pwd)
source "$HC_DIR/baseline.env"

OUT=""; NODE=""; MAP=""; MAX_WAIT=90
while [ $# -gt 0 ]; do
    case $1 in
        --out)      OUT=$2;      shift 2 ;;
        --node)     NODE=$2;     shift 2 ;;
        --map)      MAP=$2;      shift 2 ;;
        --max-wait) MAX_WAIT=$2; shift 2 ;;
        *) echo "usage: $0 --out DIR --node NODE --map MAP [--max-wait SECONDS]"; exit 2 ;;
    esac
done
if [ -z "$OUT" ] || [ -z "$NODE" ] || [ -z "$MAP" ]; then
    echo "usage: $0 --out DIR --node NODE --map MAP [--max-wait SECONDS]"; exit 2
fi

CLUSTER=$(cut -f1 "$OUT"/results-*.tsv 2>/dev/null | head -1)
CLUSTER=${CLUSTER:-unknown}
mkdir -p "$OUT/evidence"
LOG="$OUT/evidence/manual-M01-$NODE-$MAP-$(date +%Y%m%d-%H%M%S).log"
RESULTS="$OUT/results-manual.tsv"


# --- helpers ----------------------------------------------------------------

on_node() {
    local args=(debug --quiet "node/$NODE")
    [ -n "${TOOLS_IMAGE:-}" ] && args+=(--image="$TOOLS_IMAGE")
    oc "${args[@]}" -- chroot /host bash -c "$1"
}

map_paths() {      # one line per path: <map> <dev> <dm state> <checker> <device state>
    on_node "multipathd show paths format '%m %d %t %T %o' | awk -v m=$MAP '\$1 == m'"
}

say() { echo "$(date +%T) $*" | tee -a "$LOG"; }

record() {        # record STATUS "detail"
    printf '%s\tM01\t%s\t%s\t%s\n' "$CLUSTER" "$NODE/$MAP" "$1" "$2" >> "$RESULTS"
    say "RESULT $1: $2"
}

confirm() {
    local answer
    read -r -p "$1 Type 'yes' to continue: " answer
    if [ "$answer" != "yes" ]; then
        say "Stopped by operator."
        exit 1
    fi
}

path_is_down()    { map_paths | awk -v d="$1" '$2 == d && ($3 == "failed" || $4 == "faulty" || $5 == "offline")' | grep -q .; }
healthy_count()   { map_paths | awk '$3 == "active" && $4 == "ready" && $5 == "running"' | grep -c .; }
all_paths_healthy() { [ "$(healthy_count)" -eq "$TOTAL_PATHS" ]; }

# wait_for SECONDS CONDITION [ARGS]  — checks every 5s; sets TOOK
wait_for() {
    local limit=$1; shift
    local started=$SECONDS
    until "$@"; do
        if [ $((SECONDS - started)) -ge "$limit" ]; then
            TOOK=$((SECONDS - started)); return 1
        fi
        sleep ${POLL_SECONDS:-5}
    done
    TOOK=$((SECONDS - started))
}

OFFLINE_DEV=""
restore_path() {
    [ -n "$OFFLINE_DEV" ] || return
    say "Restoring /dev/$OFFLINE_DEV to running"
    on_node "echo running > /sys/block/$OFFLINE_DEV/device/state; cat /sys/block/$OFFLINE_DEV/device/state" | tee -a "$LOG"
    OFFLINE_DEV=""
}
trap 'restore_path; exit 1' INT TERM


# --- 1. starting state -------------------------------------------------------

say "== M01 path failover: node=$NODE map=$MAP"
before=$(map_paths)
echo "$before" | tee -a "$LOG"

TOTAL_PATHS=$(echo "$before" | grep -c .)
healthy=$(echo "$before" | awk '$3 == "active" && $4 == "ready" && $5 == "running"' | grep -c .)
if [ "$TOTAL_PATHS" -lt 2 ] || [ "$healthy" -ne "$TOTAL_PATHS" ]; then
    say "Map needs at least 2 healthy paths before the test (healthy $healthy of $TOTAL_PATHS). Not continuing."
    exit 1
fi

target=$(echo "$before" | awk 'NR == 1 {print $2}')
node_start_time=$(on_node "date '+%Y-%m-%d %H:%M:%S'")     # node's own clock, for journalctl


# --- 2. offline one path -----------------------------------------------------

confirm "About to set /dev/$target OFFLINE on $NODE ($((TOTAL_PATHS - 1)) path(s) remain)."
OFFLINE_DEV=$target
on_node "echo offline > /sys/block/$target/device/state; cat /sys/block/$target/device/state" | tee -a "$LOG"

# I/O first: proves the map still works, and makes multipathd notice the dead path.
io=$(on_node "dd if=/dev/mapper/$MAP of=/dev/null bs=1M count=64 iflag=direct 2>&1 | tail -1")
say "I/O through $MAP with one path offline: $io"

say "Waiting up to ${MAX_WAIT}s for multipathd to mark /dev/$target failed"
if wait_for "$MAX_WAIT" path_is_down "$target"; then
    detected="yes"; say "Marked failed after ${TOOK}s"
else
    detected="no";  say "NOT marked failed after ${TOOK}s"
fi
detect_time=$TOOK

during=$(map_paths)
echo "$during" | tee -a "$LOG"
still_active=$(echo "$during" | awk -v d="$target" '$2 != d && $3 == "active" && $4 == "ready"' | grep -c .)


# --- 3. restore --------------------------------------------------------------

confirm "Restore /dev/$target to running now."
restore_path

say "Waiting up to ${MAX_WAIT}s for all paths to be healthy again"
if wait_for "$MAX_WAIT" all_paths_healthy; then
    recovered="yes"; say "All $TOTAL_PATHS paths healthy after ${TOOK}s"
else
    recovered="no";  say "Only $(healthy_count) of $TOTAL_PATHS healthy after ${TOOK}s"
fi
recover_time=$TOOK

map_paths | tee -a "$LOG"
say "Kernel log since the test started:"
on_node "journalctl -k --since '$node_start_time' --no-pager | tail -30" | tee -a "$LOG"


# --- 4. verdict --------------------------------------------------------------

if [ "$detected" = "yes" ] && [ "$still_active" -ge 1 ] && [[ "$io" == *copied* ]] && [ "$recovered" = "yes" ]; then
    record PASS "/dev/$target offlined: marked failed in ${detect_time}s, I/O continued on $still_active path(s) ($io), reinstated in ${recover_time}s. Log: $(basename "$LOG")"
else
    record FAIL "detected=$detected (${detect_time}s) remaining_active=$still_active io='$io' recovered=$recovered (${recover_time}s). Log: $(basename "$LOG")"
fi
echo "Rebuild the report: $HC_DIR/hc.sh --report-only --out $OUT"
