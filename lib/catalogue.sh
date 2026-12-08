#!/usr/bin/env bash
# lib/catalogue.sh - every check, in one list.  Shown by `hc.sh --list`.
#
# Format:  ID | phase | doc ref | what it checks

CHECK_CATALOGUE=(
  "N00|node|-|Node probe ran (oc debug worked)"
  "N01|node|2d|Kernel matches baseline"
  "N02|node|2d|RHCOS version matches baseline"
  "N03|node|2b|lpfc module loaded"
  "N04|node|2b|lpfc driver version matches baseline"
  "N05|node|2b,5a|Emulex FC PCI functions present"
  "N06|node|2b|HBA port firmware and model in approved lists"
  "N07|node|5a|FC port state Online"
  "N08|node|2e,5c|multipathd enabled and active"
  "N09|node|2e,5e|/etc/multipath.conf matches approved hash"
  "N10|node|5b,5c,5d|Every Hitachi map has all paths active/ready/running"
  "N11|node|5d|No SCSI devices left offline"
  "N12|node|2e|FC target ports Online (LIP if not), timeouts as configured"
  "N13|node|-|No storage errors in kernel log since boot"
  "N14|node|5b|LUN / map / wwids counts (information only)"
  "N15|node|-|Local NVMe health: critical_warning 0, no media errors (nvme smart-log)"
  "X01|node|5e|Kernel identical on all nodes"
  "X02|node|5e|RHCOS identical on all nodes"
  "X03|node|5e|lpfc version identical on all nodes"
  "X04|node|2b|One firmware/model combination across all ports"
  "X05|node|5e|multipath.conf identical on all nodes"
  "X06|node|5e|Effective multipath config identical on all nodes"
  "X07|node|5a,5e|Every node sees the same array target ports (LIP first, then zoning)"
  "C00|cluster|2d|OpenShift version matches baseline"
  "C01|cluster|6a|HSPC operator CSV Succeeded, version matches"
  "C02|cluster|6a|No unapproved InstallPlans pending"
  "C03|cluster|6a,6d|HSPC pods Running and Ready, low restarts"
  "C04|cluster|6a|HSPC DaemonSets fully ready and updated"
  "C05|cluster|6a|HSPC Deployments fully available"
  "C06|cluster|6a|Hitachi CSIDriver present"
  "C07|cluster|6a|Driver registered on every VM node (csinode)"
  "C08|cluster|6b|StorageClass settings (information)"
  "C09|cluster|6b,7d|VM storage class offers RWX + Block (StorageProfile)"
  "C10|cluster|6b|VolumeSnapshotClass exists for driver"
  "C11|cluster|6c|All Hitachi PVCs Bound"
  "C12|cluster|6c|No Released/Failed Hitachi PVs"
  "C13|cluster|6c|No VolumeAttachment errors (orphans = WARN)"
  "C14|cluster|6a|No Warning events in HSPC namespace"
  "C15|cluster|6d|No error lines in HSPC container logs"
  "C16|cluster|7a,7d|Every VM resolves to evictionStrategy LiveMigrate"
  "C17|cluster|7d|All running VMIs are live-migratable"
  "C18|cluster|6d|HSPC must-gather collected (optional)"
  "F00|functional|-|TEST_IMAGE set"
  "F01|functional|6c|Filesystem PVC binds"
  "F02|functional|6c,6e|Pod mounts it; 64 MiB write/read checksum OK"
  "F03|functional|6c,7c|RWX Block PVC attached on every node, direct read OK"
  "F04|functional|6e,7c|Pod's device is a healthy multipath map on that node"
  "F05|functional|7c|Same LUN (WWID) seen on every node"
  "F06|functional|7a|Blank DataVolume succeeds"
  "F99|functional|-|Test namespace cleaned up"
  "V00|vm|-|TEST_VM_DATASOURCE set"
  "V01|vm|7a,7b|VM clones from DataSource and reaches Running"
  "V02|vm|7d|VM is LiveMigratable with LiveMigrate eviction"
  "V03|vm|7b|VM disk is a healthy multipath map on source node"
  "V04|vm|7d|Live migration completes to another node"
  "V05|vm|7d|Migration method LiveMigration (BlockMigration with same LUN = WARN)"
  "V06|vm|7d|VM disk is a healthy multipath map on target node"
  "V07|vm|7d|Same LUN on source and target"
  "V90|vm|7b,7d|Reminder: guest-side checks are manual"
  "M01|manual|5d|Path failover: one path offline, I/O continues, path reinstated"
  "M02|manual|7b,7d|Guest sees disk serial hc-rootdisk before and after migration"
  "M03|manual|7d|Guest dd loop and dmesg show no I/O errors during migration"
)

print_check_list() {
    local entry id phase doc_ref description
    printf '%-4s  %-10s  %-9s  %s\n' "ID" "PHASE" "DOC REF" "CHECK"
    for entry in "${CHECK_CATALOGUE[@]}"; do
        IFS='|' read -r id phase doc_ref description <<< "$entry"
        printf '%-4s  %-10s  %-9s  %s\n' "$id" "$phase" "$doc_ref" "$description"
    done
}

# Manual checks, used by the report to show which are still pending.
list_manual_checks() {
    local entry
    for entry in "${CHECK_CATALOGUE[@]}"; do
        [[ "$entry" == *"|manual|"* ]] && echo "$entry"
    done
}
