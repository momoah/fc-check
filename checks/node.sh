#!/usr/bin/env bash
# checks/node.sh - host-level checks on every VM node (doc 2b, 2d, 2e, 5a-5e).
#
# How it works:
#   1. lib/node-probe.sh is run on each node through `oc debug` (read-only).
#      Its output is saved as evidence/nodes/<node>.probe
#   2. Each saved probe file is checked here, then all nodes are compared.
#
# Because the probe files are kept, `--phases node-eval` can re-check them
# against a changed baseline.env without touching the cluster.


# ---------------------------------------------------------------------------
# Reading a probe file
#
# Probe lines look like:
#   K <key> <value>          a single value, e.g. "K kernel 5.14.0-..."
#   H <host> <driver> <fw> <model> <state> <wwpn> <speed> <fabric>    one per FC port
#   M <map> <wwid> <vendor>  one per multipath map
#   P <map> <dev> <dm state> <checker state> <device state>  one per path
#   R <rport> <state> <dev_loss_tmo> <fast_io_fail_tmo> <luns> <array port wwpn>   one per target port
#   O <sdX>                  a SCSI device in 'offline' state
#   D <dev> <critical_warning> <media errors> <% used> <% spare> <% spare threshold>
#     <model> <serial> <slot> <pci address>                         one per local NVMe disk
# ---------------------------------------------------------------------------

probe_value() {     # probe_value FILE KEY  -> the value of "K KEY value"
    local file=$1 key=$2
    awk -v key="$key" '$1 == "K" && $2 == key { $1 = ""; $2 = ""; sub(/^ +/, ""); print; exit }' "$file"
}

probe_lines() {     # probe_lines FILE TYPE  -> matching lines, without the type letter
    local file=$1 type=$2
    awk -v type="$type" '$1 == type { $1 = ""; sub(/^ /, ""); print }' "$file"
}

# Prints "<map> <total paths> <healthy paths>" for each Hitachi map.
# A path is healthy when: dm state = active, checker = ready, device = running.
hitachi_map_health() {
    local file=$1
    awk '
        $1 == "M" && toupper($4) ~ /^HITACHI/ { hitachi[$2] = 1 }
        $1 == "P" {
            total[$2]++
            if ($4 == "active" && $5 == "ready" && $6 == "running") healthy[$2]++
        }
        END { for (map in hitachi) print map, total[map] + 0, healthy[map] + 0 }
    ' "$file"
}

# Saves the RAW_BEGIN ... RAW_END sections of a probe as separate evidence files.
save_raw_evidence() {
    local file=$1 prefix=$2
    awk -v prefix="$prefix" '
        /^RAW_BEGIN/ { out = prefix "." $2 ".txt"; next }
        /^RAW_END/   { out = ""; next }
        out != ""    { print > out }
    ' "$file"
}


# ---------------------------------------------------------------------------
# Individual node checks.  Each takes: NODE PROBE_FILE
# ---------------------------------------------------------------------------

# N01, N02 - doc 2d
check_os_versions() {
    local node=$1 file=$2
    compare_to_baseline N01 "$node" "kernel" "$(probe_value "$file" kernel)"     "$EXPECT_KERNEL"
    compare_to_baseline N02 "$node" "rhcos"  "$(probe_value "$file" os_version)" "$EXPECT_OS_VERSION"
}

# N03, N04 - doc 2b
check_lpfc_driver() {
    local node=$1 file=$2

    if [ "$(probe_value "$file" lpfc_loaded)" = "yes" ]; then
        pass N03 "$node" "lpfc module loaded"
    else
        fail N03 "$node" "lpfc module NOT loaded"
    fi

    compare_to_baseline N04 "$node" "lpfc version" "$(probe_value "$file" lpfc_version)" "$EXPECT_LPFC_VERSION"
}

# N05 - doc 2b, 5a
check_hba_present() {
    local node=$1 file=$2
    local count
    count=$(probe_value "$file" emulex_fc_pci_functions)
    count=${count:-0}

    if [ "$count" -eq 0 ]; then
        fail N05 "$node" "no Emulex (0x10df) FC PCI functions found"
    elif [ -n "$EXPECT_HBA_PORTS" ] && [ "$count" -ne "$EXPECT_HBA_PORTS" ]; then
        warn N05 "$node" "$count Emulex FC functions, expected $EXPECT_HBA_PORTS"
    else
        pass N05 "$node" "$count Emulex FC functions"
    fi
}

