#!/usr/bin/env bash
# lib/multipath.sh — prove a volume a pod/VM is using reaches the node through
# a healthy multipath map (used by the functional and vm phases: F04, V03, V06).
#
# How:
#   1. Inside the pod (or virt-launcher) we read the block device's major:minor
#      numbers with `stat`. They come back in hex, e.g. "fd 3".
#   2. On the node, /sys/dev/block/<major>:<minor>/dm/ tells us which
#      device-mapper device that is, and its uuid ("mpath-<wwid>" for multipath).
#   3. We list that map's paths and count how many are active/ready/running.


# Script run on the node. MAJOR and MINOR are filled in as decimal numbers.
# Prints:  MAP <name> <uuid>    then one line per path: <map> <dev> <dm> <checker> <device>
node_script_for_device() {
    local major=$1 minor=$2
    cat <<EOF
sysfs=/sys/dev/block/$major:$minor
map=\$(cat \$sysfs/dm/name 2>/dev/null)
uuid=\$(cat \$sysfs/dm/uuid 2>/dev/null)
echo "MAP \$map \$uuid"
if [ -n "\$map" ]; then
    multipathd show paths format '%m %d %t %T %o' | awk -v m="\$map" '\$1 == m'
fi
EOF
}


# check_device_multipath CHECK_ID NODE HEX_MAJOR HEX_MINOR
#
# Records PASS/FAIL/WARN and sets LAST_WWID (blank if it could not be resolved).
LAST_WWID=""

check_device_multipath() {
    local check_id=$1 node=$2 hex_major=$3 hex_minor=$4
    local output map uuid paths total healthy

    LAST_WWID=""

    if [ -z "$hex_major" ] || [ -z "$hex_minor" ]; then
        warn "$check_id" "$node" "could not read the device number from inside the pod"
        return
    fi

    output=$(run_on_node "$node" "$(node_script_for_device $((16#$hex_major)) $((16#$hex_minor)))" 2>/dev/null)

    read -r _ map uuid <<< "$(grep '^MAP' <<< "$output")"
    paths=$(grep -v '^MAP' <<< "$output")

    if [ -z "$map" ] || [[ "$uuid" != mpath-* ]]; then
        warn "$check_id" "$node" "device $hex_major:$hex_minor is not a multipath map (uuid: ${uuid:-none})"
        return
    fi

    LAST_WWID=${uuid#mpath-}
    total=$(count_lines "$paths")
    healthy=$(awk '$3 == "active" && $4 == "ready" && $5 == "running"' <<< "$paths" | grep -c .)

    if [ "$total" -ge "$EXPECT_PATHS_PER_MAP" ] && [ "$healthy" -eq "$total" ]; then
        pass "$check_id" "$node" "map $map, wwid $LAST_WWID, paths $healthy of $total healthy"
    else
        fail "$check_id" "$node" "map $map, wwid $LAST_WWID, only $healthy of $total paths healthy"
    fi
}
