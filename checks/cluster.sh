#!/usr/bin/env bash
# checks/cluster.sh - read-only OpenShift API checks (doc 6a, 6b, 6c, 6d, 7 prerequisites).
# Nothing here creates or changes anything (except C18 must-gather, only if MUSTGATHER_IMAGE is set).


# C00 - doc 2d
check_openshift_version() {
    local version
    version=$(oc get clusterversion version -o jsonpath='{.status.desired.version}')
    compare_to_baseline C00 cluster "OpenShift" "$version" "$EXPECT_OCP"
}

# C01 - doc 6a
check_hspc_operator() {
    local csv_list name version phase

    csv_list=$(oc get csv -n "$CSI_NS" -o json 2>/dev/null | jq -r '
        .items[]
        | select(.metadata.name | test("hspc|hitachi"; "i"))
        | "\(.metadata.name) \(.spec.version) \(.status.phase)"')

    if [ -z "$csv_list" ]; then
        fail C01 "$CSI_NS" "no Hitachi/HSPC operator (CSV) found"
        return
    fi

    while read -r name version phase; do
        if [ "$phase" = "Succeeded" ]; then
            pass C01 "$name" "phase Succeeded, version $version"
        else
            fail C01 "$name" "phase is $phase"
        fi

        if [ -n "$EXPECT_HSPC_VERSION" ]; then
            compare_to_baseline C01 "$name" "HSPC version" "$version" "$EXPECT_HSPC_VERSION"
        fi
    done <<< "$csv_list"
}

# C02 - doc 6a
check_pending_installplans() {
    local pending
    pending=$(oc get installplan -n "$CSI_NS" -o json 2>/dev/null | jq -r '
        [.items[] | select(.spec.approved == false) | .spec.clusterServiceVersionNames | join(",")]
        | join(" ")')

    if [ -z "$pending" ]; then
        pass C02 "$CSI_NS" "no unapproved InstallPlans"
    else
        info C02 "$CSI_NS" "unapproved InstallPlan(s) waiting: $pending"
    fi
}

# C03 - doc 6a, 6d
check_hspc_pods() {
    local pod phase node not_ready restarts

    for pod in $(hspc_pod_names); do
        phase=$(pod_phase "$pod")
        node=$(pod_node "$pod")
        not_ready=$(pod_not_ready_containers "$pod")
        restarts=$(pod_restart_count "$pod")

        if [ "$phase" = "Succeeded" ]; then
            pass C03 "$pod" "completed (job pod)"
        elif [ "$phase" != "Running" ]; then
            fail C03 "$pod" "phase is $phase on $node"
        elif [ -n "$not_ready" ]; then
            fail C03 "$pod" "containers not ready: $not_ready"
        elif [ "$restarts" -gt "$RESTART_WARN" ]; then
            warn C03 "$pod" "running, but $restarts restarts, on $node"
        else
            pass C03 "$pod" "running, $restarts restarts, on $node"
        fi
    done
}

# C04 - doc 6a
check_hspc_daemonsets() {
    local name desired ready updated

    for name in $(oc get ds -n "$CSI_NS" -o jsonpath='{.items[*].metadata.name}'); do
        desired=$(oc get ds "$name" -n "$CSI_NS" -o jsonpath='{.status.desiredNumberScheduled}')
        ready=$(oc get ds "$name" -n "$CSI_NS" -o jsonpath='{.status.numberReady}')
        updated=$(oc get ds "$name" -n "$CSI_NS" -o jsonpath='{.status.updatedNumberScheduled}')

        if [ "${ready:-0}" = "${desired:-0}" ] && [ "${updated:-0}" = "${desired:-0}" ]; then
            pass C04 "ds/$name" "${ready:-0} of ${desired:-0} ready, all updated"
        else
            fail C04 "ds/$name" "${ready:-0} of ${desired:-0} ready, ${updated:-0} updated"
        fi
    done
}

# C05 - doc 6a
check_hspc_deployments() {
    local name wanted available

    for name in $(oc get deploy -n "$CSI_NS" -o jsonpath='{.items[*].metadata.name}'); do
        wanted=$(oc get deploy "$name" -n "$CSI_NS" -o jsonpath='{.spec.replicas}')
        available=$(oc get deploy "$name" -n "$CSI_NS" -o jsonpath='{.status.availableReplicas}')

        if [ "${available:-0}" = "${wanted:-1}" ]; then
            pass C05 "deploy/$name" "${available:-0} of ${wanted:-1} available"
        else
            fail C05 "deploy/$name" "${available:-0} of ${wanted:-1} available"
        fi
    done
}

# C06, C07 - doc 6a
check_csi_driver_registered() {
    local node missing=""

    if [ -z "$CSI_DRIVER" ]; then
        fail C06 cluster "no Hitachi CSIDriver found (set CSI_DRIVER in baseline.env)"
        return
    fi
    pass C06 "$CSI_DRIVER" "CSIDriver present"

    for node in $(list_vm_nodes); do
        if ! oc get csinode "$node" -o jsonpath='{.spec.drivers[*].name}' 2>/dev/null | grep -qw "$CSI_DRIVER"; then
            missing="$missing $node"
        fi
    done

    if [ -z "$missing" ]; then
        pass C07 all-nodes "driver registered on every VM node"
    else
        fail C07 all-nodes "driver missing on:$missing"
    fi
}

# C08, C09 - doc 6b, 7d
check_storage_classes() {
    local storage_classes sc

    storage_classes=$(list_hitachi_storage_classes)
    if [ -z "$storage_classes" ]; then
        fail C08 cluster "no StorageClass uses $CSI_DRIVER"
        return
    fi

    for sc in $storage_classes; do
        # C08 - settings, for the record
        info C08 "sc/$sc" "$(oc get sc "$sc" -o json | jq -r '
            "reclaim=\(.reclaimPolicy), binding=\(.volumeBindingMode), expansion=\(.allowVolumeExpansion // false), " +
            "default=\(.metadata.annotations["storageclass.kubernetes.io/is-default-class"] // "false"), " +
            "virt-default=\(.metadata.annotations["storageclass.kubevirt.io/is-default-virt-class"] // "false")"')"

        # C09 - live migration needs RWX; VM disks should be Block
        if storageprofile_offers_rwx_block "$sc"; then
            pass C09 "storageprofile/$sc" "offers RWX + Block (VM disks can live-migrate)"
        elif [ "$sc" = "$VM_STORAGE_CLASS" ]; then
            fail C09 "storageprofile/$sc" "VM storage class does NOT offer RWX + Block"
        else
            info C09 "storageprofile/$sc" "does not offer RWX + Block"
        fi
    done

    if [ -n "$VM_STORAGE_CLASS" ] && ! is_in_list "$VM_STORAGE_CLASS" "$storage_classes"; then
        warn C09 "sc/$VM_STORAGE_CLASS" "VM storage class is not provisioned by $CSI_DRIVER"
    fi
}

storageprofile_offers_rwx_block() {
    oc get storageprofile "$1" -o json 2>/dev/null | jq -e '
        .status.claimPropertySets[]?
        | select((.accessModes | index("ReadWriteMany")) and .volumeMode == "Block")' >/dev/null
}

# C10 - doc 6b
check_snapshot_class() {
    local classes
    classes=$(oc get volumesnapshotclass -o json 2>/dev/null | jq -r --arg driver "$CSI_DRIVER" '
        [.items[] | select(.driver == $driver) | .metadata.name] | join(",")')

    if [ -n "$classes" ]; then
        pass C10 cluster "VolumeSnapshotClass: $classes"
    else
        warn C10 cluster "no VolumeSnapshotClass for $CSI_DRIVER"
    fi
}

# C11 - doc 6c
check_pvcs_bound() {
    local sc_list not_bound total
    sc_list=$(list_hitachi_storage_classes | jq -R . | jq -s .)     # as a JSON array

    total=$(oc get pvc -A -o json | jq --argjson scs "$sc_list" '
        [.items[] | select(.spec.storageClassName as $c | $scs | index($c))] | length')

    not_bound=$(oc get pvc -A -o json | jq -r --argjson scs "$sc_list" '
        .items[]
        | select(.spec.storageClassName as $c | $scs | index($c))
        | select(.status.phase != "Bound")
        | "\(.metadata.namespace)/\(.metadata.name)=\(.status.phase)"' | xargs)

    if [ -z "$not_bound" ]; then
        pass C11 cluster "all $total Hitachi PVCs are Bound"
    else
        warn C11 cluster "not Bound: $not_bound"
    fi
}

# C12 - doc 6c
check_pvs_healthy() {
    local problems
    problems=$(oc get pv -o json | jq -r --arg driver "$CSI_DRIVER" '
        .items[]
        | select(.spec.csi.driver == $driver)
        | select(.status.phase != "Bound")
        | "\(.metadata.name)=\(.status.phase)"' | xargs)

    if [ -z "$problems" ]; then
        pass C12 cluster "no Released/Failed Hitachi PVs"
    else
        warn C12 cluster "PVs not Bound: $problems"
    fi
}

# C13 - doc 6c
#   Attach/detach error with the PV still present  -> FAIL (real problem)
#   Error because the PV no longer exists          -> WARN (orphaned VolumeAttachment to clean up)
check_volume_attachments() {
    local attachments va node pv message problems=0

    attachments=$(oc get volumeattachment -o json | jq -r --arg driver "$CSI_DRIVER" '
        .items[]
        | select(.spec.attacher == $driver)
        | select(.status.attachError or .status.detachError)
        | .metadata.name')

    for va in $attachments; do
        node=$(oc get volumeattachment "$va" -o jsonpath='{.spec.nodeName}')
        pv=$(oc get volumeattachment "$va" -o jsonpath='{.spec.source.persistentVolumeName}')
        message=$(oc get volumeattachment "$va" -o json | jq -r '(.status.attachError // .status.detachError).message')
        problems=$((problems + 1))

        if oc get pv "$pv" >/dev/null 2>&1; then
            fail C13 "$va" "node $node, PV $pv: $message"
        else
            warn C13 "$va" "orphaned: PV $pv no longer exists (node $node)"
        fi
    done

    if [ "$problems" -eq 0 ]; then
        pass C13 cluster "no VolumeAttachment attach/detach errors"
    fi
}

# C14 - doc 6a
check_hspc_events() {
    local events_file="$OUT/evidence/cluster/events-$CSI_NS.txt"
    local warnings

    oc get events -n "$CSI_NS" --sort-by=.lastTimestamp > "$events_file" 2>&1
    warnings=$(grep -c ' Warning ' "$events_file")

    if [ "$warnings" -eq 0 ]; then
        pass C14 "$CSI_NS" "no Warning events"
    else
        warn C14 "$CSI_NS" "$warnings Warning events (see evidence/cluster/events-$CSI_NS.txt)"
    fi
}

# C15 - doc 6d   (logs saved for every pod and every container)
check_hspc_logs() {
    local log_dir="$OUT/evidence/cluster/logs"
    local pod container log_file errors total=0

    mkdir -p "$log_dir"

    for pod in $(hspc_pod_names); do
        for container in $(pod_container_names "$pod"); do
            log_file="$log_dir/$pod.$container.log"
            oc logs -n "$CSI_NS" "$pod" -c "$container" --tail="$LOG_TAIL" > "$log_file" 2>&1

            errors=$(grep -ciE "$LOG_ERROR_REGEX" "$log_file")
            total=$((total + errors))
            if [ "$errors" -gt 0 ]; then
                info C15 "$pod/$container" "$errors error-like lines in the last $LOG_TAIL"
            fi
        done
    done

    if [ "$total" -eq 0 ]; then
        pass C15 "$CSI_NS" "no error-like lines in container logs (last $LOG_TAIL lines each)"
    fi
}

# C16 - doc 7a, 7d
check_vm_eviction_strategy() {
    local cluster_default not_live_migrate

    cluster_default=$(oc get hyperconverged -n openshift-cnv -o jsonpath='{.items[0].spec.evictionStrategy}' 2>/dev/null)
    info C16 hyperconverged "cluster default evictionStrategy = ${cluster_default:-not set}"

    # A VM's own setting wins; otherwise the cluster default applies.
    not_live_migrate=$(oc get vm -A -o json 2>/dev/null | jq -r --arg default "$cluster_default" '
        .items[]
        | ((.spec.template.spec.evictionStrategy // $default) // "unset") as $strategy
        | select($strategy != "LiveMigrate")
        | "\(.metadata.namespace)/\(.metadata.name)=\($strategy)"' | xargs)

    if [ -z "$not_live_migrate" ]; then
        pass C16 cluster "every VM resolves to evictionStrategy LiveMigrate"
    else
        warn C16 cluster "not LiveMigrate: $not_live_migrate"
    fi
}

# C17 - doc 7d
check_vms_live_migratable() {
    local not_migratable
    not_migratable=$(oc get vmi -A -o json 2>/dev/null | jq -r '
        .items[]
        | select(any(.status.conditions[]?; .type == "LiveMigratable" and .status == "False"))
        | "\(.metadata.namespace)/\(.metadata.name) (\([.status.conditions[] | select(.type == "LiveMigratable") | .reason] | join(",")))"' | xargs)

    if [ -z "$not_migratable" ]; then
        pass C17 cluster "all running VMs are live-migratable"
    else
        warn C17 cluster "not live-migratable: $not_migratable"
    fi
}

# C18 - doc 6d (optional)
collect_must_gather() {
    local dir="$OUT/evidence/cluster"

    if [ -z "$MUSTGATHER_IMAGE" ]; then
        manual C18 cluster "HSPC must-gather not collected (MUSTGATHER_IMAGE not set)"
        return
    fi

    if oc adm must-gather --image="$MUSTGATHER_IMAGE" --dest-dir="$dir/must-gather" > "$dir/must-gather.log" 2>&1; then
        pass C18 cluster "HSPC must-gather collected"
    else
        warn C18 cluster "must-gather failed (see evidence/cluster/must-gather.log)"
    fi
}

# Raw output of the commands listed in the original document, kept as evidence.
save_cluster_evidence() {
    local dir="$OUT/evidence/cluster"
    oc get csv -A 2>/dev/null | grep -iE 'hitachi|hspc'    > "$dir/csv.txt"
    oc get sub,installplan -n "$CSI_NS" -o wide            > "$dir/sub-installplan.txt" 2>&1
    oc get pods,ds,deploy -n "$CSI_NS" -o wide             > "$dir/hspc-workloads.txt" 2>&1
    oc get csidriver -o yaml                               > "$dir/csidriver.yaml" 2>&1
    oc get csinode -o wide                                 > "$dir/csinode.txt" 2>&1
    oc get sc -o yaml                                      > "$dir/storageclass.yaml" 2>&1
    oc get storageprofile -o yaml                          > "$dir/storageprofile.yaml" 2>&1
    oc get volumesnapshotclass -o yaml                     > "$dir/volumesnapshotclass.yaml" 2>&1
    oc get pvc -A -o wide                                  > "$dir/pvc.txt" 2>&1
    oc get volumeattachment                                > "$dir/volumeattachment.txt" 2>&1
}


run_cluster_phase() {
    start_phase cluster
    mkdir -p "$OUT/evidence/cluster"

    find_hitachi_csi_driver
    find_vm_storage_class
    load_hspc_pods

    check_openshift_version
    check_hspc_operator
    check_pending_installplans
    check_hspc_pods
    check_hspc_daemonsets
    check_hspc_deployments
    check_csi_driver_registered
    check_storage_classes
    check_snapshot_class
    check_pvcs_bound
    check_pvs_healthy
    check_volume_attachments
    check_hspc_events
    check_hspc_logs
    check_vm_eviction_strategy
    check_vms_live_migratable
    collect_must_gather
    save_cluster_evidence
}
