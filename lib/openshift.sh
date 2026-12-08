#!/usr/bin/env bash
# lib/openshift.sh — small, named OpenShift queries so the checks read in plain words.


# ---------------------------------------------------------------------------
# Nodes
# ---------------------------------------------------------------------------

# Nodes that can host VMs (VIRT_NODE_SELECTOR), or the --nodes list if given.
list_vm_nodes() {
    if [ -n "$NODES_OVERRIDE" ]; then
        printf '%s\n' $NODES_OVERRIDE
        return
    fi
    oc get nodes -l "$VIRT_NODE_SELECTOR" \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
}

node_is_cordoned() {
    local node=$1
    [ "$(oc get node "$node" -o jsonpath='{.spec.unschedulable}')" = "true" ]
}


# ---------------------------------------------------------------------------
# Hitachi CSI driver and VM storage class (auto-detected if not in baseline.env)
# ---------------------------------------------------------------------------

find_hitachi_csi_driver() {
    if [ -n "$CSI_DRIVER" ]; then
        return
    fi
    CSI_DRIVER=$(oc get csidriver -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' \
                 | grep -iE 'hitachi|hspc' | head -1)
}

find_vm_storage_class() {
    if [ -n "$VM_STORAGE_CLASS" ]; then
        return
    fi
    VM_STORAGE_CLASS=$(oc get sc -o json | jq -r '
        .items[]
        | select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true")
        | .metadata.name' | head -1)
}

# Storage classes whose provisioner is the Hitachi driver, one per line.
list_hitachi_storage_classes() {
    oc get sc -o json | jq -r --arg driver "$CSI_DRIVER" '
        .items[] | select(.provisioner == $driver) | .metadata.name'
}


# ---------------------------------------------------------------------------
# Pods in the HSPC namespace
#
# load_hspc_pods fetches the pod list once; the pod_* helpers read from it.
# ---------------------------------------------------------------------------
HSPC_PODS_JSON='{"items":[]}'

load_hspc_pods() {
    HSPC_PODS_JSON=$(oc get pods -n "$CSI_NS" -o json)
}

hspc_pod_names() {
    jq -r '.items[].metadata.name' <<< "$HSPC_PODS_JSON"
}

pod_field() {   # pod_field POD JQ_EXPRESSION
    jq -r --arg pod "$1" ".items[] | select(.metadata.name == \$pod) | $2" <<< "$HSPC_PODS_JSON"
}

pod_phase()                { pod_field "$1" '.status.phase'; }
pod_node()                 { pod_field "$1" '.spec.nodeName'; }
pod_container_names()      { pod_field "$1" '.spec.containers[].name'; }
pod_restart_count()        { pod_field "$1" '[.status.containerStatuses[]?.restartCount] | add // 0'; }
pod_not_ready_containers() { pod_field "$1" '[.status.containerStatuses[]? | select(.ready | not) | .name] | join(",")'; }


# ---------------------------------------------------------------------------
# Test resources (functional and vm phases)
# ---------------------------------------------------------------------------

pvc_is_bound()          { [ "$(oc get pvc "$2" -n "$1" -o jsonpath='{.status.phase}')" = "Bound" ]; }
dv_has_succeeded()      { [ "$(oc get dv "$2" -n "$1" -o jsonpath='{.status.phase}')" = "Succeeded" ]; }
vmi_is_running()        { [ "$(oc get vmi "$2" -n "$1" -o jsonpath='{.status.phase}')" = "Running" ]; }
migration_is_finished() { [ "$(oc get vmi "$2" -n "$1" -o jsonpath='{.status.migrationState.completed}')" = "true" ]; }

pod_log_contains() {    # pod_log_contains NAMESPACE POD TEXT
    oc logs "$2" -n "$1" 2>/dev/null | grep -q "$3"
}

latest_event_for() {    # latest_event_for NAMESPACE OBJECT_NAME
    oc get events -n "$1" --field-selector "involvedObject.name=$2" \
        -o jsonpath='{.items[-1:].message}' 2>/dev/null
}
