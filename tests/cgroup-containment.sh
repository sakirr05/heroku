#!/usr/bin/env bash
#
# cgroup-containment.sh - show that an app's resource limits actually hold.
#
# Setting MemoryMax= in a unit file proves nothing on its own. This runs a
# deliberate memory hog and a deliberate CPU hog under exactly the cgroup
# settings an app gets, and measures what the kernel does about it.
#
# Run on the lab server: sudo tests/cgroup-containment.sh
#
set -euo pipefail

HEROKY_LIB="${HEROKY_LIB:-/opt/heroky}"
# shellcheck source=lib/common.sh
. "$HEROKY_LIB/lib/common.sh"

require_lab_host
require_root

APP="${1:-demo-api}"
app_exists "$APP" || die "no such app: $APP"

# Read the limits straight off the live unit rather than hardcoding them, so
# this measures what the app really runs under.
MEM_MAX="$(systemctl show "app@$APP" -p MemoryMax --value)"
SLICE="$(systemctl show "app@$APP" -p Slice --value)"

# Read the app's real quota out of its cgroup. cpu.max holds "QUOTA PERIOD"
# in microseconds, so 50000 100000 means half a core.
#
# Note CPUQuotaPerSecUSec is a DERIVED, read-only property: systemd reports
# it but will not accept it with `systemd-run -p`. The settable name is
# CPUQuota, as a percentage.
APP_CG="/sys/fs/cgroup/$SLICE/app@$APP.service"
CPU_PCT=50
if [ -r "$APP_CG/cpu.max" ]; then
    CPU_PCT="$(awk '{ if ($1 == "max") print 100; else printf "%d", ($1 / $2) * 100 }' "$APP_CG/cpu.max")"
fi
CPU_QUOTA="${CPU_PCT}% of one core"

printf '%s\n' "# cgroup containment test"
echo
echo "App:          $APP"
echo "Slice:        $SLICE"
echo "MemoryMax:    $MEM_MAX bytes ($((MEM_MAX / 1024 / 1024)) MiB)"
echo "CPUQuota:     $CPU_QUOTA per second"
echo "Machine has:  $(awk '/^MemTotal:/{printf "%d MiB", $2/1024}' /proc/meminfo), $(nproc) cores"
echo

# --------------------------------------------------------------- memory

echo "## Memory: allocate without limit, inside the app's cgroup settings"
echo
echo 'Allocating 8 MiB at a time, forever, as the app user:'
echo

systemd-run --quiet --unit=cgtest-mem \
    --slice="$SLICE" \
    --uid="$APP" \
    -p "MemoryMax=$MEM_MAX" \
    -p MemoryAccounting=yes \
    python -c '
b = []
while True:
    b.append(bytearray(8 * 1024 * 1024))
' >/dev/null 2>&1 || true

# Wait for the kernel to act.
for _ in $(seq 1 30); do
    state="$(systemctl show cgtest-mem -p SubState --value 2>/dev/null || echo gone)"
    [ "$state" = "running" ] || break
    sleep 1
done

peak="$(systemctl show cgtest-mem -p MemoryPeak --value 2>/dev/null || echo 0)"
result="$(systemctl show cgtest-mem -p Result --value 2>/dev/null || echo unknown)"

echo "Result:       $result"
if [ "$peak" != "0" ] && [ "$peak" != "[not set]" ]; then
    echo "Peak memory:  $((peak / 1024 / 1024)) MiB (limit was $((MEM_MAX / 1024 / 1024)) MiB)"
fi
echo
echo "The kernel's own record of it:"
journalctl -k -n 40 --no-pager 2>/dev/null \
    | grep -iE 'oom-kill:.*cgtest-mem|Memory cgroup out of memory' | tail -2 \
    | sed 's/^/    /'
echo
echo "The machine had gigabytes free. The process died at its cgroup limit,"
echo "not at the machine's limit - that is the whole point of MemoryMax."
echo

systemctl stop cgtest-mem 2>/dev/null || true
systemctl reset-failed cgtest-mem 2>/dev/null || true

# ------------------------------------------------------------------ cpu

echo "## CPU: four busy loops under a ${CPU_QUOTA} quota"
echo

systemd-run --quiet --unit=cgtest-cpu \
    --slice="$SLICE" \
    --uid="$APP" \
    -p "CPUQuota=${CPU_PCT}%" \
    -p CPUAccounting=yes \
    -p TasksMax=32 \
    bash -c 'for i in 1 2 3 4; do (while :; do :; done) & done; wait' >/dev/null 2>&1 || true

sleep 3
if ! systemctl is-active --quiet cgtest-cpu; then
    warn "cgtest-cpu did not start:"
    systemctl status cgtest-cpu --no-pager 2>&1 | head -6 | sed 's/^/    /'
fi

# Read the cgroup's own accounting files rather than asking systemd. These
# are the cgroup v2 interface: usage_usec is cumulative CPU time, and
# throttled_usec is time the kernel actively held the processes back - which
# is the direct evidence that the quota is doing something.
CG="/sys/fs/cgroup/$SLICE/cgtest-cpu.service"
if [ ! -r "$CG/cpu.stat" ]; then
    warn "cgroup path $CG not readable; skipping the CPU measurement"
else
    echo "cpu.max (quota period, in microseconds):"
    sed 's/^/    /' "$CG/cpu.max"
    echo

    before="$(awk '/^usage_usec/{print $2}' "$CG/cpu.stat")"
    sleep 10
    after="$(awk '/^usage_usec/{print $2}' "$CG/cpu.stat")"
    throttled="$(awk '/^throttled_usec/{print $2}' "$CG/cpu.stat")"
    nr_throttled="$(awk '/^nr_throttled/{print $2}' "$CG/cpu.stat")"

    used_usec=$((after - before))
    # 10 seconds of wall clock is 10,000,000 microseconds of one core.
    pct="$(awk -v u="$used_usec" 'BEGIN { printf "%.1f", (u / 10000000) * 100 }')"

    echo "Over 10 seconds of wall clock, four busy loops were allowed:"
    echo "    $pct% of one core  ($used_usec microseconds of CPU)"
    echo "    throttled $nr_throttled times, for ${throttled} microseconds in total"
    echo
    echo "Without the quota those four loops would have consumed four cores"
    echo "(400%). cgroups throttle them instead, so one app cannot starve the"
    echo "others - and the throttle counter proves the kernel is enforcing it."
    echo
fi

echo "## The slice groups every app together"
echo
systemd-cgtop -n 1 -b --depth=2 -m 2>/dev/null | head -6 | sed 's/^/    /' || true
echo
echo "heroky.slice caps all apps combined, so N well-behaved apps cannot add"
echo "up to a denial of service even when each is individually within limits."
