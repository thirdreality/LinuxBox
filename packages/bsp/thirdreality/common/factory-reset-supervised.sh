#!/bin/bash
# 兼容入口:不要在这里加任何重置逻辑,所有逻辑都在 factory-reset.sh。
#
# 这个脚本原本是 HA Supervised 时代的另一套重置流程,只清 hassio 目录和 WiFi 就重启,
# 和 factory-reset.sh 早就分叉了:不清 enrolled 标志(重置后无法重新配网)、不卸
# thirdreality-* 包、不清 Matter/Thread 凭据。
# supervisor 2.5.8 / 3.0.0 的发布包里只引用 /lib/armbian/factory-reset.sh,本仓库也没有
# 任何调用方。保留这个文件名,只是为了防止外部或旧版调用方直接执行它、跑到旧流程,
# 所以统一转交给 factory-reset.sh。
exec /usr/lib/armbian/factory-reset.sh "$@"
