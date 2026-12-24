#!/bin/sh
# Last modified: 2026-12-23
#
# bl706_upgrade.sh - BL706/BL702 sub-board firmware upgrade (Zigbee / Thread)
#
# Usage:
#   bl706_upgrade.sh fetch    <zigbee|thread> <path|file://..|https://..> [md5]
#   bl706_upgrade.sh flash    <zigbee|thread> [image]
#   bl706_upgrade.sh upgrade  <zigbee|thread> <path|file://..|https://..> [md5]
#   bl706_upgrade.sh commit   <zigbee|thread> <image>
#   bl706_upgrade.sh flash-local <zigbee|thread>
#   bl706_upgrade.sh doctor
#
#   fetch    download/copy the image, verify it, put it in the staging area
#            (does not touch the chip, does not stop services, can be aborted)
#   flash    flash the staged image, or the image given as the second argument
#            using the preinstalled Buildroot tool bundle
#   upgrade  fetch + flash in one go (command line / production / field service)
#   commit   save the image as $GOOD_DIR/lastest_*.bin after the loader verifies
#            the write (the read-only factory directory is never written)
#   flash-local flash the last known good image ($GOOD_DIR/lastest_*), or the
#            factory image when there is none
#   doctor   check the runtime environment (commands, python deps, directory permissions)
#
# bl706_func.sh supplies GPIO control, tool setup and burn verification.
#
# Rollback:
#   A failed flash is rolled back only when it got as far as erasing the chip;
#   before that the old firmware is still intact and nothing is touched.
#   Rollback order (flash-local uses the same order):
#     1. $GOOD_DIR/lastest_{zigbee,thread}_whole_img.bin
#        (zigbee also accepts the older lastest_blz_whole_img.bin)
#     2. $PARTITION_DIR/{zigbee,thread}_whole_img.bin, the factory image
#     3. give up
#
# Directories:
#   $PARTITION_DIR  factory images; read-only (squashfs + dm-verity on Buildroot),
#                   shipped and updated with the system image
#   $GOOD_DIR       last known good images; writable. On Buildroot it is the
#                   mount of /data/bl706/lastest_partition_images, so a factory
#                   reset of /data leaves it empty and rollback falls back to
#                   the factory image
#
#   The target selects the physical port and recovery file. Firmware protocol
#   and version are not inferred from the image or the target name.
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
#   BL706_GOOD_DIR         writable location for the last successful images
#                          (default $BL706_DIR/lastest_partition_images)
#   BL706_PARTITION_DIR    read-only factory images (default $BL706_DIR/partition_images)
#   BL706_FLASH_TIMEOUT    per-attempt flash timeout in seconds (default 120)
#   BL706_STAGE_NAME       staged file name; default <chip>.staged.bin. The
#                          supervisor sets it to the original OTA file name
#                          (for example thread_whole_img_20261126.bin).
#   BL706_DIR / BL706_FUNC / BL706_STAGE / BL706_LOGDIR / BL706_LOCK / BFLB_TOOL / PYTHON
#
# ---------------------------------------------------------------- configuration
BL706_DIR=${BL706_DIR:-/usr/lib/firmware/bl706}
BL706_FUNC=${BL706_FUNC:-$BL706_DIR/bl706_func.sh}
BFLB_TOOL=${BFLB_TOOL:-$BL706_DIR/bflb_iot/core/bflb_iot_tool.py}
PYTHON=${PYTHON:-python3}
STAGE=${BL706_STAGE:-/var/lib/bl706}
LOGDIR=${BL706_LOGDIR:-/var/log/bl706}
LOCK=${BL706_LOCK:-/run/hubv3-supervisor/bl706.lock}
# Factory images: read-only, never written by this script.
PARTITION_DIR=${BL706_PARTITION_DIR:-$BL706_DIR/partition_images}
# Last known good images: the only place this script saves a firmware image.
GOOD_DIR=${BL706_GOOD_DIR:-$BL706_DIR/lastest_partition_images}

BAUDRATE=921600
FLASH_TIMEOUT=${BL706_FLASH_TIMEOUT:-120}
MANAGE_SERVICES=${BL706_MANAGE_SERVICES:-1}
ALLOW_HTTP=${BL706_ALLOW_HTTP:-0}
LOG_KEEP_DAYS=30

