#!/usr/bin/env bash
# =============================================================================
# hc.sh - FC HBA / multipath / Hitachi HSPC / OpenShift Virtualization
#         storage health check.  One cluster per run (current KUBECONFIG).
#
# Needs: oc, jq, bash 4+
#
# Phases (comma-separated, run in the order given):
#   node        read-only host checks on every VM node, via `oc debug`     checks/node.sh
#   cluster     read-only OpenShift API checks                             checks/cluster.sh
#   functional  CREATES test PVCs/pods/DataVolume in TEST_NS               checks/functional.sh
#   vm          CREATES a test VM and live-migrates it                     checks/vm.sh
#   node-eval   re-check saved node probes, no cluster access              checks/node.sh
#
# A report is always written at the end:  <out>/report.md and <out>/report.html
# (report.html is self-contained; open it in a browser and Print -> Save as PDF)
# Exit code: 0 PASS - 1 PASS WITH WARNINGS - 2 FAIL - 3 tool/usage error
# =============================================================================
set -o pipefail

HC_DIR=$(cd "$(dirname "$0")" && pwd)

source "$HC_DIR/lib/common.sh"
source "$HC_DIR/lib/openshift.sh"
source "$HC_DIR/lib/multipath.sh"
source "$HC_DIR/lib/catalogue.sh"
source "$HC_DIR/lib/report.sh"
source "$HC_DIR/lib/report-html.sh"
source "$HC_DIR/checks/node.sh"
source "$HC_DIR/checks/cluster.sh"
source "$HC_DIR/checks/functional.sh"
source "$HC_DIR/checks/vm.sh"


show_usage() {
    cat <<EOF
Usage:
  $0 [options]                     run checks (default phases: node,cluster)
  $0 --report-only --out DIR       rebuild report.md and report.html (e.g. after recording manual checks)
  $0 --fleet ROOT_DIR              combine ROOT_DIR/*/summary.txt into fleet-summary.md
  $0 --list                        list every check with its ID and description

Options:
  --phases LIST      node,cluster,functional,vm,node-eval
  --out DIR          report directory (default: ./reports/<cluster>-<date-time>)
  --cluster NAME     name used in reports (default: from the API URL)
  --baseline FILE    expected values (default: baseline.env next to hc.sh)
  --nodes "n1 n2"    only these nodes (node and functional phases)
  --keep             leave test namespace / VM in place afterwards
  --pause            vm phase: wait for Enter before migrating (for guest checks)
EOF
}


# --- defaults ---------------------------------------------------------------
PHASES="node,cluster"
OUT=""
CLUSTER=""
BASELINE="$HC_DIR/baseline.env"
NODES_OVERRIDE=""
KEEP="no"
PAUSE="no"
MODE="check"            # check | report-only | fleet | list
FLEET_ROOT=""


# --- arguments --------------------------------------------------------------
while [ $# -gt 0 ]; do
    case $1 in
        --phases)      PHASES=$2;         shift 2 ;;
        --out)         OUT=$2;            shift 2 ;;
        --cluster)     CLUSTER=$2;        shift 2 ;;
        --baseline)    BASELINE=$2;       shift 2 ;;
        --nodes)       NODES_OVERRIDE=$2; shift 2 ;;
        --keep)        KEEP="yes";        shift   ;;
        --pause)       PAUSE="yes";       shift   ;;
        --report-only) MODE="report-only"; shift  ;;
        --fleet)       MODE="fleet"; FLEET_ROOT=$2; shift 2 ;;
        --list)        MODE="list";       shift   ;;
        -h|--help)     show_usage; exit 0 ;;
        *)             echo "Unknown option: $1" >&2; show_usage; exit 3 ;;
    esac
done


# --- modes that need no cluster ----------------------------------------------
if [ "$MODE" = "list" ]; then
    print_check_list
    exit 0
fi

if [ "$MODE" = "fleet" ]; then
    write_fleet_summary "$FLEET_ROOT"
    exit 0
fi


# --- load expected values ----------------------------------------------------
if ! source "$BASELINE"; then
    echo "Cannot read baseline file: $BASELINE" >&2
    exit 3
fi

require_tool jq


# --- work out cluster name and output directory -------------------------------
needs_cluster_access() {
    [ "$MODE" = "check" ] && [ "$PHASES" != "node-eval" ]
}

if needs_cluster_access; then
    require_tool oc
    if ! oc whoami >/dev/null 2>&1; then
        echo "Not logged in to a cluster (oc whoami failed)" >&2
        exit 3
    fi
    if [ -z "$CLUSTER" ]; then
        # https://api.<cluster>.<domain>:6443  ->  <cluster>
        CLUSTER=$(oc whoami --show-server | sed -E 's#https?://api\.([^.:]+).*#\1#')
    fi
    if [ -z "$OUT" ]; then
        OUT="$PWD/reports/$CLUSTER-$(date +%Y%m%d-%H%M)"
    fi
else
    if [ -z "$OUT" ]; then
        echo "--report-only and node-eval need --out DIR" >&2
        exit 3
    fi
    if [ -z "$CLUSTER" ]; then
        CLUSTER=$(cut -f1 "$OUT"/results-*.tsv 2>/dev/null | head -1)
    fi
fi

mkdir -p "$OUT/evidence"
echo "Cluster: $CLUSTER"
echo "Output:  $OUT"

# Keep a copy of the expected values used for this run, so the report stands on its own.
# (--report-only keeps the copy from the run that produced the results.)
if [ "$MODE" = "check" ]; then
    cp "$BASELINE" "$OUT/evidence/baseline.env"
    echo "$BASELINE" > "$OUT/evidence/baseline.source"
fi


# --- run the phases ----------------------------------------------------------
if [ "$MODE" = "check" ]; then
    IFS=',' read -ra phase_list <<< "$PHASES"

    for phase in "${phase_list[@]}"; do
        case $phase in
            node)       run_node_phase ;;
            node-eval)  run_node_eval_phase ;;
            cluster)    run_cluster_phase ;;
            functional) run_functional_phase ;;
            vm)         run_vm_phase ;;
            *)          echo "Unknown phase: $phase" >&2; exit 3 ;;
        esac
    done
fi

write_report
exit $?
