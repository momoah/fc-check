# Troubleshooting: volume won't attach on one node ("valid devices are not detected")

> All WWPNs and node names below are examples. Use the values from your own environment.

**Symptom:** a pod or VM on one node stays in `ContainerCreating` / won't start. The functional test fails F01-F03 on that node, while other nodes pass. The node's other, existing volumes keep working.
The HSPC node plugin log on that node repeats:
`[HSPC0x0000c008] waiting for device detection but valid devices are not detected`

**Root cause found (example: worker-000):** the node's HBA ports had not logged in to 2 of the array's 4 ports, although the zones existed. New volumes were presented on those 2 ports (CL1-L / CL2-L), so the node could never see them. **A LIP (forced fabric re-login) on the node's HBA ports fixed it.** Restarting pods, restarting multipathd and SCSI rescans did not help.

**Fast check:** health check **X07** flags this directly ("cannot see array port ... Run a LIP on hostN first ..."), and the report lists the exact LIP command per HBA port under "Run a LIP on these HBA ports". Steps 2-4 below are the manual way to get the same answer.

Placeholders in CAPITALS: replace NODE etc. before running.

---

## 1. Save the evidence first

Deleting or restarting pods loses their logs.

**Do**
```bash
POD=$(oc get pods -n hspc-operator -o wide | grep csi-node | grep NODE | awk '{print $1}')
oc logs -n hspc-operator $POD --all-containers --since=3h > hspc-NODE.txt
```
**Check**
- `hspc-NODE.txt` shows `NodeStageVolume` requests with `ports:...` and `mappings:[{"identifier":"<node WWPN>","lun":N}...]`, followed by the `HSPC0x0000c008` error.
- Note the **ports** (e.g. `CL1-L,CL2-L`) and **LUN number**: the array presented the volume to this node on those ports.

---

## 2. Compare which array ports every node can see (the step that found it)

**Do**
```bash
for n in $(oc get nodes -o name | cut -d/ -f2); do
  echo "== $n"
  oc debug node/$n -- chroot /host bash -c '
    for r in /sys/class/fc_remote_ports/rport-*; do
      grep -q "FCP Target" $r/roles || continue
      h=$(basename $r | cut -d- -f2 | cut -d: -f1)
      echo "  host$h -> array $(cat $r/port_name) $(cat $r/port_state)"
    done | sort' 2>/dev/null
done | tee evidence-zoning-all-nodes.txt
```
**Check**
- Every node should list the **same array WWPNs** (e.g. 2 under each HBA port, 4 in total).
- A node with fewer is missing zoning. Example:
  ```
  master-000:  host14 -> ...0002, ...000a    host15 -> ...0012, ...001a
  worker-000:  host14 -> ...0002           host15 -> ...0012        <- missing ...000a and ...001a
  ```

---

## 3. Get the node's own HBA WWPNs

**Do**
```bash
oc debug node/NODE -- chroot /host bash -c 'for h in /sys/class/fc_host/host*; do echo "$(basename $h) $(cat $h/port_name)"; done' | tee evidence-zoning-missing.txt
```
**Check**
- One WWPN per HBA port (e.g. `host14 0x1000...0001`, `host15 0x1000...0002`). They should match the `identifier` values in the HSPC log.

---

## 4. Run a LIP on the affected HBA port (the fix that worked)

A LIP (Loop Initialization Primitive) makes the HBA port log back in to the fabric and rediscover array ports and LUNs.
The other fabric keeps the volumes running, but do **one HBA port at a time** and check before doing the next.

**Do**
```bash
oc debug node/NODE -- chroot /host bash -c 'echo 1 > /sys/class/fc_host/hostN/issue_lip'
sleep 30
# re-run step 2 for NODE
```
Or use `san_rta.sh` (third-party, GPL-3.0) from your workstation: `bash san_rta.sh -n NODE STORAGECLASS`. It creates a test PVC/pod per node and issues a LIP where the pod fails. Run it without `-y` so it asks first.

**Check**
- NODE now lists the same array ports as the other nodes, all `Online`.
- Then do the other HBA port if it was also missing ports.

**If the ports are still missing after a LIP:** the zones really are missing. Send the SAN team the list of node HBA port <-> array port pairs (X07 lines, or `evidence/missing-array-ports.txt`), with `evidence-zoning-all-nodes.txt` and `hspc-NODE.txt`, and keep VMs off the node meanwhile: `oc adm cordon NODE`.

---

## 5. After a LIP or zoning change, verify

**Do**
```bash
# re-run step 2 for the node, then:
oc debug node/NODE -- chroot /host bash -c 'for h in /sys/class/fc_host/host*; do echo "- - -" > /sys/class/scsi_host/$(basename $h)/scan; done'
./hc.sh --phases functional,node --nodes "NODE" --out reports/fix-NODE-$(date +%Y%m%d)
```
**Check**
- Step 2 shows the full set of array ports for NODE.
- X07 PASS; F01-F05 PASS for NODE.
- `oc adm uncordon NODE` if cordoned.

---

## Background: what the terms mean

- **WWPN:** the fixed address of an FC port, like a MAC address. Each node HBA port and each array port has one.
- **Fabric:** a separate SAN network (its own switches). Two fabrics (A and B) both lead to the same array, for redundancy.
- **hostN** (e.g. host14 / host15): Linux's name for each node HBA port. One is cabled to fabric A, the other to fabric B.
- **CL1-L / CL2-L:** array ports. CL1 / CL2 are the array's two controller sides; the letter is the port.
- **Zoning (SAN switches):** which node port may talk to which array port. Set up by the SAN team. Missing here.
- **Host group / LUN mapping (array):** which node WWPNs may see which volume on which array port. Set up automatically by HSPC.
- **`lsblk -S` HCTL** = Host:Channel:Target:LUN. The same LUN number on both hosts = two paths to one volume; `multipath -ll` combines them.

## Things that looked like clues but weren't

- **Orphaned, blacklisted `sda`:** the local SATADOM. Normal; multipath should ignore local disks.
- **`/proc/scsi/scsi` showing no Hitachi devices:** it only lists LUNs attached right now. Use `lsblk -S` while a volume is attached.
- **Restarting the HSPC node pod / multipathd, SCSI rescans:** none help when the HBA port has not logged in to the array port. A LIP does.
- **Stale multipath maps / reused LUN numbers:** suspected, ruled out by step 2.
- **Assuming the zoning was missing:** it looked that way, but the zones existed. Always try a LIP before asking the SAN team.
