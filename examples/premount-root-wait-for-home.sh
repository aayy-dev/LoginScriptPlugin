#!/bin/bash
#
# Example LoginScriptPlugin script: hold the login until the home folder is
# mounted, for Macs where a home folder lives on an external drive that
# /etc/fstab mounts.
#
# LoginScriptPlugin runs this as root on every login, automatic login
# included, right before macOS sets up the home folder. Arguments:
#   $1 = UID, $2 = GID, $3 = home folder, e.g. /Users/alice
#
# * If the home folder isn't on such a drive, or the drive is already mounted,
#   the login goes ahead right away.
# * Otherwise it checks ten times a second and goes ahead the moment the drive
#   is there. Every limit below is a maximum, not a delay.
# * If macOS sees the drive but doesn't mount it, this script mounts it.
# * If the drive never shows up, is the wrong one, or is read-only, it refuses
#   the login (exit 77). Letting it go
#   ahead would make macOS create a new, empty home folder on the internal disk.
#
# The drive is looked up in /etc/fstab, and after that in the optional HOMES
# file (same format), in case a macOS update resets /etc/fstab. With a
# "UUID=..." entry it also makes sure that the right drive is mounted.
#
# Write mount points without symbolic links (for example /private/tmp, not
# /tmp), because mount(8) reports the resolved path.
#
# Install as root:wheel, mode 755, in
# /Library/Application Support/LoginScriptPlugin/. Each wait is logged to LOG.


declare -r FSTAB="/etc/fstab"
declare -r HOMES="/Library/Application Support/LoginScriptPlugin/homes.conf"
declare -r LOG="/var/log/wait-for-home.log"
declare -ri EX_NOPERM=77

declare -ri STARTING_UP=300     # The Mac counts as starting up for this long.
declare -ri NOT_SEEN=60         # Give up if the drive hasn't been seen: starting up,
declare -ri NOT_SEEN_LATER=10   #   and at any later login, when it's just unplugged.
declare -ri NOT_MOUNTED=180     # Give up if it was seen but isn't mounted.
declare -ri CHECKING=900        # Unless macOS is still checking it, after a power cut,
declare -ri AFTER_CHECK=30      #   and then it gets this long to be mounted.
declare -ri HELP_AFTER=4        # Leave macOS alone for this long, normal starts end here.
declare -ri MOUNT_AFTER=8       # Mount it ourselves this long after it was seen,
declare -ri MOUNT_AGAIN=10      #   try again this often,
declare -ri MOUNT_TRIES=3       #   and don't use up NOT_MOUNTED after this many failures.
declare -ri UNUSABLE=5          # Waiting won't help with a wrong or read-only drive.
declare -ri NO_ANSWER=5         # Don't wait longer than this for one answer from macOS.

export PATH=/usr/bin:/bin:/usr/sbin:/sbin
home="$3"
mount_point=""
uuid=""
unusable=""
unusable_since=0
seen=0
hopeless=0
checked=0
helper=""
now=0


function log() {
    echo "$(date '+%F %T') $*" >> "$LOG"
}

# Seconds on a counter that only ever moves forward. SECONDS and date follow the
# clock, which macOS may correct by any amount while this script is waiting.
function tick() {
    now="$(sysctl -n kern.monotonicclock 2>/dev/null)"
    [[ "$now" =~ ^[0-9]+$ ]] || now=$SECONDS
}

# Was the Mac started a while ago? (macOS moves boottime along with the clock.)
function up_for_a_while() {
    local boot="sec = ([0-9]+)"
    [[ "$(sysctl -n kern.boottime 2>/dev/null)" =~ $boot ]] \
        && (( $(date +%s) - BASH_REMATCH[1] > STARTING_UP ))
}

