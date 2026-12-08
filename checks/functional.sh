#!/usr/bin/env bash
# checks/functional.sh — CREATES test resources in TEST_NS (doc 6c, 6e, 7a, 7c).
#
#   F01–F02  Filesystem PVC + pod: bind, mount, 64 MiB write/read checksum
#   F03–F05  RWX Block PVC attached to a pod on every VM node at once;
#            each node's device must be a healthy multipath map, same LUN everywhere
#   F06      Blank DataVolume (the CDI path VM disks use)
#   F99      Delete the test namespace (unless --keep)


# ---------------------------------------------------------------------------
# Manifests
# ---------------------------------------------------------------------------

manifest_filesystem_test() {
    # The pod writes 64 MiB of random data with direct I/O, reads it back,
    # compares checksums, then prints RW_OK or RW_MISMATCH and sleeps.
    cat <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: hc-fs
spec:
  accessModes: [ReadWriteOnce]
  volumeMode: Filesystem
  storageClassName: $VM_STORAGE_CLASS
  resources: {requests: {storage: $TEST_SIZE}}
---
apiVersion: v1
kind: Pod
metadata:
  name: hc-fs
spec:
  restartPolicy: Never
  containers:
  - name: test
    image: $TEST_IMAGE
    command:
    - sh
    - -c
    - |
      head -c 67108864 /dev/urandom > /tmp/source
      dd if=/tmp/source of=/data/testfile bs=1M oflag=direct status=none
      before=\$(sha256sum < /tmp/source)
      after=\$(dd if=/data/testfile bs=1M iflag=direct status=none | sha256sum)
      if [ "\$before" = "\$after" ]; then echo RW_OK; else echo RW_MISMATCH; fi
      sleep 3600
    volumeMounts: [{name: data, mountPath: /data}]
  volumes:
  - name: data
    persistentVolumeClaim: {claimName: hc-fs}
EOF
}

manifest_shared_block_pvc() {
    cat <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: hc-rwx
spec:
  accessModes: [ReadWriteMany]
  volumeMode: Block
  storageClassName: $VM_STORAGE_CLASS
  resources: {requests: {storage: $TEST_SIZE}}
EOF
}

manifest_pinned_pod() {
    # Pinned to one node. Prints the device's major:minor ("DEV fd 3"),
    # then reads 64 MiB with direct I/O and prints READ_OK or READ_FAIL.
    local node=$1
    cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: hc-pin-$node
  labels: {app: hc-pin}
spec:
  restartPolicy: Never
  nodeSelector: {kubernetes.io/hostname: $node}
  containers:
  - name: test
    image: $TEST_IMAGE
    command:
    - sh
    - -c
    - |
      echo "DEV \$(stat -L -c '%t %T' /dev/xvda)"
      if dd if=/dev/xvda of=/dev/null bs=1M count=64 iflag=direct status=none; then echo READ_OK; else echo READ_FAIL; fi
      sleep 3600
    volumeDevices: [{name: data, devicePath: /dev/xvda}]
  volumes:
  - name: data
    persistentVolumeClaim: {claimName: hc-rwx}
EOF
}

manifest_blank_datavolume() {
    cat <<EOF
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: hc-dv
  annotations: {cdi.kubevirt.io/storage.bind.immediate.requested: "true"}
spec:
  source: {blank: {}}
  storage:
    storageClassName: $VM_STORAGE_CLASS
    resources: {requests: {storage: $TEST_SIZE}}
EOF
}


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

# F01, F02 — doc 6c, 6e
test_filesystem_volume() {
    local ns=$TEST_NS

    manifest_filesystem_test | oc apply -n "$ns" -f - >/dev/null

    if ! wait_until "$BIND_TIMEOUT" pvc_is_bound "$ns" hc-fs; then
        fail F01 pvc/hc-fs "not Bound after ${WAITED}s: $(latest_event_for "$ns" hc-fs)"
        return
    fi
    pass F01 pvc/hc-fs "Bound in ${WAITED}s (storage class $VM_STORAGE_CLASS)"

    if ! wait_until "$BIND_TIMEOUT" pod_log_contains "$ns" hc-fs RW_; then
        fail F02 pod/hc-fs "pod not running after ${WAITED}s: $(latest_event_for "$ns" hc-fs)"
        return
    fi

    local node
    node=$(oc get pod hc-fs -n "$ns" -o jsonpath='{.spec.nodeName}')
    if pod_log_contains "$ns" hc-fs RW_OK; then
        pass F02 pod/hc-fs "mounted on $node, 64 MiB write/read checksum OK (${WAITED}s)"
    else
        fail F02 pod/hc-fs "mounted on $node, but write/read checksum did NOT match"
    fi
}

