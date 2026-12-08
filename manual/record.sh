#!/usr/bin/env bash
# record.sh - record the outcome of a manual check so it appears in report.md.
#   manual/record.sh --out <report dir> M02 PASS "serial hc-rootdisk visible before and after, vda"
#   manual/record.sh --out <report dir> M04 WARN "Hitachi recommendation still outstanding (case 0123)"
# Then: hc.sh --report-only --out <report dir>
[ "$1" = --out ] || { echo "usage: $0 --out DIR <M0x> <PASS|WARN|FAIL> \"detail\""; exit 2; }
OUT=$2; ID=$3; ST=$4; shift 4
case $ST in PASS|WARN|FAIL) ;; *) echo "status must be PASS, WARN or FAIL"; exit 2;; esac
CLUSTER=$(cut -f1 "$OUT"/results-*.tsv 2>/dev/null | head -1)
printf '%s\t%s\t%s\t%s\t%s\n' "${CLUSTER:-unknown}" "$ID" "${USER:-operator}@$(date +%F)" "$ST" "$*" >> "$OUT/results-manual.tsv"
echo "recorded $ID $ST"
