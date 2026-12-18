#!/bin/sh
#
# bl706_upgrade.sh - BL706/BL702 sub-board firmware upgrade (Zigbee / Thread)
#
# Usage:
#   bl706_upgrade.sh fetch    <zigbee|thread> <path|file://..|https://..> [sha256]
#   bl706_upgrade.sh flash    <zigbee|thread> [image]
#   bl706_upgrade.sh upgrade  <zigbee|thread> <path|file://..|https://..> [sha256]
#   bl706_upgrade.sh commit   <zigbee|thread> <image>
#   bl706_upgrade.sh rollback <zigbee|thread>
#   bl706_upgrade.sh doctor
#
#   fetch    download/copy the image, verify it, put it in the staging area
#            (does not touch the chip, does not stop services, can be aborted)
#   flash    flash the staged image, or the image given as the second argument
#            (takes the serial port, resets the chip); extracts bflb_iot.tar.gz
#            first if the tool bundle is missing (factory reset removes it)
#   upgrade  fetch + flash in one go (command line / production / field service)
#   commit   copy a verified image to partition_images/lastest_*.bin; call this
#            only after the firmware has booted and answered a version request
#   rollback flash partition_images/lastest_*.bin (or the factory image) back
#   doctor   check the runtime environment (commands, python deps, directory permissions)
#
# Relation to the original script:
#   This script sources bl706_func.sh and only borrows the GPIO helpers
#   (reset_module / enter_isp_mode / disable_isp); pin numbers stay maintained
#   in the original script. The original script needs one line before the final
#   `case "$1" in` (factory behavior unchanged):
#       [ -n "$BL706_LIB_ONLY" ] && return 0
#
# Rollback:
#   A failed flash is rolled back only when it got as far as erasing the chip;
#   before that the old firmware is still intact and nothing is touched.
#   Rollback order: $PARTITION_DIR/lastest_{zigbee,thread}_whole_img.bin, then
#   the factory image (zigbee_whole_img.bin / thread_whole_img.bin), then give up.
#
#   lastest_* is written by "commit", which the supervisor calls only after the
#   version readback succeeds. A flash that verifies but does not boot must not
#   overwrite the last known good image.
#
# Exit codes:
#   0   success
#   1   usage error
#   2   bad chip argument
#   3   another upgrade is already running
#   4   fetch / verification failed (the chip was not touched)
#   5   failed to stop services or the serial port is still busy (chip untouched)
#   6   flash failed before the chip was erased (old firmware still intact)
#   7   unsupported OS or environment problem (missing tool, directory not writable)
#   8   flash failed after erasing; the last known good firmware was flashed back
#   9   flash failed after erasing and rollback failed (the chip may have no firmware)
#   143 terminated by a signal (TERM / INT / HUP)
#
# stdout contract (parsed by supervisor):
#   STATE: <phase>     fetching verifying preparing flashing erasing writing
#                      verifying_flash rolling_back done
#   PROGRESS: <0-100>  write progress percentage
#   STAGED: <path>     image is in the staging area
#   VARIANT: <zigbee|thread>  detected firmware variant (supervisor updates host config)
#   INFO: / WARN: / ERROR: / HINT:  other messages
#
# Environment variables (all have defaults):
#   BL706_MANAGE_SERVICES  1=this script stops/starts services (default, standalone);
#                          0=services are managed by the caller (supervisor); this
#                            script only checks that the serial port is free
#   BL706_SERVICES_ZIGBEE  default "systemd:home-assistant systemd:zigbee2mqtt"
#                          (list services in stop order)
#   BL706_SERVICES_THREAD  default "systemd:otbr-agent"
#                          format "type:name", type = systemd | docker
#   BL706_ALLOW_HTTP       1=allow plain http downloads (default: https only)
#   BL706_SKIP_CHIP_CHECK  1=skip the "image looks like the right chip" check
#   BL706_FLASH_TIMEOUT    per-attempt flash timeout in seconds (default 120)
#   BL706_STAGE_NAME       staged file name; default <chip>.staged.bin. The
#                          supervisor sets it to the original OTA file name
#                          (for example thread_whole_img_20261126.bin).
#   BL706_DIR / BL706_FUNC / BL706_STAGE / BL706_LOGDIR / BL706_LOCK / BFLB_TOOL / PYTHON
#
# Note: the Bouffalo tool writes to $BL706_DIR/bflb_iot/chips/bl702/{img_create_iot,eflash_loader};
#       on a read-only rootfs point these at a writable location (e.g. /var/lib/bl706).
#       doctor checks the write permissions.

