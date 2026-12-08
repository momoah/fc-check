# Fibre Channel SAN for OpenShift admins - a primer

For OpenShift admins who haven't worked with Fibre Channel (FC) attached nodes.
It explains how a VM disk gets from the storage array to a node, what "healthy" looks like, and the most common thing that breaks.

---

## 1. The pieces, in network terms

| SAN term | Think of it as | Notes |
|---|---|---|
| **HBA** (Host Bus Adapter) | The node's storage network card | Our nodes have one card with **two ports** |
| **WWPN** (World Wide Port Name) | A **MAC address** for an FC port | Fixed to the port. Every node port and every array port has one, e.g. `0x10000000c9a00001` |
| **Fabric** | A **separate storage network** with its own switches | We have two: **Fabric A** and **Fabric B**. Both lead to the same array. If one fails, the other keeps working |
| **hostN** (e.g. `host14`, `host15`) | Linux's name for each HBA port | One port is cabled to Fabric A, the other to Fabric B |
| **Array port** (e.g. `CL1-L`, `CL2-L`) | The storage array's network ports | Hitachi naming: `CL1`/`CL2` = the array's two controller sides, the letter = the port. Each has its own WWPN |
| **LUN / LDEV** | A disk on the array | One PVC = one LUN. The array calls it an LDEV |
| **Zoning** (on the SAN switches) | **Firewall rules** | Which node port may talk to which array port. **Set up by hand by the SAN team** |
| **Host group / LUN mapping** (on the array) | **An access list on the storage** | Which node WWPNs may see which LUNs on which array port. **Set up automatically by the CSI driver (HSPC)** |
| **Path** | One route from node to LUN | node port -> fabric -> array port -> LUN |
| **Multipath** (`multipathd`) | Bonding / teaming for disks | Combines all paths to one LUN into one device, and fails over if a path dies |

**Both access lists must allow it:** zoning (switches) **and** host group (array). If either is missing, the node can't see the disk.

---

## 2. How a VM disk reaches a node

```
PVC created
   |
   v
HSPC (Hitachi CSI driver) creates the LUN on the array
   |
   v
VM is scheduled to a node
   |
   v
HSPC maps the LUN to that node's WWPNs, on array ports CL1-L and CL2-L      (host group, automatic)
   |
   v
Node sees the LUN through each zoned path                                  (needs zoning!)
   Fabric A: host14 --> CL1-L --> LUN  =  /dev/sdX
   Fabric B: host15 --> CL2-L --> LUN  =  /dev/sdY
   |
   v
multipathd sees sdX and sdY have the same WWID and combines them  =  /dev/mapper/mpathN
   |
   v
kubelet hands mpathN to the virt-launcher pod  =  the VM's disk
```

- **One LUN shows up once per path.** With 2 fabrics that's 2 `sd` devices for every volume, combined into one `mpath` device.
- VMs only ever use the `mpath` device, never the individual `sd` paths. That's what keeps them running when a cable, switch or array port fails.
- **Live migration works because the LUN is attached to both nodes at once** (RWX block). Nothing is copied; the target node just uses the same LUN.

---

## 3. What "healthy" looks like on a node

All commands run on the node through `oc debug` and only read information.

**Which array ports can this node reach?**
```bash
oc debug node/NODE -- chroot /host bash -c 'for r in /sys/class/fc_remote_ports/rport-*; do grep -q "FCP Target" $r/roles && echo "$(basename $r) $(cat $r/port_name) $(cat $r/port_state)"; done'
```
Healthy: **every node lists the same array port WWPNs**, all `Online`. Ours: 2 per fabric, 4 in total.

**Which LUNs and paths does it see?**
```bash
oc debug node/NODE -- chroot /host lsblk -S -o NAME,HCTL,VENDOR,TRAN
```
`HCTL` = Host:Channel:Target:LUN. Healthy: each Hitachi LUN appears **twice**, once per host (`14:...:7` and `15:...:7` = LUN 7 via both fabrics).

**Are the paths combined and healthy?**
```bash
oc debug node/NODE -- chroot /host multipath -ll
```
Healthy: one `mpath` per volume, each with **2 paths**, both `active ready running`:
```
mpathae (360060e80...) dm-6 HITACHI,OPEN-V
  |- 14:0:0:4 sdb active ready running
  `- 15:0:0:4 sdd active ready running
```

A node with **no volumes attached shows no Hitachi devices at all**. That's normal: LUNs only appear on a node while a volume is attached there.

---

## 4. The most common problem: a node can't see some array ports

**Symptoms**
- A pod or VM on **one node** stays in `ContainerCreating` / won't start, while the same thing works on other nodes.
- That node's **existing** VMs keep working fine.
- The HSPC node plugin log on that node repeats: `[HSPC0x0000c008] waiting for device detection but valid devices are not detected`.

**What's actually wrong**
- The node can't see some of the array ports the other nodes see. For example, it sees CL1-C / CL2-C but not CL1-L / CL2-L.
- HSPC puts new volumes on CL1-L / CL2-L, so the node never finds them. Its existing volumes happen to be on ports it can see.
- Two possible causes:
  1. **The HBA port hasn't logged in to those array ports**, even though the zones exist. This is what happened to us. A **LIP** (forced fabric re-login) fixes it.
  2. **The zones are missing** on the SAN switches. Only the SAN team can fix that.

**How to spot it**
- Health check **X07** flags it, and the report lists the exact LIP command for each affected HBA port under "Run a LIP on these HBA ports".
- Manually: run the "which array ports" command (section 3) on every node and compare. The odd one out is the problem node.

**Fix, in this order**
1. **LIP the affected HBA port**, one port at a time: `oc debug node/NODE -- chroot /host bash -c 'echo 1 > /sys/class/fc_host/hostN/issue_lip'`, or run `san_rta.sh -n NODE`.
2. Re-check (section 3, or `./hc.sh --phases node`).
3. **Still missing?** Send the SAN team the missing node port <-> array port pairs (from X07). Cordon the node until it's fixed.

**What does NOT fix it:** restarting the HSPC pod, restarting multipathd, or SCSI rescans.

The full step-by-step is in `TROUBLESHOOTING-lun-not-detected.md`.

---

## 5. Who does what

| Task | Who |
|---|---|
| Zoning on the SAN switches | **SAN team** |
| LIP (HBA re-login) when a node is missing array ports | **OpenShift admins**, one HBA port at a time |
| Array ports, host group settings, LDEV checks | **Storage team** / Hitachi |
| Host groups and LUN mapping for PVCs | **HSPC**, automatically |
| multipath config on nodes (`/etc/multipath.conf`) | **OpenShift admins**, via MachineConfig. Never edit on the node by hand |
| Spotting problems (paths, zoning, driver health) | **OpenShift admins**, with the health check (`hc.sh`) |

---

## 6. Things that look scary but are normal

- **An orphaned, blacklisted `sda`:** usually the local boot disk (e.g. SATADOM). Multipath should ignore local disks.
- **Local NVMe disks listed as `[orphan]` by multipathd:** same, local disks.
- **`/proc/scsi/scsi` showing no Hitachi devices:** it only lists LUNs attached right now. Use `lsblk -S` while a volume is attached.
- **A VM migration reported as `BlockMigration`:** with a cloud-init disk, KubeVirt copies that small disk. The main disk still uses the shared LUN.

---

*Hitachi port names (CLx-y) are standard Hitachi naming. Matching a WWPN to a port name from its last digits is based on an older Hitachi-family example and should be confirmed by the storage team for your array.*
