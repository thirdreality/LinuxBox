#!/bin/sh
# HubV3 / HubV3B / HubV3L. The periphs bank has different numbers on the two kernels.
BL706_DIR=${BL706_DIR:-/usr/lib/firmware/bl706}
BFLB_IOT_DIR=$BL706_DIR/bflb_iot
BFLB_TOOL=${BFLB_TOOL:-$BFLB_IOT_DIR/core/bflb_iot_tool.py}
PYTHON=${PYTHON:-python3}
export PYTHONWARNINGS='ignore::SyntaxWarning'
export PYTHONDONTWRITEBYTECODE=1
if [ -f /etc/armbian-release ]; then
    GPIOCHIP=gpiochip0
else
    GPIOCHIP=gpiochip1
fi

pins_for() {
    case "$1" in
        zigbee|blz) RST_LINE=1;  ISP_LINE=3;  PORT=/dev/ttyAML3 ;;
        thread)     RST_LINE=27; ISP_LINE=29; PORT=/dev/ttyAML6 ;;
        *) echo "Invalid mode: $1. Use zigbee, blz or thread." >&2; return 1 ;;
    esac
}

reset_module() {
    pins_for "$1" || return 1
    gpioset "$GPIOCHIP" "$RST_LINE=0" || return 1
    sleep 0.1
    gpioset "$GPIOCHIP" "$RST_LINE=1" || return 1
    sleep 0.1
}

enter_isp_mode() {
    pins_for "$1" || return 1
    gpioset "$GPIOCHIP" "$ISP_LINE=1" || return 1
    sleep 0.1
    reset_module "$1" || return 1
    disable_isp "$1"
}

disable_isp() {
    pins_for "$1" || return 1
    gpioset "$GPIOCHIP" "$ISP_LINE=0" || return 1
    sleep 0.1
}

bl706_install_deps() {
    [ -f /etc/armbian-release ] || { echo 'Buildroot requires a preinstalled flashing environment.' >&2; return 1; }
    "$PYTHON" -m pip install --break-system-packages pylink-square==0.5.0 pyserial==3.5 \
        ecdsa==0.15 portalocker==2.0.0 pycryptodome==3.9.8 bflb-crypto-plus==1.0 pycklink==0.1.1
}

# The loader generates files under chips/bl702 and log. Use a temporary copy
# when the preinstalled tool resides on a read-only Buildroot filesystem.
BL706_WORK=
bl706_prepare_tool() {
    if [ ! -f "$BFLB_TOOL" ] && [ -f /etc/armbian-release ]; then
        [ -r "$BL706_DIR/bflb_iot.tar.gz" ] || { echo 'Missing bflb_iot.tar.gz' >&2; return 1; }
        "$PYTHON" -c 'import serial, Crypto, ecdsa, portalocker, pylink, cklink' 2>/dev/null || bl706_install_deps || return 1
        tar -xzf "$BL706_DIR/bflb_iot.tar.gz" -C "$BL706_DIR" || return 1
    fi
    [ -r "$BFLB_TOOL" ] || { echo "Missing preinstalled tool: $BFLB_TOOL" >&2; return 1; }
    [ "$BFLB_TOOL" = "$BFLB_IOT_DIR/core/bflb_iot_tool.py" ] || return 0
    awk -F '"' '/^[[:space:]]*VERSION[[:space:]]*=[[:space:]]*"/ {
        split($2,v,"[.]"); ok=(v[1]+0>1 || (v[1]+0==1 && (v[2]+0>8 || (v[2]+0==8 && v[3]+0>=6)))); exit
    } END {exit !ok}' "$BFLB_IOT_DIR/config.py" || { echo 'Bouffalo tool 1.8.6 or newer required' >&2; return 1; }
    if [ ! -w "$BFLB_IOT_DIR/chips/bl702/img_create_iot" ] || [ ! -w "$BFLB_IOT_DIR/chips/bl702/eflash_loader" ]; then
        BL706_WORK=$(mktemp -d /tmp/bl706-tool.XXXXXX) || return 1
        cp -R "$BFLB_IOT_DIR" "$BL706_WORK/bflb_iot" || return 1
        BFLB_TOOL=$BL706_WORK/bflb_iot/core/bflb_iot_tool.py
    fi
}