# ---------------------------------------------------------------- configuration
BL706_DIR=${BL706_DIR:-/usr/lib/firmware/bl706}
BL706_FUNC=${BL706_FUNC:-$BL706_DIR/bl706_func.sh}
BFLB_TOOL=${BFLB_TOOL:-$BL706_DIR/bflb_iot/core/bflb_iot_tool.py}
PYTHON=${PYTHON:-python3}
STAGE=${BL706_STAGE:-/var/lib/bl706}
LOGDIR=${BL706_LOGDIR:-/var/log/bl706}
LOCK=${BL706_LOCK:-/run/bl706-flash.lock}
# Factory images and the last known good copy live here. A successful flash
# updates lastest_{zigbee,thread}_whole_img.bin; rollback reads it first.
PARTITION_DIR=${BL706_PARTITION_DIR:-$BL706_DIR/partition_images}

# Current 1m whole-flash images (zigbee / thread) are all this size.
SIZE_1M=1046642
BAUDRATE=921600
FLASH_TIMEOUT=${BL706_FLASH_TIMEOUT:-120}
MANAGE_SERVICES=${BL706_MANAGE_SERVICES:-1}
ALLOW_HTTP=${BL706_ALLOW_HTTP:-0}
SKIP_CHIP_CHECK=${BL706_SKIP_CHIP_CHECK:-0}
LOG_KEEP_DAYS=30

# ---------------------------------------------------------------- common
usage() {
    cat <<EOF
Usage: $0 fetch    <zigbee|thread> <path|file://..|https://..> [sha256]
       $0 flash    <zigbee|thread> [image]
       $0 upgrade  <zigbee|thread> <path|file://..|https://..> [sha256]
       $0 commit   <zigbee|thread> <image>
       $0 rollback <zigbee|thread>
       $0 doctor
EOF
}

need() {   # need cmd...
    for _c in "$@"; do
        command -v "$_c" >/dev/null 2>&1 || { echo "ERROR: required command not found: $_c"; exit 7; }
    done
}

port_of() {
    case "$1" in
        zigbee) echo /dev/ttyAML3 ;;
        thread) echo /dev/ttyAML6 ;;
        *)      return 1 ;;
    esac
}

staged_path() {
    # BL706_STAGE_NAME lets the supervisor keep the original OTA file name
    # (for example thread_whole_img_20261126.bin) instead of renaming it.
    _n=${BL706_STAGE_NAME:-$1.staged.bin}
    _n=${_n##*/}
    case "$_n" in ""|.|..) _n="$1.staged.bin" ;; esac
    echo "$STAGE/$_n"
}

# ---------------------------------------------------------------- image family
# zigbee / thread images share the same hardware but must never be mixed.
# The family decides the factory fallback name and the last-known-good name.
image_family() {   # $1=chip $2=image
    case "$1" in
        thread) echo thread ;;
        *)      echo zigbee ;;
    esac
}

# Last known good image for a family: the copy saved after the previous
# successful flash, else the factory image. Returns 1 when neither exists.
rollback_candidates() {   # $1=chip; prints candidates, best first
    case "$1" in
        thread)
            echo "$PARTITION_DIR/lastest_thread_whole_img.bin"
            echo "$PARTITION_DIR/thread_whole_img.bin"
            ;;
        *)
            echo "$PARTITION_DIR/lastest_zigbee_whole_img.bin"
            echo "$PARTITION_DIR/zigbee_whole_img.bin"
            ;;
    esac
}

