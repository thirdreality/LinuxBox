#!/bin/bash

# Do not use set -e to avoid aborting the whole script when a single command fails
# set -e

SCRIPT="HubV3"

# 重置过程中任何 dpkg/apt 交互提示(debconf、apt-listchanges)都没人回答,会一直挂到超时
export DEBIAN_FRONTEND=noninteractive
export APT_LISTCHANGES_FRONTEND=none

# supervisor 触发重置时，是 fork 后直接用 /bin/bash 执行本脚本，不经过 hubv3-factory-reset.service。
# 所以本脚本和 supervisor 在同一个 supervisor.service cgroup 里。那个 unit 没有设置 KillMode
# （默认是 control-group），并且是 Restart=on-failure：只要 supervisor 在重置中途崩溃、被 restart
# 或被 stop，systemd 就会把整个 cgroup 连同本脚本一起杀掉，设备会停在半重置状态。
# 这里用 systemd-run --scope 把自己放进一个独立的 scope 重新执行。systemd-run 会原地 exec
# 目标命令，PID 不变，supervisor 的 waitpid 和输出重定向（/var/log/factory-reset.log）都照常工作，
# 只是脱离了 supervisor 的 cgroup。如果是手动 systemctl start hubv3-factory-reset 运行的，
# 本来就有独立的 cgroup，不需要这一步。
if [ -z "${HUBV3_FR_SCOPED:-}" ] && [ -d /run/systemd/system ] && command -v systemd-run >/dev/null 2>&1 \
   && ! grep -q 'hubv3-factory-reset\.service' /proc/self/cgroup 2>/dev/null; then
    # 不用 exec：如果 systemd-run 建 scope 失败（dbus 卡住等），exec 之后脚本就没了，重置根本不会执行。
    # 改成作为子进程运行，子进程一启动就写 marker。父进程拿 marker 判断子进程有没有真正跑起来：
    # 跑起来了就沿用它的退出码退出；没跑起来就退回到原 cgroup 里继续执行。
    # 代价是 PID 会变；不过 supervisor 等的是父进程，父进程会一直等到子进程结束（正常情况下子进程会直接重启设备）。
    # 万一 supervisor 的 cgroup 被杀，死的只是父进程，scope 里的子进程会继续跑完。
    export HUBV3_FR_SCOPED=1
    export HUBV3_FR_MARKER="/run/hubv3-factory-reset.scoped.$$"
    rm -f "$HUBV3_FR_MARKER"
    _fr_rc=0
    systemd-run --scope --quiet --collect --unit="hubv3-factory-reset-run-$$" \
        --description="Hubv3 factory reset (detached from caller cgroup)" \
        /bin/bash "$(readlink -f "$0")" "$@" || _fr_rc=$?
    if [ -e "$HUBV3_FR_MARKER" ]; then
        rm -f "$HUBV3_FR_MARKER"
        exit "$_fr_rc"
    fi
    echo "WARNING: systemd-run --scope failed (rc=$_fr_rc); continuing in caller cgroup" >&2
    unset HUBV3_FR_SCOPED HUBV3_FR_MARKER
fi
# 在 scope 里的子进程：先告诉父进程“已经跑起来了”
if [ -n "${HUBV3_FR_MARKER:-}" ]; then : > "$HUBV3_FR_MARKER" 2>/dev/null || true; fi

# OTBR 老形态的 SysV 脚本(feb106c 之前;otbr-nat44 更早一代才有)
FIREWALL_SERVICE="/etc/init.d/otbr-firewall"
NAT44_SERVICE="/etc/init.d/otbr-nat44"
# OTBR 新形态的防火墙脚本(setup/teardown 由 otbr-agent.service 的 drop-in 成对调用)
OTBR_FIREWALL_SCRIPT="/usr/lib/thirdreality/otbr-firewall.sh"
SYSCTL_ACCEPT_RA_FILE="/etc/sysctl.d/60-otbr-accept-ra.conf"
SYSCTL_IP_FORWARD_FILE="/etc/sysctl.d/60-otbr-ip-forward.conf"

DPKG_LOCK_FILES=(
    "/var/lib/dpkg/lock-frontend"
    "/var/lib/dpkg/lock"
    "/var/cache/apt/archives/lock"
    "/var/lib/apt/lists/lock"
)
DPKG_READY=0
# 等待其他进程释放 dpkg 锁的最长秒数;超时后才 TERM/KILL 持锁进程
DPKG_LOCK_WAIT=120

# U 盘同步(hubv3-usb-sync.sh)装进来、但不带 thirdreality- 前缀的包,重置时一并 purge。
# 包名取 deb 的 Package 字段(即 install_deb_if_needed 的第二个参数)。
# TODO: install_zwave_debs 目前还是空函数,zwave 的包名定下来后加到这里。
EXTRA_PURGE_PACKAGES=(gm3server)

function _ts() { date '+%Y-%m-%d %H:%M:%S'; }
# 只有输出到终端时才带 ANSI 颜色。作为 service 运行时 stdout 是 journal,
# supervisor 还可能重定向到 /var/log/factory-reset.log,颜色码在这两处都会变成乱码。
if [ -t 1 ]; then
    _C_INFO='\e[1;34m'; _C_ERR='\e[1;31m'; _C_RST='\e[0m'
else
    _C_INFO=''; _C_ERR=''; _C_RST=''
fi
function print_info()  { echo -e "${_C_INFO}[$( _ts )] [${SCRIPT}] INFO:${_C_RST} $1"; }
function print_error() { echo -e "${_C_ERR}[$( _ts )] [${SCRIPT}] ERROR:${_C_RST} $1"; }

# Helper: check whether a systemd service unit exists on this system.
# Returns 0 if the unit is known, non-zero otherwise.
service_exists() {
    local unit="$1"
    systemctl list-unit-files "$unit" >/dev/null 2>&1 || systemctl status "$unit" >/dev/null 2>&1
}