# F03, F04, F05 — doc 6c, 6e, 7c
test_shared_block_volume_on_every_node() {
    local ns=$TEST_NS
    local node nodes_tested=() wwids=""

    manifest_shared_block_pvc | oc apply -n "$ns" -f - >/dev/null

    # Start one pinned pod per node, all at once (RWX = multi-attach).
    for node in $(list_vm_nodes); do
        if node_is_cordoned "$node"; then
            info F03 "$node" "skipped: node is cordoned"
            continue
        fi
        manifest_pinned_pod "$node" | oc apply -n "$ns" -f - >/dev/null
        nodes_tested+=("$node")
    done

    # Check each pod, then check the device on its node.
    for node in "${nodes_tested[@]}"; do
        local pod="hc-pin-$node"

        if ! wait_until "$BIND_TIMEOUT" pod_log_contains "$ns" "$pod" READ_; then
            fail F03 "$node" "pod not running after ${WAITED}s: $(latest_event_for "$ns" "$pod")"
            continue
        fi

        if pod_log_contains "$ns" "$pod" READ_OK; then
            pass F03 "$node" "RWX block volume attached, direct read OK (${WAITED}s)"
        else
            fail F03 "$node" "attached, but direct read FAILED"
        fi

        local hex_major hex_minor
        read -r _ hex_major hex_minor <<< "$(oc logs "$pod" -n "$ns" | grep '^DEV')"
        check_device_multipath F04 "$node" "$hex_major" "$hex_minor"
        wwids="$wwids $LAST_WWID"
    done

    # F05 — every node should see the same LUN
    local distinct
    distinct=$(printf '%s\n' $wwids | sort -u)
    if [ "$(count_lines "$distinct")" -eq 1 ]; then
        pass F05 all-nodes "same LUN on every node tested: $distinct"
    else
        fail F05 all-nodes "LUN differs or missing across nodes: $(xargs <<< "$distinct")"
    fi
}

# F06 — doc 7a
test_blank_datavolume() {
    local ns=$TEST_NS

    manifest_blank_datavolume | oc apply -n "$ns" -f - >/dev/null

    if wait_until "$BIND_TIMEOUT" dv_has_succeeded "$ns" hc-dv; then
        pass F06 dv/hc-dv "Succeeded in ${WAITED}s; PVC $(oc get pvc hc-dv -n "$ns" -o jsonpath='{.spec.accessModes} {.spec.volumeMode}')"
    else
        fail F06 dv/hc-dv "phase $(oc get dv hc-dv -n "$ns" -o jsonpath='{.status.phase}') after ${WAITED}s"
    fi
}

# F99
clean_up_test_namespace() {
    oc get events -n "$TEST_NS" --sort-by=.lastTimestamp > "$OUT/evidence/functional-events.txt" 2>&1

    if [ "$KEEP" = "yes" ]; then
        info F99 "$TEST_NS" "test namespace kept (--keep)"
    else
        oc delete ns "$TEST_NS" --wait=true >/dev/null
        info F99 "$TEST_NS" "test namespace deleted"
    fi
}


run_functional_phase() {
    start_phase functional

    if [ -z "$TEST_IMAGE" ]; then
        fail F00 cluster "TEST_IMAGE is not set (needs a mirrored image with sh, dd, stat, head, sha256sum)"
        return
    fi

    find_hitachi_csi_driver
    find_vm_storage_class

    oc create ns "$TEST_NS" >/dev/null 2>&1
    oc label ns "$TEST_NS" app=storage-healthcheck --overwrite >/dev/null

    test_filesystem_volume
    test_shared_block_volume_on_every_node
    test_blank_datavolume
    clean_up_test_namespace
}
