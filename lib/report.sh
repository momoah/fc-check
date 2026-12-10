#!/usr/bin/env bash
# lib/report.sh - turns results-*.tsv into report.md and summary.txt,
# and combines summaries from many clusters into fleet-summary.md.
#
# Every non-PASS result is sorted by what the reader should do:
#
#   1. Action required   every FAIL                                         -> overall FAIL (exit 2)
#   2. Needs attention   WARN on a check NOT in OBSERVATIONS below          -> overall "PASS - N need attention" (exit 1)
#   3. Observations      WARN on a check in OBSERVATIONS (known-benign)     -> does not change the overall result
#
# A FAIL is always "Action required", even on an observation check
# (e.g. C03 with a pod not running). Only the WARN case becomes an observation.
# "(manual checks pending)" is added while any M0x check has no result.


# Expected values shown in the report's "Baseline used" section (test settings left out).
BASELINE_REPORT_KEYS=(
    EXPECT_OCP EXPECT_OS_VERSION EXPECT_KERNEL
    EXPECT_LPFC_VERSION ALLOWED_FW ALLOWED_MODELS EXPECT_HBA_PORTS
    MULTIPATH_CONF_SHA EXPECT_PATHS_PER_MAP EXPECT_DEV_LOSS_TMO EXPECT_FAST_IO_FAIL_TMO
    EXPECT_HSPC_VERSION CSI_DRIVER VM_STORAGE_CLASS RESTART_WARN
)

# Prints "| KEY | value |" rows from the baseline snapshot, read in a subshell
# so the snapshot never changes the values of the current run.
baseline_rows() {
    local snapshot=$1
    (
        # shellcheck disable=SC1090
        source "$snapshot"
        local key
        for key in "${BASELINE_REPORT_KEYS[@]}"; do
            case $key in
                CSI_DRIVER|VM_STORAGE_CLASS) echo "| $key | ${!key:-(auto-detected)} |" ;;
                *)                           echo "| $key | ${!key:-(not set)} |" ;;
            esac
        done
    )
}

# Checks whose WARN results are usually benign, and what they usually mean.
declare -A OBSERVATIONS=(
    [C03]="Container restarts, usually from node reboots (e.g. MachineConfig rollouts)"
    [C12]="Released PV, usually a Retain storage class leaving a LUN to clean up"
    [C13]="Orphaned VolumeAttachment: its PV was deleted; cleanup item"
    [C14]="Warning events in the HSPC namespace; often transient"
    [N13]="Kernel log storage errors since boot, often past path flaps that have recovered"
)

is_observation() { [ -n "${OBSERVATIONS[$1]:-}" ]; }


manual_result_for() {       # manual_result_for FILE CHECK_ID
    awk -F'\t' -v id="$2" '$2 == id { printf "%s: %s<br>", $4, $5 }' "$1"
}

# Splits results.tsv into the three report groups (status, check, target, detail).
split_results() {
    local all=$1
    : > "$OUT/.action.tsv"; : > "$OUT/.attention.tsv"; : > "$OUT/.observations.tsv"
    local cluster id target status detail
    while IFS=$'\t' read -r cluster id target status detail; do
        case $status in
            FAIL)
                printf '%s\t%s\t%s\n' "$id" "$target" "$detail" >> "$OUT/.action.tsv" ;;
            WARN)
                if is_observation "$id"; then
                    printf '%s\t%s\t%s\n' "$id" "$target" "$detail" >> "$OUT/.observations.tsv"
                else
                    printf '%s\t%s\t%s\n' "$id" "$target" "$detail" >> "$OUT/.attention.tsv"
                fi ;;
        esac
    done < "$all"
}

table_rows() {              # table_rows FILE  -> "| check | target | detail |"
    awk -F'\t' '{ printf "| %s | %s | %s |\n", $1, $2, $3 }' "$1"
}