# Helper: 包在 dpkg 数据库里是否还有残留(ii / iU / iF / rc 等,只要不是 not-installed)。
# 不能只看 service unit:unit 已经没了、包却还在(比如之前 purge 失败)时也要能清掉。
pkg_present() {
    local st
    st=$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null) || return 1
    case "$st" in
        ""|not-installed) return 1 ;;
    esac
    return 0
}

# 所有 apt-get 调用都带锁等待:wait_for_dpkg_lock 之后如果又有别的进程(例如 U 盘同步的
# dpkg -i)抢到锁,apt 最多等 60 秒,而不是立刻失败。这个函数会遮蔽同名命令,但对 xargs
# 这类外部调用无效,所以本脚本里不要再写 "xargs apt-get"。
apt-get() { command apt-get -o DPkg::Lock::Timeout=60 "$@"; }

# nodejs / mosquitto 是出厂基础组件(见 Zigbee 清理函数里的注释),重置时不能删。但如果它们
# 当初是作为 thirdreality-* 包的依赖装进来的(apt 标记为 auto),purge 那些包之后
# apt-get autoremove 会把它们一起带走。所以要在第一次 autoremove 之前改标为 manual。
BASE_PACKAGES=(nodejs mosquitto)
protect_base_packages() {
    local p
    for p in "${BASE_PACKAGES[@]}"; do
        if apt-mark showauto "$p" 2>/dev/null | grep -qx "$p"; then
            print_info "Marking base package $p as manually installed (protect from autoremove)"
            apt-mark manual "$p" >/dev/null 2>&1 || print_error "apt-mark manual $p failed"
        fi
    done
}

error_handler() {
    local lineno=$1
    print_error "Error occurred at line $lineno (continuing anyway)"
}

# set -E 让 ERR trap 在函数和子 shell 里也生效。不加的话,出错几乎都发生在 remove_* 函数内部,
# 日志里一条 "Error occurred at line" 都看不到。if / && / || 条件里的失败不会触发 trap。
set -E
trap 'error_handler $LINENO' ERR

APT_AUTO_SERVICES=(
    "apt-daily.service"
    "apt-daily-upgrade.service"
    "unattended-upgrades.service"
)

APT_AUTO_TIMERS=(
    "apt-daily.timer"
    "apt-daily-upgrade.timer"
)

get_trhub_model() {
  if [ -f /etc/armbian-release ]; then
    local board=$(grep "^BOARD=" /etc/armbian-release | cut -d'=' -f2)
    if [ -n "$board" ]; then
      echo "$board"
    else
      echo "trhubv3"
    fi
  else
    echo "trhubv3"
  fi
}

# disable 之前把每个 unit 的原始状态(systemctl is-enabled 的输出)记到文件里,restore 时
# 按记录还原,而不是无条件 enable —— 出厂镜像如果本来就关着 unattended-upgrades,重置后
# 不能被打开。记录写文件而不放变量:上一次重置如果中途被杀(超时、断电),这些 unit 还处于
# mask 状态,此时重新记录会把 "masked" 当成原始状态。所以记录文件已存在就沿用旧记录,
# 只有 restore 完成后才删除。
APT_UNIT_STATE_FILE="/var/lib/hubv3-factory-reset/apt-units.state"

function disable_apt_auto_services() {
    print_info "Disabling apt automatic update services (start)"
    local unit st
    if [ ! -s "$APT_UNIT_STATE_FILE" ]; then
        mkdir -p "${APT_UNIT_STATE_FILE%/*}" >/dev/null 2>&1 || true
        : > "${APT_UNIT_STATE_FILE}.tmp" 2>/dev/null || true
        for unit in "${APT_AUTO_SERVICES[@]}" "${APT_AUTO_TIMERS[@]}"; do
            st=$(systemctl is-enabled "$unit" 2>/dev/null || true)
            echo "$unit ${st:-not-found}" >> "${APT_UNIT_STATE_FILE}.tmp" 2>/dev/null || true
        done
        mv -f "${APT_UNIT_STATE_FILE}.tmp" "$APT_UNIT_STATE_FILE" >/dev/null 2>&1 || true
    else
        print_info "Reusing apt unit states saved by an earlier, interrupted run"
    fi
    print_info "Saved apt unit states: $(tr '\n' ' ' < "$APT_UNIT_STATE_FILE" 2>/dev/null)"

    for unit in "${APT_AUTO_SERVICES[@]}" "${APT_AUTO_TIMERS[@]}"; do
        systemctl stop "$unit" >/dev/null 2>&1 || true
        systemctl disable "$unit" >/dev/null 2>&1 || true
        systemctl mask "$unit" >/dev/null 2>&1 || true
    done
    print_info "Disabling apt automatic update services (done)"
}

function restore_apt_auto_services() {
    print_info "Restoring apt automatic update services (start)"
    local unit st
    for unit in "${APT_AUTO_SERVICES[@]}" "${APT_AUTO_TIMERS[@]}"; do
        st=$(awk -v u="$unit" '$1 == u {print $2; exit}' "$APT_UNIT_STATE_FILE" 2>/dev/null || true)
        case "$st" in
            masked|masked-runtime)
                # 原本就是 mask 的,保持不动
                ;;
            enabled)
                systemctl unmask "$unit" >/dev/null 2>&1 || true
                systemctl enable "$unit" >/dev/null 2>&1 || true
                ;;
            "")
                # 没有记录(状态文件没写成功):退回旧行为
                systemctl unmask "$unit" >/dev/null 2>&1 || true
                systemctl enable "$unit" >/dev/null 2>&1 || true
                ;;
            *)
                # disabled / static / indirect / not-found 等:只撤销我们加的 mask
                systemctl unmask "$unit" >/dev/null 2>&1 || true
                ;;
        esac
        # 不启动服务,因为马上就要 reboot 了
        print_info "    $unit -> ${st:-<no record, enabled>}"
    done
    rm -f "$APT_UNIT_STATE_FILE" >/dev/null 2>&1 || true
    rmdir "${APT_UNIT_STATE_FILE%/*}" >/dev/null 2>&1 || true
    print_info "Restoring apt automatic update services (done)"
}

