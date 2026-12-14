#!/bin/sh
#
# bl706_upgrade.sh - BL706/BL702 sub-board firmware upgrade (Zigbee / Thread)
#
# Usage:
#   bl706_upgrade.sh fetch   <zigbee|thread> <path|file://..|https://..> [sha256]
#   bl706_upgrade.sh flash   <zigbee|thread>
#   bl706_upgrade.sh upgrade <zigbee|thread> <path|file://..|https://..> [sha256]
#   bl706_upgrade.sh doctor
#
#   fetch   download/copy the image, verify it, put it in the staging area
#           (does not touch the chip, does not stop services, can be aborted)
#   flash   flash the staged image (takes the serial port, resets the chip)
#   upgrade fetch + flash in one go (command line / production / field service)
#   doctor  check the runtime environment (commands, python deps, directory permissions)
#
# Relation to the original script:
#   This script sources bl706_func.sh and only borrows the GPIO helpers
#   (reset_module / enter_isp_mode / disable_isp); pin numbers stay maintained
#   in the original script. The original script needs one line before the final
#   `case "$1" in` (factory behavior unchanged):
#       [ -n "$BL706_LIB_ONLY" ] && return 0
#
# Exit codes:
#   0   success
#   1   usage error
#   2   bad chip argument
#   3   another upgrade is already running
#   4   fetch / verification failed (the chip was not touched)
#   5   failed to stop services or the serial port is still busy (chip untouched)
#   6   flash failed (after retries; the chip may have no firmware)
#   7   environment problem (missing command/tool/dependency, directory not writable)
#   143 terminated by a signal (TERM / INT / HUP)
#
# stdout contract (parsed by supervisor):
#   STATE: <phase>     fetching verifying preparing flashing erasing writing
#                      verifying_flash done
#   PROGRESS: <0-100>  write progress percentage
#   STAGED: <path>     image is in the staging area
#   VARIANT: <blz|zigate|thread>  detected firmware variant (supervisor updates host config)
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

# Current 1m whole-flash images (blz / zigate / thread) are all this size.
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
Usage: $0 fetch   <zigbee|thread> <path|file://..|https://..> [sha256]
       $0 flash   <zigbee|thread>
       $0 upgrade <zigbee|thread> <path|file://..|https://..> [sha256]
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

staged_path() { echo "$STAGE/$1.staged.bin"; }

LOCKED=0
acquire_lock() {
    [ "$LOCKED" = 1 ] && return 0
    need flock
    exec 9>"$LOCK" || { echo "ERROR: cannot open lock file $LOCK"; exit 7; }
    flock -n 9 || { echo "ERROR: another upgrade is running"; exit 3; }
    LOCKED=1
}

load_lib() {   # borrow the GPIO helpers from the original script
    [ -f "$BL706_FUNC" ] || { echo "ERROR: $BL706_FUNC not found"; exit 7; }
    grep -q 'BL706_LIB_ONLY' "$BL706_FUNC" \
        || { echo "ERROR: $BL706_FUNC has no BL706_LIB_ONLY guard (see header of this script)"; exit 7; }
    BL706_LIB_ONLY=1
    . "$BL706_FUNC"
}

ensure_tool() {   # first use: unpack the Bouffalo tool (bl706_func.sh does the same)
    [ -f "$BFLB_TOOL" ] && return 0
    [ -f "$BL706_DIR/bflb_iot.tar.gz" ] \
        || { echo "ERROR: bflb tool not found: $BFLB_TOOL (and no $BL706_DIR/bflb_iot.tar.gz)"; return 1; }
    echo "INFO: extracting $BL706_DIR/bflb_iot.tar.gz"
    tar -xzf "$BL706_DIR/bflb_iot.tar.gz" -C "$BL706_DIR" \
        || { echo "ERROR: failed to extract $BL706_DIR/bflb_iot.tar.gz"; return 1; }
    [ -f "$BFLB_TOOL" ] || { echo "ERROR: bflb tool still missing after extraction: $BFLB_TOOL"; return 1; }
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
    _sz=$(stat -c %s "$1")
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
# Markers in the current 1m whole images:
#   blz    -> 3R_BL702_... (and no OpenThread/)
#   zigate -> Zigate Dongle
#   thread -> OpenThread/
# A future Thread version string may also contain 3R_BL702_, so OpenThread/ wins and
# the Zigbee check excludes it.
detect_variant() {   # $1=file $2=chip; returns 1 if it cannot be identified
    case "$2" in
        thread)
            grep -a -q 'OpenThread/' "$1" && echo thread
            ;;
        zigbee)
            if grep -a -q 'OpenThread/' "$1"; then
                return 1
            elif grep -a -q 'Zigate Dongle' "$1"; then
                echo zigate
            elif grep -a -q '3R_BL702_' "$1"; then
                echo blz
            else
                return 1
            fi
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
    need curl sha256sum stat awk tr grep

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

