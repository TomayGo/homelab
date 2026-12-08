#!/bin/bash
IFACE="$1"
[ -z "$IFACE" ] && exit 0

DRV=/sys/bus/thunderbolt/drivers/thunderbolt-net
IFUPDOWN_LOCK=/var/lock/thunderbolt-net-ifupdown.lock

# Called from udev (DEVPATH is set): re-exec detached so the carrier wait below
# does not block the udev event queue and does not get killed with the event.
# After=networking.service: at boot tb0/tb1 appear around the time "ifup -a"
# starts. ifupdown2 does not queue (it fails at once while another instance
# holds its lock), so our ifdown/ifup made "ifup -a" give up and bond0, vmbr0,
# dummy0 and vmbr9 were never created (pve-3, 2026-12-09). Once
# networking.service is up this ordering adds no delay to hotplug recovery.
if [ -n "$DEVPATH" ] && [ -z "$TB_RECOVER_DETACHED" ]; then
    systemd-run --quiet --collect --no-block \
        --unit="thunderbolt-net-recover-${IFACE}-$$" \
        --property=After=networking.service \
        --setenv=TB_RECOVER_DETACHED=1 \
        /usr/local/bin/thunderbolt-net-recover.sh "$IFACE"
    exit 0
fi

# Prevent concurrent runs for the same interface
# (also stops the rebind below from recursing via the udev add/move it causes)
exec 200>"/var/lock/thunderbolt-net-recover-${IFACE}.lock"
flock -n 200 || exit 0

logger -t thunderbolt-net "Recovering interface $IFACE"

# Second guard for runs without the ordering above (by hand): wait while
# networking.service is starting or still has a job queued. Bounded.
for ((i = 0; i < 60; i++)); do
    [ "$(systemctl show -p ActiveState --value networking.service 2>/dev/null)" != "activating" ] &&
        [ -z "$(systemctl show -p Job --value networking.service 2>/dev/null)" ] && break
    sleep 1
done

# Run ifup/ifdown. tb0 and tb1 recover at the same time, so serialize our own
# calls, and retry while an instance we do not control (ifreload,
# networking.service) holds the ifupdown2 lock: exit 89 = already running.
# IFUPDOWN_LOCK covers one command only, so that a carrier wait on one
# interface never delays the other.
run_ifupdown() {
    local i rc
    for ((i = 0; i < 30; i++)); do
        flock -o -w 60 "$IFUPDOWN_LOCK" "$@" 2>/dev/null
        rc=$?
        [ "$rc" -ne 89 ] && break
        sleep 1
    done
    return "$rc"
}

wait_carrier() {
    local i
    for ((i = 0; i < $1; i++)); do
        [ "$(cat "/sys/class/net/$IFACE/carrier" 2>/dev/null)" = "1" ] && return 0
        sleep 1
    done
    return 1
}

# At boot "ifup -a" has normally configured the link already, and bouncing it
# again would only drop it. A re-created netdev has no address, so it fails the
# check at once and gets the full recovery.
if ifquery --check "$IFACE" >/dev/null 2>&1 && wait_carrier 10; then
    logger -t thunderbolt-net "$IFACE already configured with carrier, not bouncing"
else
    # Clear stale ifupdown2 state from failed boot-time ifup
    run_ifupdown ifdown --force "$IFACE"
    sleep 1

    for attempt in 1 2 3; do
        if run_ifupdown ifup --force "$IFACE"; then
            logger -t thunderbolt-net "$IFACE recovered (attempt $attempt)"
            break
        fi
        logger -t thunderbolt-net "$IFACE ifup failed (attempt $attempt)"
        sleep $((attempt * 2))
    done
fi

ethtool -K "$IFACE" tso off gso off gro off 2>/dev/null

# A wedged ThunderboltIP login (peer rebooted while we were bouncing the netdev)
# leaves this side NO-CARRIER while the peer still believes it is logged in.
# A local down/up does NOT fix that -- only a logout the peer notices does, so
# unbind/rebind the driver instead of needing a bounce on the other node.
if ! wait_carrier 20; then
    TBDEV=$(basename "$(readlink -f "/sys/class/net/$IFACE/device" 2>/dev/null)")
    if [ -n "$TBDEV" ] && [ -e "$DRV/$TBDEV" ]; then
        logger -t thunderbolt-net "$IFACE NO-CARRIER after ifup, rebinding thunderbolt-net $TBDEV"
        echo "$TBDEV" > "$DRV/unbind" 2>/dev/null
        sleep 3
        echo "$TBDEV" > "$DRV/bind" 2>/dev/null
        # the rebind re-creates the netdev; the udev run it triggers exits on the
        # lock we hold, so finish the configuration here
        for ((i = 0; i < 10; i++)); do
            [ -e "/sys/class/net/$IFACE" ] && break
            sleep 1
        done
        run_ifupdown ifup --force "$IFACE"
        ethtool -K "$IFACE" tso off gso off gro off 2>/dev/null
        if wait_carrier 15; then
            logger -t thunderbolt-net "$IFACE carrier up after rebind"
        else
            logger -t thunderbolt-net "$IFACE still NO-CARRIER after rebind (peer down?)"
        fi
    else
        logger -t thunderbolt-net "$IFACE NO-CARRIER and no thunderbolt device bound (peer down?)"
    fi
fi

# Set the TB offloads (waits for both TB interfaces, idempotent).
# Runs in the FOREGROUND: this script is already detached from udev, and a
# backgrounded child would be killed with the systemd-run unit's cgroup,
# leaving the offloads on after the netdev was re-created.
/usr/local/bin/thunderbolt-ecmp-setup.sh </dev/null >/dev/null 2>&1