function log_dpkg_lock_holders() {
    local file holders
    for file in "${DPKG_LOCK_FILES[@]}"; do
        if [ -f "$file" ]; then
            holders=$(fuser "$file" 2>/dev/null || true)
            if [ -n "$holders" ]; then
                print_info "Lock file $file held by PIDs: $holders"
                for pid in $holders; do
                    if [ -d "/proc/$pid" ]; then
                        local proc_info
                        proc_info=$(ps -p "$pid" -o pid=,ppid=,cmd= 2>/dev/null || true)
                        if [ -n "$proc_info" ]; then
                            print_info "    $proc_info"
                        fi
                    fi
                done
            else
                print_info "Lock file $file exists but fuser reported no holders; possible stale lock"
            fi
        fi
    done

    local running
    running=$(pgrep -a -f '(apt[-. ]|apt$|dpkg|unattended-upgrade)' 2>/dev/null || true)
    if [ -n "$running" ]; then
        print_info "Running package-management processes:\n$running"
    fi
}

function terminate_package_processes() {
    local killed_any=0
    local pids cmdline exe_path

    pids=$(pgrep -f 'apt|dpkg|unattended-upgrade' 2>/dev/null || true)
    for pid in $pids; do
        if [ -z "$pid" ] || ! kill -0 "$pid" >/dev/null 2>&1; then
            continue
        fi

        exe_path=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)
        cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)

        # 按可执行文件名匹配。旧写法 =~ /(apt|dpkg|unattended-upgrade)/ 要求名字后面还有 "/",
        # /usr/bin/dpkg、/usr/bin/apt-get 都匹配不上,只命中 /usr/lib/apt/methods/*。
        # unattended-upgrade 是 python 脚本,由下面的 cmdline 条件匹配。
        if [[ "${exe_path##*/}" =~ ^(apt|apt-get|apt-mark|aptitude|dpkg)$ ]] ||
           [[ "$cmdline" == *"/usr/share/unattended-upgrades/"* ]] ||
           [[ "$cmdline" == *"/usr/lib/apt/"* ]] ||
           [[ "$cmdline" == *"systemd-apt-"* ]]; then
            print_info "Killing PID $pid ($cmdline)"
            kill -9 "$pid" >/dev/null 2>&1 || true
            killed_any=1
        fi
    done

    if [ "$killed_any" -eq 0 ]; then
        print_info "No package-management processes required termination"
    fi
}

# 当前持有任一 dpkg/apt 锁的 PID(空格分隔,不含本脚本自己)。
function dpkg_lock_holders() {
    local existing=() f
    for f in "${DPKG_LOCK_FILES[@]}"; do
        if [ -e "$f" ]; then
            existing+=("$f")
        fi
    done
    if [ "${#existing[@]}" -eq 0 ]; then
        return 0
    fi
    fuser "${existing[@]}" 2>/dev/null | tr -s ' \t' '\n' | grep -E '^[0-9]+$' | grep -vx "$$" | sort -un | xargs
}

# 不删除锁文件:dpkg 用 fcntl 加锁,锁文件本来就一直存在。删掉它时如果还有进程持锁,
# 原进程拿着旧 inode 上的锁,我们的 apt-get 新建一个锁文件照样能拿到锁,结果是两个 dpkg
# 同时写数据库。正确做法是先等持锁进程自己退出,超时后再精确地结束它们。
function wait_for_dpkg_lock() {
    if [ "$DPKG_READY" -eq 1 ]; then
        return 0
    fi

    print_info "Ensuring dpkg is idle (start)"
    log_dpkg_lock_holders

    local waited=0 holders
    holders=$(dpkg_lock_holders)
    while [ -n "$holders" ] && [ "$waited" -lt "$DPKG_LOCK_WAIT" ]; do
        sleep 2
        waited=$((waited + 2))
        holders=$(dpkg_lock_holders)
    done

    if [ -n "$holders" ]; then
        print_info "dpkg still locked after ${waited}s by PIDs: $holders; sending TERM"
        kill -TERM $holders >/dev/null 2>&1 || true
        sleep 5
        holders=$(dpkg_lock_holders)
        if [ -n "$holders" ]; then
            print_info "Lock holders survived TERM, sending KILL: $holders"
            kill -KILL $holders >/dev/null 2>&1 || true
            sleep 1
        fi
    elif [ "$waited" -gt 0 ]; then
        print_info "dpkg lock released after ${waited}s"
    fi

    # 兜底:此刻没持锁、但随时可能去抢锁的 apt 前端 / unattended-upgrades
    terminate_package_processes

    # 被打断的安装要先配置完,后面的 purge 才能正常进行
    print_info "Repairing dpkg state (dpkg --configure -a only; skip apt-get -f install when no network)"
    dpkg --configure -a >/dev/null 2>&1 || true

    print_info "Ensuring dpkg is idle (done)"
    DPKG_READY=1
}

# ---------------------------------------------------------------------------
# OTBR 的清理按两代形态各写一份，两份都会被调用:现网既有已经升级到"总闸模型"的机器,
# 也有仍是老形态(otbr-agent/otbr-web 各自 enable、init.d 防火墙、外部 mDNSResponder)
# 的机器,单靠任一份都会漏。分界线是 2026-07 的 feb106c
# "feat(otbr-agent): Pair firewall setup/teardown and add hubv3 master switch"。
#
# 边界原则:**当前包拥有的文件一律交给 apt-get purge 删**(unit、/usr/sbin/otbr-*、
# /usr/share/otbr-web、/etc/default/otbr-*、/etc/sysctl.d/60-otbr-*、
# /etc/modules-load.d/otbr.conf、/usr/lib/thirdreality/* 等)。手工删这些会造成
# "dpkg 认为包还装着、文件却已消失"的不一致,之后同版本 deb 又会被 U 盘安装器判为
# "已是最新"跳过,反倒修不回来。这里只手工清理**当前包不再拥有的历史孤儿文件**
# (init.d 脚本、mDNSResponder 那一套)以及**运行期状态与全局配置**
# (ipset/iptables、rt_tables、sysctl、/var/lib/thread)。
#
# avahi 一律不碰:老形态用的是外部 mDNSResponder(mdnsd / libdns_sd / libnss_mdns),
# 与系统 avahi-daemon 无关,后者是共享组件。
# ---------------------------------------------------------------------------

