#!/usr/bin/env bash
# checks/vm.sh — CREATES a test VM and live-migrates it once (doc 7a, 7b, 7d).
#
#   V01  VM disk cloned from TEST_VM_DATASOURCE, VM reaches Running
#   V02  VM is LiveMigratable
#   V03  VM disk is a healthy multipath map on the source node
#   V04  Live migration completes to a different node
#   V05  Migration method: LiveMigration = PASS; BlockMigration with the same
#        LUN on both nodes = WARN (a non-shared disk such as cloud-init was copied);
#        BlockMigration with a different LUN = FAIL
#   V06  VM disk is a healthy multipath map on the target node
#   V07  Same LUN on source and target
#   V90  Reminder: guest-side checks M02 / M03 are manual
#
# The VM takes its boot settings (firmware, devices) from the image's own
# preference label via "inferFromVolume", so UEFI/BIOS images both work.

TEST_VM_NAME=hc-vm

# Guest login for the manual checks (M02/M03), set by cloud-init.
# The password is random per run and only printed at the --pause prompt.
TEST_VM_CLOUDINIT=${TEST_VM_CLOUDINIT:-yes}      # "no" = no login disk (automated checks only)
TEST_VM_USER=${TEST_VM_USER:-cloud-user}
TEST_VM_PASSWORD=${TEST_VM_PASSWORD:-$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 16)}


manifest_test_vm() {
    local datasource_ns=${TEST_VM_DATASOURCE%/*}
    local datasource_name=${TEST_VM_DATASOURCE#*/}

    # Disk size: blank = let CDI size the clone from the source image.
    local disk_size_line=""
    if [ -n "$TEST_VM_DISK_SIZE" ]; then
        disk_size_line="resources: {requests: {storage: $TEST_VM_DISK_SIZE}}"
    fi

    # Optional cloud-init disk, for the guest login used in M02/M03.
    local cloudinit_disk="" cloudinit_volume=""
    if [ "$TEST_VM_CLOUDINIT" = "yes" ]; then
        cloudinit_disk="
          - name: cloudinitdisk
            disk: {bus: virtio}"
        cloudinit_volume="
      - name: cloudinitdisk
        cloudInitNoCloud:
          userData: |
            #cloud-config
            user: $TEST_VM_USER
            password: $TEST_VM_PASSWORD
            chpasswd: {expire: false}
            ssh_pwauth: false"
    fi

    cat <<EOF
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: $TEST_VM_NAME
spec:
  runStrategy: Always
  preference: {inferFromVolume: rootdisk, inferFromVolumeFailurePolicy: Ignore}
  dataVolumeTemplates:
  - metadata:
      name: $TEST_VM_NAME-root
    spec:
      sourceRef: {kind: DataSource, name: $datasource_name, namespace: $datasource_ns}
      storage:
        storageClassName: $VM_STORAGE_CLASS
        $disk_size_line
  template:
    spec:
      evictionStrategy: LiveMigrate
      domain:
        cpu: {sockets: 1}
        memory: {guest: $TEST_VM_MEMORY}
        devices:
          disks:
          - name: rootdisk
            serial: hc-rootdisk
            disk: {bus: virtio}$cloudinit_disk
      volumes:
      - name: rootdisk
        dataVolume: {name: $TEST_VM_NAME-root}$cloudinit_volume
EOF
}

manifest_migration() {
    cat <<EOF
apiVersion: kubevirt.io/v1
kind: VirtualMachineInstanceMigration
metadata:
  name: hc-migration-$(date +%s)
spec:
  vmiName: $TEST_VM_NAME
EOF
}


vmi_node() {
    oc get vmi "$TEST_VM_NAME" -n "$TEST_NS" -o jsonpath='{.status.nodeName}'
}

# Device number of the VM's root disk, read inside the virt-launcher pod on NODE.
# Prints "<hex major> <hex minor>".
vm_disk_device_number() {
    local node=$1
    local launcher
    launcher=$(oc get pod -n "$TEST_NS" -l "vm.kubevirt.io/name=$TEST_VM_NAME" \
               --field-selector "spec.nodeName=$node,status.phase=Running" -o name | head -1)
    oc exec -n "$TEST_NS" "$launcher" -c compute -- stat -L -c '%t %T' /dev/rootdisk 2>/dev/null
}

# A namespace left from an earlier run may still be deleting; nothing can be created in it.
wait_for_old_test_namespace_to_go() {
    if [ "$(oc get ns "$TEST_NS" -o jsonpath='{.status.phase}' 2>/dev/null)" = "Terminating" ]; then
        echo "   waiting for old $TEST_NS namespace to finish deleting"
        wait_until 300 sh -c "! oc get ns $TEST_NS"
    fi
}


