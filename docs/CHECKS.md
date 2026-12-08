# Health check catalogue

## How results appear in the report
- **Action required:** every FAIL.
- **Needs attention:** WARNs that should be looked at (e.g. N15 media errors).
- **Observations:** WARNs from C03 (restarts), C12 (Released PVs), C13 (orphaned VolumeAttachments), C14 (Warning events) and N13 (kernel log errors). Usually benign, listed with a "usually means" note, and they don't change the overall result.

Every test in `hc.sh`, what it checks, why, and the commands behind it.
Doc refs (e.g. 5b) point to sections of the original "Red Hat Health Checks for FC HBA Driver and Hitachi CSI" document.

- **Node** commands run on each node via `oc debug node/NODE -- chroot /host bash -c '...'` (read-only).
- In commands, words in CAPITALS like NODE or POD are placeholders: replace them before running.
- **Cluster** commands run from your workstation with `oc` (read-only).
- **Functional / VM** tests create resources in namespace `hc-storage-test`.
- Settings in `baseline.env` are shown in CAPITALS.

---

## Node checks (per node)

### N00 - Node probe ran
- **Checks:** the debug pod started and the probe script returned output.
- **Why:** every other node check depends on it. A failure usually means the debug image could not be pulled.
- **Commands:** from the `fc-csi-hc` folder: `oc debug node/NODE -- chroot /host bash -c "$(cat lib/node-probe.sh)"` (passes the script's contents to the node)

### N01 - Kernel version (2d)
- **Checks:** kernel matches EXPECT_KERNEL.
- **Why:** the lpfc driver and multipath behaviour were validated on one kernel.
- **Commands:** `uname -r`

### N02 - RHCOS version (2d)
- **Checks:** OS version matches EXPECT_OS_VERSION.
- **Why:** confirms the node is on the expected RHCOS build for the OCP release.
- **Commands:** `VERSION` from `/etc/os-release`

### N03 - lpfc module loaded (2b)
- **Checks:** the Emulex `lpfc` kernel module is loaded.
- **Why:** without it the FC HBAs and all SAN storage are unavailable.
- **Commands:** `grep '^lpfc ' /proc/modules`

### N04 - lpfc driver version (2b)
- **Checks:** driver version contains EXPECT_LPFC_VERSION.
- **Why:** the driver version is part of the firmware/driver combination Hitachi supports.
- **Commands:** `cat /sys/module/lpfc/version`

### N05 - HBA present (2b, 5a)
- **Checks:** the number of Emulex FC PCI functions equals EXPECT_HBA_PORTS (2).
- **Why:** a missing port means one fabric path is gone before anything else is tested.
- **Commands:** reads `/sys/bus/pci/devices/*/vendor` (0x10df) and `class` (0x0c04...). Equivalent to `lspci -nn | grep -i 10df`

### N06 - HBA firmware and model (2b)
- **Checks:** each lpfc port's firmware is in ALLOWED_FW and its model is in ALLOWED_MODELS (WARN if not).
- **Why:** firmware differed between servers; one approved version should run everywhere.
- **Commands:** `cat /sys/class/scsi_host/hostN/fwrev`, `modelname`, `proc_name`

### N07 - FC port state (5a)
- **Checks:** every lpfc port is `Online`.
- **Why:** a port that is down halves the paths to every LUN.
- **Commands:** `cat /sys/class/fc_host/hostN/port_state`, `port_name`, `speed`

### N08 - multipathd service (2e, 5c)
- **Checks:** multipathd is enabled and active.
- **Why:** without multipathd, a path failure is not handled and I/O fails.
- **Commands:** `systemctl is-enabled multipathd`, `systemctl is-active multipathd`

### N09 - multipath.conf matches approved file (2e, 5e)
- **Checks:** the sha256 of `/etc/multipath.conf` equals MULTIPATH_CONF_SHA (INFO if not set).
- **Why:** proves the node runs the reviewed config, not just a config.
- **Commands:** `sha256sum /etc/multipath.conf`

### N10 - Hitachi path health (5b, 5c, 5d)
- **Checks:** every HITACHI multipath map has at least EXPECT_PATHS_PER_MAP paths, all `active` / `ready` / `running`.
- **Why:** a map running on fewer paths still works, but has no redundancy left.
- **Commands:** `multipathd show maps format "%n %w %s"`, `multipathd show paths format "%m %d %t %T %o"`. `multipath -ll` is saved as evidence.

### N11 - No offline SCSI devices (5d)
- **Checks:** no `/sys/block/sd*/device/state` reads `offline`.
- **Why:** catches paths left offline, e.g. after a failover test.
- **Commands:** `cat /sys/block/sd*/device/state`

### N12 - FC target ports and timeouts (2e)
- **Checks:** every FCP target rport is `Online` (if not: **FAIL**, and the report recommends a LIP on that HBA port); on ports with LUNs behind them, `dev_loss_tmo` = EXPECT_DEV_LOSS_TMO (30) and `fast_io_fail_tmo` = EXPECT_FAST_IO_FAIL_TMO (5) (WARN if different). Ports with no LUNs on this node are INFO: multipathd only sets timeouts on ports it uses.
- **Why:** confirms the array ports are visible and the configured failover timeouts are actually applied.
- **Commands:** reads `/sys/class/fc_remote_ports/rport-*/roles`, `port_state`, `dev_loss_tmo`, `fast_io_fail_tmo`; LUN count: `ls -d /sys/class/fc_remote_ports/RPORT/device/target*/*:*:*:*`

### N13 - Kernel log storage errors
- **Checks:** no storage-related errors in the kernel log since boot (WARN otherwise; the matching lines are kept).
- **Why:** shows past path flaps or I/O errors that have since recovered.
- **Commands:** `journalctl -k -b --no-pager | grep -iE 'lpfc.*(error|fail|link down)|I/O error|blk_update_request|Failing path|rejecting I/O to offline device'`

### N14 - LUN counts (5b) - information only
- **Checks:** records the number of Hitachi SCSI devices, multipath maps and wwids entries.
- **Why:** for the record only. With CSI, LUNs are mapped only to nodes that use them, so counts differ between nodes by design.
- **Commands:** `grep -c 'Vendor: HITACHI' /proc/scsi/scsi`, `grep -c '^/' /etc/multipath/wwids`

### N15 - Local NVMe disk health
- **Checks:** for every `/dev/nvme*n1` on the node, from the drive's own SMART / health log:
  - `critical_warning` must be 0. Non-zero = **FAIL**: the drive itself reports a failure condition (spare below threshold, temperature, reliability degraded, read-only, or backup device failed). This is the main red flag.
  - `media_errors` must be 0, otherwise **WARN**.
  - SMART log unreadable = **WARN**.
- **Why:** catches failing local disks before they fail. The array's own drives can't be seen from the node; they are monitored on the array.
- **Report:** one table of disks needing attention: NODE, HEALTH, CRITICAL WARNING, MEDIA ERRORS, MODEL, SERIAL, SLOT, PCI_ADDRESS. Every disk is in `evidence/local-nvme.tsv`, which also records wear (`percentage_used`) and spare values for later use; these are not judged yet.
- **Commands:** `nvme smart-log /dev/nvmeXn1`; `/sys/class/nvme/nvmeX/model`, `serial`; PCI address from `readlink -f /sys/class/nvme/nvmeX/device`; slot from `/sys/bus/pci/slots/*/address`

---

## Node consistency (all nodes compared)

### X01 / X02 / X03 - Same kernel, RHCOS and lpfc version on all nodes (5e)
- **Checks:** each value is identical across every node.
- **Why:** a node that missed an update behaves differently during failover or migration.
- **Commands:** compares the values saved by N01, N02 and N04.

### X04 - One firmware/model combination (2b)
- **Checks:** all lpfc ports share one firmware + model pair (WARN if mixed).
- **Why:** mixed firmware was found originally; this confirms it has been resolved.
- **Commands:** compares the values saved by N06.

### X05 - Same multipath.conf on all nodes (5e)
- **Checks:** the `/etc/multipath.conf` hash is identical everywhere.
- **Why:** proves the MachineConfig rolled out to every node.
- **Commands:** compares the values saved by N09.

### X06 - Same effective multipath config (5e)
- **Checks:** the hash of the running config is identical everywhere.
- **Why:** catches differences from built-in defaults or a multipathd that wasn't reloaded.
- **Commands:** `multipathd show config | sha256sum`

### X07 - Same array ports on every node (5a, 5e)
- **Checks:** every node sees the same set of array target port WWPNs. For each port a node is missing, **FAIL**: which HBA port should see it, a recommendation to **run a LIP on that HBA port first**, and the zone to ask the SAN team for if a LIP doesn't bring it back. The missing pairs are saved to `evidence/missing-array-ports.txt`, and the report lists the LIP command per HBA port under "Run a LIP on these HBA ports".
- **How the HBA port is worked out:** on a node that does see the array port, find the fabric (`fc_host` fabric_name) of the HBA port that sees it, then pick this node's HBA port on the same fabric. If fabric names aren't available, match by host number (e.g. host14 <-> host14).
- **Why:** volumes are presented on specific array ports (e.g. CL1-L / CL2-L). A node that can't see those ports can't attach those volumes, even though its other volumes work. Example: the zones existed, but the HBA ports hadn't logged in to two array ports; a LIP fixed it.
- **Commands:** `/sys/class/fc_remote_ports/rport-*/port_name` (FCP Target ports), `/sys/class/fc_host/host*/port_name` and `fabric_name`, compared across nodes. LIP: `echo 1 > /sys/class/fc_host/hostN/issue_lip`.

---

## Cluster checks

### C00 - OpenShift version (2d)
- **Checks:** cluster version matches EXPECT_OCP.
- **Commands:** `oc get clusterversion version -o jsonpath='{.status.desired.version}'`

### C01 - HSPC operator (6a)
- **Checks:** the HSPC CSV is `Succeeded`; its version matches EXPECT_HSPC_VERSION (if set).
- **Why:** a failed or wrong-version operator means the CSI driver isn't in its supported state.
- **Commands:** `oc get csv -n hspc-operator -o json`

### C02 - Pending InstallPlans (6a) - information
- **Checks:** lists any unapproved InstallPlans.
- **Why:** shows an operator upgrade is waiting, so nobody approves it by accident during the check window.
- **Commands:** `oc get installplan -n hspc-operator -o json` (`spec.approved == false`)

### C03 - HSPC pods (6a, 6d)
- **Checks:** every pod is `Running` with all containers ready; restarts at or below RESTART_WARN (3), otherwise WARN.
- **Why:** a crash-looping node plugin blocks attach/mount on that node.
- **Commands:** `oc get pods -n hspc-operator -o json`

### C04 - HSPC DaemonSets (6a)
- **Checks:** ready = desired = updated.
- **Why:** the node plugin must run on every node that hosts VMs.
- **Commands:** `oc get ds -n hspc-operator` (`desiredNumberScheduled`, `numberReady`, `updatedNumberScheduled`)

### C05 - HSPC Deployments (6a)
- **Checks:** available replicas = desired replicas.
- **Why:** the controller handles provisioning and attach; it must be up.
- **Commands:** `oc get deploy -n hspc-operator`

### C06 - CSIDriver present (6a)
- **Checks:** a CSIDriver with `hitachi` or `hspc` in its name exists (or CSI_DRIVER).
- **Commands:** `oc get csidriver`

### C07 - Driver registered on every VM node (6a)
- **Checks:** each VM node's CSINode lists the Hitachi driver.
- **Why:** a node without it cannot mount Hitachi volumes, so VMs fail to start or migrate there.
- **Commands:** `oc get csinode NODE -o jsonpath='{.spec.drivers[*].name}'`

### C08 - StorageClass settings (6b) - information
- **Checks:** records reclaim policy, binding mode, volume expansion, default and virt-default flags.
- **Why:** for the record; e.g. `Retain` leaves LUNs behind when PVCs are deleted.
- **Commands:** `oc get sc -o json`

### C09 - RWX + Block for VM storage (6b, 7d)
- **Checks:** the StorageProfile for VM_STORAGE_CLASS offers `ReadWriteMany` + `Block` (FAIL if not).
- **Why:** live migration requires shared storage with ReadWriteMany (RWX) access mode (Documented: OCP 4.20 Virtualization, Live migration requirements).
- **Commands:** `oc get storageprofile SC -o json` (`.status.claimPropertySets`)

### C10 - VolumeSnapshotClass (6b)
- **Checks:** a VolumeSnapshotClass exists for the driver (WARN if not).
- **Why:** needed for VM snapshots and snapshot-based backups.
- **Commands:** `oc get volumesnapshotclass -o json`

### C11 - PVCs Bound (6c)
- **Checks:** every PVC on a Hitachi storage class is `Bound` (WARN otherwise).
- **Commands:** `oc get pvc -A -o json`

### C12 - PVs healthy (6c)
- **Checks:** no Hitachi PVs are `Released` or `Failed` (WARN otherwise).
- **Why:** these usually mean leftover LUNs on the array.
- **Commands:** `oc get pv -o json`

### C13 - VolumeAttachment errors (6c)
- **Checks:** no attach/detach errors. FAIL if the PV still exists (a real problem); WARN if the PV is gone (an orphan to clean up).
- **Why:** attach errors stop VMs starting or migrating.
- **Commands:** `oc get volumeattachment -o json`, `oc get pv PV`

### C14 - Warning events (6a)
- **Checks:** no Warning events in the HSPC namespace (WARN otherwise; all events saved).
- **Commands:** `oc get events -n hspc-operator --sort-by=.lastTimestamp`

### C15 - Container logs (6d) - information
- **Checks:** counts error-like lines (LOG_ERROR_REGEX) in the last LOG_TAIL (200) lines of every pod and container; all logs saved.
- **Commands:** `oc logs -n hspc-operator POD -c CONTAINER --tail=200`

### C16 - VM eviction strategy (7a, 7d)
- **Checks:** every VM resolves to `LiveMigrate`, from its own setting or the cluster default (WARN otherwise).
- **Why:** without it, draining a node for upgrades shuts the VM down instead of migrating it.
- **Commands:** `oc get hyperconverged -n openshift-cnv -o jsonpath='{.items[0].spec.evictionStrategy}'`, `oc get vm -A -o json`

### C17 - VMs live-migratable (7d)
- **Checks:** no running VM has `LiveMigratable=False` (WARN with the reason).
- **Commands:** `oc get vmi -A -o json` (status condition `LiveMigratable`)

### C18 - HSPC must-gather (6d) - optional
- **Checks:** collects HSPC must-gather if MUSTGATHER_IMAGE is set; otherwise listed as MANUAL.
- **Commands:** `oc adm must-gather --image=MUSTGATHER_IMAGE`

---

## Functional tests (create resources)

### F00 - Test image set
- **Checks:** TEST_IMAGE is set; nothing is created without it.

### F01 - Filesystem PVC binds (6c)
- **Checks:** PVC `hc-fs` (RWO, Filesystem, 1Gi) is `Bound` within BIND_TIMEOUT (300s); time recorded.
- **Why:** confirms the provisioner creates a LUN on request.
- **Commands:** `oc apply` PVC, `oc get pvc hc-fs -o jsonpath='{.status.phase}'`

### F02 - Mount and write/read (6c, 6e)
- **Checks:** pod `hc-fs` mounts the volume, writes 64 MiB of random data with direct I/O, reads it back, and the checksums match.
- **Why:** proves the full attach -> stage -> mount -> I/O path works end to end.
- **Commands (in the pod):** `head -c 67108864 /dev/urandom`, `dd ... oflag=direct`, `dd ... iflag=direct | sha256sum`. Result read with `oc logs hc-fs`

### F03 - Shared block volume on every node (6c, 7c)
- **Checks:** RWX Block PVC `hc-rwx` is attached to one pod per VM node at the same time; each pod reads 64 MiB with direct I/O. Cordoned nodes are skipped.
- **Why:** live migration needs the same disk attached to two nodes at once; this checks every node can do it.
- **Commands:** pods pinned with `nodeSelector: kubernetes.io/hostname`; in each pod `dd if=/dev/xvda of=/dev/null bs=1M count=64 iflag=direct`; `oc get node N -o jsonpath='{.spec.unschedulable}'`

### F04 - Pod device is a healthy multipath map (6e, 7c)
- **Checks:** the device the pod sees is a `mpath-` device-mapper map on that node, with all paths healthy.
- **Why:** proves the volume is published through multipath, not a single `sd` path that would fail with one link.
- **Commands:** in the pod `stat -L -c '%t %T' /dev/xvda`; on the node `cat /sys/dev/block/MAJ:MIN/dm/name`, `dm/uuid`, then `multipathd show paths format '%m %d %t %T %o'`

### F05 - Same LUN on every node (7c)
- **Checks:** the WWID found in F04 is identical on every node.
- **Why:** confirms every node is looking at the same LUN, which is what migration relies on.
- **Commands:** compares the WWIDs from F04.

### F06 - Blank DataVolume (7a)
- **Checks:** DataVolume `hc-dv` (blank, 1Gi) reaches `Succeeded`; time recorded.
- **Why:** exercises the CDI path that VM disks are created through.
- **Commands:** `oc apply` DataVolume, `oc get dv hc-dv -o jsonpath='{.status.phase}'`

### F99 - Clean-up
- **Checks:** deletes namespace `hc-storage-test` and waits until it is gone (skipped with `--keep`).
- **Commands:** `oc delete ns hc-storage-test --wait=true`

---

## VM tests (create a VM)

### V00 - DataSource set
- **Checks:** TEST_VM_DATASOURCE is set; otherwise the VM test is skipped and listed as MANUAL.

### V01 - VM clones and starts (7a, 7b)
- **Checks:** VM `hc-vm` is cloned from the DataSource and reaches `Running` within VM_TIMEOUT (900s); time recorded.
- **Why:** the way production VMs are created (clone from a golden image).
- **Commands:** `oc apply` VirtualMachine (firmware and devices taken from the image's preference via `inferFromVolume`), `oc get vmi hc-vm -o jsonpath='{.status.phase}'`

### V02 - VM live-migratable (7d)
- **Checks:** VMI condition `LiveMigratable=True`.
- **Commands:** `oc get vmi hc-vm -o jsonpath='{.status.conditions[?(@.type=="LiveMigratable")].status}'`

### V03 - VM disk healthy on source node (7b)
- **Checks:** the VM's disk is a healthy multipath map on the node it runs on; WWID recorded.
- **Commands:** `oc exec VIRT_LAUNCHER -c compute -- stat -L -c '%t %T' /dev/rootdisk`, then the same node lookup as F04.

### V04 - Live migration completes (7d)
- **Checks:** a migration finishes within MIGRATION_TIMEOUT (600s), didn't fail, and the VM is on a different node; duration recorded.
- **Commands:** `oc create` VirtualMachineInstanceMigration; `oc get vmi hc-vm` (`.status.migrationState.completed`, `.failed`, `.status.nodeName`)

### V05 - Migration method (7d)
- **Checks:** `LiveMigration` = PASS. `BlockMigration` with the same LUN on both nodes (V07) = WARN: a non-shared disk such as the cloud-init disk was copied, but the root disk stayed on the shared LUN. `BlockMigration` without a matching LUN = FAIL.
- **Why:** BlockMigration means KubeVirt copied some disk data over the network instead of reusing shared storage. To see if cloud-init causes it, run once with `TEST_VM_CLOUDINIT="no"`.
- **Commands:** `oc get vmi hc-vm -o jsonpath='{.status.migrationMethod}'`

### V06 - VM disk healthy on target node (7d)
- **Checks:** same as V03, on the node the VM moved to.

### V07 - Same LUN before and after (7d)
- **Checks:** the source and target WWIDs are identical.
- **Why:** confirms the VM kept the same disk across the move.

### V90 - Reminder
- Records that the guest-side checks (M02, M03) still have to be done by hand.

---

## Manual checks

### M01 - Path failover (5d)
- **Checks:** with one path offlined, multipath marks it failed, the map keeps serving I/O on the other path, and the path is reinstated after restore.
- **Why:** the only way to prove failover works, rather than just that it's configured.
- **How:** `manual/path-failover.sh --out DIR --node NODE --map mpathX`. Use the test volume (functional phase with `--keep`).
- **Commands (on the node):** `echo offline > /sys/block/sdX/device/state`, `multipathd show paths format '%m %d %t %T %o'`, `dd if=/dev/mapper/mpathX of=/dev/null bs=1M count=64 iflag=direct`, `echo running > /sys/block/sdX/device/state`

### M02 - Guest disk serial (7b, 7d)
- **Checks:** inside the test VM, the disk shows serial `hc-rootdisk` before and after migration.
- **How:** run the vm phase with `--pause`, then `virtctl console hc-vm -n hc-storage-test`. Log in with the user and random password shown at the pause prompt (set by cloud-init; the image must include cloud-init).
- **Commands (in the guest):** `lsblk -o NAME,SERIAL`

### M03 - Guest I/O during migration (7d)
- **Checks:** a write loop keeps running through the migration, with no I/O errors in `dmesg`.
- **Commands (in the guest):** `dmesg -w`, `while :; do dd if=/dev/zero of=/var/tmp/t bs=1M count=256 oflag=direct status=none; date; done`

### M04 - Vendor firmware sign-off (2b) - optional, not in the report
- Hitachi/Broadcom confirmation of the HBA firmware + lpfc driver combination. Not listed as a pending manual check; once confirmed, set `ALLOWED_FW` so N06 checks it on every run.

Record any manual result with `manual/record.sh --out DIR ID PASS|WARN|FAIL "detail"`, then rebuild the report with `./hc.sh --report-only --out DIR`.