# ---------------------------------------------------------------- common
usage() {
    cat <<EOF
Usage: $0 fetch    <zigbee|thread> <path|file://..|https://..> [md5]
       $0 flash    <zigbee|thread> [image]
       $0 upgrade  <zigbee|thread> <path|file://..|https://..> [md5]
       $0 commit   <zigbee|thread> <image>
       $0 flash-local <zigbee|thread>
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

# Keep the established lastest_blz name readable, but write the SDK's
# lastest_zigbee_whole_img.bin so both sides agree on the backup.
recovery_file_tag() {
    case "$1" in
        zigbee) echo zigbee ;;
        thread) echo thread ;;
        *) return 1 ;;
    esac
}

rollback_candidates() {
    _fam=$(recovery_file_tag "$1") || return 1
    echo "$GOOD_DIR/lastest_${_fam}_whole_img.bin"
    if [ "$_fam" = zigbee ]; then
        # Backups written by older supervisor versions.
        echo "$GOOD_DIR/lastest_blz_whole_img.bin"
    fi
    echo "$PARTITION_DIR/${1}_whole_img.bin"
}

rollback_image_for() {   # $1=chip; prints the first usable candidate
    for _c in $(rollback_candidates "$1"); do
        image_available "$_c" || continue
        echo "$_c"
        return 0
    done
    return 1
}

# Remember the image that is now running, so the next failed upgrade can go
# back to it. The copy is atomic (write to .part, then rename).
# GOOD_DIR is a mount of /data on Buildroot and is there before the first commit.
# Armbian ships nothing there, so it is created on first use. An existing
# directory is never touched (no chmod or chown): it may be a mount point.
ensure_good_dir() {
    if [ ! -d "$GOOD_DIR" ]; then
        # The mode must not depend on the caller's umask.
        (umask 022; mkdir -p "$GOOD_DIR") 2>/dev/null || {
            echo "ERROR: cannot create $GOOD_DIR (read-only filesystem?)"
            return 1
        }
        echo "INFO: created $GOOD_DIR"
    fi
    # Buildroot without /data mounted: the mount point is there, on the
    # read-only system partition.
    if [ ! -w "$GOOD_DIR" ]; then
        echo "ERROR: $GOOD_DIR is not writable (read-only filesystem: is /data mounted?)"
        return 1
    fi
}

commit_good_image() {   # $1=chip $2=image
    _fam=$(recovery_file_tag "$1") || return 1
    _dst="$GOOD_DIR/lastest_${_fam}_whole_img.bin"
    ensure_good_dir || return 1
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
    echo "ERROR: cannot save last known good image to $_dst"
    return 1
}

LOCKED=0
acquire_lock() {
    [ "$LOCKED" = 1 ] && return 0
    need flock
    mkdir -p "$(dirname "$LOCK")" || exit 7
    exec 9>"$LOCK" || { echo "ERROR: cannot open lock file $LOCK"; exit 7; }
    # Factory tools and probes still take the original lock exclusively.
    flock -s -n 9 || { echo "ERROR: another upgrade is running"; exit 3; }
    case "$1" in zigbee|thread) ;; *) echo "ERROR: invalid target"; exit 1 ;; esac
    exec 8>"$LOCK.$1" || exit 7
    flock -n 8 || { echo "ERROR: $1 upgrade is running"; exit 3; }
    LOCKED=1
}

load_lib() {
    [ -f "$BL706_FUNC" ] || { echo "ERROR: $BL706_FUNC not found"; exit 7; }
    grep -q 'BL706_LIB_ONLY' "$BL706_FUNC" \
        || { echo "ERROR: $BL706_FUNC has no BL706_LIB_ONLY guard (see header of this script)"; exit 7; }
    BL706_LIB_ONLY=1
    . "$BL706_FUNC"
    for helper in bl706_prepare_tool bl706_cleanup_tool bl706_flash_ok; do
        command -v "$helper" >/dev/null || { echo "ERROR: $BL706_FUNC lacks $helper"; exit 7; }
    done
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

image_available() {
    [ -f "$1" ] && [ -r "$1" ] && [ -s "$1" ]
}

# The release manifest publishes no checksum, so the caller supplies an MD5
# when it has one. Without a digest only readability is checked.
check_download() {
    image_available "$1" || { echo "ERROR: missing, unreadable or empty download"; return 1; }
    [ -n "$2" ] || return 0
    [ "${#2}" -eq 32 ] || { echo "ERROR: md5 must be 32 hex characters"; return 1; }
    _want=$(echo "$2" | tr 'A-F' 'a-f')
    case "$_want" in *[!0-9a-f]*) echo "ERROR: md5 is not hexadecimal"; return 1 ;; esac
    _got=$(md5sum "$1" | awk '{print $1}')
    [ "$_got" = "$_want" ] || { echo "ERROR: md5 mismatch (got $_got)"; return 1; }
}

