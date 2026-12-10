# Extending the health check

How the tool is put together, and how to add a new check.


## How it fits together

```
hc.sh                 entry point: reads options, loads everything below, runs phases, writes the report
baseline.env          expected values (the single source of truth)

lib/
  common.sh           pass / warn / fail / info / manual, compare_to_baseline, wait_until, run_on_node
  openshift.sh        small oc helpers (list VM nodes, find the Hitachi CSI driver, pod helpers, ...)
  multipath.sh        checks that a device is a healthy multipath map
  node-probe.sh       runs ON each node (read-only) and prints one fact per line
  catalogue.sh        the list of every check: ID, phase, description (hc.sh --list)
  report.sh           results-*.tsv -> report.md and summary.txt; fleet summary
  report-html.sh      report.md -> self-contained report.html

checks/
  node.sh             N.. and X.. checks: read the saved node probes
  cluster.sh          C.. checks: oc get ... against the API
  functional.sh       F.. checks: create test volumes and pods
  vm.sh               V.. checks: create a test VM and live-migrate it

manual/               M.. checks: helper scripts run by a person
ansible/              optional fleet runner
```

What happens on a run:

1. `hc.sh` loads `baseline.env` and every file in `lib/` and `checks/`.
2. For each phase it calls `run_<phase>_phase` (for example `run_cluster_phase`).
3. Each check calls `pass`, `warn`, `fail`, `info` or `manual`. That adds one line to `results-<phase>.tsv`.
4. `write_report` (in `lib/report.sh`) reads every `results-*.tsv` and writes `report.md`, `report.html` and `summary.txt`.

The checks never write to the report directly. They only record results, and the report is built from the results.


## The one function every check uses

```bash
pass ID TARGET "detail"     # PASS
warn ID TARGET "detail"     # WARN    -> "Needs attention" (or "Observations", see below)
fail ID TARGET "detail"     # FAIL    -> "Action required", overall FAIL
info ID TARGET "detail"     # INFO    -> recorded only
```

- `ID` is the check ID from the catalogue, for example `C19`.
- `TARGET` is what was checked: a node name, `cluster`, `all-nodes`, a PVC name.
- `detail` is one line of plain text. Tabs and newlines are flattened.

To compare against `baseline.env`, use:

```bash
compare_to_baseline ID TARGET "label" "$actual" "$EXPECTED_VALUE"
```

It gives INFO when the expected value is blank, PASS when the actual value contains the expected value, and FAIL otherwise.


## Recipe 1: a new cluster (API) check

Example: check that the worker MachineConfigPool is not degraded.

**1. Write the check** in `checks/cluster.sh`, next to the others:

```bash
# C19
check_worker_mcp() {
    local degraded
    degraded=$(oc get mcp worker -o jsonpath='{.status.conditions[?(@.type=="Degraded")].status}')
    if [ "$degraded" = "False" ]; then
        pass C19 cluster "worker MachineConfigPool not degraded"
    else
        fail C19 cluster "worker MachineConfigPool Degraded=${degraded:-unknown}"
    fi
}
```

**2. Call it** from `run_cluster_phase` at the bottom of the same file:

```bash
    check_vms_live_migratable
    check_worker_mcp            # <- new
    collect_must_gather
```

**3. Add it to the catalogue** in `lib/catalogue.sh`:

```bash
  "C19|cluster|-|Worker MachineConfigPool not degraded"
```

**4. Document it** in `CHECKS.md`: what it checks, why, and the command.

That's all. The report picks it up automatically.


## Recipe 2: a new node (kernel / host) check

Node checks work in two halves, because the node is only reached once per run:

- `lib/node-probe.sh` runs on the node and **prints facts**.
- `checks/node.sh` runs on your machine and **judges the facts** from the saved probe file.

Keeping them apart means `--phases node-eval` can re-judge old probes after you change `baseline.env`, without touching the cluster.

Example: check the lpfc LUN queue depth.

**1. Collect the fact** in `lib/node-probe.sh`. Add one `K key value` line:

```bash
echo "K lpfc_lun_queue_depth $(cat /sys/module/lpfc/parameters/lpfc_lun_queue_depth 2>/dev/null || echo none)"
```

