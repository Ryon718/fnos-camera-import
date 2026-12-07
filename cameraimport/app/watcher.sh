#!/bin/bash
# ============================================================
# USB 轮询守护
#
# 为什么不用 udev：FPK 应用卸载后不应在 /etc/udev 留下规则，
# 系统升级也可能重置 /etc。改为轮询 /sys/block（3 秒一次，
# 读 sysfs 开销可忽略），安装卸载都干净。
# ============================================================
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

: "${CAM_VAR:?CAM_VAR 未设置}"
: "${CAM_APPDEST:?CAM_APPDEST 未设置}"

TRIGGER="$CAM_VAR/trigger"
NOTIFY_T="$CAM_VAR/notify-test"
IMPLOG="$CAM_VAR/log/importer.log"
mkdir -p "$CAM_VAR/log"
touch "$TRIGGER" "$NOTIFY_T"

log_msg() { echo "$(date '+%F %T') [watcher] $*" >> "$CAM_VAR/log/watcher.log"; }

declare -A SEEN=()
LAST_TRIG=$(stat -c %Y "$TRIGGER" 2>/dev/null || echo 0)
LAST_NOTIFY=$(stat -c %Y "$NOTIFY_T" 2>/dev/null || echo 0)

log_msg "启动，轮询间隔 3s"

run_import() {  # 参数可为空（扫全部）
    "$CAM_APPDEST/importer.sh" "$@" >> "$IMPLOG" 2>&1
}

while :; do
    # 1) 新出现的可移动 U 盘（相机）
    for d in /sys/block/sd*; do
        [ -d "$d" ] || continue
        [ "$(cat "$d/removable" 2>/dev/null)" = "1" ] || continue
        pk=$(basename "$d")
        if [ -z "${SEEN[$pk]:-}" ]; then
            SEEN[$pk]=1
            log_msg "发现可移动设备 /dev/$pk，开始导入"
            run_import "$pk"
            log_msg "/dev/$pk 处理结束"
        fi
    done

    # 2) 拔掉的设备从已知集合移除，下次插入会重新处理
    for k in "${!SEEN[@]}"; do
        [ -d "/sys/block/$k" ] || unset "SEEN[$k]"
    done

    # 3) 界面上的「立即导入一次」
    if [ -f "$TRIGGER" ]; then
        t=$(stat -c %Y "$TRIGGER" 2>/dev/null || echo 0)
        if [ "$t" != "$LAST_TRIG" ]; then
            LAST_TRIG="$t"
            log_msg "收到手动触发"
            run_import
            log_msg "手动触发处理结束"
        fi
    fi

    # 4) 界面上的「发测试通知」
    if [ -f "$NOTIFY_T" ]; then
        t=$(stat -c %Y "$NOTIFY_T" 2>/dev/null || echo 0)
        if [ "$t" != "$LAST_NOTIFY" ]; then
            LAST_NOTIFY="$t"
            log_msg "收到通知测试请求"
            "$CAM_APPDEST/notify.sh" test >> "$CAM_VAR/log/notify.log" 2>&1
        fi
    fi

    sleep 3
done