write_report() {
    local all_results="$OUT/results.tsv"
    local report="$OUT/report.md"
    local actions attention observations passes pending=0 overall exit_code
    local id phase doc_ref description phase_file

    cat "$OUT"/results-*.tsv > "$all_results" 2>/dev/null
    split_results "$all_results"

    actions=$(grep -c . "$OUT/.action.tsv")
    attention=$(grep -c . "$OUT/.attention.tsv")
    observations=$(grep -c . "$OUT/.observations.tsv")
    passes=$(awk -F'\t' '$4 == "PASS"' "$all_results" | wc -l)

    while IFS='|' read -r id phase doc_ref description; do
        if [ -z "$(manual_result_for "$all_results" "$id")" ]; then
            pending=$((pending + 1))
        fi
    done < <(list_manual_checks)

    if [ "$actions" -gt 0 ]; then
        overall="FAIL"; exit_code=2
    elif [ "$attention" -gt 0 ]; then
        overall="PASS - $attention item(s) need attention"; exit_code=1
    else
        overall="PASS"; exit_code=0
    fi
    if [ "$pending" -gt 0 ] && [ "$exit_code" -lt 2 ]; then
        overall="$overall (manual checks pending)"
    fi

    {
        echo "# Storage health check - $CLUSTER"
        echo
        echo "Generated $(date -Iseconds). Evidence: \`evidence/\`. All results: \`results.tsv\`."
        echo
        echo "## Assessment: **$overall**"
        echo
        echo "| Action required | Needs attention | Observations | Passed | Manual pending |"
        echo "|---|---|---|---|---|"
        echo "| $actions | $attention | $observations | $passes | $pending |"
        echo

        # 1. Action required
        echo "## 1. Action required"
        echo
        if [ "$actions" -gt 0 ]; then
            echo "Failed checks. Fix these before signing off."
            echo
            echo "| Check | Target | Detail |"
            echo "|---|---|---|"
            table_rows "$OUT/.action.tsv"
        else
            echo "None."
        fi
        echo

        # LIP recommendations (from N12 / X07)
        local lip_file="$OUT/evidence/lip-candidates.tsv"
        if [ -s "$lip_file" ]; then
            echo "### Run a LIP on these HBA ports"
            echo
            echo "These nodes can't see array ports that other nodes can, or an array port isn't Online."
            echo "A LIP makes the HBA port log back in to the fabric, which usually brings the ports back."
            echo "Do one HBA port at a time (the other fabric keeps the volumes running), then re-run: ./hc.sh --phases node"
            echo "If the ports are still missing after a LIP, ask the SAN team to check zoning (see the X07 lines above)."
            echo
            echo "| Node | HBA port | Why | Command |"
            echo "|---|---|---|---|"
            sort -u "$lip_file" | awk -F'\t' '{ printf "| %s | %s | %s | `oc debug node/%s -- chroot /host bash -c \"echo 1 > /sys/class/fc_host/%s/issue_lip\"` |\n", $1, $2, $3, $1, $2 }'
            echo
            echo "Or run san_rta.sh against the node, which issues a LIP where its test pod fails."
            echo
        fi

        # 2. Needs attention
        echo "## 2. Needs attention"
        echo
        if [ "$attention" -gt 0 ]; then
            echo "Not failing, but should be looked at and planned for."
            echo
            echo "| Check | Target | Detail |"
            echo "|---|---|---|"
            table_rows "$OUT/.attention.tsv"
        else
            echo "None."
        fi
        echo

        local nvme_inventory="$OUT/evidence/local-nvme.tsv"
        if [ -f "$nvme_inventory" ] && awk -F'\t' 'NR > 1 && $3 != "OK"' "$nvme_inventory" | grep -q .; then
            echo "### Local NVMe disks needing attention"
            echo
            echo "| NODE | HEALTH | CRITICAL WARNING | MEDIA ERRORS | MODEL | SERIAL | SLOT | PCI_ADDRESS |"
            echo "|---|---|---|---|---|---|---|---|"
            awk -F'\t' 'NR > 1 && $3 != "OK" { printf "| %s | %s | %s | %s | %s | %s | %s | %s |\n", $1, $3, $4, $5, $9, $10, $11, $12 }' "$nvme_inventory"
            echo
            echo "A non-zero CRITICAL WARNING is the drive reporting a failure condition: replace it. Media errors: watch the drive."
            echo
        fi

        # 3. Observations
        echo "## 3. Observations"
        echo
        if [ "$observations" -gt 0 ]; then
            echo "Recorded for technical review. These are usually benign and do not change the assessment."
            echo
            echo "| Check | Target | Detail | Usually means |"
            echo "|---|---|---|---|"
            awk -F'\t' '{ print }' "$OUT/.observations.tsv" | while IFS=$'\t' read -r id target detail; do
                echo "| $id | $target | $detail | ${OBSERVATIONS[$id]} |"
            done
        else
            echo "None."
        fi
        echo

        # 4. Manual checks
        echo "## 4. Manual checks"
        echo
        echo "| Check | Description | Result |"
        echo "|---|---|---|"
        while IFS='|' read -r id phase doc_ref description; do
            local result
            result=$(manual_result_for "$all_results" "$id")
            echo "| $id | $description | ${result:-NOT RUN} |"
        done < <(list_manual_checks)
        echo

        # 5. Everything, by phase
        echo "## 5. All results by phase"
        echo
        for phase in node cluster functional vm manual; do
            phase_file="$OUT/results-$phase.tsv"
            [ -s "$phase_file" ] || continue
            echo "### $phase"
            echo
            echo "| Status | Check | Target | Detail |"
            echo "|---|---|---|---|"
            awk -F'\t' '{ printf "| %s | %s | %s | %s |\n", $4, $2, $3, $5 }' "$phase_file"
            echo
        done
        echo "All local NVMe disks: \`evidence/local-nvme.tsv\`"
        echo

        # 6. Expected values used
        echo "## 6. Baseline used"
        echo
        local snapshot="$OUT/evidence/baseline.env"
        if [ -f "$snapshot" ]; then
            echo "Expected values this run was checked against (from \`$(cat "$OUT/evidence/baseline.source" 2>/dev/null || echo baseline.env)\`; full copy: [evidence/baseline.env](evidence/baseline.env)). \"(not set)\" means that check only records the value."
            echo
            echo "| Setting | Expected value |"
            echo "|---|---|"
            baseline_rows "$snapshot"
        else
            echo "No baseline snapshot in this report folder (results produced before snapshots were added)."
        fi
    } > "$report"

    rm -f "$OUT/.action.tsv" "$OUT/.attention.tsv" "$OUT/.observations.tsv"

    {
        echo "cluster=\"$CLUSTER\""
        echo "overall=\"$overall\""
        echo "actions=$actions"
        echo "attention=$attention"
        echo "observations=$observations"
        echo "manual_pending=$pending"
    } > "$OUT/summary.txt"

    echo
    echo "== $CLUSTER: $overall   (action required $actions / needs attention $attention / observations $observations / manual pending $pending)"
    md_to_html "$report" "$OUT/report.html" "Storage health check - $CLUSTER"
    echo "   report: $report"
    echo "   html:   $OUT/report.html  (open in a browser, Print -> Save as PDF)"
    return "$exit_code"
}


write_fleet_summary() {
    local root=$1
    local summary_file cluster overall actions attention observations manual_pending dir
    local fleet="$root/fleet-summary.md"

    {
        echo "# Fleet storage health check - $(date -Iseconds)"
        echo
        echo "| Cluster | Overall | Action required | Needs attention | Observations | Manual pending | Report |"
        echo "|---|---|---|---|---|---|---|"
        for summary_file in "$root"/*/summary.txt; do
            [ -f "$summary_file" ] || continue
            cluster=""; overall=""; actions=""; attention=""; observations=""; manual_pending=""
            # shellcheck disable=SC1090
            source "$summary_file"
            dir=$(basename "$(dirname "$summary_file")")
            echo "| $cluster | **$overall** | $actions | $attention | $observations | $manual_pending | [$dir/report.md]($dir/report.md) |"
        done
    } > "$fleet"

    md_to_html "$fleet" "$root/fleet-summary.html" "Fleet storage health check"
    cat "$fleet"
    echo
    echo "html: $root/fleet-summary.html  (open in a browser, Print -> Save as PDF)"
}