# N06, N07 - doc 2b, 5a   (one result per FC port)
check_hba_ports() {
    local node=$1 file=$2
    local host driver firmware model state wwpn speed

    while read -r host driver firmware model state wwpn speed _fabric; do
        local target="$node/$host"

        if [ "$driver" != "lpfc" ]; then
            info N06 "$target" "not an lpfc port (driver: $driver)"
            continue
        fi

        # N06 firmware and model
        if [ -n "$ALLOWED_FW" ] && ! is_in_list "$firmware" "$ALLOWED_FW"; then
            warn N06 "$target" "firmware $firmware not in approved list [$ALLOWED_FW] ($model)"
        elif [ -n "$ALLOWED_MODELS" ] && ! is_in_list "$model" "$ALLOWED_MODELS"; then
            warn N06 "$target" "model $model not in approved list [$ALLOWED_MODELS] (firmware $firmware)"
        else
            pass N06 "$target" "firmware $firmware, model $model"
        fi

        # N07 link state
        if [ "$state" = "Online" ]; then
            pass N07 "$target" "port Online, $wwpn, $speed"
        else
            fail N07 "$target" "port state is $state ($wwpn)"
        fi
    done < <(probe_lines "$file" H)
}

# N08 - doc 2e, 5c
check_multipathd_service() {
    local node=$1 file=$2
    local enabled active
    enabled=$(probe_value "$file" multipathd_enabled)
    active=$(probe_value "$file" multipathd_active)

    if [ "$enabled" = "enabled" ] && [ "$active" = "active" ]; then
        pass N08 "$node" "multipathd enabled and active"
    else
        fail N08 "$node" "multipathd enabled=$enabled active=$active"
    fi
}

# N09 - doc 2e, 5e
check_multipath_conf() {
    local node=$1 file=$2
    local hash
    hash=$(probe_value "$file" multipath_conf_sha)

    if [ "$hash" = "missing" ]; then
        fail N09 "$node" "/etc/multipath.conf is missing"
    elif [ -z "$MULTIPATH_CONF_SHA" ]; then
        info N09 "$node" "multipath.conf hash ${hash:0:12} (no approved hash set; see X05)"
    elif [ "$hash" = "$MULTIPATH_CONF_SHA" ]; then
        pass N09 "$node" "multipath.conf matches the approved file"
    else
        fail N09 "$node" "multipath.conf differs from the approved file (hash ${hash:0:12})"
    fi
}

# N10 - doc 5b, 5c, 5d
check_hitachi_paths() {
    local node=$1 file=$2
    local map total healthy
    local maps_ok=0 maps_bad=0

    while read -r map total healthy; do
        if [ "$total" -lt "$EXPECT_PATHS_PER_MAP" ] || [ "$healthy" -lt "$total" ]; then
            fail N10 "$node/$map" "healthy paths $healthy of $total (expected $EXPECT_PATHS_PER_MAP)"
            maps_bad=$((maps_bad + 1))
        else
            maps_ok=$((maps_ok + 1))
        fi
    done < <(hitachi_map_health "$file")

    if [ $((maps_ok + maps_bad)) -eq 0 ]; then
        info N10 "$node" "no Hitachi multipath maps (no volumes attached to this node)"
    elif [ "$maps_bad" -eq 0 ]; then
        pass N10 "$node" "$maps_ok Hitachi maps, all paths active/ready/running"
    fi
}

# N11 - doc 5d
check_no_offline_devices() {
    local node=$1 file=$2
    local offline
    offline=$(probe_lines "$file" O | xargs)

    if [ -z "$offline" ]; then
        pass N11 "$node" "no SCSI devices offline"
    else
        fail N11 "$node" "SCSI devices offline: $offline"
    fi
}