bl706_cleanup_tool() {
    if [ -n "$BL706_WORK" ]; then rm -rf "$BL706_WORK"; BL706_WORK=; fi
}

# The loader can return zero on a failed burn. Require its verify and SHA records.
bl706_flash_ok() {
    [ "$1" -eq 0 ] || return 1
    tr '\r' '\n' < "$2" > "$2.txt" || return 1
    awk '/\[All Success\]/ {done=1} /Verify success/ {verified=1}
        /Sha caled by host:/ {host[$NF]=1}
        /Sha caled by dev:/ {dev[$NF]=1; seen=1}
        END {
            if (!done || !verified || !seen) exit 1
            for (hash in dev) if (length(hash)!=64 || hash !~ /^[[:xdigit:]]+$/ || !(hash in host)) exit 1
        }' "$2.txt"
}

# bl706_upgrade.sh sources the helpers without dispatching its own arguments here.
[ "${BL706_LIB_ONLY:-}" = 1 ] && return 0

finish_flash() {
    result=$?
    trap - EXIT INT TERM HUP
    if [ "$in_isp" = 1 ]; then
        disable_isp "$mode" || result=1
        reset_module "$mode" || result=1
    fi
    bl706_cleanup_tool
    rm -f "$burn_log" "$burn_log.txt"
    exit "$result"
}

flash_firmware() {
    # Factory images: read-only, only ever read here.
    image_dir=${BL706_PARTITION_DIR:-$BL706_DIR/partition_images}
    firmware=${2:-$image_dir/${1}_whole_img.bin}
    if [ ! -f "$firmware" ] || [ ! -r "$firmware" ] || [ ! -s "$firmware" ]; then
        echo "Missing, unreadable or empty image: $firmware" >&2
        return 1
    fi
    lock=${BL706_LOCK:-/run/hubv3-supervisor/bl706.lock}
    mkdir -p "$(dirname "$lock")" || return 1
    exec 9>"$lock" || return 1
    flock -n 9 || { echo 'BL706 flash busy' >&2; return 1; }
    burn_log=$(mktemp /tmp/bl706-flash.XXXXXX) || return 1
    in_isp=0
    trap finish_flash EXIT
    trap 'exit 143' INT TERM HUP
    bl706_prepare_tool || return 1
    echo "Burning $1 on $PORT from $firmware"
    for attempt in 1 2; do
        in_isp=1
        enter_isp_mode "$1" || return 1
        # Show the loader's output as it arrives and keep a copy for the
        # verify/sha checks below. Redirecting the output to a file and
        # printing it after the burn made the whole flash look hung until it
        # finished; -u stops python from buffering when stdout is not a tty.
        # Not a pipeline: dash has no pipefail, so the exit status would be
        # tail's rather than the loader's.
        : >"$burn_log"
        "$PYTHON" -u "$BFLB_TOOL" --chipname=bl702 --port="$PORT" --baudrate=921600 \
            --addr=0x0 --firmware="$firmware" --single >"$burn_log" 2>&1 &
        tool_pid=$!
        tail -f "$burn_log" &
        tail_pid=$!
        wait "$tool_pid"
        tool_rc=$?
        kill "$tail_pid" 2>/dev/null
        wait "$tail_pid" 2>/dev/null
        bl706_flash_ok "$tool_rc" "$burn_log" && return 0
        echo "Burn attempt $attempt failed" >&2
    done
    return 1
}

mode=${2:-zigbee}
[ "$mode" != blz ] || mode=zigbee
case "${1:-}" in
    start|restart)
        disable_isp "$mode" && reset_module "$mode"
        ;;
    flash)
        pins_for "$mode" && flash_firmware "$mode" "${3:-}"
        ;;
    install) bl706_install_deps ;;
    *) echo "Usage: $0 {start|restart|flash} [zigbee|blz|thread] [image_path] | install" >&2; exit 1 ;;
esac
