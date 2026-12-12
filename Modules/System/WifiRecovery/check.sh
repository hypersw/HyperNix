# Invoked by systemd once per minute. All elapsed times use boot uptime,
# since a Pi may start with a stale wall clock and have no network for NTP.
interface=$1
wired_interface=$2
outage_seconds=$3
cooldown_seconds=$4
enqueue_log=$5
net="/sys/class/net/$interface"
attempt="$STATE_DIRECTORY/attempt"
sample="$RUNTIME_DIRECTORY/sample"
export LC_ALL=C
read -r uptime _ </proc/uptime
now=${uptime%%.*}
read -r boot_id </proc/sys/kernel/random/boot_id

report() {
    local message="Wi-Fi recovery on $HOSTNAME ($interface): $*"
    printf '%s\n' "$message"
    "$enqueue_log" "$message"
}

write_attempt() {
    printf '%s %s\n' "$@" >"$attempt.tmp"
    mv -T "$attempt.tmp" "$attempt"
    sync -f "$STATE_DIRECTORY"
}

attempt_boot=
attempt_uptime=0
if [[ -f $attempt ]]; then
    # Older versions recorded a third field (pending or clear). Both
    # forms still count against the cooldown.
    read -r attempt_boot attempt_uptime _legacy_state <"$attempt"
    if [[ -z $attempt_boot || ! $attempt_uptime =~ ^[0-9]+$ ]]; then
        echo "Invalid Wi-Fi recovery state in $attempt" >&2
        exit 1
    fi
fi

if [[ -n $attempt_boot && $boot_id != "$attempt_boot" && ! -e $RUNTIME_DIRECTORY/post-boot ]]; then
    report "host booted since the last recovery reboot request; cooldown applies"
    touch "$RUNTIME_DIRECTORY/post-boot"
fi

observe_link() {
    local flags block link
    if [[ -e $STATE_DIRECTORY/inhibit ]]; then
        echo maintenance
        return
    fi
    if ! systemctl --quiet is-active wpa_supplicant.service; then
        echo supplicant-inactive
        return
    fi
    if [[ ! -d $net/phy80211 ]] || ! flags=$(cat "$net/flags" 2>/dev/null); then
        echo unavailable
        return
    fi
    for block in "$net"/phy80211/rfkill*/{soft,hard}; do
        if [[ -r $block && $(cat "$block") == 1 ]]; then
            echo rfkill
            return
        fi
    done
    if (( (flags & 1) == 0 )); then
        echo administratively-down
        return
    fi
    if ! link=$(timeout 10s iw dev "$interface" link); then
        echo unknown
    elif [[ $link == 'Connected to '* ]]; then
        echo connected
    elif [[ $link != 'Not connected.' ]]; then
        echo unknown
    elif [[ $wired_interface != - && $(cat "/sys/class/net/$wired_interface/carrier" 2>/dev/null) == 1 ]]; then
        echo wired
    else
        echo disconnected
    fi
}

previous=
since=$now
last_seen=$now
if [[ -f $sample ]]; then
    read -r previous since last_seen <"$sample"
fi
state=$(observe_link)
# A long gap in observations (e.g. the timer was stopped) cannot count
# towards sustained disconnection.
if [[ $state != "$previous" ]] || (( now - last_seen > 180 )); then
    since=$now
fi
printf '%s %s %s\n' "$state" "$since" "$now" >"$sample"

if [[ $state != "$previous" ]]; then
    case "$state" in
        connected)
            if [[ -n $previous || -e $RUNTIME_DIRECTORY/post-boot ]]; then
                report "Wi-Fi associated again"
            fi ;;
        disconnected) report "Wi-Fi unassociated; observing for ${outage_seconds}s before considering reboot" ;;
        *) report "reboot detection suspended ($state)" ;;
    esac
fi

if [[ $state != disconnected ]] || (( now - since < outage_seconds )); then
    exit 0
fi

defer() {
    # Emit each reason at most once per boot, even during extended outages.
    local reason=$1
    shift
    if [[ ! -e $RUNTIME_DIRECTORY/defer-$reason ]]; then
        report "$*"
        touch "$RUNTIME_DIRECTORY/defer-$reason"
    fi
    exit 0
}

if [[ -n $attempt_boot ]]; then
    elapsed=$now
    if [[ $boot_id == "$attempt_boot" ]]; then
        elapsed=$((now - attempt_uptime))
    fi
    if (( elapsed < cooldown_seconds )); then
        defer cooldown "reboot deferred by ${cooldown_seconds}s cooldown"
    fi
fi

# Honour the transactional upgrade lock, and check the on-push rebuild
# separately since older versions of that service do not use the lock.
exec 9>>/run/nixos-upgrade-transactional.lock
if ! flock -n 9; then
    defer upgrade "reboot deferred while the transactional upgrade lock is held"
fi
for unit in nixos-upgrade.service auto-rebuild-switch.service; do
    unit_state=$(systemctl show --property=ActiveState --value "$unit")
    case "$unit_state" in
        inactive|failed) ;;
        *) defer rebuild "reboot deferred while $unit is $unit_state" ;;
    esac
done
if [[ $(observe_link) != disconnected ]]; then
    defer link-changed "reboot skipped because link conditions changed during the check"
fi

# Rate-limit requests even when shutdown is inhibited, and persist the
# attempt across boots before asking systemd to reboot.
read -r uptime _ </proc/uptime
write_attempt "$boot_id" "${uptime%%.*}"
report "Wi-Fi disconnected for $((now - since))s; requesting a graceful reboot"
if ! systemctl --check-inhibitors=yes reboot; then
    report "reboot request failed or was inhibited; further attempts deferred by ${cooldown_seconds}s cooldown"
    exit 1
fi