# 新形态(feb106c 之后):hubv3-otbr-agent 是总闸,Wants=otbr-agent(后者又 Wants=otbr-web),
# otbr-agent 是 PartOf=hubv3、otbr-web 是 BindsTo=otbr-agent,因此只有总闸被 enable。
# 防火墙由 otbr-agent.service 的 ExecStartPre/ExecStopPost 调 otbr-firewall.sh 成对建拆。
function _remove_otbr_agent_current()
{
    if ! service_exists "hubv3-otbr-agent.service" && [ ! -x "${OTBR_FIREWALL_SCRIPT}" ]; then
        print_info "otbr (current layout) not present; skipping _remove_otbr_agent_current"
        return 0
    fi

    print_info "_remove_otbr_agent_current (start)"

    # 先停总闸:整条链随之停止,且 otbr-agent 的 ExecStopPost 会把防火墙规则拆掉。
    # 之后再逐个兜底,防止 unit 依赖关系已被改动。
    /usr/bin/systemctl stop hubv3-otbr-agent > /dev/null 2>&1 || true
    /usr/bin/systemctl stop otbr-web > /dev/null 2>&1 || true
    /usr/bin/systemctl stop otbr-agent > /dev/null 2>&1 || true

    /usr/bin/systemctl disable hubv3-otbr-agent > /dev/null 2>&1 || true
    /usr/bin/systemctl disable otbr-web > /dev/null 2>&1 || true
    /usr/bin/systemctl disable otbr-agent > /dev/null 2>&1 || true

    killall otbr-web otbr-agent > /dev/null 2>&1 || true

    # 兜底拆防火墙(ipset、OTBR_FORWARD_INGRESS/EGRESS 链、NAT64 的 mangle/nat/forward),
    # 应对 ExecStopPost 没跑到的情况;脚本本身是幂等的。
    if [ -x "${OTBR_FIREWALL_SCRIPT}" ]; then
        "${OTBR_FIREWALL_SCRIPT}" teardown > /dev/null 2>&1 || true
    fi

    # systemd drop-in:purge 正常也会带走,这里兜底 purge 失败的情况
    rm -f /etc/systemd/system/otbr-agent.service.d/firewall.conf > /dev/null 2>&1 || true
    rm -f /etc/systemd/system/otbr-web.service.d/ordering.conf > /dev/null 2>&1 || true
    rmdir /etc/systemd/system/otbr-agent.service.d > /dev/null 2>&1 || true
    rmdir /etc/systemd/system/otbr-web.service.d > /dev/null 2>&1 || true

    print_info "_remove_otbr_agent_current (done)"
}

# 老形态(feb106c 之前):otbr-agent / otbr-web 各自独立 enable,hubv3-otbr-agent 当时只是
# Type=oneshot 的一次性配置脚本(2025-10 的 a1c2d36 就已存在,语义与现在的总闸不同);
# 防火墙是 ot-br-posix 自带的 /etc/init.d/otbr-firewall,用 update-rc.d 注册。
# 更早一代(a2266f7 之前)还有 /etc/init.d/otbr-nat44、外部 mDNSResponder 一套,以及
# otbr-agent-init.sh 作为 ExecStartPre。这些文件新包都不再包含,属于孤儿,手工清理。
function _remove_otbr_agent_legacy()
{
    local found=0
    local f
    # 探测项必须是"只有老形态才有"的文件。注意不能用 /lib/thirdreality/hubv3-otbr-agent.sh:
    # 本系统是 usrmerge(/lib -> /usr/lib),它与新包安装的
    # /usr/lib/thirdreality/hubv3-otbr-agent.sh 是同一个文件,拿它当老形态标志会在纯新形态
    # 机器上恒为真,连带把新包的文件删掉,造成 dpkg 状态与磁盘不一致。
    for f in "${FIREWALL_SERVICE}" "${NAT44_SERVICE}" /etc/init.d/mdns /etc/nss_mdns.conf \
             /etc/dbus-1/system.d/otbr-agent.conf /usr/lib/thirdreality/otbr-agent-init.sh \
             /usr/lib/libnss_mdns.so.2 \
             /usr/lib/libnss_mdns-0.2.so /usr/lib/libdns_sd.so /usr/lib/libdns_sd.so.1; do
        if [ -e "$f" ]; then
            found=1
        fi
    done
    if [ "$found" -eq 0 ]; then
        print_info "otbr (legacy layout) not present; skipping _remove_otbr_agent_legacy"
        return 0
    fi

    print_info "_remove_otbr_agent_legacy (start)"

    # 老形态下这两个是各自 enable 的,新形态的清理只停总闸时会漏掉它们
    /usr/bin/systemctl stop otbr-web > /dev/null 2>&1 || true
    /usr/bin/systemctl stop otbr-agent > /dev/null 2>&1 || true
    /usr/bin/systemctl disable otbr-web > /dev/null 2>&1 || true
    /usr/bin/systemctl disable otbr-agent > /dev/null 2>&1 || true
    killall otbr-web otbr-agent > /dev/null 2>&1 || true

    # init.d 防火墙 / NAT44:先按 SysV 停,再摘掉 rcX.d 注册,最后删脚本本身
    for f in otbr-firewall otbr-nat44; do
        /usr/bin/systemctl stop "$f" > /dev/null 2>&1 || true
        /usr/bin/systemctl disable "$f" > /dev/null 2>&1 || true
    done
    if [ -x "${FIREWALL_SERVICE}" ]; then
        "${FIREWALL_SERVICE}" stop > /dev/null 2>&1 || true
    fi
    if [ -x "${NAT44_SERVICE}" ]; then
        "${NAT44_SERVICE}" stop > /dev/null 2>&1 || true
    fi
    if command -v update-rc.d > /dev/null 2>&1; then
        update-rc.d otbr-firewall remove > /dev/null 2>&1 || true
        update-rc.d otbr-nat44 remove > /dev/null 2>&1 || true
        update-rc.d mdns remove > /dev/null 2>&1 || true
    fi
    rm -f "${FIREWALL_SERVICE}" "${NAT44_SERVICE}" > /dev/null 2>&1 || true

    # 外部 mDNSResponder 一套(内置 mDNS 之前的形态)。注意与 avahi 无关,不要动 avahi。
    rm -f /etc/init.d/mdns /etc/nss_mdns.conf > /dev/null 2>&1 || true
    rm -f /etc/rc2.d/S52mdns /etc/rc3.d/S52mdns /etc/rc4.d/S52mdns /etc/rc5.d/S52mdns \
          /etc/rc0.d/K16mdns /etc/rc6.d/K16mdns > /dev/null 2>&1 || true
    rm -f /usr/lib/libnss_mdns.so.2 /usr/lib/libnss_mdns-0.2.so \
          /usr/lib/libdns_sd.so /usr/lib/libdns_sd.so.1 > /dev/null 2>&1 || true

    # otbr-agent 的 dbus 策略文件与老的 ExecStartPre 脚本,新包都不再安装
    if [ -e /etc/dbus-1/system.d/otbr-agent.conf ]; then
        rm -f /etc/dbus-1/system.d/otbr-agent.conf > /dev/null 2>&1 || true
        /usr/bin/systemctl reload dbus > /dev/null 2>&1 || true
    fi
    rm -f /usr/lib/thirdreality/otbr-agent-init.sh > /dev/null 2>&1 || true
    # 最早一代的 hubv3-otbr-agent.sh 曾写作 /lib/thirdreality/,但 usrmerge 下它与新包的
    # /usr/lib/thirdreality/hubv3-otbr-agent.sh 是同一个文件,所以这里不能删 ——
    # 那属于当前包拥有的文件,交给 purge。

    print_info "_remove_otbr_agent_legacy (done)"
}

