#!/bin/bash
# node-probe.sh - READ-ONLY collector. Runs on an RHCOS node via:
#   oc debug node/<node> -- chroot /host bash -c "$(cat node-probe.sh)"
# Output is line-oriented so the evaluator can parse it with awk:
#   K <key> <value>                         scalar facts
#   H <host> <driver> <fwrev> <model> <port_state> <wwpn> <speed> <fabric_name>
#   M <map> <wwid> <vendor,product,rev>     multipath maps
#   P <map> <dev> <dm_st> <chk_st> <dev_st> multipath paths
#   R <rport> <state> <dev_loss_tmo> <fast_io_fail_tmo> <luns behind this port> <array port wwpn>
#   O <sdX>                                 SCSI device in 'offline' state
#   E <text>                                recent storage-related kernel log line
#   D <dev> <critical_warning> <media_errors> <percentage_used> <available_spare> <spare_threshold>
#     <model> <serial> <slot> <pci_address>                          one per local NVMe disk
#   RAW_BEGIN <name> ... RAW_END            raw command output kept as evidence
set -u
export LC_ALL=C

echo "K probe_version 1"
echo "K hostname $(hostname)"
echo "K kernel $(uname -r)"
# shellcheck disable=SC1091
. /etc/os-release 2>/dev/null
echo "K os_version ${VERSION:-unknown}"
echo "K ocp_version ${OPENSHIFT_VERSION:-unknown}"
echo "K uptime_s $(cut -d. -f1 /proc/uptime)"

# --- HBA / driver (2b, 5a) -------------------------------------------------
if grep -q '^lpfc ' /proc/modules; then echo "K lpfc_loaded yes"; else echo "K lpfc_loaded no"; fi
echo "K lpfc_version $(cat /sys/module/lpfc/version 2>/dev/null || echo none)"
n=0
for d in /sys/bus/pci/devices/*; do
  [ "$(cat "$d/vendor" 2>/dev/null)" = "0x10df" ] || continue
  case "$(cat "$d/class" 2>/dev/null)" in 0x0c04*) n=$((n+1));; esac
done
echo "K emulex_fc_pci_functions $n"

for h in /sys/class/fc_host/host*; do
  [ -e "$h" ] || continue
  hn=${h##*/}; sh=/sys/class/scsi_host/$hn
  drv=$(cat "$sh/proc_name" 2>/dev/null)
  fw=$(sed 's/,.*//; s/ /_/g' "$sh/fwrev" 2>/dev/null)
  model=$(tr ' ' '_' < "$sh/modelname" 2>/dev/null)
  state=$(cat "$h/port_state" 2>/dev/null)
  wwpn=$(cat "$h/port_name" 2>/dev/null)
  speed=$(tr ' ' '_' < "$h/speed" 2>/dev/null)
  fabric=$(cat "$h/fabric_name" 2>/dev/null)
  echo "H $hn ${drv:-?} ${fw:-?} ${model:-?} ${state:-?} ${wwpn:-?} ${speed:-?} ${fabric:-?}"
done

# --- multipath (2e, 5c, 5e) -------------------------------------------------
echo "K multipathd_enabled $(systemctl is-enabled multipathd 2>&1 | head -1)"
echo "K multipathd_active $(systemctl is-active multipathd 2>&1 | head -1)"
if [ -f /etc/multipath.conf ]; then
  echo "K multipath_conf_sha $(sha256sum /etc/multipath.conf | cut -c1-64)"
else
  echo "K multipath_conf_sha missing"
fi
echo "K multipathd_config_sha $(multipathd show config 2>/dev/null | sha256sum | cut -c1-64)"
echo "K wwids_entries $(grep -c '^/' /etc/multipath/wwids 2>/dev/null || echo 0)"
echo "K hitachi_scsi_devices $(grep -c 'Vendor: HITACHI' /proc/scsi/scsi 2>/dev/null || echo 0)"

