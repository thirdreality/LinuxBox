#!/bin/sh
# refer to pinctrl-meson-axg.c
# 3R-LinuxBOx_MA v0.1 2022.11.11

reset_module()
{
    if [ "$1" = "zigbee" ]; then
        # pin A113X_RST_ZG: GPIOA_17
        gpioset 0 43=0    # Reset 拉低
        sleep 0.1
        gpioset 0 43=1    # Reset 释放
    elif [ "$1" = "thread" ]; then
        # Thread reset: 需要确认实际引脚
        gpioset 0 2=0
        sleep 0.1
        gpioset 0 2=1
    else
        echo "Invalid mode: $1. Use 'zigbee' or 'thread'."
        exit 1
    fi
    sleep 0.1
}

enter_isp_mode()
{
    if [ "$1" = "zigbee" ]; then
        # pin Z_ISP: GPIOA_16
        gpioset 0 42=1    # ISP 拉高 (进入 ISP 模式)
        sleep 0.1

        reset_module "zigbee"

        gpioset 0 42=0    # ISP 释放
    elif [ "$1" = "thread" ]; then
        # Thread boot: 需要确认实际引脚

        gpioset 0 4=1
        sleep 0.1

        reset_module "thread"

        gpioset 0 4=0
    else
        echo "Invalid mode: $1. Use 'zigbee' or 'thread'."
        exit 1
    fi

    sleep 0.1
}

disable_isp()
{
    if [ "$1" = "zigbee" ]; then
        # pin Z_ISP: GPIOA_16
        gpioset 0 42=0    # 确保 ISP 引脚为低
    elif [ "$1" = "thread" ]; then
        gpioset 0 4=0
    fi
    sleep 0.1
}

bflb_pip_install_dependence()
{
    #apt-get install python3-dev -y
    pip install pylink-square==0.5.0 --break-system-packages
    pip install pyserial==3.5 --break-system-packages
    pip install ecdsa==0.15 --break-system-packages
    pip install portalocker==2.0.0 --break-system-packages
    pip install pycryptodome==3.9.8 --break-system-packages
    pip install bflb-crypto-plus==1.0 --break-system-packages
    pip install pycklink==0.1.1 --break-system-packages
}

flash_firmware()
{
    mode=$1
    image_path=$2

    if [ "$mode" = "zigbee" ]; then
        port="/dev/ttyAML3"
        firmware="${image_path:-/usr/lib/firmware/bl706/partition_images/blz_whole_img.bin}"
        #firmware="${image_path:-/usr/lib/firmware/bl706/partition_images/zigate_whole_img.bin}"
    elif [ "$mode" = "zigate" ]; then
        port="/dev/ttyAML3"
        firmware="${image_path:-/usr/lib/firmware/bl706/partition_images/zigate_whole_img.bin}"
        mode="zigbee"  # Set mode to zigbee for subsequent processing
    elif [ "$mode" = "blz" ]; then
        port="/dev/ttyAML3"
        firmware="${image_path:-/usr/lib/firmware/bl706/partition_images/blz_whole_img.bin}"
        mode="zigbee"  # Set mode to zigbee for subsequent processing
    elif [ "$mode" = "thread" ]; then
        port="/dev/ttyAML6"
        firmware="${image_path:-/usr/lib/firmware/bl706/partition_images/thread_whole_img.bin}"
    else
        echo "Invalid mode: $mode. Use 'zigbee', 'zigate', 'blz' or 'thread'."
        exit 1
    fi

    if [ ! -f "$firmware" ]; then
        echo "Firmware not found: $firmware"
        exit 1
    fi

    if [ ! -d "/usr/lib/firmware/bl706/bflb_iot" ]; then
        bflb_pip_install_dependence
        tar -zxvf /lib/firmware/bl706/bflb_iot.tar.gz -C /lib/firmware/bl706/
    fi

    enter_isp_mode $mode

    echo "Burning Image, mode: $mode. port: $port . firmware: $firmware"
    python3 /usr/lib/firmware/bl706/bflb_iot/core/bflb_iot_tool.py --chipname=bl702 --port=$port --baudrate=921600 --addr=0x0 --firmware="$firmware" --single

    if [ $? -eq 0 ]; then
        echo "Burn successfully"
    else
        echo "Burning failed, try again"
        bflb_pip_install_dependence
        python3 /usr/lib/firmware/bl706/bflb_iot/core/bflb_iot_tool.py --chipname=bl702 --port=$port --baudrate=921600 --addr=0x0 --firmware="$firmware" --single
    fi

    disable_isp $mode
}

# When sourced by bl706_upgrade.sh, only load the GPIO helpers above.
[ -n "$BL706_LIB_ONLY" ] && return 0

case "$1" in
    start)
    mode=${2:-zigbee}  # default to zigbee if no second argument
    echo "BL706: start $mode ..."
    disable_isp $mode # Default to zigbee if mode not specified
    reset_module $mode
    ;;

    restart)
    mode=${2:-zigbee}  # default to zigbee if no second argument
    echo "BL706: restart $mode ..."
    disable_isp $mode # Default to zigbee if mode not specified
    reset_module $mode
    ;;

    flash)
    mode=${2:-zigbee}  # [zigbee|thread]: default to zigbee if no second argument
    image_path=${3:-}  # optional image file path; empty uses the partition_images default
    echo "BL706: flash $mode (image: ${image_path:-default}) ..."
    flash_firmware "$mode" "$image_path"
    disable_isp "$mode"
    reset_module "$mode"
    ;;

    install)
    echo "BL706: bflb_pip_install_dependence..."
    bflb_pip_install_dependence
    ;;

    *)
    echo "Usage: $0 {start [zigbee|thread]|restart [zigbee|thread]|flash [zigbee|thread] [image_path]|install}"
    exit 1
    ;;
esac