# 对外入口:两代形态都清,然后 purge 包、收尾全局配置。
# 独立于 remove_homeassistant_core 调用 —— 以前它被塞在那个函数里,而那个函数在
# home-assistant.service 不存在时直接 return,导致没装 HA 的机器上 OTBR 永远清不掉。
remove_otbr_agent()
{
    print_info "remove_otbr_agent (start)"

    _remove_otbr_agent_current
    _remove_otbr_agent_legacy

    # 包自己的 prerm 才是权威拆除逻辑(停总闸、拆防火墙、删 drop-in、清 rt_tables/sysctl.d、
    # 删 /var/lib/thread),所以先让 purge 跑。失败只告警,不手工删包文件。
    # 不只看 ii:iU / iF / rc 这些半装或残留状态也要 purge
    if pkg_present thirdreality-otbr-agent; then
        apt-get purge -y thirdreality-otbr-agent > /dev/null 2>&1 || \
            print_error "purge thirdreality-otbr-agent failed; package files may remain (left in place on purpose to keep dpkg state consistent)"
    fi

    # 全局配置收尾:即使 purge 跑过也要复核,其中 /etc/sysctl.conf 里 postinst 追加的
    # optmem_max 从来没有任何 prerm 清理过。
    if [ -f /etc/iproute2/rt_tables ]; then
        sed -i.bak '/88[[:space:]]\+openthread/d' /etc/iproute2/rt_tables > /dev/null 2>&1 || true
        rm -f /etc/iproute2/rt_tables.bak > /dev/null 2>&1 || true
    fi
    if [ -f /etc/sysctl.conf ]; then
        sed -i '/^net\.core\.optmem_max=65536$/d' /etc/sysctl.conf > /dev/null 2>&1 || true
        sed -i '/^# OpenThread configuration$/d' /etc/sysctl.conf > /dev/null 2>&1 || true
    fi
    rm -f "${SYSCTL_ACCEPT_RA_FILE}" "${SYSCTL_IP_FORWARD_FILE}" > /dev/null 2>&1 || true
    rm -f /etc/modules-load.d/otbr.conf > /dev/null 2>&1 || true
    rm -rf /var/lib/thread > /dev/null 2>&1 || true

    systemctl daemon-reload > /dev/null 2>&1 || true
    sysctl -p /etc/sysctl.conf > /dev/null 2>&1 || true

    print_info "remove_otbr_agent (done)"
}

remove_homeassistant_core()
{
    if ! service_exists "home-assistant.service" && ! pkg_present thirdreality-hacore && \
       ! pkg_present thirdreality-hacore-config && ! pkg_present thirdreality-python3.13 && \
       ! pkg_present thirdreality-python3; then
        print_info "home-assistant (unit and packages) not present; skipping remove_homeassistant_core"
        return 0
    fi

    print_info "remove_homeassistant_core (start)"
    /usr/bin/systemctl stop home-assistant > /dev/null 2>&1 || true
    /usr/bin/systemctl stop matter-server > /dev/null 2>&1 || true

    /usr/bin/systemctl disable home-assistant > /dev/null 2>&1 || true
    /usr/bin/systemctl disable matter-server > /dev/null 2>&1|| true

    dpkg --configure -a > /dev/null 2>&1 || true

    apt-get purge -y thirdreality-hacore > /dev/null 2>&1 || true
    apt-get purge -y thirdreality-hacore-config > /dev/null 2>&1 || true
    apt-get purge -y thirdreality-python3.13 > /dev/null 2>&1 || true
    apt-get purge -y thirdreality-python3 > /dev/null 2>&1 || true

    apt-get autoremove -y >/dev/null 2>&1 || true
    systemctl daemon-reload || true

    # OTBR 的清理已移到独立的 remove_otbr_agent(主流程直接调用):它与 HA 无关,
    # 留在这里会被本函数开头"没有 home-assistant.service 就 return"挡掉。
    print_info "remove_homeassistant_core (done)"
}