# Records an HBA port that should get a LIP (forced fabric re-login), for the report's
# "Run a LIP" table. One line per node/port: NODE<TAB>hostN<TAB>reason
note_lip_candidate() {
    local node=$1 host=$2 reason=$3
    printf '%s\t%s\t%s\n' "$node" "$host" "$reason" >> "$OUT/evidence/lip-candidates.tsv"
}

# True if a baseline timeout is set and the port's value differs from it.
timeouts_differ_from_baseline() {
    local dev_loss=$1 fast_io=$2
    if [ -n "$EXPECT_DEV_LOSS_TMO" ] && [ "$dev_loss" != "$EXPECT_DEV_LOSS_TMO" ]; then
        return 0
    fi
    if [ -n "$EXPECT_FAST_IO_FAIL_TMO" ] && [ "$fast_io" != "$EXPECT_FAST_IO_FAIL_TMO" ]; then
        return 0
    fi
    return 1
}

# N12 - doc 2e
#   multipathd applies the timeouts only to ports that carry LUNs it manages,
#   so a port with no LUNs on this node keeps driver defaults: INFO, not WARN.
#   (Probes saved before this change have no LUN count: timeouts are checked as before.)
check_target_ports() {
    local node=$1 file=$2
    local rport state dev_loss fast_io luns wwpn
    local count=0 problems=0

    while read -r rport state dev_loss fast_io luns wwpn; do
        count=$((count + 1))

        if [ "$state" != "Online" ]; then
            local lip_host
            lip_host="host$(echo "$rport" | sed -E 's/^rport-([0-9]+):.*/\1/')"
            fail N12 "$node/$rport" "target port state is $state - run a LIP on $lip_host, then re-check (see report section 'Run a LIP')"
            note_lip_candidate "$node" "$lip_host" "array port $wwpn is $state"
            problems=$((problems + 1))
        elif [ "$luns" = "0" ]; then
            info N12 "$node/$rport" "no LUNs behind this port on this node (timeouts $dev_loss / $fast_io not applied, normal)"
        elif timeouts_differ_from_baseline "$dev_loss" "$fast_io"; then
            warn N12 "$node/$rport" "dev_loss_tmo=$dev_loss fast_io_fail_tmo=$fast_io (expected $EXPECT_DEV_LOSS_TMO / $EXPECT_FAST_IO_FAIL_TMO)"
            problems=$((problems + 1))
        fi
    done < <(probe_lines "$file" R)

    if [ "$count" -eq 0 ]; then
        fail N12 "$node" "no FC target ports visible"
    elif [ "$problems" -eq 0 ]; then
        pass N12 "$node" "$count target ports Online; timeouts $EXPECT_DEV_LOSS_TMO / $EXPECT_FAST_IO_FAIL_TMO on every port with LUNs"
    fi
}

# N13
check_kernel_log() {
    local node=$1 file=$2
    local errors
    errors=$(probe_value "$file" klog_storage_errors)

    if [ "${errors:-0}" -eq 0 ]; then
        pass N13 "$node" "no storage errors in kernel log since boot"
    else
        warn N13 "$node" "$errors storage-related kernel log lines since boot (see 'E' lines in evidence/nodes/$node.probe)"
    fi
}

# ---------------------------------------------------------------------------
# N15 - local NVMe disk health (nvme smart-log)
#
#   critical_warning != 0      FAIL   the drive itself reports a failure condition
#   media_errors > 0          WARN   unrecoverable data integrity errors recorded
#   SMART log unreadable      WARN
# Wear and spare values are collected into evidence/local-nvme.tsv but not judged.
# ---------------------------------------------------------------------------

# Names for the critical_warning bits (NVMe SMART / Health log).
nvme_warning_names() {
    local value=$(( $1 ))
    local names=""
    (( value & 1 ))  && names="$names spare-below-threshold"
    (( value & 2 ))  && names="$names temperature"
    (( value & 4 ))  && names="$names reliability-degraded"
    (( value & 8 ))  && names="$names read-only"
    (( value & 16 )) && names="$names backup-device-failed"
    (( value & 32 )) && names="$names pmr-read-only"
    echo "${names# }" | tr ' ' ','
}