rollback_image_for() {   # $1=chip; prints the first usable candidate
    for _c in $(rollback_candidates "$1"); do
        [ -f "$_c" ] || continue
        # A damaged or wrong-chip lastest_* must fall through to the factory
        # image instead of aborting the rollback.
        verify_image "$_c" >/dev/null 2>&1 || {
            echo "WARN: unusable rollback image (bad size): $_c" >&2
            continue
        }
        image_matches_chip "$_c" "$1" >/dev/null 2>&1 || {
            echo "WARN: unusable rollback image (wrong chip): $_c" >&2
            continue
        }
        echo "$_c"
        return 0
    done
    return 1
}

# Remember the image that is now running, so the next failed upgrade can go
# back to it. The copy is atomic (write to .part, then rename).
commit_good_image() {   # $1=chip $2=image
    _fam=$(image_family "$1" "$2")
    _dst="$PARTITION_DIR/lastest_${_fam}_whole_img.bin"
    [ -d "$PARTITION_DIR" ] || return 0
    if command -v cmp >/dev/null 2>&1 && cmp -s "$2" "$_dst"; then
        return 0
    fi
    _tmp="$_dst.part.$$"
    if cp "$2" "$_tmp" 2>/dev/null && mv -f "$_tmp" "$_dst" 2>/dev/null; then
        sync
        echo "INFO: saved last known good image: $_dst"
        return 0
    fi
    rm -f "$_tmp"
    echo "WARN: cannot save last known good image to $_dst"
    return 0
}

LOCKED=0
acquire_lock() {
    [ "$LOCKED" = 1 ] && return 0
    need flock
    exec 9>"$LOCK" || { echo "ERROR: cannot open lock file $LOCK"; exit 7; }
    flock -n 9 || { echo "ERROR: another upgrade is running"; exit 3; }
    LOCKED=1
}

# The tool bundle is a directory extracted from bflb_iot.tar.gz. Factory reset
# may delete it, so flash must be able to restore it on demand.
ensure_tool() {
    [ -f "$BFLB_TOOL" ] && return 0
    _t="$BL706_DIR/bflb_iot.tar.gz"
    [ -f "$_t" ] || _t="/lib/firmware/bl706/bflb_iot.tar.gz"
    [ -f "$_t" ] || {
        echo "ERROR: bflb tool missing and no tarball at $BL706_DIR/bflb_iot.tar.gz"
        return 1
    }
    echo "INFO: extracting $_t"
    tar -xzf "$_t" -C "$BL706_DIR" || {
        echo "ERROR: cannot extract $_t"
        return 1
    }
    [ -f "$BFLB_TOOL" ] || {
        echo "ERROR: bflb tool still missing after extracting $_t"
        return 1
    }
    return 0
}

load_lib() {   # borrow the GPIO helpers from the original script
    [ -f "$BL706_FUNC" ] || { echo "ERROR: $BL706_FUNC not found"; exit 7; }
    grep -q 'BL706_LIB_ONLY' "$BL706_FUNC" \
        || { echo "ERROR: $BL706_FUNC has no BL706_LIB_ONLY guard (see header of this script)"; exit 7; }
    BL706_LIB_ONLY=1
    . "$BL706_FUNC"
}

# ---------------------------------------------------------------- service management
# Only used when BL706_MANAGE_SERVICES=1 (standalone); the supervisor sets it to 0
# and only checks that the serial port is free.
services_of() {
    case "$1" in
        zigbee) echo "${BL706_SERVICES_ZIGBEE:-systemd:home-assistant systemd:zigbee2mqtt}" ;;
        thread) echo "${BL706_SERVICES_THREAD:-systemd:otbr-agent}" ;;
    esac
}