# Find the longest mount point in a file that is the home folder or a folder
# above it. fstab writes spaces in paths as \040.
function find_drive() {
    local spec mp rest
    [[ -r "$1" ]] || return
    while read -r spec mp rest || [[ -n "$spec" ]]; do
        [[ -z "$mp" || "$spec" == \#* ]] && continue
        mp="${mp//\\040/ }"
        if [[ "$home" == "$mp" || "$home" == "$mp"/* ]] && (( ${#mp} > ${#mount_point} )); then
            mount_point="$mp"
            uuid=""
            [[ "$spec" == UUID=* ]] && uuid="$(printf '%s' "${spec#UUID=}" | tr a-f A-F)"
        fi
    done < "$1"
}

# Which device is mounted on the mount point, and how? Empty if none is.
# (No here-strings: they need a temporary file, and the disk may be full.
# And always read with a time limit: a tool may hang if the drive does.)
function mounted_device() {
    local line
    device=""
    options=""
    while read -t $NO_ANSWER -r line; do
        if [[ "$line" == *" on $mount_point ("* ]]; then
            device="${line%% on *}"
            options=", ${line##* (}"
        fi
    done < <(mount)
}

# Is macOS checking or repairing this drive right now?
function being_checked() {
    local key value names=""
    while IFS=: read -t $NO_ANSWER -r key value; do
        case "$key" in
            *"Device Identifier"|*"Part of Whole"|*"APFS Physical Store")
                names+="${names:+|}${value//[[:space:]]/}" ;;
        esac
    done < <(diskutil info "$uuid" 2>/dev/null)
    # No answer? Then any check that's running may be this one.
    pgrep -f "fsck_[a-z]+ .*/dev/r?(${names:-disk[0-9s]+})( |\$)" >/dev/null
}

# Something is mounted, but it can't be used as a home folder.
function not_usable() {
    if [[ "$unusable" != "$1" ]]; then
        log "$1"
        unusable="$1"
        unusable_since=$now
    fi
}

function ready() {
    local device options actual=""
    mounted_device
    if [[ -z "$device" ]]; then
        unusable=""
        return 1
    fi
    if [[ -n "$uuid" ]]; then
        # Only a UUID that is known to be different counts as the wrong drive.
        read -t $NO_ANSWER -r actual < <(/System/Library/Filesystems/apfs.fs/Contents/Resources/apfs.util -k "$device" 2>/dev/null)
        if [[ "$actual" =~ ^[0-9A-F-]{36}$ && "$actual" != "$uuid" ]]; then
            not_usable "$mount_point has another drive on it: $device ($actual)"
            return 1
        fi
    fi
    if [[ "$options" == *", read-only"* ]]; then
        not_usable "$mount_point is mounted read-only, the drive may be damaged: $device"
        return 1
    fi
    unusable=""
    return 0
}

# Runs next to the wait, so a slow diskutil never holds up the login.
function help_along() {
    local parent=$1 device options info moved elsewhere="Mount Point: */" since=-1 last=-1000 tries=0 result
    sleep $HELP_AFTER
    while kill -0 "$parent" 2>/dev/null; do
        if info="$(diskutil info "$uuid" 2>/dev/null)"; then
            tick
            if (( since < 0 )); then
                since=$now
                kill -USR1 "$parent"
            fi
            mounted_device
            # Without its fstab line macOS puts the drive in /Volumes. Waiting
            # doesn't help then, and diskutil mount would just leave it there.
            moved=0
            [[ "$info" =~ $elsewhere && "$info"$'\n' != *"Mount Point:"*" $mount_point"$'\n'* ]] && moved=1
            if [[ -z "$device" ]] && (( (moved || now - since >= MOUNT_AFTER) && now - last >= MOUNT_AGAIN )) \
                && ! being_checked; then
                if (( moved )); then
                    log "the drive is mounted somewhere else, moving it to $mount_point"
                    diskutil unmount "$uuid" >/dev/null 2>&1
                else
                    log "macOS sees the drive but didn't mount it, mounting it now"
                fi
                result="$(diskutil mount -mountPoint "$mount_point" "$uuid" 2>&1)"
                mounted_device
                if [[ -z "$device" ]]; then
                    log "that failed: ${result//$'\n'/ }"
                    (( ++tries >= MOUNT_TRIES )) && kill -USR2 "$parent"
                fi
                tick
                last=$now
            fi
        fi
        sleep 1
    done
}


find_drive "$FSTAB"
[[ -n "$mount_point" ]] || find_drive "$HOMES"
[[ -n "$mount_point" ]] || exit 0

tick
declare -r start=$now
if ready; then
    log "$mount_point was already mounted"
    exit 0
fi

limit=$NOT_SEEN
up_for_a_while && limit=$NOT_SEEN_LATER
if [[ -n "$uuid" ]]; then
    trap 'seen=1' USR1
    trap 'hopeless=1' USR2
    help_along $$ </dev/null >/dev/null 2>&1 &
    helper=$!
    trap 'kill "$helper" 2>/dev/null' EXIT
fi

while true; do
    if ready; then
        log "$mount_point mounted, waited $((now - start))s"
        exit 0
    fi
    [[ -n "$unusable" ]] && (( now - unusable_since >= UNUSABLE )) && break
    if (( now - start >= (seen && ! hopeless ? NOT_MOUNTED : limit) )); then
        if [[ -n "$uuid" ]] && (( now - start < CHECKING )) && being_checked; then
            checked=$now
        elif (( ! checked || now - checked >= AFTER_CHECK )); then
            break
        fi
    fi
    sleep 0.1
    tick
done

if [[ -n "$unusable" ]]; then
    log "refused login for $home"
elif (( seen )); then
    log "$mount_point couldn't be mounted in $((now - start))s, refused login for $home"
else
    log "the drive for $mount_point wasn't found in $((now - start))s, refused login for $home"
fi
exit $EX_NOPERM