# V01, V02
test_vm_starts() {
    manifest_test_vm | oc apply -n "$TEST_NS" -f - >/dev/null || {
        fail V01 "vm/$TEST_VM_NAME" "VM was rejected by the API (see the error above)"
        return 1
    }

    if ! wait_until "$VM_TIMEOUT" vmi_is_running "$TEST_NS" "$TEST_VM_NAME"; then
        fail V01 "vm/$TEST_VM_NAME" "not Running after ${WAITED}s; VM status: $(oc get vm "$TEST_VM_NAME" -n "$TEST_NS" -o jsonpath='{.status.printableStatus}')"
        return 1
    fi
    pass V01 "vm/$TEST_VM_NAME" "disk cloned and VM Running in ${WAITED}s on $(vmi_node)"

    local migratable
    migratable=$(oc get vmi "$TEST_VM_NAME" -n "$TEST_NS" -o jsonpath='{.status.conditions[?(@.type=="LiveMigratable")].status}')
    if [ "$migratable" = "True" ]; then
        pass V02 "vm/$TEST_VM_NAME" "LiveMigratable, evictionStrategy LiveMigrate"
    else
        fail V02 "vm/$TEST_VM_NAME" "LiveMigratable = ${migratable:-unknown}"
    fi
}

# V04 (V05 is judged after V07, because it depends on the LUN check)
MIGRATION_METHOD=""

test_live_migration() {
    local source_node=$1
    local started target_node failed

    started=$(date -Iseconds)
    manifest_migration | oc create -n "$TEST_NS" -f - >/dev/null

    if ! wait_until "$MIGRATION_TIMEOUT" migration_is_finished "$TEST_NS" "$TEST_VM_NAME"; then
        fail V04 "vm/$TEST_VM_NAME" "migration not finished after ${WAITED}s"
        return 1
    fi

    target_node=$(vmi_node)
    failed=$(oc get vmi "$TEST_VM_NAME" -n "$TEST_NS" -o jsonpath='{.status.migrationState.failed}')
    MIGRATION_METHOD=$(oc get vmi "$TEST_VM_NAME" -n "$TEST_NS" -o jsonpath='{.status.migrationMethod}')

    if [ "$failed" != "true" ] && [ "$target_node" != "$source_node" ]; then
        pass V04 "vm/$TEST_VM_NAME" "migrated $source_node -> $target_node in ${WAITED}s (started $started)"
    else
        fail V04 "vm/$TEST_VM_NAME" "migration failed=$failed, node $source_node -> $target_node"
        return 1
    fi
}

# V05
judge_migration_method() {
    local same_lun=$1      # yes / no

    if [ "$MIGRATION_METHOD" = "LiveMigration" ]; then
        pass V05 "vm/$TEST_VM_NAME" "method LiveMigration (shared storage, no disk copy)"
    elif [ "$MIGRATION_METHOD" = "BlockMigration" ] && [ "$same_lun" = "yes" ]; then
        warn V05 "vm/$TEST_VM_NAME" "method BlockMigration: a non-shared disk was copied (cloud-init=$TEST_VM_CLOUDINIT); root disk stayed on the same shared LUN (V07)"
    else
        fail V05 "vm/$TEST_VM_NAME" "method ${MIGRATION_METHOD:-unknown} and root disk LUN not confirmed the same on both nodes"
    fi
}


run_vm_phase() {
    start_phase vm

    if [ -z "$TEST_VM_DATASOURCE" ]; then
        manual V00 cluster "TEST_VM_DATASOURCE not set; VM test skipped"
        return
    fi

    find_vm_storage_class
    wait_for_old_test_namespace_to_go
    oc create ns "$TEST_NS" >/dev/null 2>&1

    test_vm_starts || return

    # V03 — disk path health on the source node
    local source_node source_wwid target_node
    source_node=$(vmi_node)
    check_device_multipath V03 "$source_node" $(vm_disk_device_number "$source_node")
    source_wwid=$LAST_WWID

    if [ "$PAUSE" = "yes" ]; then
        echo
        echo ">> VM $TEST_NS/$TEST_VM_NAME is on $source_node."
        echo ">> In another terminal:  virtctl console $TEST_VM_NAME -n $TEST_NS"
        if [ "$TEST_VM_CLOUDINIT" = "yes" ]; then
            echo ">> Login: $TEST_VM_USER / $TEST_VM_PASSWORD   (allow a minute for first boot; needs cloud-init in the image)"
        else
            echo ">> No login set (TEST_VM_CLOUDINIT=no)."
        fi
        echo ">> In the guest: lsblk -o NAME,SERIAL ; start dmesg -w and a dd loop."
        read -r -p ">> Press Enter to start the live migration " _
    fi

    if test_live_migration "$source_node"; then
        # V06, V07 — disk path health on the target node, same LUN
        target_node=$(vmi_node)
        check_device_multipath V06 "$target_node" $(vm_disk_device_number "$target_node")

        if [ -n "$source_wwid" ] && [ "$source_wwid" = "$LAST_WWID" ]; then
            pass V07 "vm/$TEST_VM_NAME" "same LUN on source and target: $source_wwid"
            judge_migration_method yes
        else
            fail V07 "vm/$TEST_VM_NAME" "LUN source=${source_wwid:-unknown} target=${LAST_WWID:-unknown}"
            judge_migration_method no
        fi
    fi

    oc get vmim -n "$TEST_NS" -o yaml > "$OUT/evidence/vm-migrations.yaml" 2>&1
    manual V90 "vm/$TEST_VM_NAME" "guest-side checks M02/M03 (disk serial, dd loop, dmesg) are manual"

    if [ "$KEEP" != "yes" ]; then
        oc delete ns "$TEST_NS" --wait=true >/dev/null
    fi
}