svc_is_active() {   # $1 = type:name
    case ${1%%:*} in
        systemd) systemctl is-active --quiet "${1#*:}" ;;
        docker)  [ "$(docker inspect -f '{{.State.Running}}' "${1#*:}" 2>/dev/null)" = "true" ] ;;
        *)       return 1 ;;
    esac
}
svc_stop() {
    case ${1%%:*} in
        systemd) systemctl stop "${1#*:}" ;;
        docker)  docker stop "${1#*:}" ;;
    esac
}
svc_start() {
    case ${1%%:*} in
        systemd) systemctl start "${1#*:}" ;;
        docker)  docker start "${1#*:}" ;;
    esac
}

STOPPED=""
stop_services() {   # $1=chip $2=port
    if [ "$MANAGE_SERVICES" = 1 ]; then
        for s in $(services_of "$1"); do
            if svc_is_active "$s"; then
                echo "INFO: stopping $s"
                svc_stop "$s" || { echo "ERROR: failed to stop $s"; return 1; }
                STOPPED="$s $STOPPED"          # prepend: start in reverse order
            fi
        done
    fi
    # Whoever stopped the services, confirm the serial port is really free
    if fuser "$2" >/dev/null 2>&1; then
        echo "ERROR: $2 is still in use:"
        fuser -v "$2" 2>&1
        return 1
    fi
}

start_services() {
    [ "$MANAGE_SERVICES" = 1 ] || return 0
    for s in $STOPPED; do
        echo "INFO: starting $s"
        svc_start "$s" || echo "WARN: failed to start $s"
    done
    STOPPED=""
}

# ---------------------------------------------------------------- fetch / verify
fetch_image() {   # $1=source $2=dest
    case "$1" in
        https://*)
            curl -fsSL --proto '=https' --proto-redir '=https' \
                 --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 120 \
                 -o "$2" "$1"
            _r=$?
            [ "$_r" -eq 60 ] && echo "HINT: TLS verification failed, check the system clock"
            return $_r
            ;;
        http://*)
            [ "$ALLOW_HTTP" = 1 ] || { echo "ERROR: plain http not allowed (set BL706_ALLOW_HTTP=1 to override)"; return 1; }
            curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 120 -o "$2" "$1"
            ;;
        file://*)
            _p=${1#file://}
            [ -f "$_p" ] || { echo "ERROR: no such file: $_p"; return 1; }
            cp "$_p" "$2"
            ;;
        *)
            [ -f "$1" ] || { echo "ERROR: no such file: $1"; return 1; }
            cp "$1" "$2"
            ;;
    esac
}

verify_image() {   # $1=file $2=sha256 (optional)
    _sz=$(wc -c < "$1")
    [ "$_sz" -eq "$SIZE_1M" ] || { echo "ERROR: bad image size $_sz, expected $SIZE_1M"; return 1; }
    if [ -n "$2" ]; then
        [ "${#2}" -eq 64 ] || { echo "ERROR: sha256 must be 64 hex characters"; return 1; }
        _want=$(echo "$2" | tr 'A-F' 'a-f')
        _got=$(sha256sum "$1" | awk '{print $1}')
        [ "$_got" = "$_want" ] || { echo "ERROR: sha256 mismatch (got $_got)"; return 1; }
    fi
    echo "INFO: image ok, size=$_sz"
}

# Prevent flashing an image for chip A into chip B (same hardware; the ROM won't stop it).
# Only the Thread image is identified, by its OpenThread string; anything else is
# treated as Zigbee. Deliberately loose: a future firmware that renames an
# internal symbol must not be rejected.
detect_variant() {   # $1=file $2=chip; returns 1 if it cannot be identified
    case "$2" in
        thread)
            grep -a -q 'OpenThread/' "$1" && echo thread
            ;;
        zigbee)
            grep -a -q 'OpenThread/' "$1" && return 1
            echo zigbee
            ;;
        *)
            return 1
            ;;
    esac
}

image_matches_chip() {   # $1=file $2=chip
    [ "$SKIP_CHIP_CHECK" = 1 ] && return 0
    if ! detect_variant "$1" "$2" >/dev/null; then
        case "$2" in
            zigbee) echo "ERROR: image does not look like a zigbee firmware (set BL706_SKIP_CHIP_CHECK=1 to bypass)" ;;
            thread) echo "ERROR: image does not look like a thread firmware (set BL706_SKIP_CHIP_CHECK=1 to bypass)" ;;
            *)      echo "ERROR: unknown chip '$2'" ;;
        esac
        return 1
    fi
    return 0
}