remove_zigbee2mqtt()
{
    if ! service_exists "zigbee2mqtt.service" && ! pkg_present thirdreality-zigbee-mqtt && [ ! -d /opt/zigbee2mqtt ]; then
        print_info "zigbee2mqtt (unit, package and /opt dir) not present; skipping remove_zigbee2mqtt"
        return 0
    fi

    print_info "remove_zigbee2mqtt (start)"
    /usr/bin/systemctl stop zigbee2mqtt.service > /dev/null 2>&1|| true
    /usr/bin/systemctl disable zigbee2mqtt.service > /dev/null 2>&1 || true

    # Do NOT stop/disable mosquitto: it is a pre-installed base component and is
    # enabled by default. The device reboots at the end of factory reset, so
    # leaving it enabled lets it start automatically on the next boot.

    dpkg --configure -a > /dev/null 2>&1 || true

    apt-get purge -y thirdreality-zigbee-mqtt > /dev/null 2>&1 || true

    # NOTE: nodejs and mosquitto are now pre-installed base components of the
    # factory image (nodejs is also required by the openthread web UI, and
    # mosquitto is the shipped MQTT broker), so factory reset must NOT remove
    # them. Only the zigbee2mqtt application and its data are removed here.

    apt-get autoremove -y >/dev/null 2>&1 || true
    systemctl daemon-reload || true

    rm -rf /opt/zigbee2mqtt > /dev/null 2>&1 || true
    print_info "remove_zigbee2mqtt (done)"
}

remove_matter2mqtt()
{
    # Also check the directories: a service unit may be gone while the fabric
    # credentials in /var/lib survive an earlier manual uninstall.
    if ! service_exists "matter2mqtt.service" && [ ! -d /var/lib/matter2mqtt ] && [ ! -d /opt/matter2mqtt ]; then
        print_info "matter2mqtt not present; skipping remove_matter2mqtt"
        return 0
    fi

    print_info "remove_matter2mqtt (start)"
    /usr/bin/systemctl stop matter-ble-proxy.service > /dev/null 2>&1 || true
    /usr/bin/systemctl stop matter2mqtt.service > /dev/null 2>&1 || true

    /usr/bin/systemctl disable matter-ble-proxy.service > /dev/null 2>&1 || true
    /usr/bin/systemctl disable matter2mqtt.service > /dev/null 2>&1 || true

    # mosquitto stays: pre-installed base component (see remove_zigbee2mqtt)

    apt-get purge -y thirdreality-matter2mqtt > /dev/null 2>&1 || true

    # /opt may hold npm-runtime leftovers not owned by the package; /var/lib
    # holds the Matter fabric credentials and commissioned-node storage and
    # must not survive a factory reset.
    rm -rf /opt/matter2mqtt > /dev/null 2>&1 || true
    rm -rf /var/lib/matter2mqtt > /dev/null 2>&1 || true

    systemctl daemon-reload || true
    print_info "remove_matter2mqtt (done)"
}

remove_music_assistant()
{
    if ! service_exists "music-assistant.service" && ! pkg_present thirdreality-music-assistant; then
        print_info "music-assistant (unit and package) not present; skipping remove_music_assistant"
        return 0
    fi

    print_info "remove_music_assistant (start)"
    /usr/bin/systemctl stop music-assistant.service > /dev/null 2>&1 || true
    /usr/bin/systemctl disable music-assistant.service > /dev/null 2>&1 || true

    apt-get purge -y thirdreality-music-assistant > /dev/null 2>&1 || true
    print_info "remove_music_assistant (done)"
}

remove_linuxbox_bridge()
{
    if ! service_exists "linuxbox-hubv3-bridge.service" && ! pkg_present thirdreality-bridge; then
        print_info "linuxbox bridge (unit and package) not present; skipping remove_linuxbox_bridge"
        return 0
    fi

    print_info "remove_linuxbox_bridge (start)"
    /usr/bin/systemctl stop linuxbox-hubv3-bridge.service > /dev/null 2>&1 || true
    /usr/bin/systemctl disable linuxbox-hubv3-bridge.service > /dev/null 2>&1 || true

    apt-get purge -y thirdreality-bridge > /dev/null 2>&1 || true
    print_info "remove_linuxbox_bridge (done)"
}

# 删除控制台自动登录 override（agetty --autologin root）。串口必须输密码登录，
# 已出货的设备镜像里这个 override 还在，恢复出厂时一并清掉。
remove_console_autologin()
{
    local f removed=0
    for f in /etc/systemd/system/serial-getty@.service.d/override.conf \
             /etc/systemd/system/getty@.service.d/override.conf; do
        if [ -e "$f" ] && grep -q -e '--autologin' "$f" 2>/dev/null; then
            rm -f "$f" >/dev/null 2>&1 || true
            rmdir --ignore-fail-on-non-empty "${f%/*}" >/dev/null 2>&1 || true
            print_info "Removed console autologin override: $f"
            removed=1
        fi
    done
    if [ "$removed" -eq 1 ]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
}

restore_serial_tty()
{
    print_info "Restoring serial tty service (start)"

    remove_console_autologin

    # root 没有可用密码（L 锁定 / NP 空密码）时不能打开串口，否则要么登不进、要么免密。
    local root_st
    root_st=$(passwd -S root 2>/dev/null | awk '{print $2}')
    if [ "$root_st" != "P" ]; then
        print_error "root has no usable password (status: ${root_st:-unknown}); keeping serial getty masked"
        systemctl mask serial-getty@ttyAML0.service >/dev/null 2>&1 || true
        return 0
    fi
    systemctl unmask serial-getty@ttyAML0.service >/dev/null 2>&1 || true
    systemctl enable serial-getty@ttyAML0.service >/dev/null 2>&1 || true
    systemctl start serial-getty@ttyAML0.service >/dev/null 2>&1 || true
    print_info "Restoring serial tty service (done)"
}