# One health word per disk: OK, or the problems found, comma-separated.
nvme_disk_health() {    # crit media
    local crit=$1 media=$2
    local problems=""

    if [ "$crit" = "?" ] || [ "$media" = "?" ]; then
        echo "unreadable"; return
    fi
    [ $(( crit )) -ne 0 ]  && problems="$problems,$(nvme_warning_names "$crit")"
    [ "$media" != "0" ]    && problems="$problems,media-errors"

    if [ -z "$problems" ]; then echo "OK"; else echo "${problems#,}"; fi
}

check_local_nvme_disks() {
    local node=$1 file=$2
    local line dev crit media used spare spare_thr model serial slot pci health
    local disks=0 problems=0

    if [ "$(probe_value "$file" nvme_cli)" != "yes" ]; then
        info N15 "$node" "local NVMe not checked (nvme-cli not found, or probe from an older version)"
        return
    fi

    while read -r line; do
        set -- $line
        if [ $# -lt 10 ]; then      # probe from before this change: media errors only
            dev=$1 crit=0 media=$2 used="?" spare="?" spare_thr="?" model=$3 serial=$4 slot=$5 pci=$6
        else
            dev=$1 crit=$2 media=$3 used=$4 spare=$5 spare_thr=$6 model=$7 serial=$8 slot=$9 pci=${10}
        fi
        disks=$((disks + 1))
        health=$(nvme_disk_health "$crit" "$media")
        local where="model $model, serial $serial, slot $slot, $pci"

        if [ "$health" = "OK" ]; then
            continue
        elif [ "$health" = "unreadable" ]; then
            warn N15 "$node/$dev" "could not read SMART log ($where)"
        elif [ $(( crit )) -ne 0 ]; then
            fail N15 "$node/$dev" "critical_warning $crit: $health ($where)"
        else
            warn N15 "$node/$dev" "$media media errors ($where)"
        fi
        problems=$((problems + 1))
    done < <(probe_lines "$file" D)

    if [ "$disks" -eq 0 ]; then
        info N15 "$node" "no local NVMe disks found"
    elif [ "$problems" -eq 0 ]; then
        pass N15 "$node" "$disks local NVMe disks: critical_warning 0, media errors 0"
    fi
}

# Writes evidence/local-nvme.tsv: every local NVMe disk on every node.
save_local_nvme_inventory() {
    local dir=$1
    local out="$OUT/evidence/local-nvme.tsv"
    local file node line dev crit media used spare spare_thr model serial slot pci

    printf 'NODE\tDEVICE\tHEALTH\tCRITICAL_WARNING\tMEDIA_ERRORS\tWEAR_%%\tSPARE_%%\tSPARE_THRESHOLD_%%\tMODEL\tSERIAL\tSLOT\tPCI_ADDRESS\n' > "$out"
    for file in "$dir"/*.probe; do
        [ -e "$file" ] || continue
        node=$(basename "$file" .probe)
        while read -r line; do
            set -- $line
            if [ $# -lt 10 ]; then
                dev=$1 crit=0 media=$2 used="?" spare="?" spare_thr="?" model=$3 serial=$4 slot=$5 pci=$6
            else
                dev=$1 crit=$2 media=$3 used=$4 spare=$5 spare_thr=$6 model=$7 serial=$8 slot=$9 pci=${10}
            fi
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$node" "$dev" "$(nvme_disk_health "$crit" "$media")" "$crit" "$media" "$used" \
                "$spare" "$spare_thr" "${model//_/ }" "$serial" "$slot" "$pci" >> "$out"
        done < <(probe_lines "$file" D)
    done
}

# N14 - doc 5b (information only: LUN counts differ per node by design)
report_lun_counts() {
    local node=$1 file=$2
    local maps uptime_hours
    maps=$(hitachi_map_health "$file" | grep -c .)
    local uptime_s; uptime_s=$(probe_value "$file" uptime_s)
    uptime_hours=$(( ${uptime_s:-0} / 3600 ))

    info N14 "$node" "Hitachi SCSI devices=$(probe_value "$file" hitachi_scsi_devices), maps=$maps, wwids=$(probe_value "$file" wwids_entries), uptime=${uptime_hours}h"
}


# ---------------------------------------------------------------------------
# Cross-node consistency (doc 5e)
# ---------------------------------------------------------------------------

# check_same_on_all_nodes CHECK_ID KEY DIR
check_same_on_all_nodes() {
    local check_id=$1 key=$2 dir=$3
    local file values distinct

    values=$(for file in "$dir"/*.probe; do probe_value "$file" "$key"; done | grep . | sort | uniq -c)
    distinct=$(count_lines "$values")

    if [ "$distinct" -le 1 ]; then
        pass "$check_id" all-nodes "$key identical: $(awk '{print substr($2, 1, 40)}' <<< "$values")"
    else
        fail "$check_id" all-nodes "$key differs: $(awk '{printf "%s node(s) %s; ", $1, substr($2, 1, 16)}' <<< "$values")"
    fi
}

check_firmware_consistency() {
    local dir=$1
    local combos distinct

    combos=$(cat "$dir"/*.probe | awk '$1 == "H" && $3 == "lpfc" { print $4, $5 }' | sort | uniq -c)
    distinct=$(count_lines "$combos")

    if [ "$distinct" -le 1 ]; then
        pass X04 all-nodes "one firmware/model combination: $(xargs <<< "$combos")"
    else
        warn X04 all-nodes "mixed firmware/model across ports: $(awk '{printf "%s port(s) %s %s; ", $1, $2, $3}' <<< "$combos")"
    fi
}

# X07 - every node must see the same array target ports (zoning).
# A node missing a port can't use any volume the array presents on that port.
# For each missing port it names the HBA port to LIP first, and the zone to check if a LIP
# doesn't bring the port back: this node's HBA port <-> that array port.
#
# Which HBA port belongs in the zone is worked out by fabric: on a node that does see
# the array port, note the fabric (fc_host fabric_name) of the HBA port that sees it,
# then pick this node's HBA port on the same fabric. If fabric names aren't available,
# fall back to the same host number (e.g. host14 <-> host14).

# All "node host array_wwpn" triples from R lines (host number taken from rport-14:0-5).
array_port_table() {
    local dir=$1 file node
    for file in "$dir"/*.probe; do
        node=$(basename "$file" .probe)
        awk -v n="$node" '$1 == "R" && $7 ~ /^0x/ { split($2, a, "[-:]"); print n, "host" a[2], $7 }' "$file"
    done
}

# All "node host hba_wwpn fabric" from H lines (fabric "?" in probes from older versions).
hba_port_table() {
    local dir=$1 file node
    for file in "$dir"/*.probe; do
        node=$(basename "$file" .probe)
        awk -v n="$node" '$1 == "H" { print n, $2, $7, ($9 == "" ? "?" : $9) }' "$file"
    done
}

check_array_ports_consistent() {
    local dir=$1
    local arrays hbas all_ports file node node_ports port missing
    local seen_node seen_host fabric my_host my_wwpn zone_list
    local problems=0 without_data=""

    arrays=$(array_port_table "$dir")
    hbas=$(hba_port_table "$dir")
    all_ports=$(awk '{ print $3 }' <<< "$arrays" | sort -u)

    if [ -z "$all_ports" ]; then
        info X07 all-nodes "no array port WWPNs in probes (probe from an older version)"
        return
    fi

    for file in "$dir"/*.probe; do
        grep -q '^K probe_version' "$file" || continue
        node=$(basename "$file" .probe)
        node_ports=$(awk -v n="$node" '$1 == n { print $3 }' <<< "$arrays" | sort -u)
        if [ -z "$node_ports" ]; then
            without_data="$without_data $node"
            continue
        fi

        missing=$(comm -23 <(echo "$all_ports") <(echo "$node_ports"))
        [ -z "$missing" ] && continue
        problems=$((problems + 1))
        zone_list=""

        for port in $missing; do
            # a node that does see this array port, and through which HBA port
            read -r seen_node seen_host _ <<< "$(awk -v p="$port" '$3 == p { print; exit }' <<< "$arrays")"
            fabric=$(awk -v n="$seen_node" -v h="$seen_host" '$1 == n && $2 == h { print $4; exit }' <<< "$hbas")

            # this node's HBA port on the same fabric (or same host number as fallback)
            if [ -n "$fabric" ] && [ "$fabric" != "?" ] && [ "$fabric" != "0x0" ]; then
                read -r my_host my_wwpn <<< "$(awk -v n="$node" -v f="$fabric" '$1 == n && $4 == f { print $2, $3; exit }' <<< "$hbas")"
            else
                read -r my_host my_wwpn <<< "$(awk -v n="$node" -v h="$seen_host" '$1 == n && $2 == h { print $2, $3; exit }' <<< "$hbas")"
                fabric="unknown, matched by host number"
            fi

            fail X07 "$node" "cannot see array port $port via ${my_host:-?} (${my_wwpn:-?}); $seen_node sees it via $seen_host (fabric $fabric). Run a LIP on ${my_host:-?} first; if still missing, ask the SAN team for zone ${my_wwpn:-?} <-> $port"
            note_lip_candidate "$node" "${my_host:-?}" "cannot see array port $port"
            zone_list="$zone_list ${my_host:-?}:${my_wwpn:-?}<->$port"
        done
        echo "$node$zone_list" >> "$OUT/evidence/missing-array-ports.txt"
    done

    [ -n "$without_data" ] && info X07 all-nodes "no array port WWPNs for:$without_data"
    if [ "$problems" -eq 0 ]; then
        pass X07 all-nodes "every node sees the same $(count_lines "$all_ports") array ports: $(xargs <<< "$all_ports")"
    fi
}

check_nodes_consistent() {
    local dir=$1
    check_same_on_all_nodes X01 kernel                 "$dir"
    check_same_on_all_nodes X02 os_version             "$dir"
    check_same_on_all_nodes X03 lpfc_version           "$dir"
    check_firmware_consistency                         "$dir"
    check_same_on_all_nodes X05 multipath_conf_sha     "$dir"
    check_same_on_all_nodes X06 multipathd_config_sha  "$dir"
    check_array_ports_consistent                       "$dir"
}


# ---------------------------------------------------------------------------
# Phase entry points
# ---------------------------------------------------------------------------

collect_node_probes() {
    local dir=$1
    local probe_script node

    probe_script=$(cat "$HC_DIR/lib/node-probe.sh")
    mkdir -p "$dir"
    rm -f "$dir"/*

    for node in $(list_vm_nodes); do
        echo "   probing $node"
        run_on_node "$node" "$probe_script" > "$dir/$node.probe" 2> "$dir/$node.err" &

        # limit how many debug pods run at once
        while [ "$(jobs -rp | wc -l)" -ge "$NODE_PARALLEL" ]; do
            sleep 1
        done
    done
    wait
}

check_all_node_probes() {
    local dir=$1
    local file node

    rm -f "$OUT/evidence/missing-array-ports.txt" "$OUT/evidence/lip-candidates.tsv"

    for file in "$dir"/*.probe; do
        [ -e "$file" ] || continue
        node=$(basename "$file" .probe)

        # N00 - did the probe run at all?
        if ! grep -q '^K probe_version' "$file"; then
            fail N00 "$node" "probe did not run: $(head -c 300 "$dir/$node.err" 2>/dev/null)"
            continue
        fi

        save_raw_evidence "$file" "$dir/$node"

        check_os_versions        "$node" "$file"
        check_lpfc_driver        "$node" "$file"
        check_hba_present        "$node" "$file"
        check_hba_ports          "$node" "$file"
        check_multipathd_service "$node" "$file"
        check_multipath_conf     "$node" "$file"
        check_hitachi_paths      "$node" "$file"
        check_no_offline_devices "$node" "$file"
        check_target_ports       "$node" "$file"
        check_kernel_log         "$node" "$file"
        report_lun_counts        "$node" "$file"
        check_local_nvme_disks   "$node" "$file"
    done

    check_nodes_consistent "$dir"
    save_local_nvme_inventory "$dir"
}

run_node_phase() {
    start_phase node
    collect_node_probes   "$OUT/evidence/nodes"
    check_all_node_probes "$OUT/evidence/nodes"
}

run_node_eval_phase() {
    start_phase node
    echo "   (re-checking saved probes, no cluster access)"
    check_all_node_probes "$OUT/evidence/nodes"
}