Keep the probe read-only. Use `2>/dev/null` and a fallback value so a missing file never breaks the probe.

**2. Add an expected value** to `baseline.env`:

```bash
EXPECT_LPFC_QUEUE_DEPTH=""      # e.g. 32. Blank = record only (INFO)
```

**3. Judge it** in `checks/node.sh`:

```bash
# N16
check_lpfc_queue_depth() {
    local node=$1 file=$2
    compare_to_baseline N16 "$node" "lpfc queue depth" \
        "$(probe_value "$file" lpfc_lun_queue_depth)" "$EXPECT_LPFC_QUEUE_DEPTH"
}
```

`probe_value FILE KEY` returns the value of a `K` line. For lines with several fields (like `H` or `R`), use `probe_lines FILE TYPE`.

**4. Call it** from `check_all_node_probes` in `checks/node.sh`:

```bash
        check_local_nvme_disks   "$node" "$file"
        check_lpfc_queue_depth   "$node" "$file"     # <- new
```

**5. Optional: the same on every node.** Add one line to `check_nodes_consistent`:

```bash
    check_same_on_all_nodes X08 lpfc_lun_queue_depth "$dir"
```

**6. Catalogue and docs.** Add `N16` (and `X08`) to `lib/catalogue.sh`, and describe them in `CHECKS.md`.

**7. Optional: show the expected value in the report.** Add `EXPECT_LPFC_QUEUE_DEPTH` to `BASELINE_REPORT_KEYS` at the top of `lib/report.sh`.


## Recipe 3: a check whose WARN is usually harmless

Some warnings are normal (for example, pod restarts after a node reboot). To show them under **Observations** instead of **Needs attention**, add the check ID to `OBSERVATIONS` in `lib/report.sh`, with a short "usually means":

```bash
    [C19]="Pool updating during a MachineConfig rollout; re-check after it finishes"
```

A FAIL is always "Action required", even for an observation check.


## Recipe 4: a new manual check

1. Add it to the catalogue with phase `manual` and the next unused ID, for example `"M05|manual|-|What a person checks"` (M04 was used once and retired).
2. Describe how to do it in `CHECKS.md`.
3. Record the result with `manual/record.sh --out DIR M05 PASS "what you saw"`, then run `./hc.sh --report-only --out DIR`.

Until it has a result, the report shows it as `NOT RUN`, and the overall result says "(manual checks pending)".


## Recipe 5: a new phase

Only needed for a new group of checks that should be run on their own.

1. Create `checks/<name>.sh` with a `run_<name>_phase` function. Start it with `start_phase <name>`, which creates `results-<name>.tsv`.
2. Add `source "$HC_DIR/checks/<name>.sh"` to `hc.sh`, next to the other `source` lines.
3. Add `<name>) run_<name>_phase ;;` to the `case` in `hc.sh`.
4. Add `<name>` to the phase loop in `write_report` (`for phase in node cluster functional vm manual`), so it gets its own section in "All results by phase".
5. Add the phase to the `--phases` help text in `hc.sh` and to `README.md`.


## Rules worth keeping

- **Read-only by default.** Node and cluster checks must not change anything. Anything that creates resources belongs in `functional` or `vm`, inside `$TEST_NS`, and is cleaned up at the end.
- **One ID per check, never reused.** Old reports refer to IDs, so retire an ID instead of giving it a new meaning.
- **Expected values live in `baseline.env`,** not in the check. Blank means "record only".
- **Save evidence** for anything a person may want to look at later, under `$OUT/evidence/`.
- **Plain ASCII** in scripts and docs.

Before committing, run:

```bash
bash -n hc.sh lib/*.sh checks/*.sh manual/*.sh   # syntax
shellcheck hc.sh lib/*.sh checks/*.sh manual/*.sh # if installed
./hc.sh --list                                    # new IDs appear
./hc.sh --phases node-eval --out OLD_REPORT_DIR   # node checks against saved probes
```

The last command only re-judges probes that already contain the new fact, so for a new probe line you need one real `--phases node` run first.