fetch_stage() {   # $1=chip $2=source $3=sha256 (optional)
    chip=$1; src=$2; sha=$3
    port_of "$chip" >/dev/null || { echo "ERROR: bad chip '$chip' (use zigbee|thread)"; return 2; }
    [ -n "$src" ] || { echo "ERROR: no source given"; return 2; }
    need curl sha256sum awk tr grep

    part="$STAGE/$chip.part.$$"
    trap 'rm -f "$part"' EXIT
    trap 'exit 143' INT TERM HUP

    rc=0
    echo "STATE: fetching"
    if ! fetch_image "$src" "$part"; then
        echo "ERROR: fetch failed: $src"
        rc=4
    else
        echo "STATE: verifying"
        if verify_image "$part" "$sha" && image_matches_chip "$part" "$chip"; then
            if mv -f "$part" "$(staged_path "$chip")"; then
                echo "STAGED: $(staged_path "$chip")"
                variant=$(detect_variant "$(staged_path "$chip")" "$chip") && echo "VARIANT: $variant"
            else
                echo "ERROR: cannot move image into $STAGE"; rc=7
            fi
        else
            rc=4
        fi
    fi
    rm -f "$part"
    trap - EXIT INT TERM HUP
    return $rc
}

# ---------------------------------------------------------------- flash
TOOL_PID=""

run_tool() {   # $1=port $2=image $3=logfile; returns the tool (or timeout) exit code
    : >"$3"
    "$PYTHON" -u "$BFLB_TOOL" --chipname=bl702 --port="$1" \
        --baudrate="$BAUDRATE" --addr=0x0 --firmware="$2" --single >"$3" 2>&1 &
    TOOL_PID=$!
    _start=$(date +%s)
    last=""; st_erase=0; st_write=0; st_verify=0
    while kill -0 "$TOOL_PID" 2>/dev/null; do
        if [ $st_erase = 0 ] && grep -q 'Erase flash from' "$3"; then
            st_erase=1; echo "STATE: erasing"
        fi
        p=$(tr '\r' '\n' <"$3" | grep -o '"progress":[0-9]*' | tail -1 | cut -d: -f2)
        if [ -n "$p" ]; then
            if [ $st_write = 0 ]; then st_write=1; echo "STATE: writing"; fi
            if [ "$p" != "$last" ]; then echo "PROGRESS: $p"; last=$p; fi
        fi
        if [ $st_verify = 0 ] && grep -q 'xip mode Verify' "$3"; then
            st_verify=1; echo "STATE: verifying_flash"
        fi
        if [ $(($(date +%s) - _start)) -ge "$FLASH_TIMEOUT" ]; then
            echo "ERROR: flash timed out after ${FLASH_TIMEOUT}s"
            kill "$TOOL_PID" 2>/dev/null
            wait "$TOOL_PID" 2>/dev/null
            TOOL_PID=""
            return 124
        fi
        sleep 1
    done
    wait "$TOOL_PID"; _rc=$?
    TOOL_PID=""
    p=$(tr '\r' '\n' <"$3" | grep -o '"progress":[0-9]*' | tail -1 | cut -d: -f2)
    if [ -n "$p" ] && [ "$p" != "$last" ]; then echo "PROGRESS: $p"; fi
    return $_rc
}

