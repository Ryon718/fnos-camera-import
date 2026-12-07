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

# 单例保护。cmd/main 靠 pid 文件判断"是否在运行"，pid 文件一旦丢失或被覆盖
# （升级、异常退出、CAM_VAR 被清），它就会再起一个 watcher。两个进程同时扫
# /sys/block、同时调 importer，会抢同一块卡并互相把对方挤出锁。
# flock 随进程退出自动释放，不依赖 pid 文件，比"查 pid 是否活着"可靠。
exec 8>"$CAM_VAR/watcher.lock" 2>/dev/null || { log_msg "无法打开 watcher.lock"; exit 1; }
if ! flock -n 8; then
    log_msg "已有 watcher 实例在运行（pid $(cat "$CAM_VAR/watcher.pid" 2>/dev/null || echo 未知)），本实例退出"
    exit 0
fi
echo $$ > "$CAM_VAR/watcher.pid"

declare -A SEEN=()
declare -A FAILS=()
MAX_FAIL=3          # 连续失败次数上限，避免设备真有故障时每 3 秒刷一次日志
LAST_TRIG=$(stat -c %Y "$TRIGGER" 2>/dev/null || echo 0)
LAST_NOTIFY=$(stat -c %Y "$NOTIFY_T" 2>/dev/null || echo 0)

log_msg "启动，轮询间隔 3s"

run_import() {  # 参数可为空（扫全部）
    # 8>&- 必须加：fd 8 是 watcher 的单例锁，importer 会跑几十分钟，被它继承
    # 就等于锁被一个长命子进程攥着 —— 期间 watcher 一旦重启，新实例拿不到锁、
    # 直接退出，界面上却看不出任何异常。
    "$CAM_APPDEST/importer.sh" "$@" 8>&- >> "$IMPLOG" 2>&1
}

while :; do
    # 1) 新出现的可移动 U 盘（相机）
    for d in /sys/block/sd*; do
        [ -d "$d" ] || continue
        [ "$(cat "$d/removable" 2>/dev/null)" = "1" ] || continue
        pk=$(basename "$d")
        [ -n "${SEEN[$pk]:-}" ] && continue

        log_msg "发现可移动设备 /dev/$pk，开始导入"
        if run_import "$pk"; then
            SEEN[$pk]=1
            unset "FAILS[$pk]" 2>/dev/null || true
            log_msg "/dev/$pk 处理结束"
        else
            rc=$?
            n=$(( ${FAILS[$pk]:-0} + 1 ))
            FAILS[$pk]=$n
            if [ "$n" -ge "$MAX_FAIL" ]; then
                SEEN[$pk]=1
                log_msg "/dev/$pk 连续失败 $n 次（退出码 $rc），本次不再重试，拔插设备可重新触发"
            else
                log_msg "/dev/$pk 导入未完成（退出码 $rc），第 $n/$MAX_FAIL 次，下轮重试"
            fi
        fi
    done

    # 2) 拔掉的设备从已知集合移除，下次插入会重新处理
    for k in "${!SEEN[@]}"; do
        if [ ! -d "/sys/block/$k" ]; then
            unset "SEEN[$k]"
            unset "FAILS[$k]" 2>/dev/null || true
        fi
    done
    for k in "${!FAILS[@]}"; do
        [ -d "/sys/block/$k" ] || unset "FAILS[$k]" 2>/dev/null || true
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