update_zigbee2mqtt_config()
{
    local config_file="/opt/zigbee2mqtt/data/configuration.yaml"
    
    if [ ! -f "$config_file" ]; then
        return 0
    fi
    
    print_info "Checking Zigbee2MQTT configuration file"
    
    local timestamp
    timestamp=$(date +%Y%m%d%H%M%S)
    local backup_file="/opt/zigbee2mqtt/data/configuration_${timestamp}.yaml"
    
    print_info "Creating backup: $backup_file"
    cp "$config_file" "$backup_file" || {
        print_error "Failed to create backup file"
        return 1
    }
    
    print_info "Updating Zigbee2MQTT frontend settings"
    
    local rc=0
    # python 退出码:0 = 已修改,3 = 无需修改,其他 = 出错
    /usr/bin/python3 << 'PYTHON_EOF' || rc=$?
import sys

config_file = "/opt/zigbee2mqtt/data/configuration.yaml"

try:
    with open(config_file, 'r', encoding='utf-8') as f:
        lines = f.readlines()
    
    modified = False
    result_lines = []
    in_frontend_section = False
    
    for line in lines:
        stripped = line.lstrip()
        
        if line.strip() == 'frontend:':
            in_frontend_section = True
            result_lines.append(line)
            continue
        
        if in_frontend_section and stripped and not line.startswith(' ') and not line.startswith('\t'):
            in_frontend_section = False
        
        if in_frontend_section and stripped.startswith('enabled:'):
            current_value = stripped.split(':', 1)[1].strip().lower()
            if current_value == 'false':
                result_lines.append("  enabled: true\n")
                modified = True
            else:
                result_lines.append(line)
        else:
            result_lines.append(line)
    
    if modified:
        with open(config_file, 'w', encoding='utf-8') as f:
            f.writelines(result_lines)
        print("Frontend enabled set to true", file=sys.stderr)
    else:
        print("Frontend already enabled, no changes needed", file=sys.stderr)
        sys.exit(3)
    
    sys.exit(0)

except Exception as e:
    print(f"Error updating configuration: {e}", file=sys.stderr)
    sys.exit(1)
PYTHON_EOF

    if [ "$rc" -eq 3 ]; then
        # 没有改动时备份和原文件完全一样,删掉它,免得每次重置都多出一个 yaml
        rm -f "$backup_file" || true
        print_info "Frontend already enabled; nothing changed, backup removed"
        return 0
    fi
    if [ "$rc" -ne 0 ]; then
        print_error "Failed to update configuration (python exit $rc)"
        if [ -f "$backup_file" ]; then
            print_info "Restoring from backup due to update failure"
            # 还原成功后备份就是多余的了;还原失败时保留备份
            cp "$backup_file" "$config_file" && rm -f "$backup_file" || true
        fi
        return 1
    fi
    
    print_info "Zigbee2MQTT configuration updated successfully"
}

# ========== 主流程开始 ==========

print_info "=== Factory reset script started ==="
echo "System is starting to perform factory reset actions." | wall

# 设置 LED 为 factory reset 状态
if [ -e "/usr/local/bin/supervisor" ]; then
    /usr/local/bin/supervisor led clear || true
    /usr/local/bin/supervisor led factory_reset || true
fi

trhub_model=$(get_trhub_model)
print_info "TRHub model: $trhub_model"

# Stop and disable automatic apt services to avoid lock contention
disable_apt_auto_services

wait_for_dpkg_lock

# 必须在第一次 apt-get autoremove(remove_homeassistant_core 里)之前
protect_base_packages

remove_homeassistant_core

# remove otbr-agent (Thread border router). 独立于 HA 调用:两代形态各一份清理,
# 都会跑;没装 HA 的机器也要能清干净。
remove_otbr_agent

# remove matter2mqtt (conflicting stack with the native matter-server; either
# may be installed — the removal is a no-op when absent)
remove_matter2mqtt

# remove zigbee2mqtt
if [ "$trhub_model" == "trhubv3" ] || [ "$trhub_model" == "trhubv3a" ] || [ "$trhub_model" == "trhubv3l" ]; then
    remove_zigbee2mqtt
    remove_linuxbox_bridge
else
    /usr/bin/systemctl stop linuxbox-hubv3-bridge.service > /dev/null 2>&1 || true
    /usr/bin/systemctl stop zigbee2mqtt.service > /dev/null 2>&1 || true
    update_zigbee2mqtt_config
fi

/usr/bin/sync

remove_music_assistant

print_info "Purging remaining thirdreality packages (start)"
if [ "$trhub_model" == "trhubv3" ] || [ "$trhub_model" == "trhubv3a" ] || [ "$trhub_model" == "trhubv3l" ]; then
    # 用 purge 而不是 remove:remove 会留下 conffile 和 rc 状态。按 dpkg 数据库取状态,
    # 不只看 ii,iU / iF / rc 残留也一并清掉。EXTRA_PURGE_PACKAGES 是 U 盘同步装进来、
    # 但不带 thirdreality- 前缀的包。
    debs=$(dpkg-query -W -f='${db:Status-Status} ${Package}\n' 'thirdreality-*' 2>/dev/null \
           | awk '$1 != "not-installed" {print $2}')
    for p in "${EXTRA_PURGE_PACKAGES[@]}"; do
        if pkg_present "$p"; then
            debs="$debs $p"
        fi
    done
    debs=$(echo $debs)
    if [ -n "$debs" ]; then
        print_info "Found packages to purge: $debs"
        # 先一次 purge 全部;整批失败时(某个包的 prerm 出错会让整个事务中止)逐个重试,
        # 避免一个坏包把其余包都留下。
        if ! apt-get purge -y $debs; then
            print_error "Batch purge failed; retrying one package at a time"
            for p in $debs; do
                apt-get purge -y "$p" || print_error "purge $p failed"
            done
        fi
    else
        print_info "No thirdreality packages found"
    fi
fi
print_info "Purging remaining thirdreality packages (done)"