# Success criteria (matches eflash_loader_v2.4.7 output; re-check if the tool version changes):
#   exit code 0 + "[All Success]" + "Verify success" + host/device SHA256 match
# Note: the leading "Not ack OK" in the log is a normal handshake retry, not a failure.
flash_ok() {   # $1=rc $2=logfile
    [ "$1" -eq 0 ] || return 1
    tr '\r' '\n' <"$2" >"$2.txt"
    grep -q '\[All Success\]' "$2.txt" || return 1
    grep -q 'Verify success'  "$2.txt" || return 1
    _h=$(grep -o 'Sha caled by host: [0-9a-f]*' "$2.txt" | awk '{print $NF}')
    _d=$(grep -o 'Sha caled by dev: [0-9a-f]*'  "$2.txt" | awk '{print $NF}')
    [ -n "$_h" ] && [ -n "$_d" ] || return 1
    # Every device-side SHA must appear in the host-side SHA list
    for x in $_d; do echo "$_h" | grep -q "$x" || return 1; done
}

# True when the log shows the chip was erased. Only then can a failed flash
# have destroyed the old firmware, so only then is a rollback necessary.
log_erased() {   # $1=logfile
    [ -f "$1" ] || return 1
    tr '\r' '\n' <"$1" | grep -q 'Erase flash from\|Erase flash OK\|erase flash OK\|chip erase'
}

ISP=0
cleanup() {
    rc=$?
    trap - EXIT INT TERM HUP
    if [ -n "$TOOL_PID" ]; then
        kill "$TOOL_PID" 2>/dev/null
        wait "$TOOL_PID" 2>/dev/null
    fi
    if [ "$ISP" = 1 ]; then
        disable_isp "$chip"
        reset_module "$chip"
        sleep 1
    fi
    start_services
    # Keep the image where it is. OTA images live in the supervisor's
    # bl706-ota directory under their original names; the factory image in
    # partition_images/ is the recovery baseline and must never be moved.
    exit $rc
}

# Flash one image, up to 3 attempts. Sets FLASH_LAST_LOG and FLASH_ERASED
# (true when any attempt reached the erase stage, i.e. the old firmware may
# already be gone). Returns 0 on success.
do_flash() {   # $1=image $2=log base name [$3=phase, default flashing]
    _phase=${3:-flashing}
    FLASH_ERASED=0
    FLASH_LAST_LOG=""
    _n=0
    while :; do
        _n=$((_n + 1))
        # Keep the phase stable: the supervisor and cancel logic must not have
        # to parse "flashing attempt=N".
        echo "STATE: $_phase"
        echo "INFO: flash attempt $_n"
        enter_isp_mode "$chip"
        run_tool "$port" "$1" "$2.try$_n.log"
        _rc=$?
        FLASH_LAST_LOG="$2.try$_n.log"
        log_erased "$FLASH_LAST_LOG" && FLASH_ERASED=1
        flash_ok "$_rc" "$FLASH_LAST_LOG" && return 0
        echo "WARN: attempt $_n failed (rc=$_rc), log: $FLASH_LAST_LOG"
        [ "$_n" -ge 3 ] && return 1
    done
}

# Re-flash the last known good image after a failed upgrade. Only called when
# the chip was erased; the old firmware cannot be assumed to be intact.
# Each candidate is validated first; a damaged lastest_* falls through to the
# factory image instead of aborting the rollback.
rollback_flash() {   # $1=chip
    _tried=""
    for _rb in $(rollback_candidates "$1"); do
        [ -f "$_rb" ] || continue
        if ! verify_image "$_rb" >/dev/null 2>&1 ||
           ! image_matches_chip "$_rb" "$1" >/dev/null 2>&1; then
            echo "WARN: skipping unusable rollback image: $_rb"
            _tried="$_tried $_rb"
            continue
        fi
        echo "STATE: rolling_back"
        echo "INFO: rolling back to $_rb"
        if do_flash "$_rb" "$log.rb" rolling_back; then
            echo "INFO: rollback succeeded: $_rb"
            return 0
        fi
        echo "WARN: rollback attempt failed: $_rb (log: $FLASH_LAST_LOG)"
        _tried="$_tried $_rb"
    done
    [ -n "$_tried" ] || echo "ERROR: no rollback image (no lastest_*, no factory image)"
    return 1
}