ISP=0
OK=0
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
    # On success move the staged image to last-good; on failure keep it for retry
    if [ "$OK" = 1 ]; then mv -f "$img" "$STAGE/$chip.last-good.bin"; fi
    exit $rc
}

flash_staged() {   # $1=chip
    chip=$1
    port=$(port_of "$chip") || { echo "ERROR: bad chip '$chip' (use zigbee|thread)"; exit 2; }
    need timeout fuser gpioset grep tr cut awk tar "$PYTHON"
    mkdir -p "$LOGDIR" "$STAGE" || { echo "ERROR: cannot create $LOGDIR / $STAGE"; exit 7; }
    img=$(staged_path "$chip")
    [ -f "$img" ] || { echo "ERROR: no staged image for $chip, run fetch first"; exit 4; }
    variant=$(detect_variant "$img" "$chip") && echo "INFO: variant=$variant"

    acquire_lock
    ensure_tool || exit 7

    log="$LOGDIR/$chip-$(date +%Y%m%d-%H%M%S)"
    find "$LOGDIR" -type f -name "$chip-*" -mtime +"$LOG_KEEP_DAYS" -exec rm -f {} \; 2>/dev/null

    trap cleanup EXIT
    trap 'exit 143' INT TERM HUP

    echo "STATE: preparing"
    stop_services "$chip" "$port" || exit 5

    ISP=1
    n=0
    while :; do
        n=$((n+1))
        echo "STATE: flashing attempt=$n"
        enter_isp_mode "$chip"
        run_tool "$port" "$img" "$log.try$n.log"
        _rc=$?
        if flash_ok "$_rc" "$log.try$n.log"; then
            break
        fi
        echo "WARN: attempt $n failed (rc=$_rc), log: $log.try$n.log"
        [ "$n" -ge 3 ] && { echo "ERROR: flashing failed after $n attempts"; exit 6; }
    done

    _cid=$(grep -oE '[Cc]hip[Ii][Dd]: [0-9a-f]*' "$log.try$n.log.txt" | awk '{print $2}')
    [ -n "$_cid" ] && echo "INFO: chip_id=$_cid"

    disable_isp "$chip"
    reset_module "$chip"
    ISP=0
    sleep 1
    OK=1
    echo "STATE: done"
}

# ---------------------------------------------------------------- doctor
chk() {   # chk <description> <command...>
    _d=$1; shift
    if "$@" >/dev/null 2>&1; then echo "OK:   $_d"; else echo "FAIL: $_d"; DOCTOR_BAD=1; fi
}

doctor() {
    DOCTOR_BAD=0
    for c in flock timeout curl sha256sum stat awk fuser gpioset "$PYTHON"; do
        chk "command: $c" command -v "$c"
    done
    chk "bl706_func.sh exists ($BL706_FUNC)"            test -f "$BL706_FUNC"
    chk "bl706_func.sh has BL706_LIB_ONLY guard"        grep -q 'BL706_LIB_ONLY' "$BL706_FUNC"
    chk "bflb tool extracted or tarball present" \
        sh -c "test -f '$BFLB_TOOL' || test -f '$BL706_DIR/bflb_iot.tar.gz'"
    if [ -d "$BL706_DIR/bflb_iot" ]; then
        chk "bflb tmp dir writable ($BL706_DIR/bflb_iot/chips/bl702/img_create_iot)" \
            test -w "$BL706_DIR/bflb_iot/chips/bl702/img_create_iot"
        chk "bflb loader dir writable ($BL706_DIR/bflb_iot/chips/bl702/eflash_loader)" \
            test -w "$BL706_DIR/bflb_iot/chips/bl702/eflash_loader"
    else
        chk "bflb package not extracted yet; $BL706_DIR writable" \
            test -w "$BL706_DIR"
    fi
    for m in serial Crypto ecdsa portalocker pylink cklink; do
        chk "python module: $m"                         "$PYTHON" -c "import $m"
    done
    chk "stage dir writable ($STAGE)"  sh -c "mkdir -p '$STAGE' && touch '$STAGE/.w' && rm -f '$STAGE/.w'"
    chk "log dir writable ($LOGDIR)"   sh -c "mkdir -p '$LOGDIR' && touch '$LOGDIR/.w' && rm -f '$LOGDIR/.w'"
    echo "INFO: python=$("$PYTHON" --version 2>&1)  manage_services=$MANAGE_SERVICES"
    [ "$DOCTOR_BAD" = 0 ] || exit 7
    echo "INFO: environment looks good"
}

# ---------------------------------------------------------------- main
main() {
    cmd=$1
    [ $# -gt 0 ] && shift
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
