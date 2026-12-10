# FC / Hitachi CSI storage health check

Final health check for OpenShift Virtualization clusters using Emulex FC HBAs,
multipath and Hitachi HSPC storage. Runs against whichever cluster you are
logged into with `oc`, and writes a report with an overall PASS / WARN / FAIL.

Needs: `oc`, `jq`, bash. Settings live in `baseline.env`.


## What it checks

- **node** (read-only): HBA driver and firmware, FC port state, multipathd,
  multipath.conf, path health of every Hitachi LUN, offline devices, kernel
  log errors, media errors on local NVMe disks. Then compares all nodes
  against each other.
- **cluster** (read-only): HSPC operator and pods, CSI driver on every node,
  storage classes (RWX + Block for VMs), PVC/PV/attachment state, events and
  logs, VM eviction strategy and live-migratability.
- **functional** (creates test resources): provisions test volumes, attaches
  one to every node at once, confirms each node sees it through a healthy
  multipath map, and creates a blank DataVolume.
- **vm** (creates a test VM): clones a VM from a DataSource, live-migrates
  it, and checks the disk paths on both nodes.
- **manual**: path failover and guest-side checks, using the helper scripts in `manual/`.

`./hc.sh --list` shows every check with its ID. `CHECKS.md` explains each check: what, why, and the commands used. `RUNBOOK.md` is the shortest full run. `TROUBLESHOOTING-*.md` covers known problems and fixes. New to Fibre Channel? Start with `FC-SAN-PRIMER.md`. `EXTENDING.md` explains the structure and how to add checks. `AUTOMATION.md` covers scheduled runs across clusters.


## Usage

Log in first, then run from the `fc-csi-hc` folder.

```bash
./hc.sh                                   # read-only: node + cluster
./hc.sh --phases node,cluster,functional  # add volume tests
./hc.sh --phases vm --pause               # VM + live migration test
```

Options:

- `--phases LIST` - any of `node,cluster,functional,vm` (default `node,cluster`)
- `--nodes "n1 n2"` - only these nodes (quick test runs)
- `--out DIR` - where to write the report (default `reports/<cluster>-<date-time>`)
- `--keep` - leave test resources in place afterwards
- `--pause` - stop before the VM migration so you can watch inside the guest
- `--baseline FILE` - use a different settings file
- `--list` - list all checks

Other modes:

- `./hc.sh --phases node-eval --out DIR` - re-score saved node results after editing `baseline.env` (no cluster access)
- `./hc.sh --report-only --out DIR` - rebuild the report, e.g. after recording manual checks
- `./hc.sh --fleet DIR` - one summary across several cluster reports in DIR (`fleet-summary.md` and `fleet-summary.html`)


## Manual checks

```bash
manual/path-failover.sh --out DIR --node NODE --map mpathX     # guided path failover
manual/record.sh --out DIR M02 PASS "what you saw"             # record any manual result
./hc.sh --report-only --out DIR                                # add them to the report
```

Manual checks: M01 path failover, M02 guest disk serial, M03 guest I/O during
migration.


## Before the first run

- `baseline.env`: set `VIRT_NODE_SELECTOR`, `VM_STORAGE_CLASS` and `EXPECT_HSPC_VERSION`.
- For **functional**: set `TEST_IMAGE`. The tools image already in the cluster works:
  `oc get is tools -n openshift -o jsonpath='{.status.tags[?(@.tag=="latest")].items[0].dockerImageReference}'`
- For **vm**: set `TEST_VM_DATASOURCE` to an image you have seen boot in a normal VM.
- After the first clean run: set `MULTIPATH_CONF_SHA`, and `ALLOWED_FW` once the vendor confirms the firmware.


## Output

`reports/<cluster>-<date-time>/`

- `report.md` - overall result, then: Action required (FAILs), Needs attention, Observations (usually benign), manual checks, all results
- `report.html` - the same report as one self-contained page (no external files). Open it in a browser and use Print -> Save as PDF to get a PDF. `--report-only` rebuilds it.
- `results.tsv` - every result as one line (opens in a spreadsheet)
- `evidence/` - raw command output and logs, plus `baseline.env`: a copy of the expected values used for that run

`baseline.env` is the single source of truth for expected values. Each report also lists the values it was checked against (section 6), so old reports stay readable after the baseline changes.

Exit code: 0 PASS, 1 items need attention, 2 FAIL. Observations don't change it.


## Good to know

- Read-only phases change nothing. `oc debug` starts a short-lived pod per node.
- Test resources go in namespace `hc-storage-test` and are deleted at the end unless `--keep`.
- `path-failover.sh` only offlines one path, only on a map with at least 2 healthy paths, and restores it on exit or Ctrl-C.
- Not tested against a live cluster by the author. A few sysfs and device paths are assumed; checks report WARN rather than guess if something can't be read.
- Ansible (`ansible/`) is optional, for running many clusters unattended from saved kubeconfigs.
