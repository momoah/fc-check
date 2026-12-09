#!/usr/bin/env bash
# lib/catalogue.sh - every check, in one list.  Shown by `hc.sh --list`.
#
# Format:  ID | phase | (unused) | what it checks

CHECK_CATALOGUE=(
  "N00|node|-|Node probe ran (oc debug worked)"
  "N01|node|-|Kernel matches baseline"
  "N02|node|-|RHCOS version matches baseline"
  "N03|node|-|lpfc module loaded"
  "N04|node|-|lpfc driver version matches baseline"
  "N05|node|-|Emulex FC PCI functions present"
  "N06|node|-|HBA port firmware and model in approved lists"
  "N07|node|-|FC port state Online"
  "N08|node|-|multipathd enabled and active"
  "N09|node|-|/etc/multipath.conf matches approved hash"
  "N10|node|-|Every Hitachi map has all paths active/ready/running"
  "N11|node|-|No SCSI devices left offline"
  "N12|node|-|FC target ports Online (LIP if not), timeouts as configured"
  "N13|node|-|No storage errors in kernel log since boot"
  "N14|node|-|LUN / map / wwids counts (information only)"
  "N15|node|-|Local NVMe health: critical_warning 0, no media errors (nvme smart-log)"
  "X01|node|-|Kernel identical on all nodes"
  "X02|node|-|RHCOS identical on all nodes"
  "X03|node|-|lpfc version identical on all nodes"
  "X04|node|-|One firmware/model combination across all ports"
  "X05|node|-|multipath.conf identical on all nodes"
  "X06|node|-|Effective multipath config identical on all nodes"
  "X07|node|-|Every node sees the same array target ports (LIP first, then zoning)"
  "C00|cluster|-|OpenShift version matches baseline"
  "C01|cluster|-|HSPC operator CSV Succeeded, version matches"
  "C02|cluster|-|No unapproved InstallPlans pending"
  "C03|cluster|-|HSPC pods Running and Ready, low restarts"
  "C04|cluster|-|HSPC DaemonSets fully ready and updated"
  "C05|cluster|-|HSPC Deployments fully available"
  "C06|cluster|-|Hitachi CSIDriver present"
  "C07|cluster|-|Driver registered on every VM node (csinode)"
  "C08|cluster|-|StorageClass settings (information)"
  "C09|cluster|-|VM storage class offers RWX + Block (StorageProfile)"
  "C10|cluster|-|VolumeSnapshotClass exists for driver"
  "C11|cluster|-|All Hitachi PVCs Bound"
  "C12|cluster|-|No Released/Failed Hitachi PVs"
  "C13|cluster|-|No VolumeAttachment errors (orphans = WARN)"
  "C14|cluster|-|No Warning events in HSPC namespace"
  "C15|cluster|-|No error lines in HSPC container logs"
  "C16|cluster|-|Every VM resolves to evictionStrategy LiveMigrate"
  "C17|cluster|-|All running VMIs are live-migratable"
  "C18|cluster|-|HSPC must-gather collected (optional)"
  "F00|functional|-|TEST_IMAGE set"
  "F01|functional|-|Filesystem PVC binds"
  "F02|functional|-|Pod mounts it; 64 MiB write/read checksum OK"
  "F03|functional|-|RWX Block PVC attached on every node, direct read OK"
  "F04|functional|-|Pod's device is a healthy multipath map on that node"
  "F05|functional|-|Same LUN (WWID) seen on every node"
  "F06|functional|-|Blank DataVolume succeeds"
  "F99|functional|-|Test namespace cleaned up"
  "V00|vm|-|TEST_VM_DATASOURCE set"
  "V01|vm|-|VM clones from DataSource and reaches Running"
  "V02|vm|-|VM is LiveMigratable with LiveMigrate eviction"
  "V03|vm|-|VM disk is a healthy multipath map on source node"
  "V04|vm|-|Live migration completes to another node"
  "V05|vm|-|Migration method LiveMigration (BlockMigration with same LUN = WARN)"
  "V06|vm|-|VM disk is a healthy multipath map on target node"
  "V07|vm|-|Same LUN on source and target"
  "V90|vm|-|Reminder: guest-side checks are manual"
  "M01|manual|-|Path failover: one path offline, I/O continues, path reinstated"
  "M02|manual|-|Guest sees disk serial hc-rootdisk before and after migration"
  "M03|manual|-|Guest dd loop and dmesg show no I/O errors during migration"
)

print_check_list() {
    local entry id phase doc_ref description
    printf '%-4s  %-10s  %s\n' "ID" "PHASE" "CHECK"
    for entry in "${CHECK_CATALOGUE[@]}"; do
        IFS='|' read -r id phase doc_ref description <<< "$entry"
        printf '%-4s  %-10s  %s\n' "$id" "$phase" "$description"
    done
}

# Manual checks, used by the report to show which are still pending.
list_manual_checks() {
    local entry
    for entry in "${CHECK_CATALOGUE[@]}"; do
        [[ "$entry" == *"|manual|"* ]] && echo "$entry"
    done
}
