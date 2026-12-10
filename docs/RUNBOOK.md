# Full test run - quick runbook

Runs every check (automated and manual) against the cluster you are logged into with `oc`.
Phases run in the order listed: `functional` goes first, so its test LUN is on every node
while the node checks (N10, N12) run.

---

## 1. Run all automated checks

**Do**
```bash
cd fc-csi-hc
D=reports/$(date +%Y%m%d)-$(oc whoami --show-server | sed -E 's#https?://api\.([^.:]+).*#\1#')
./hc.sh --phases functional,node,cluster,vm --keep --pause --out $D
```

At the pause, in a second terminal (the login user and password are shown on screen):
```bash
virtctl console hc-vm -n hc-storage-test
lsblk -o NAME,SERIAL
while :; do dd if=/dev/zero of=/var/tmp/t bs=1M count=256 oflag=direct status=none; date '+%T' >> /var/tmp/loop.log; done
```

Press Enter in the first terminal to start the live migration.
The console disconnects during the migration; this is expected. Reconnect, then:
```bash
# Ctrl-C to stop the loop
lsblk -o NAME,SERIAL          # same disk still shows hc-rootdisk  (M02)
tail -40 /var/tmp/loop.log    # no gap of more than a few seconds  (M03)
```

**Check**
- The run ends with a summary line: `== CLUSTER: ...`
- V05 WARN is expected while `TEST_VM_CLOUDINIT="yes"` (the cloud-init disk is copied during migration).

---

## 2. Path failover (M01)

**Do**
```bash
grep F04 $D/results-functional.tsv | head -1          # note NODE and mpathX
manual/path-failover.sh --out $D --node NODE --map mpathX
```
Answer `yes` at both prompts. Ctrl-C at any point restores the path.

**Check**
- `RESULT PASS: ... marked failed in Ns, I/O continued ..., reinstated in Ns`

---

## 3. Record manual results, rebuild the report, clean up

**Do**
```bash
manual/record.sh --out $D M02 PASS "serial hc-rootdisk before and after" && \
manual/record.sh --out $D M03 PASS "loop continued, no gap in loop.log" && \
./hc.sh --report-only --out $D && \
oc delete ns hc-storage-test --wait
```
Change PASS/WARN/FAIL and the text to match what you actually saw.

**Check**
- `$D/report.md` shows the overall result, and no manual check reads `NOT RUN`.
- For a PDF: open `$D/report.html` in a browser and use Print -> Save as PDF.
- `oc get ns hc-storage-test` returns NotFound.

---

## Read-only check only

For clusters where nothing should be created:
```bash
./hc.sh
```

---

## If something is left behind

- Path stuck offline after M01:
  `oc debug node/NODE -- chroot /host bash -c 'echo running > /sys/block/sdX/device/state'`
- Test namespace still there: `oc delete ns hc-storage-test --wait`
- Released PVs left over (storage class with Retain): `oc get pv | grep hc-storage-test`, then delete them.
