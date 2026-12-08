#!/usr/bin/env bash
# lib/common.sh — small helpers used by every phase.
#
#   Recording results ......... pass / warn / fail / info / manual
#   Comparing to baseline ..... compare_to_baseline
#   Waiting ................... wait_until (sets WAITED)
#   Running on a node ......... run_on_node


# ---------------------------------------------------------------------------
# Colours (only when printing to a terminal)
# ---------------------------------------------------------------------------
if [ -t 1 ]; then
    COLOUR_PASS=$'\e[32m'
    COLOUR_WARN=$'\e[33m'
    COLOUR_FAIL=$'\e[31m'
    COLOUR_INFO=$'\e[36m'
    COLOUR_MANUAL=$'\e[35m'
    COLOUR_RESET=$'\e[0m'
else
    COLOUR_PASS=""; COLOUR_WARN=""; COLOUR_FAIL=""; COLOUR_INFO=""; COLOUR_MANUAL=""; COLOUR_RESET=""
fi


# ---------------------------------------------------------------------------
# Results
#
# Every result is one line in results-<phase>.tsv:
#     cluster <TAB> check id <TAB> target <TAB> status <TAB> detail
# ---------------------------------------------------------------------------
RESULTS_FILE=/dev/null

start_phase() {
    local phase=$1
    RESULTS_FILE="$OUT/results-$phase.tsv"
    : > "$RESULTS_FILE"          # re-running a phase replaces only its own results
    echo
    echo "== Phase: $phase"
}

record_result() {
    local status=$1
    local check_id=$2
    local target=$3
    shift 3
    local detail="$*"

    # Tabs and newlines would break the TSV file, so flatten them.
    detail=${detail//$'\t'/ }
    detail=${detail//$'\n'/ }

    printf '%s\t%s\t%s\t%s\t%s\n' "$CLUSTER" "$check_id" "$target" "$status" "$detail" >> "$RESULTS_FILE"

    local colour_var="COLOUR_$status"
    printf '%s%-6s%s %-4s %-28s %s\n' "${!colour_var}" "$status" "$COLOUR_RESET" "$check_id" "$target" "$detail"
}

pass()   { record_result PASS   "$@"; }
warn()   { record_result WARN   "$@"; }
fail()   { record_result FAIL   "$@"; }
info()   { record_result INFO   "$@"; }
manual() { record_result MANUAL "$@"; }


# ---------------------------------------------------------------------------
# compare_to_baseline CHECK_ID TARGET LABEL ACTUAL EXPECTED
#
#   EXPECTED blank        -> INFO (nothing to compare against)
#   ACTUAL contains it    -> PASS
#   otherwise             -> FAIL
# "contains" so that e.g. lpfc version "0:14.4.0.6" matches "14.4.0.6".
# ---------------------------------------------------------------------------
compare_to_baseline() {
    local check_id=$1 target=$2 label=$3 actual=$4 expected=$5

    if [ -z "$expected" ]; then
        info "$check_id" "$target" "$label = $actual (no baseline set)"
    elif [[ "$actual" == *"$expected"* ]]; then
        pass "$check_id" "$target" "$label = $actual"
    else
        fail "$check_id" "$target" "$label = $actual, expected $expected"
    fi
}


# is_in_list VALUE "a b c"  -> true if VALUE is one of the space-separated words
is_in_list() {
    local value=$1
    local list=$2
    local item
    for item in $list; do
        [ "$value" = "$item" ] && return 0
    done
    return 1
}


# count_lines "text"  -> number of non-empty lines
count_lines() {
    printf '%s\n' "$1" | grep -c .
}


# ---------------------------------------------------------------------------
# wait_until TIMEOUT_SECONDS COMMAND [ARGS...]
#
# Re-runs COMMAND every 3 seconds until it succeeds or the timeout passes.
# Sets WAITED to the number of seconds it took. Returns 1 on timeout.
# ---------------------------------------------------------------------------
WAITED=0

wait_until() {
    local timeout=$1
    shift
    local started=$SECONDS

    while ! "$@" >/dev/null 2>&1; do
        WAITED=$((SECONDS - started))
        if [ "$WAITED" -ge "$timeout" ]; then
            return 1
        fi
        sleep 3
    done

    WAITED=$((SECONDS - started))
    return 0
}


# ---------------------------------------------------------------------------
# run_on_node NODE "bash script text"
#
# Runs a script on the node's host OS through `oc debug node/...`.
# Uses TOOLS_IMAGE for the debug pod if set (disconnected clusters).
# ---------------------------------------------------------------------------
run_on_node() {
    local node=$1
    local script=$2
    local debug_args=(debug --quiet "node/$node")

    if [ -n "${TOOLS_IMAGE:-}" ]; then
        debug_args+=(--image="$TOOLS_IMAGE")
    fi

    oc "${debug_args[@]}" -- chroot /host bash -c "$script"
}


require_tool() {
    if ! command -v "$1" >/dev/null; then
        echo "Missing tool: $1" >&2
        exit 3
    fi
}