fetch_stage() {   # $1=chip $2=source $3=md5 (optional)
    chip=$1; src=$2; sha=$3
    port_of "$chip" >/dev/null || { echo "ERROR: bad chip '$chip' (use zigbee|thread)"; return 2; }
    [ -n "$src" ] || { echo "ERROR: no source given"; return 2; }
    [ -z "$sha" ] || need md5sum awk tr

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
        if check_download "$part" "$sha"; then
            if mv -f "$part" "$(staged_path "$chip")"; then
                echo "STAGED: $(staged_path "$chip")"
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
    timeout "$FLASH_TIMEOUT" "$PYTHON" -u "$BFLB_TOOL" --chipname=bl702 --port="$1" \
        --baudrate="$BAUDRATE" --addr=0x0 --firmware="$2" --single >"$3" 2>&1 &
    TOOL_PID=$!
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
        sleep 1
    done
    wait "$TOOL_PID"; _rc=$?
    TOOL_PID=""
    p=$(tr '\r' '\n' <"$3" | grep -o '"progress":[0-9]*' | tail -1 | cut -d: -f2)
    if [ -n "$p" ] && [ "$p" != "$last" ]; then echo "PROGRESS: $p"; fi
    return $_rc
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
    # The service pre-start reader takes the same target lock.
    exec 8>&- 9>&-
    start_services
    bl706_cleanup_tool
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
        enter_isp_mode "$chip" || { echo "ERROR: cannot enter ISP mode"; return 1; }
        run_tool "$port" "$1" "$2.try$_n.log"
        _rc=$?
        FLASH_LAST_LOG="$2.try$_n.log"
        log_erased "$FLASH_LAST_LOG" && FLASH_ERASED=1
        bl706_flash_ok "$_rc" "$FLASH_LAST_LOG" && return 0
        echo "WARN: attempt $_n failed (rc=$_rc), log: $FLASH_LAST_LOG"
        [ "$_n" -ge 3 ] && return 1
    done
}

# Re-flash the last known good image after a failed upgrade. Only called when
# the chip was erased; the old firmware cannot be assumed to be intact.
# Ignore missing, empty or unreadable files. Try the next candidate on write failure.
rollback_flash() {   # $1=chip
    _tried=""
    for _rb in $(rollback_candidates "$1"); do
        image_available "$_rb" || continue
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
    need timeout fuser gpioset grep tr cut awk tail "$PYTHON"
    mkdir -p "$LOGDIR" "$STAGE" || { echo "ERROR: cannot create $LOGDIR / $STAGE"; exit 7; }
    image_available "$img" || { echo "ERROR: missing, unreadable or empty image: $img"; exit 4; }

    acquire_lock "$1"

    log="$LOGDIR/$chip-$(date +%Y%m%d-%H%M%S)"
    find "$LOGDIR" -type f -name "$chip-*" -mtime +"$LOG_KEEP_DAYS" -exec rm -f {} \; 2>/dev/null

    trap cleanup EXIT
    trap 'exit 143' INT TERM HUP

    bl706_prepare_tool || exit 7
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

    disable_isp "$chip" && reset_module "$chip" || exit 7
    ISP=0
    sleep 1

    echo "STATE: done"
}

# The supervisor requests this copy after the loader has verified the write.
commit_image() {   # $1=chip $2=image
    chip=$1
    img=$2
    [ -n "$img" ] || { echo "ERROR: no image given"; exit 1; }
    image_available "$img" || { echo "ERROR: missing, unreadable or empty image: $img"; exit 4; }
    commit_good_image "$chip" "$img" || exit 7
}

# Flash a local image without going through the network. Used by
# "supervisor ... flash" when no image is given; it picks the last known good
# image, then the factory one.
flash_local_image() {   # $1=chip [$2=explicit image]
    chip=$1
    if [ -n "$2" ]; then
        flash_staged "$chip" "$2"
        return $?
    fi
    img=$(rollback_image_for "$chip") || {
        echo "ERROR: no local image (no lastest_*, no factory image)"
        exit 4
    }
    echo "INFO: local image: $img"
    flash_staged "$chip" "$img"
}