multipathd show maps format "%n %w %s" 2>/dev/null | tail -n +2 | awk 'NF>=2 {print "M",$1,$2,$3}'
multipathd show paths format "%m %d %t %T %o" 2>/dev/null | tail -n +2 | awk 'NF>=5 {print "P",$1,$2,$3,$4,$5}'

for s in /sys/block/sd*/device/state; do
  [ -e "$s" ] || continue
  [ "$(cat "$s")" = "offline" ] && { d=${s#/sys/block/}; echo "O ${d%%/*}"; }
done

for r in /sys/class/fc_remote_ports/rport-*; do
  [ -e "$r" ] || continue
  grep -q 'FCP Target' "$r/roles" 2>/dev/null || continue
  luns=$(ls -d "$r"/device/target*/*:*:*:* 2>/dev/null | wc -l)
  echo "R ${r##*/} $(cat "$r/port_state") $(cat "$r/dev_loss_tmo" 2>/dev/null || echo ?) $(cat "$r/fast_io_fail_tmo" 2>/dev/null || echo ?) $luns $(cat "$r/port_name")"
done

# --- local NVMe disks (N15) --------------------------------------------------
# media_errors from `nvme smart-log`; model/serial from sysfs; slot from /sys/bus/pci/slots.
if command -v nvme >/dev/null; then
  echo "K nvme_cli yes"
  for dev in /dev/nvme*n1; do
    [ -e "$dev" ] || continue
    name=${dev#/dev/}; ctrl=${name%n1}; sys=/sys/class/nvme/$ctrl
    smart=$(nvme smart-log "$dev" 2>/dev/null)
    # value of the first "key : value" line whose key matches; strips spaces, commas and %
    smart_value() { awk -F: -v k="$1" 'tolower($1) ~ k { v = $2; gsub(/[ ,%\t]/, "", v); print v; exit }' <<< "$smart"; }
    crit=$(smart_value '^critical_warning')
    media=$(smart_value 'media_errors')
    used=$(smart_value 'percentage_used|percent_used')
    spare=$(smart_value '^available_spare[ \t]*$')
    spare_thr=$(smart_value 'available_spare_threshold|spare_thresh')
    model=$(xargs < "$sys/model" 2>/dev/null | tr ' ' '_')
    serial=$(xargs < "$sys/serial" 2>/dev/null)
    pci=$(basename "$(readlink -f "$sys/device")")
    slot="-"
    for s in /sys/bus/pci/slots/*; do
      [ "$(cat "$s/address" 2>/dev/null)" = "${pci%.*}" ] && { slot=$(basename "$s"); break; }
    done
    echo "D $name ${crit:-?} ${media:-?} ${used:-?} ${spare:-?} ${spare_thr:-?} ${model:-?} ${serial:-?} $slot $pci"
  done
else
  echo "K nvme_cli no"
fi

# --- kernel log since boot (storage-related only) ---------------------------
pat='lpfc.*(error|fail|link down|link is down)|I/O error|blk_update_request|multipath.*(Failing path|remaining active paths: 0)|rejecting I/O to offline device'
cnt=$(journalctl -k -b --no-pager 2>/dev/null | grep -ciE "$pat")
echo "K klog_storage_errors ${cnt:-0}"
journalctl -k -b --no-pager 2>/dev/null | grep -iE "$pat" | tail -20 | sed 's/^/E /'

# --- raw evidence -----------------------------------------------------------
echo "RAW_BEGIN multipath_ll";  multipath -ll 2>&1;                   echo "RAW_END"
echo "RAW_BEGIN lspci_10df";    lspci -nn 2>/dev/null | grep -i 10df;  echo "RAW_END"
echo "RAW_BEGIN port_state";    grep -H . /sys/class/fc_host/host*/port_state 2>/dev/null; echo "RAW_END"
echo "RAW_BEGIN proc_scsi_lun"; grep -E 'Host|Vendor' /proc/scsi/scsi 2>/dev/null; echo "RAW_END"
echo "RAW_BEGIN multipath_conf"; cat /etc/multipath.conf 2>/dev/null; echo "RAW_END"
exit 0