print_info "Removing hassio/homeassistant/thread and thirdreality paths (start)"
rm -rf /usr/share/hassio > /dev/null 2>&1 || true
# 原先只有 factory-reset-supervised.sh 会删这个文件(那个脚本现在只转发到这里)
rm -f /etc/hassio.json > /dev/null 2>&1 || true
rm -rf /var/lib/homeassistant > /dev/null 2>&1 || true
# /lib/thirdreality/conf/ 不再清空:里面的 configuration_blz.yaml.default /
# configuration_zigate.yaml.default / mosquitto.conf.default 是
# **thirdreality-zigbee-mqtt 包拥有的文件**(dpkg -S /lib/thirdreality/conf/... 可查),
# 而 post-fix-zigbee2mqtt.sh 正是靠它们生成 mosquitto.conf 与 z2m 的 configuration.yaml。
# 手工删等于删别人包的文件:purge 成功时这么做是多余的,purge 失败时则留下
# "dpkg 认为文件在、磁盘上却没了"的不一致,连重装同版本都救不回来。交给
# remove_zigbee2mqtt 的 purge 处理。
# backup/ 与 archives/ 是本脚本(supervisor)自己的数据目录,只清内容、不删目录本身。
rm -rf /lib/thirdreality/backup/*  > /dev/null 2>&1 || true
rm -rf /lib/thirdreality/archives/* > /dev/null 2>&1 || true
rm -rf /usr/lib/firmware/bl706/bflb_iot > /dev/null 2>&1 || true
print_info "Removing hassio/homeassistant/thread and thirdreality paths (done)"

/usr/bin/sync
sleep 0.5

# Clear the enrol flag before the network goes: supervisor 3.0.0 refuses to
# provision an already-enrolled box ("Already enrolled, refusing provisioning"),
# so a factory-reset box must lose the flag or it can never be set up again.
# Best effort: an absent flag is the normal case on a box that never enrolled.
if [ -e "/var/lib/hubv3-supervisor/enrolled" ]; then
    rm -rf /var/lib/hubv3-supervisor/enrolled || true
    print_info "Removed /var/lib/hubv3-supervisor/enrolled (enrol flag)"
fi

# Remove the supervisor's host state file if present. A box that never got that
# far simply doesn't have it, so absence is normal and skipped silently.
if [ -e "/var/lib/hubv3-supervisor/host" ]; then
    rm -rf /var/lib/hubv3-supervisor/host || true
    print_info "Removed /var/lib/hubv3-supervisor/host"
fi

print_info "Removing NetworkManager connections (start)"
if [ -e "/usr/bin/nmcli" ]; then
    nmcli -t -f UUID con show | xargs -I {} nmcli con delete uuid {} 2>/dev/null || true
fi
# nmcli 依赖 NetworkManager 正在运行;NM 没起来时上面会静默失败,WiFi 密码会留在磁盘上。
# 直接删 keyfile 兜底,重启后 NM 读到的就是空配置。
rm -f /etc/NetworkManager/system-connections/* > /dev/null 2>&1 || true
print_info "Removing NetworkManager connections (done)"

# reset wifi connection information
if [ -e "/etc/wpa_supplicant/wpa_supplicant-nl80211-wlan0.conf" ]; then
    rm -rf /etc/wpa_supplicant/wpa_supplicant-nl80211-wlan0.conf || true
fi

/usr/bin/systemctl daemon-reload || true

mkdir -p /var/lib/homeassistant/homeassistant || true
mkdir -p /var/lib/homeassistant/matter_server || true

# Restore serial tty service
restore_serial_tty

# Restore apt-related services (do not actively start units)
restore_apt_auto_services

# Set LED to white (indicates reboot is about to happen)
if [ -e "/usr/local/bin/supervisor" ]; then
    /usr/local/bin/supervisor led white || true
fi

print_info "=== Factory reset script finished, rebooting ==="
echo "Factory reset completed. Rebooting now..."  | wall

/usr/bin/sync
sleep 1
/usr/bin/sync

# Force reboot even if previous commands failed
#
# 先让日志落盘:镜像用的是 armbian-ramlog,/var/log(包括 journal 和 supervisor 写的
# /var/log/factory-reset.log)放在 zram 里。强制重启不会执行 armbian-ramlog 的 stop,
# 不手动 write 一次,这次重置的日志重启后就丢了,出问题也没法查。
journalctl --sync > /dev/null 2>&1 || true
if [ -x /usr/lib/armbian/armbian-ramlog ]; then
    /usr/lib/armbian/armbian-ramlog write > /dev/null 2>&1 || true
fi
/usr/bin/sync

# 首选 systemctl reboot -f:不逐个 stop 服务(避免某个服务卡住、拖到 90 秒超时),但仍由
# systemd 杀掉进程、卸载或只读重挂文件系统后再重启。旧代码首选的 reboot -f 相当于
# systemctl reboot -ff,完全不卸载文件系统,和直接按复位键差不多。
print_info "Executing reboot (systemctl reboot -f)..."
systemctl reboot -f > /dev/null 2>&1 || true
# 正常情况下 systemd 会在这段时间内杀掉本脚本;能走到下面说明重启没有发生
sleep 30

print_error "systemctl reboot -f did not reboot within 30s; trying immediate reboot -f"
/usr/bin/sync
/usr/sbin/reboot -f > /dev/null 2>&1 || /sbin/reboot -f > /dev/null 2>&1 || true
sleep 10

# 最后兜底:SysRq。s = 同步,u = 所有文件系统只读重挂,b = 立即重启;每步之间留时间让内核做完。
# 对 root 来说 /proc/sysrq-trigger 始终可用,不受 kernel.sysrq 设置限制。
print_error "reboot -f failed too; falling back to SysRq s/u/b"
echo s > /proc/sysrq-trigger 2>/dev/null || true
sleep 5
echo u > /proc/sysrq-trigger 2>/dev/null || true
sleep 5
echo b > /proc/sysrq-trigger 2>/dev/null || true