flash_staged() {   # $1=chip [$2=image]
    chip=$1
    img=${2:-$(staged_path "$chip")}
    port=$(port_of "$chip") || { echo "ERROR: bad chip '$chip' (use zigbee|thread)"; exit 2; }
    need fuser gpioset grep tr cut awk "$PYTHON"
    ensure_tool || exit 7
    [ -f "$BFLB_TOOL" ] || { echo "ERROR: bflb tool not found: $BFLB_TOOL"; exit 7; }
    mkdir -p "$LOGDIR" "$STAGE" || { echo "ERROR: cannot create $LOGDIR / $STAGE"; exit 7; }
    [ -f "$img" ] || { echo "ERROR: no image to flash for $chip: $img"; exit 4; }
    verify_image "$img" || exit 4
    # Re-check even for a direct "flash" (fetch already checked, but the image
    # could have been replaced). BL706_SKIP_CHIP_CHECK=1 bypasses this.
    image_matches_chip "$img" "$chip" || exit 4
    variant=$(detect_variant "$img" "$chip") && echo "INFO: variant=$variant"

    acquire_lock

    log="$LOGDIR/$chip-$(date +%Y%m%d-%H%M%S)"
    find "$LOGDIR" -type f -name "$chip-*" -mtime +"$LOG_KEEP_DAYS" -exec rm -f {} \; 2>/dev/null

    trap cleanup EXIT
    trap 'exit 143' INT TERM HUP

    echo "STATE: preparing"
    stop_services "$chip" "$port" || exit 5

    ISP=1
    if ! do_flash "$img" "$log"; then
        if [ "$FLASH_ERASED" = 1 ]; then
            # The chip was erased and the write did not finish: the old
            # firmware is gone, so put the last known good one back.
            echo "ERROR: flashing failed after 3 attempts (chip was erased)"
            if rollback_flash "$chip"; then
                disable_isp "$chip"; reset_module "$chip"; ISP=0; sleep 1
                echo "ERROR: upgrade failed, last known good firmware restored"
                exit 8
            fi
            disable_isp "$chip"; reset_module "$chip"; ISP=0; sleep 1
            echo "ERROR: upgrade failed and rollback failed; the chip may be empty"
            exit 9
        fi
        # ISP entry or tool handshake failed before any erase: the old
        # firmware is still there, nothing to roll back.
        echo "ERROR: flashing failed before erase; old firmware untouched"
        exit 6
    fi

    _cid=$(grep -o -i 'ChipID: [0-9a-f]*' "$FLASH_LAST_LOG.txt" 2>/dev/null | awk '{print $2}')
    [ -n "$_cid" ] && echo "INFO: chip_id=$_cid"

    disable_isp "$chip"
    reset_module "$chip"
    ISP=0
    sleep 1

    # Do NOT commit here. The supervisor calls "commit" only after the
    # firmware booted and answered a version request; a flash that verifies
    # but does not boot must not replace lastest_*.
    echo "STATE: done"
}

# Copy a verified image to partition_images/lastest_*.bin. Called by the
# supervisor after the post-flash version readback succeeds.
commit_image() {   # $1=chip $2=image
    chip=$1
    img=$2
    [ -n "$img" ] || { echo "ERROR: no image given"; exit 1; }
    [ -f "$img" ] || { echo "ERROR: no such image: $img"; exit 4; }
    verify_image "$img" || exit 4
    image_matches_chip "$img" "$chip" || exit 4
    commit_good_image "$chip" "$img" || exit 7
}

# Flash the last known good image (or the factory image) without going through
# the upgrade path. Used by "supervisor ... upgrade restore".
rollback_staged() {   # $1=chip [$2=explicit image]
    chip=$1
    if [ -n "$2" ]; then
        flash_staged "$chip" "$2"
        return $?
    fi
    img=$(rollback_image_for "$chip") || {
        echo "ERROR: no rollback image (no lastest_*, no factory image)"
        exit 4
    }
    echo "INFO: rollback image: $img"
    flash_staged "$chip" "$img"
}

# ---------------------------------------------------------------- doctor
chk() {   # chk <description> <command...>
    _d=$1; shift
    if "$@" >/dev/null 2>&1; then echo "OK:   $_d"; else echo "FAIL: $_d"; DOCTOR_BAD=1; fi
}

