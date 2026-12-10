# Running the health check automatically

`hc.sh` already does everything one cluster needs. Automation only has to:

1. run it against each cluster with that cluster's credentials,
2. on a schedule,
3. put the reports somewhere people can read them.

Use the Ansible runner in `ansible/` (good with AAP), or a cron job (good for one jump host).


## What the runner machine needs

- `oc`, `jq` and `bash` (in AAP, inside the execution environment).
- Network access to each cluster's API.
- A kubeconfig per cluster.
- The `fc-csi-hc` folder (a git checkout works well, since then everyone runs the same version).

The node phase uses `oc debug node/...`, which starts a privileged pod on each node. So the account needs rights to do that, not just read access. Ask your RBAC owner what fits. A dedicated service account per cluster is easier to audit than a personal login.


## Choose phases per environment

| Environment | Phases | Why |
| --- | --- | --- |
| Production | `node,cluster` | Read-only. Safe to run as often as you like. |
| Model | `node,cluster,functional` | Adds the volume tests (creates and deletes a test namespace). |
| Sandbox | `node,cluster,functional,vm` | Adds the VM and live migration test. |

Don't use `--pause` in automation. It waits for someone to press Enter.


## Option A: Ansible

**1. Edit `ansible/inventory.yml`.** One host per cluster. Nothing is SSH'd to; each host is just a name, a kubeconfig and its phases.

```yaml
all:
  vars:
    hc_dir: "{{ playbook_dir }}/.."
    report_root: "/var/tmp/fc-csi-hc/{{ lookup('pipe', 'date +%Y%m%d') }}"
  children:
    clusters:
      hosts:
        sandbox:
          kubeconfig: /home/ops/.kube/sandbox
          hc_phases: node,cluster,functional,vm
        prod-a:
          kubeconfig: /home/ops/.kube/prod-a
          hc_phases: node,cluster
          hc_baseline: "{{ hc_dir }}/baselines/prod-a.env"   # optional, per-cluster expected values
```

**2. Try one cluster:**

```bash
cd ansible
ansible-playbook -i inventory.yml site.yml -l sandbox
```

**3. Run them all:**

```bash
ansible-playbook -i inventory.yml site.yml
```

What it does:

- runs `hc.sh` against every cluster, in parallel (Ansible forks),
- writes each report to `REPORT_ROOT/<cluster>/`,
- builds `fleet-summary.md` and `fleet-summary.html` in `REPORT_ROOT`,
- **fails the job if any cluster has a FAIL**, so AAP shows it red.

**In AAP:** create a project from your git repo, a job template for `ansible/site.yml`, and store the kubeconfigs as credentials. Then add a schedule and a notification for failed jobs.


## Option B: cron on a jump host

A small wrapper script, for example `run-all.sh`:

```bash
#!/bin/bash
# run-all.sh - read-only health check on every cluster in ~/.kube/hc/
cd /opt/fc-csi-hc || exit 3
root=/var/tmp/fc-csi-hc/$(date +%Y%m%d)
for kc in ~/.kube/hc/*; do
    name=$(basename "$kc")
    KUBECONFIG=$kc ./hc.sh --cluster "$name" --phases node,cluster --out "$root/$name"
done
./hc.sh --fleet "$root"
```

And a crontab entry (06:00 every weekday):

```
0 6 * * 1-5  /opt/fc-csi-hc/run-all.sh > /var/tmp/fc-csi-hc/last-run.log 2>&1
```


## Things to know

- **Manual checks stay pending.** Automated runs never do M01 to M03, so their reports say "(manual checks pending)". This is expected. Do the manual checks once after a change (for example after an upgrade), not on every scheduled run.
- **Exit codes:** 0 PASS, 1 needs attention, 2 FAIL, 3 tool or usage error. Only 3 means the run itself broke.
- **Baselines:** the default `baseline.env` is used for every cluster. If clusters differ (for example during a staged upgrade), give each its own file with `hc_baseline` or `--baseline`. Every report keeps a copy of the values it used.
- **Upgrades:** update `baseline.env` (kernel, RHCOS, lpfc versions) in the same change as the upgrade, or every run afterwards fails on version checks.
- **Disconnected clusters:** `TOOLS_IMAGE` and `TEST_IMAGE` must point at images the cluster can pull.
- **Clean up old reports**, for example in the same cron job:

  ```bash
  find /var/tmp/fc-csi-hc -mindepth 1 -maxdepth 1 -type d -mtime +90 -exec rm -rf {} +
  ```


## Publishing the reports

Each run produces a folder that can be served as-is:

```
REPORT_ROOT/
  fleet-summary.html      links to each cluster's report.html
  fleet-summary.md
  prod-a/
    report.html           self-contained, no external files
    report.md
    results.tsv
    evidence/
```

Copy the whole `REPORT_ROOT` folder (S3 bucket, web server, file share) and the links between the fleet summary, the reports and `evidence/baseline.env` keep working.

The evidence folder holds node names, WWPNs and logs, so keep the published location internal.