# ---------------------------------------------------------------- doctor
chk() {   # chk <description> <command...>
    _d=$1; shift
    if "$@" >/dev/null 2>&1; then echo "OK:   $_d"; else echo "FAIL: $_d"; DOCTOR_BAD=1; fi
}

doctor() {
    DOCTOR_BAD=0
    for c in flock timeout curl md5sum awk fuser gpioset mktemp cp "$PYTHON"; do
        chk "command: $c" command -v "$c"
    done
    chk "bl706_func.sh exists ($BL706_FUNC)"            test -f "$BL706_FUNC"
    chk "bl706_func.sh has BL706_LIB_ONLY guard"        grep -q 'BL706_LIB_ONLY' "$BL706_FUNC"
    if [ -f "$BFLB_TOOL" ]; then
        chk "bflb tool version 1.8.6"                   grep -q 'VERSION = "1.8.6"' "$BL706_DIR/bflb_iot/config.py"
        chk "bflb flash configs exist"                  test -d "$BL706_DIR/bflb_iot/utils/flash/bl702"
        chk "bflb tool runs ($BFLB_TOOL --help)"        "$PYTHON" "$BFLB_TOOL" --help
        chk "temporary workspace writable" test -w /tmp
    elif [ -f /etc/armbian-release ]; then
        chk "Armbian tool archive" test -r "$BL706_DIR/bflb_iot.tar.gz"
    else
        chk "Buildroot tool preinstalled" test -r "$BFLB_TOOL"
    fi
    # UART flashing only needs these four. pylink/cklink are optional
    # debug-probe backends and are patched to import optionally in 1.8.6.
    for m in serial Crypto ecdsa portalocker; do
        chk "python module: $m"                         "$PYTHON" -c "import $m"
    done
    chk "stage dir writable ($STAGE)"  sh -c "mkdir -p '$STAGE' && touch '$STAGE/.w' && rm -f '$STAGE/.w'"
    chk "log dir writable ($LOGDIR)"   sh -c "mkdir -p '$LOGDIR' && touch '$LOGDIR/.w' && rm -f '$LOGDIR/.w'"
    if [ ! -d "$GOOD_DIR" ]; then _gs="missing, created by the first commit"
    elif [ -w "$GOOD_DIR" ]; then _gs=writable
    else _gs="read-only (is /data mounted?)"; fi
    echo "INFO: factory images $PARTITION_DIR; last known good $GOOD_DIR ($_gs)"
    echo "INFO: python=$("$PYTHON" --version 2>&1)  manage_services=$MANAGE_SERVICES"
    [ "$DOCTOR_BAD" = 0 ] || exit 7
    echo "INFO: environment looks good"
}

# The sub-board is present on Armbian too: same ports, same GPIO lines, same
# firmware paths. Only the system image needs recovery + swupdate. On Buildroot
# still require exactly one valid Hub entry in sw-versions, so a stray file
# cannot pretend to be a Hub image.
require_supported_platform() {
    if [ -e /etc/armbian-release ]; then
        return 0
    fi
    if [ ! -r /etc/sw-versions ] ||
       ! LC_ALL=C awk '
           { sub(/\r$/, "") }
           $1 ~ /^hubv3[bl]?$/ {
               count++
               if (NF != 2 || length($2) >= 64 || $2 !~ /^[0-9][a-zA-Z0-9._+-]*$/) bad=1
           }
           END { exit (count != 1 || bad) }
       ' /etc/sw-versions; then
        echo "ERROR: BL706 upgrade requires Armbian or Buildroot with a valid Hub entry in /etc/sw-versions"
        exit 7
    fi
}

# ---------------------------------------------------------------- main
main() {
    cmd=$1
    [ $# -gt 0 ] && shift
    case "$cmd" in
        fetch|commit) require_supported_platform ;;
        flash|upgrade|flash-local) require_supported_platform; load_lib ;;
    esac
    case "$cmd" in
        doctor)
            doctor
            ;;
        fetch)
            mkdir -p "$STAGE" || { echo "ERROR: cannot create $STAGE"; exit 7; }
            acquire_lock "$1"
            fetch_stage "$@"
            exit $?
            ;;
        flash)
            flash_staged "$@"
            ;;
        commit)
            acquire_lock "$1"
            commit_image "$@"
            ;;
        flash-local)
            flash_local_image "$@"
            ;;
        upgrade)
            mkdir -p "$STAGE" || { echo "ERROR: cannot create $STAGE"; exit 7; }
            acquire_lock "$1"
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