doctor() {
    DOCTOR_BAD=0
    for c in flock curl sha256sum awk fuser gpioset tar "$PYTHON"; do
        chk "command: $c" command -v "$c"
    done
    chk "bl706_func.sh exists ($BL706_FUNC)"            test -f "$BL706_FUNC"
    chk "bl706_func.sh has BL706_LIB_ONLY guard"        grep -q 'BL706_LIB_ONLY' "$BL706_FUNC"
    if [ -f "$BFLB_TOOL" ]; then
        chk "bflb tool version 1.8.6"                   grep -q 'VERSION = "1.8.6"' "$BL706_DIR/bflb_iot/config.py"
        chk "bflb flash configs exist"                  test -d "$BL706_DIR/bflb_iot/utils/flash/bl702"
        chk "bflb tool runs ($BFLB_TOOL --help)"        "$PYTHON" "$BFLB_TOOL" --help
        chk "bflb chips dir writable"                   test -w "$BL706_DIR/bflb_iot/chips/bl702"
        chk "bflb loader dir writable"                  test -w "$BL706_DIR/bflb_iot/chips/bl702/eflash_loader"
    else
        chk "bflb tool not extracted yet (ensure_tool will extract on flash)" \
            test -f "$BL706_DIR/bflb_iot.tar.gz"
    fi
    # The UART path needs these; pylink and cklink are optional probes and are
    # not installed in the HubV3 image.
    for m in serial Crypto ecdsa portalocker; do
        chk "python module: $m"                         "$PYTHON" -c "import $m"
    done
    chk "stage dir writable ($STAGE)"  sh -c "mkdir -p '$STAGE' && touch '$STAGE/.w' && rm -f '$STAGE/.w'"
    chk "log dir writable ($LOGDIR)"   sh -c "mkdir -p '$LOGDIR' && touch '$LOGDIR/.w' && rm -f '$LOGDIR/.w'"
    echo "INFO: python=$("$PYTHON" --version 2>&1)  manage_services=$MANAGE_SERVICES"
    [ "$DOCTOR_BAD" = 0 ] || exit 7
    echo "INFO: environment looks good"
}

# Standalone use must follow the same policy as the supervisor, even if
# another component installed sw-versions on an Armbian system.
require_buildroot() {
    if [ -e /etc/armbian-release ] || [ ! -r /etc/sw-versions ] ||
       ! LC_ALL=C awk '
           { sub(/\r$/, "") }
           $1 ~ /^hubv3[al]?$/ {
               count++
               if (NF != 2 || length($2) >= 64 || $2 !~ /^[0-9][a-zA-Z0-9._+-]*$/) bad=1
           }
           END { exit (count != 1 || bad) }
       ' /etc/sw-versions; then
        echo "ERROR: BL706 upgrade requires Buildroot with a valid Hub entry in /etc/sw-versions"
        exit 7
    fi
}

# ---------------------------------------------------------------- main
main() {
    cmd=$1
    [ $# -gt 0 ] && shift
    case "$cmd" in
        fetch|flash|upgrade|rollback|commit) require_buildroot ;;
    esac
    case "$cmd" in
        doctor)
            doctor
            ;;
        fetch)
            mkdir -p "$STAGE" || { echo "ERROR: cannot create $STAGE"; exit 7; }
            acquire_lock
            fetch_stage "$@"
            exit $?
            ;;
        flash)
            load_lib
            flash_staged "$@"
            ;;
        commit)
            commit_image "$@"
            ;;
        rollback)
            load_lib
            rollback_staged "$@"
            ;;
        upgrade)
            load_lib
            mkdir -p "$STAGE" || { echo "ERROR: cannot create $STAGE"; exit 7; }
            acquire_lock
            fetch_stage "$@" || exit $?
            flash_staged "$1"
            ;;
        -h|--help|help)
            usage
            exit 0
            ;;
        *)
            usage
            exit 1
            ;;
    esac
}

main "$@"
