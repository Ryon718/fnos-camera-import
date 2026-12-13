#!/bin/bash
# ============================================================
# 相机素材导入引擎（以 root 运行）
#   importer.sh           扫描所有可移动 USB 盘
#   importer.sh sdb       只处理 /dev/sdb 这块盘
# ============================================================
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

: "${CAM_VAR:?CAM_VAR 未设置}"
: "${CAM_ETC:?CAM_ETC 未设置}"
: "${CAM_APPDEST:?CAM_APPDEST 未设置}"

CONFIG="$CAM_ETC/config.json"
STATUS="$CAM_VAR/status.json"
HISTORY="$CAM_VAR/history.jsonl"
LOG="$CAM_VAR/log/importer.log"
STAGE="$CAM_VAR/stage"
NOTIFY_BIN="${CAM_APPDEST}/notify.sh"
START_TS=$(date +%s)

# 本次处理这块盘时测到的 USB 链路速率（5000Mbps / 480Mbps / 未知）。
# 写进 status.json 与 history，界面和日志都能看到 —— 用户问「为什么只有 40MB/s」
# 的时候，一次就能分清是插在 USB 2.0 口上，还是卡本身慢。
LINK=""
# 弹出时反查设备名用：本次处理过的分区 UUID（全量），以及磁盘的 sysfs 设备路径
DISK_UUIDS=""
CUR_SYSFS=""

mkdir -p "$CAM_VAR/log" "$STAGE"

log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

PYBIN=""
if command -v python3 >/dev/null 2>&1; then
    PYBIN=python3
elif command -v python >/dev/null 2>&1 && \
     python -c 'import sys; sys.exit(0 if sys.version_info.major==3 else 1)' >/dev/null 2>&1; then
    PYBIN=python
fi

# rsync 的进度输出在非 TTY 下全靠 \r 原地刷新，整场传输可能一个换行都没有
# （实测 60MB 传输 wc -l = 1）。所以要靠 tr 换成 \n 才能逐条 read。
# 但 tr 的 stdout 是管道时默认 4KB 块缓冲 —— 几十条进度行加起来才几百字节，
# 于是整场传输脚本一行都收不到，界面首页永远 0%，直到结束才一次性吐出。
# stdbuf -o0 把 tr 的输出缓冲关掉。实测 80MB@10MBps：不加时 8 条进度全挤在
# 同一秒出现，加了之后逐秒到达。没有 stdbuf 就退回原样，功能不受影响。
TRBUF=""
command -v stdbuf >/dev/null 2>&1 && TRBUF="stdbuf -o0"

# 同一时刻只跑一个实例。
#
# v1.0.3 之前用 `exec 9>lock; flock -w 90 9`。这个方案的致命缺陷是锁挂在文件
# 描述符上，而 fd 会被 fork 继承：脚本里任何一处 `( ... )`、`$(...)`、进程替换
# 都会把 fd 9 带进子进程。子进程拿着同一个 fd 再 flock 时，内核认为"这个 fd
# 已经持有该锁"，直接返回成功 —— 于是两个 importer 同时跑、两路 rsync 往同一个
# 目录写同一批文件。实测一次导入在 21:05:54 打出"任务结束"，rsync 却继续裸跑到
# 21:46，期间没有校验、没有通知、没有 history、卡也没弹出。
#
# 改成 mkdir 原子锁 + 存活探测：mkdir 是文件系统级原子操作，不经过 fd，fork 再多
# 也复制不走。锁目录里记 pid，进程已消失就判定为陈旧锁（上次被 kill 留下的）并
# 清理，不会像 flock 那样在没有进程持有时依然占着。
LOCKDIR="$CAM_VAR/run.lock.d"
acquire_lock() {
    local waited=0 old
    while :; do
        if mkdir "$LOCKDIR" 2>/dev/null; then
            echo $$ > "$LOCKDIR/pid"
            LOCK_HELD=1
            return 0
        fi
        old=$(cat "$LOCKDIR/pid" 2>/dev/null)
        if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then
            :                       # 持有者还活着，继续等
        else
            log "清理陈旧锁（pid=${old:-未知} 已不存在）"
            rm -rf "$LOCKDIR" 2>/dev/null
            continue
        fi
        [ "$waited" -ge 90 ] && return 75
        sleep 1
        waited=$((waited + 1))
    done
}

LOCK_HELD=0
if ! acquire_lock; then
    log "等待 90 秒仍未取得锁（另一实例仍在运行），本次跳过，稍后重试"
    exit 75        # EX_TEMPFAIL：告知 watcher 这是可重试的临时失败
fi

# 退出时一定要还锁，否则下一次导入会被自己挡住 90 秒。
cleanup_lock() {
    local p
    p=$(cat "$LOCKDIR/pid" 2>/dev/null)
    [ "$p" = "$$" ] && rm -rf "$LOCKDIR" 2>/dev/null
    return 0
}

# 被 TERM/INT 打断时，必须连 rsync 一起收掉。
# bash 不会把信号转发给子进程：脚本一退，coproc 里的 rsync 就变成孤儿，
# 继续按 38MB/s 往目标目录写，而应用已经"停止"了。用户看到界面空闲、拔卡、
# 或者卸载重装，都会留下写到一半的文件。
RSYNC_PID=""
cleanup_all() {
    if [ -n "$RSYNC_PID" ]; then
        pkill -TERM -P "$RSYNC_PID" 2>/dev/null   # 先收 rsync 与 tr
        kill -TERM "$RSYNC_PID" 2>/dev/null
        local i
        for i in 1 2 3; do
            kill -0 "$RSYNC_PID" 2>/dev/null || break
            sleep 1
        done
        pkill -KILL -P "$RSYNC_PID" 2>/dev/null
        kill -KILL "$RSYNC_PID" 2>/dev/null
    fi
    cleanup_lock
}
trap cleanup_all EXIT
trap 'log "收到终止信号，终止 rsync 后退出"; exit 143' TERM INT

# ---------- 配置 ----------
get_cfg() {  # key default
    local v=""
    if [ -n "$PYBIN" ]; then
        v=$("$PYBIN" - "$CONFIG" "$1" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    v = d.get(sys.argv[2])
    print("" if v is None else (str(v).lower() if isinstance(v, bool) else v))
except Exception:
    pass
PY
)
    fi
    [ -z "$v" ] && v="$2"
    printf '%s' "$v"
}

# 某张卡（按分区 UUID）用户单独指定的目录。没指定就返回默认目录。
# 为什么要认 UUID 而不是型号：Pocket 3 和 Mavic 都报 DJI，型号串经常是空的，
# 按品牌猜必然认错；UUID 是每张卡唯一的，且用户完全不用关心它是什么。
device_dest() {  # uuid_full
    local u="$1" v=""
    if [ -n "$u" ] && [ -n "$PYBIN" ]; then
        v=$("$PYBIN" - "$CONFIG" "$u" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    e = (d.get("devices") or {}).get(sys.argv[2]) or {}
    print(e.get("dest") or "")
except Exception:
    pass
PY
)
    fi
    printf '%s' "${v:-$DEST_DEFAULT}"
}

if [ ! -f "$CONFIG" ]; then
    log "缺少配置文件 $CONFIG"
    exit 1
fi

ENABLED=$(get_cfg enabled true)
[ "$ENABLED" = "true" ] || { log "自动导入已停用"; exit 0; }

# 默认目标目录：没有单独指定保存位置的设备都存到这里。
# DEST 是「当前这个分区」实际用的目录，在 process_part 里按 UUID 改写。
DEST_DEFAULT=$(get_cfg dest_path "/vol1/1000/Photos/Camera")
DEST="$DEST_DEFAULT"
INCLUDE_LRF=$(get_cfg include_lrf false)
DELETE_SRC=$(get_cfg delete_source false)
EJECT=$(get_cfg eject_after true)
MIN_FREE_GB=$(get_cfg skip_when_low_space 10)
OWNER_UID=$(get_cfg owner_uid 1000)
OWNER_GID=$(getent passwd "$OWNER_UID" 2>/dev/null | cut -d: -f4)
[ -z "$OWNER_GID" ] && OWNER_GID="$OWNER_UID"

# 目录布局：month=2026-12/  day=2026-12-05/  flat=直接放目标目录
LAYOUT=$(get_cfg layout month)
case "$LAYOUT" in
    month|day|flat) ;;
    *) LAYOUT=month ;;
esac

# 目标目录若不在该用户自己的目录下，文件会被 chown 给该用户、却摆在别人的目录里：
# 飞牛文件管理器按目录树展示，详情页的所有者按 inode 的 uid —— 两者不是一回事。
DEST_UID=$(printf '%s' "$DEST_DEFAULT" | sed -n 's#^/vol[0-9][0-9]*/\([0-9][0-9]*\)/.*#\1#p')
if [ -n "$DEST_UID" ] && [ "$DEST_UID" != "$OWNER_UID" ]; then
    log "警告：默认目录 $DEST_DEFAULT 位于 uid=$DEST_UID 的目录下，但所有者将设为 uid=$OWNER_UID"
fi

# ---------- 通知开关 ----------
N_ENABLED=false; N_ON_SUCCESS=true; N_ON_FAILURE=true; N_ON_SKIP=false
load_notify_flags() {
    local k v
    while IFS='=' read -r k v; do
        case "$k" in
            enabled)    N_ENABLED="$v" ;;
            on_success) N_ON_SUCCESS="$v" ;;
            on_failure) N_ON_FAILURE="$v" ;;
            on_skip)    N_ON_SKIP="$v" ;;
        esac
    done < <( [ -n "$PYBIN" ] && "$PYBIN" - "$CONFIG" <<'PY' 2>/dev/null
import json, sys
try:
    n = json.load(open(sys.argv[1], encoding="utf-8")).get("notify") or {}
except Exception:
    n = {}
for k in ("enabled", "on_success", "on_failure", "on_skip"):
    v = n.get(k)
    print("%s=%s" % (k, "true" if v is True else ("false" if v is False else "")))
PY
)
}
load_notify_flags

notify() {  # event KEY=VAL...
    local ev="$1"; shift
    [ "$N_ENABLED" = "true" ] || return 0
    case "$ev" in
        success) [ "$N_ON_SUCCESS" = "true" ] || return 0 ;;
        fail)    [ "$N_ON_FAILURE" = "true" ] || return 0 ;;
        skip)    [ "$N_ON_SKIP" = "true" ]    || return 0 ;;
    esac
    [ -x "$NOTIFY_BIN" ] || { log "通知模块不可执行：$NOTIFY_BIN"; return 0; }
    "$NOTIFY_BIN" "$ev" "$@" >>"$LOG" 2>&1 || true
}

# ---------- 状态 ----------
# pct/speed/eta 由 rsync 的 progress2 提供，便于界面显示真实速率与剩余时间
set_status() {  # running phase device tag done total pct speed eta
    printf '{"running":%s,"phase":"%s","device":"%s","tag":"%s","link":"%s","done":%s,"total":%s,"pct":%s,"speed":"%s","eta":%s,"ts":%s}\n' \
        "$1" "$2" "$3" "$4" "${LINK:-}" "${5:-0}" "${6:-0}" "${7:-0}" "${8:-}" "${9:-0}" "$(date +%s)" > "$STATUS"
}

# USB 链路速率。排查「为什么这么慢」时第一个要看的就是它：
# 同一条线同一个卡，接在 USB 2.0 口上是 480Mbps（实测 38MB/s 上下），
# 接在 3.0 口上是 5000Mbps（实测 64MB/s，裸读 80–85）。
# /sys/block/sdX/device 是 SCSI 节点，speed 文件在更上层的 USB 设备节点里，
# 逐层往上找到第一个带 speed 的目录，就是这块盘接入的 USB 设备。
usb_link() {  # $1=磁盘名 sdb → 5000Mbps / 480Mbps / 未知
    local d sp
    d=$(realpath "/sys/block/$1/device" 2>/dev/null) || { printf '未知'; return 0; }
    while [ -n "$d" ] && [ "$d" != "/" ]; do
        if [ -r "$d/speed" ]; then
            sp=$(cat "$d/speed" 2>/dev/null)
            case "$sp" in
                ''|*[!0-9.]*) printf '未知' ;;
                *)            printf '%sMbps' "$sp" ;;
            esac
            return 0
        fi
        d=$(dirname "$d")
    done
    printf '未知'
}

# "12.34MB/s" / "980.12kB/s" / "1.20GB/s" -> 字节/秒（非法值返回 0）
speed_to_bps() {
    awk -v s="${1:-}" 'BEGIN{
        if (s == "") { print 0; exit }
        sub(/\/s$/, "", s)
        mul = 1
        if      (s ~ /[Kk]B$/) { mul = 1024;       sub(/[Kk]B$/, "", s) }
        else if (s ~ /[Mm]B$/) { mul = 1048576;    sub(/[Mm]B$/, "", s) }
        else if (s ~ /[Gg]B$/) { mul = 1073741824; sub(/[Gg]B$/, "", s) }
        else if (s ~ /B$/)     {                   sub(/B$/,     "", s) }
        gsub(/[^0-9.]/, "", s)
        if (s == "") { print 0; exit }
        printf "%.0f\n", s * mul
    }'
}

# "0:02:10" / "2:10" -> 秒
eta_to_sec() {
    local t="$1" a b c
    case "$t" in
        *:*:*)
            IFS=: read -r a b c <<< "$t"
            printf '%s' $((10#${a:-0} * 3600 + 10#${b:-0} * 60 + 10#${c:-0}))
            ;;
        *:*)
            IFS=: read -r a b <<< "$t"
            printf '%s' $((10#${a:-0} * 60 + 10#${b:-0}))
            ;;
        "") printf '0' ;;
        *)  printf '%s' "$((10#${t:-0}))" ;;
    esac
}

# 决定文件落到哪个子目录。CAM_20261205104117_0001_D.MP4 -> 2026-12 / 2026-12-05
# 文件名里取不到日期就退回文件 mtime（相机写卡时间，通常等于拍摄时间）。
file_bucket() {  # 文件名 完整路径
    local n="${1:-}" f="${2:-}" d=""
    if [[ "$n" =~ (20[0-9]{2})([01][0-9])([0-3][0-9]) ]]; then
        case "$LAYOUT" in
            day)   printf '%s-%s-%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" ;;
            month) printf '%s-%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" ;;
            *)     printf '.' ;;    # flat：根目录。不能用空串，见下方 read 的说明
        esac
        return 0
    fi
    d=$(date -r "$f" '+%Y-%m-%d' 2>/dev/null || true)
    [ -z "$d" ] && d="未知日期"
    case "$LAYOUT" in
        day)   printf '%s' "$d" ;;
        month) printf '%s' "${d%-*}" ;;
        *)     printf '.' ;;
    esac
}

# ---------- 空间检查 ----------
mkdir -p "$DEST" 2>/dev/null
probe="$DEST"
while [ ! -d "$probe" ] && [ "$probe" != "/" ]; do probe="$(dirname "$probe")"; done
FREE_GB=$(df -BG --output=avail "$probe" 2>/dev/null | tail -n1 | tr -dc '0-9')
[ -z "$FREE_GB" ] && FREE_GB=0
if [ "$FREE_GB" -lt "${MIN_FREE_GB:-0}" ]; then
    log "目标空间不足（剩余 ${FREE_GB}G < ${MIN_FREE_GB}G），跳过本次导入"
    notify skip "reason=目标剩余 ${FREE_GB}GB，低于阈值 ${MIN_FREE_GB}GB"
    set_status false idle "" "" 0 0
    exit 0
fi

log "==== 任务开始 目标=$DEST 用户=$OWNER_UID 含LRF=$INCLUDE_LRF 删源=$DELETE_SRC 弹出=$EJECT ===="

# ---------- 清理源文件 ----------
# $1 挂载点，$2 清单（每行：源文件绝对路径<TAB>字节数）
#
# 清单里只能有「目标库确实存在同名同字节数副本」的文件 —— 删卡上的素材不可恢复，
# 判据不能比判重更松。
#
# 为什么按「基名」删、而不是只删清单里的那一个文件：DJI 一条视频在卡上是三个文件
# 共用基名 —— DJI_0001.MP4（本体）+ DJI_0001.LRF（低码率代理）+ DJI_0001.THM
# （缩略图）。以前只删本体、并且把 LRF/THM 排除在导入之外，结果是卡上剩下两个
# 没有本体的附属文件：相机浏览时仍按数据库里的记录列出条目，点开却发现播不了，
# 界面上就是一堆「打不开的占位图」。1.0.17 起按基名一起清。
cleanup_src() {
    local MP="$1" LIST="$2"
    local -A DELBASE=()
    local f sz b
    while IFS=$'\t' read -r f sz; do
        [ -n "$f" ] || continue
        [ -f "$f" ] || continue
        b="${f##*/}"; b="${b%.*}"
        [ -n "$b" ] && DELBASE["$b"]=1
    done < "$LIST"
    if [ "${#DELBASE[@]}" -eq 0 ]; then
        printf '0 0'
        return 0
    fi

    local ndel=0 nfail=0
    while IFS= read -r f; do
        b="${f##*/}"; b="${b%.*}"
        [ -n "${DELBASE[$b]:-}" ] || continue
        if rm -f -- "$f" 2>>"$LOG"; then
            ndel=$((ndel + 1))
        else
            nfail=$((nfail + 1))
        fi
    done < <(find "$MP/DCIM" -type f 2>/dev/null)

    # 只在 DCIM 内部收空目录（-mindepth 1 保住 DCIM 本身，相机下次写入不需要它被重建）
    find "$MP/DCIM" -mindepth 1 -type d -empty -delete 2>/dev/null
    printf '%s %s' "$ndel" "$nfail"
}

# 删完把卡上还剩什么如实写进日志。
# 相机屏幕上的「打不开的占位图」往往就是这些残留（比如只删了 MP4、留下同基名的
# THM/LRF），但用户看不见文件、我们也看不见相机屏幕 —— 不打清单就只能靠猜。
log_src_left() {
    local MP="$1" n
    # 设备中途被拔掉时 $MP/DCIM 会整个消失。这时如果照常统计，结果是「0 个文件」
    # 于是打印「源 DCIM 已清空」—— 明明一个都没删，日志却说清空了，比不打还糟。
    if [ ! -d "$MP/DCIM" ]; then
        log "源 DCIM 已不可访问（设备可能已拔出），无法确认删除结果"
        return 0
    fi
    n=$(find "$MP/DCIM" -type f 2>/dev/null | wc -l)
    if [ "$n" -eq 0 ]; then
        log "源 DCIM 已清空"
        return 0
    fi
    log "源 DCIM 仍有 $n 个文件未删除（列出前 10 个）"
    find "$MP/DCIM" -type f -printf '  %10s  %P\n' 2>/dev/null | head -10 | while IFS= read -r l; do
        log "$l"
    done
}

# ---------- 单个分区 ----------
process_part() {
    local DEV="$1"
    local PART_START
    PART_START=$(date +%s)   # 本分区总耗时起点（含挂载与预扫）
    local FS
    FS=$(blkid -o value -s TYPE "/dev/$DEV" 2>/dev/null)
    case "$FS" in
        exfat|vfat|msdos) ;;
        *) log "/dev/$DEV 文件系统=${FS:-未知}，跳过"; return 0 ;;
    esac

    local MP OWN=0
    local del_src="$DELETE_SRC"
    MP=$(findmnt -n -o TARGET --source "/dev/$DEV" 2>/dev/null | head -n1)
    if [ -z "$MP" ]; then
        MP="$STAGE/$DEV"
        mkdir -p "$MP"
        local mo="ro"
        [ "$del_src" = "true" ] && mo="rw"
        if ! mount -o "$mo,iocharset=utf8" "/dev/$DEV" "$MP" 2>>"$LOG"; then
            log "挂载 /dev/$DEV 失败"
            notify fail "device=$DEV" "reason=无法挂载分区"
            return 1
        fi
        OWN=1
    elif [ "$del_src" = "true" ]; then
        if findmnt -n -o OPTIONS --source "/dev/$DEV" 2>/dev/null | grep -q '\(^\|,\)ro\(,\|$\)'; then
            if ! mount -o remount,rw "$MP" 2>>"$LOG"; then
                log "/dev/$DEV 无法重挂为可写，本分区跳过删除源文件"
                del_src="false"
            fi
        fi
    fi

    local UUIDFULL UUID SIZE TAG
    UUIDFULL=$(blkid -o value -s UUID "/dev/$DEV" 2>/dev/null)
    UUID="${UUIDFULL:0:8}"
    # 记下全量 UUID：弹出时设备名若已变，靠它把这块盘重新认出来
    [ -n "$UUIDFULL" ] && DISK_UUIDS="${DISK_UUIDS:+$DISK_UUIDS }$UUIDFULL"
    SIZE=$(blockdev --getsize64 "/dev/$DEV" 2>/dev/null)
    TAG="$(( ${SIZE:-0} / 1073741824 ))G-${UUID:-x}"   # 只用于通知里标识设备，不进目录

    # 把这个分区记进「见过的卡」：UUID + 容量 + 时间，追加一行。
    # 界面「卡片与目录」靠它列出历史设备 —— 改回默认不再等于「这张卡从列表消失」，
    # 不插卡也能给任意一张卡指定目录。只追加、不碰 config.json，
    # 免得和 /api/config 的整份保存互相覆盖。空卡（没有 DCIM）也要记，
    # 否则刚格式化过的卡在界面上照样查不到。
    if [ -n "$UUIDFULL" ]; then
        mkdir -p "$CAM_VAR" 2>/dev/null
        printf '%s\t%s\t%s\n' "$UUIDFULL" "${SIZE:-0}" "$(date +%s)" >> "$CAM_VAR/devices.tsv" 2>>"$LOG"
        # 这个文件只用来「认得出来过谁」，留最近 200 张足够；不裁剪会无限长
        if [ "$(wc -l < "$CAM_VAR/devices.tsv" 2>/dev/null || echo 0)" -gt 500 ]; then
            tail -n 200 "$CAM_VAR/devices.tsv" > "$CAM_VAR/devices.tsv.tmp" 2>/dev/null \
                && mv -f "$CAM_VAR/devices.tsv.tmp" "$CAM_VAR/devices.tsv"
        fi
    fi

    if [ ! -d "$MP/DCIM" ]; then
        log "/dev/$DEV 无 DCIM 目录，跳过"
        [ "$OWN" = "1" ] && umount "$MP" 2>/dev/null
        return 0
    fi

    # 按设备分配目录：config.json 的 devices 里按键是分区 UUID。
    # 相机在机身里格式化会换 UUID，那时这里会静默落到默认目录 —— 所以一定要
    # 在日志里写明，否则用户只会看到「设置莫名其妙失效了」却查不到原因。
    DEST=$(device_dest "$UUIDFULL")
    if [ "$DEST" = "$DEST_DEFAULT" ]; then
        log "/dev/$DEV（$UUID）未单独指定目录，使用默认 $DEST"
    else
        log "/dev/$DEV（$UUID）按卡指定存到 $DEST"
    fi

    mkdir -p "$DEST" 2>/dev/null
    chown "$OWNER_UID:$OWNER_GID" "$DEST" 2>/dev/null

    local EX=(--exclude='*.[Tt][Hh][Mm]' --exclude='*.[Dd][Aa][Tt]')
    [ "$INCLUDE_LRF" != "true" ] && EX+=(--exclude='*.[Ll][Rr][FV]' --exclude='*.[Ss][Rr][Tt]')
    local FEX=()
    [ "$INCLUDE_LRF" != "true" ] && FEX+=(! -iname '*.lrf' ! -iname '*.lrv' ! -iname '*.srt')

    local TOTAL
    TOTAL=$(find "$MP/DCIM" -type f ! -iname '*.THM' ! -iname '*.DAT' \
                ${FEX[@]+"${FEX[@]}"} 2>/dev/null | wc -l)

    # ---------- 规划 ----------
    # 旧布局照搬了相机内部结构（<容量-UUID>/DCIM/CAM_001/文件），三层嵌套对浏览
    # 和相册都没有意义。现在按 layout 直接摊平到目标目录下：
    #   month（默认）2026-12/文件名   day 2026-12-05/文件名   flat 直接放目标目录
    #
    # 判重绝对不能只看「$DEST/<本次算出来的 bucket>/<文件名>」。
    # 用户换过布局（month↔day↔flat），或者早期版本按 <容量-UUID>/DCIM/CAM_001/
    # 三层结构导过同一张卡，文件其实早就在库里，只是不在这次算出来的那个位置。
    # 只看目标路径就会把它当成新文件整份重传 —— 实测一张卡重传了 44GB。
    # 所以先对整个目标库建一次「文件名 + 字节数」索引，跨目录认定同一个文件。
    mkdir -p "$STAGE"
    local IDX="$STAGE/have.$$.idx"
    # 索引要把「默认目录」也一起扫。用户刚给某张卡单独指了目录时，之前导过的
    # 那批文件还躺在默认目录下，只索引新目录会把它们当成「没导入过」—— 一插卡
    # 就是几十 GB 的整库重传。两个目录相同时只扫一次，行为与旧版完全一致。
    : > "$IDX"
    find "$DEST" -name '.cameraimport-partial' -prune -o -type f -printf '%f\t%s\n' 2>/dev/null >> "$IDX"
    if [ "$DEST_DEFAULT" != "$DEST" ] && [ -d "$DEST_DEFAULT" ]; then
        find "$DEST_DEFAULT" -name '.cameraimport-partial' -prune -o -type f -printf '%f\t%s\n' 2>/dev/null >> "$IDX"
    fi
    local HAVE_N
    HAVE_N=$(awk 'END{print NR}' "$IDX")
    local -A HAVESET=()
    local hb hs
    while IFS=$'\t' read -r hb hs; do
        [ -n "$hb" ] || continue
        HAVESET["$hb|$hs"]=1
    done < "$IDX"
    rm -f "$IDX"

    # rsync 正常中断（TERM）时会把临时文件改名成正式文件名，下次能接着补；
    # 但如果进程被 SIGKILL —— 拔卡、断电、OOM —— 就会留下 .文件名.XXXXXX 的
    # 残片。它既不在索引里、也不会被下次传输复用，只是闷声占着磁盘，用户只会
    # 看到"空间莫名少了几十 GB"。这里只统计并提示，不自动删：判断错了删掉的
    # 就是素材本身，这个风险不值得冒。
    # *.bad 是本版新增的：校验没过（半截/全零）的文件被改名的结果。正常情况下
    # 源卡再插一次就会重传成功、并顺手把 .bad 删掉；留在库里的 .bad 说明那份
    # 素材源卡上已经没有了，需要用户自己看一眼再决定。
    # .cameraimport-partial/ 里是 rsync 的半截文件：不影响相册（隐藏目录），
    # 但会占空间，所以一并统计进这条提示。
    if find "$DEST" -type f \( -name '.*.??????' -o -name '*.bad' \
            -o -path '*/.cameraimport-partial/*' \) -print -quit 2>/dev/null | grep -q .; then
        local ORPH_N ORPH_MB
        read -r ORPH_N ORPH_MB < <(find "$DEST" -type f \( -name '.*.??????' -o -name '*.bad' \
            -o -path '*/.cameraimport-partial/*' \) -printf '1 %s\n' 2>/dev/null \
            | awk '{n++; s+=$2} END{printf "%d %d", n+0, s/1048576}')
        log "提示：目标库有 $ORPH_N 个中断残留的半截/异常文件（含 .bad 与隐藏的 .cameraimport-partial），合计约 $ORPH_MB MB，确认无用后可手工删除"
    fi

    local PLAN="$STAGE/plan.$$.tsv"
    # 本次「库里已有、所以没进队列」的源文件。删源功能必须也认这份清单：
    # 一张卡第二次插进来时 PEND=0，以前直接 return，卡上一个文件都不会删 ——
    # 用户的感受就是「勾了删除，卡里还是满的」。
    local SKIPLIST="$STAGE/skip.$$.tsv"
    : > "$PLAN"
    : > "$SKIPLIST"
    local full name leaf bucket size SKIP_HAVE=0 REPAIR=0 tgt tsz tmt smt mgap
    while IFS=$'\t' read -r full size; do
        [ -z "$full" ] && continue
        name="${full##*/}"
        leaf="${full%/*}"
        bucket=$(file_bucket "$name" "$full")
        tgt="$DEST/$bucket/$name"

        # 先看「本次应该落到的那个位置」上有没有不对劲的文件。这一步不能省：
        # 全库索引只看「文件名+大小」，如果库里别处存在一份完整副本（比如旧布局
        # 目录里那份），索引就会命中、直接跳过，而目标路径上那个坏掉的文件永远
        # 得不到修复 —— 相册里就是个播不动的残片。判断必须在索引之前。
        #
        # 判据有两条，缺一不可：
        #   · 字节数不同 —— 半截文件；
        #   · mtime 不同  —— 1.0.16 的真实事故：传输被 USB 读错误打断时，rsync
        #     留下了字节数与源完全一致、内容却有洞的文件（1.73GB 全尺寸），只是
        #     没来得及落时间戳。只看大小的旧逻辑认定「已完整」，库里那份从此
        #     再也不会被修，重新插卡也只是「无新增素材」。现在 mtime 不一致就
        #     重排队，rsync 的 quick check（大小 + mtime）自然会重传这一份。
        if [ -f "$tgt" ]; then
            tsz=$(stat -c %s "$tgt" 2>/dev/null)
            if [ "$tsz" != "$size" ]; then
                REPAIR=$((REPAIR + 1))
                printf '%s\t%s\t%s\t%s\n' "$bucket" "$leaf" "$name" "$size" >> "$PLAN"
                continue
            fi
            tmt=$(stat -c %Y "$tgt" 2>/dev/null)
            smt=$(stat -c %Y "$full" 2>/dev/null)
            if [ -n "$tmt" ] && [ -n "$smt" ]; then
                mgap=$(( tmt - smt )); [ "$mgap" -lt 0 ] && mgap=$(( -mgap ))
                if [ "$mgap" -gt 2 ]; then
                    REPAIR=$((REPAIR + 1))
                    log "/dev/$DEV 目标文件时间戳与源不符（相差 ${mgap}s），按未完成处理：$name"
                    printf '%s\t%s\t%s\t%s\n' "$bucket" "$leaf" "$name" "$size" >> "$PLAN"
                    continue
                fi
            fi
        fi

        # 库里已有同名且字节数完全相同的文件 → 已导入过，不进本次队列
        if [ -n "${HAVESET["$name|$size"]:-}" ]; then
            SKIP_HAVE=$((SKIP_HAVE + 1))
            printf '%s\t%s\n' "$full" "$size" >> "$SKIPLIST"
            continue
        fi

        printf '%s\t%s\t%s\t%s\n' "$bucket" "$leaf" "$name" "$size" >> "$PLAN"
    done < <(find "$MP/DCIM" -type f ! -iname '*.THM' ! -iname '*.DAT' \
                ${FEX[@]+"${FEX[@]}"} -printf '%p\t%s\n' 2>/dev/null)

    [ "$SKIP_HAVE" -gt 0 ] && \
        log "/dev/$DEV 目标库已有 $SKIP_HAVE 个同名同大小文件，跳过（库索引 $HAVE_N 条）"
    [ "$REPAIR" -gt 0 ] && \
        log "/dev/$DEV 发现 $REPAIR 个上次未传完/时间戳不符的文件，本次重传（rsync 按 quick check 判断实传量）"

    local PEND BYTES_TOTAL
    PEND=$(awk 'END{print NR}' "$PLAN")
    [ -z "$PEND" ] && PEND=0
    # 必须用 printf "%.0f"，不能用 print s+0。
    # awk 的默认输出格式是 %.6g，13.7GB 会变成 "1.3766e+10"，bash 的 [ -gt ]
    # 和 $(( )) 都不认科学计数法 —— 结果是进度恒为 0%，并且每解析一行进度就报
    # 一次 "integer expression expected"。实测这个坑让整个进度显示彻底失效。
    BYTES_TOTAL=$(awk -F'\t' '{s+=$4} END{printf "%.0f", s+0}' "$PLAN")
    case "$BYTES_TOTAL" in ''|*[!0-9]*) BYTES_TOTAL=0 ;; esac

    if [ "$PEND" -eq 0 ]; then
        log "/dev/$DEV 无新增素材（源 $TOTAL 个，已全部导入过），跳过传输"
        # 但「跳过传输」不等于「跳过清理」：勾了删源的用户第二次插卡，期待的是
        # 卡被清空，而不是原样不动。这里只删「库里确实有同名同字节数副本」的
        # 那批（SKIPLIST），判据与判重完全一致。
        if [ "$del_src" = "true" ] && [ -s "$SKIPLIST" ] && [ -d "$MP/DCIM" ]; then
            local cres cdel cfail
            cres=$(cleanup_src "$MP" "$SKIPLIST")
            cdel="${cres% *}"; cfail="${cres#* }"
            log "按配置清理已在库的源文件：删除 $cdel 个（含同基名的 .LRF/.THM 等附属文件），失败 ${cfail:-0} 个"
            [ "${cfail:-0}" -gt 0 ] && log "有 $cfail 个源文件删除失败，可能是卡为只读或被占用"
            sync
            log_src_left "$MP"
        fi
        rm -f "$PLAN" "$SKIPLIST"
        [ "$OWN" = "1" ] && umount "$MP" 2>/dev/null
        set_status false idle "" "" 0 0
        return 0
    fi

    log "开始导入 /dev/$DEV ($TAG)：源 $TOTAL 个，待传 $PEND 个，布局=$LAYOUT，链路=$LINK，目标=$DEST"
    set_status true copying "$DEV" "$TAG" 0 "$PEND" 0 "" -1

    local DONE=0 BYTES=0 RC=0 ANYFAIL=0 raw item rest ilen
    # SRC_GONE：传输途中源设备从系统里消失（拔线、链路掉死）。
    # 必须自己判、并立刻收手，见下面读循环里的说明。
    local SRC_GONE=0 last_prog=0
    local COPY_START COPY_SECS AVG_BPS
    local SPD_MAX="" SPD_MIN="" SPD_CNT=0 bps
    local LAST_SPEED="" last_ts=0 now
    local cur_bytes=0 done_total=0 overall=0 eta=-1 el=0 run_start_bytes=0
    COPY_START=$(date +%s)

    # 按 (目标子目录, 源子目录) 分组，每组一次 rsync。
    # 源根用叶子目录、文件名只写 basename，rsync 就会把文件平铺到目标下，
    # 不会带出 CAM_001/ 这一层。
    local gb gl nlist destdir rlog sup
    # 每一组 rsync 单独写一份自己的日志。为什么不从 importer.log 里 grep：
    # 那是我们自己拼的日志，rsync 的原话（read errors mapping "路径"、xxx failed
    # verification）是 stderr 原样追加进去的，混着其它输出，边界不稳定。
    # --log-file 让 rsync 把逐文件的结果单独写干净一份，出错的文件名精确可提取。
    # 用固定文件名：有 mkdir 锁保证同时只有一个 importer，不会互相踩；下一轮会
    # 清空重写，出问题还能直接看 $CAM_VAR/stage/rsync.log。
    rlog="$STAGE/rsync.log"
    # 被判为「不可信」的文件名，最后统一交给校验环节处理
    sup="$STAGE/suspect.txt"
    : > "$rlog"
    : > "$sup"
    while IFS=$'\t' read -r gb gl; do
        [ -z "$gl" ] && continue
        # 源设备已经断开，剩下的组不用再试（每组都会立刻报同样的 EIO）
        [ "$SRC_GONE" = "1" ] && break
        nlist="$STAGE/list.$$.txt"
        awk -F'\t' -v b="$gb" -v l="$gl" '$1==b && $2==l {print $3}' "$PLAN" > "$nlist"
        if [ ! -s "$nlist" ]; then
            rm -f "$nlist"
            continue
        fi

        destdir="$DEST/$gb"
        mkdir -p "$destdir"
        chown "$OWNER_UID:$OWNER_GID" "$destdir" 2>/dev/null

        # 这里刻意**不加** --no-whole-file（v1.0.8 加过，v1.0.10 撤回）。
        # 曾经以为本地到本地时 delta 能实现"续传"，实测证明没有收益：
        #   · delta 只减少"管道上流动的字节"，而这里的管道是本机 pipe，免费；
        #   · 无论 delta 与否，rsync 都要把源文件从头读一遍（算滚动校验和），
        #     也要把目标文件整份写出来（匹配到的块是从 basis 复制进临时文件的）。
        # 实测 13.77GB 带 --no-whole-file：417 秒，起步阶段 min 6.2MB/s（先在读
        # 3.35GB 的 basis 算校验和）；同一张卡全量直传按 38.5MB/s 只需约 358 秒。
        # 也就是说 delta 让人多等 16%，一个字节都没省在 USB 上。
        # 中断留下的半截文件照样会被修好：大小不同 → rsync 重新传这一份，
        # 耗时与 delta 相同，结果完全一致。
        #
        # 不要用 --ignore-existing：它的语义是"目标存在就跳过"，不看完整性。
        # 上次传输中断会留下大小不对的半截文件（--partial 会保留），校验因此
        # 失败、触发重试，而 --ignore-existing 在重试时照样跳过它，永远修不好。
        # 用 rsync 默认的 quick check（大小 + mtime，mtime 由 -t 保留）：
        # 完整的文件照样跳过，不完整的会重传，新文件正常传输。 相册素材动辄十几 GB，中断一次白传几十 GB，这个差别很大。
        run_start_bytes=$BYTES
        local ncnt nbytes
        # 同样要 printf "%.0f"：这里以前是 print n+0, s+0，日志里于是出现
        # 「1 个 / 1.3766e+10 字节」这种读不了的数字。
        read -r ncnt nbytes < <(awk -F'\t' -v b="$gb" -v l="$gl" \
            '$1==b && $2==l {n++; s+=$4} END{printf "%d %.0f\n", n+0, s+0}' "$PLAN")
        case "$nbytes" in ''|*[!0-9]*) nbytes=0 ;; esac
        log "rsync 开始 $gl → $destdir（$ncnt 个 / $nbytes 字节）"

        # 用 coproc，不用 `exec 8< <( ... )`。
        # v1.0.3 的真实事故：脚本先退出了，rsync 还在后台裸跑 40 分钟，校验、
        # 通知、history、弹卡全部跳过，界面却显示"空闲"。进程替换拿不到子进程
        # pid，就无法 wait —— 脚本想走就走。coproc 有 pid，循环结束后 wait
        # 到底，脚本退出时 rsync 一定已经结束。
        # coproc 里开 pipefail，是为了让 wait 拿到 rsync 的退出码而不是 tr 的。
        #
        # --partial-dir=.cameraimport-partial：被打断的半截文件放进隐藏子目录，
        # 不留在素材的真实文件名上。原因是那个位置太敏感了——
        #   · 相册会把 3.9GB 的半个 mp4 当成一条坏素材扫进来；
        #   · 判重索引按「文件名+字节数」认文件，一个正好写满大小的残片会被
        #     当成「已导入」，从此不再重传（1.0.16 首版就是这么出的事故）。
        # 放进 .cameraimport-partial 后，目标位置要么没有文件、要么是完整文件，
        # 校验环节因此只需要处理「缺失 / 大小不符 / 时间戳不符」三种确定情况。
        # 注意：本地到本地 rsync 默认走 whole-file，不会拿这份残片做增量，
        # 所以它省不了时间（瓶颈是读卡），只是把残片藏起来、并在成功后自动清掉。
        coproc RSYNC_PIPE {
            set -o pipefail
            rsync -rt --partial --no-inc-recursive \
                  --partial-dir=.cameraimport-partial \
                  --info=progress2 --chown="$OWNER_UID:$OWNER_GID" \
                  --log-file="$rlog" \
                  "${EX[@]}" --files-from="$nlist" --out-format='%i|%n|%l' \
                  "$gl/" "$destdir/" 2>>"$LOG" | $TRBUF tr '\r' '\n'
        }
        local RSPID="${RSYNC_PIPE_PID:-}"
        local rfd="${RSYNC_PIPE[0]:-}"
        local rc_read
        RSYNC_PID="$RSPID"      # 供 trap cleanup_all 收尾

        # read 带 -t 2：rsync 在一大批小文件里可能十几秒不吐一行，没有这个超时，
        # while 会一直阻塞，status.json 也就一直是旧值，界面看起来像卡死。
        # 注意：不能用 `IFS='|' read` 之后再判断行内是否含 |，那样 | 已被切走，
        # 判断恒为假（这个坑让 v1.0.2 的计数一直是 0）。整行读入再自己拆。
        while :; do
            # 2>/dev/null 不是可选的：coproc 的子进程一退出，bash 就会把那个
            # fd 关掉，循环最后一次 read 会抛 "Bad file descriptor"。它不影响
            # 流程（read 返回 1，走下面的 break），但会原样进 importer.log，
            # 看上去像出错了。
            # 它必须写在 <&"$rfd" 之前：重定向按从左到右生效，<& 先失败的话
            # 报错会打到"当时"的 stderr 上，后面再静音就来不及了。
            if IFS= read -r -t 2 raw 2>/dev/null <&"$rfd"; then
                :
            else
                rc_read=$?
                if [ "$rc_read" -gt 128 ]; then
                    # 超时（>128 是 read 的超时返回），rsync 还活着，只是没输出
                    if [ ! -b "/dev/$DEV" ]; then
                        log "源设备 /dev/$DEV 已从系统消失（拔线/掉线），中止本次传输"
                        SRC_GONE=1
                        break
                    fi
                    # 20 秒没有进度就别再显示旧速率：界面上"96MB/s 还在涨"其实
                    # 早就卡住了，比不显示更误导。
                    if [ "$last_prog" -gt 0 ] && [ $(( $(date +%s) - last_prog )) -gt 20 ]; then
                        LAST_SPEED=""
                    fi
                    set_status true copying "$DEV" "$TAG" "$DONE" "$PEND" \
                               "$overall" "$LAST_SPEED" "$eta"
                    continue
                fi
                break
            fi

            case "$raw" in
                "") continue ;;
            esac

            # 每收到一行都顺手确认源设备还在。
            #
            # 为什么必须自己判：拔线之后块设备节点会立刻从 /sys/block 和 /dev
            # 消失，但 rsync 不会马上退出 —— 它已经读进内核页缓存的那些页还在，
            # 于是它继续把缓存里的数据往目标盘写，progress2 照常报字节和速率。
            # 实测：16:27 拔线，界面一路显示 96MB/s、进度从 47% 涨到 100%，
            # 直到 16:30:46 才报失败，白写了 10.7GB 再改名 .bad。用户看到的是
            # "设备未检测到 + 正在拷贝 30%"，也就是所谓的「假传」。
            if [ ! -b "/dev/$DEV" ]; then
                log "源设备 /dev/$DEV 已从系统消失（拔线/掉线），中止本次传输"
                SRC_GONE=1
                break
            fi

            if [[ "$raw" == *"%"* && "$raw" == *"/s"* ]]; then
                # progress2 行：  1,234,567  45%   12.34MB/s    0:02:10
                # 首列的字节数是本组内的已传量，加上前面几组的 run_start_bytes
                # 就是整体进度——多组（跨月）时百分比也不会来回跳。
                if [[ "$raw" =~ ^[[:space:]]*([0-9,]+)[[:space:]]+([0-9]+)%[[:space:]]+([0-9.]+[[:space:]]*[KkMmGg]?B/s)[[:space:]]+([0-9]+:[0-9:]+) ]]; then
                    cur_bytes="${BASH_REMATCH[1]//,/}"
                    LAST_SPEED="${BASH_REMATCH[3]// /}"
                    now=$(date +%s)
                    last_prog=$now
                    el=$((now - COPY_START))
                    [ "$el" -lt 1 ] && el=1

                    done_total=$((run_start_bytes + cur_bytes))
                    [ "$done_total" -gt "$BYTES_TOTAL" ] && done_total=$BYTES_TOTAL
                    if [ "$BYTES_TOTAL" -gt 0 ]; then
                        overall=$((done_total * 100 / BYTES_TOTAL))
                    else
                        overall=0
                    fi
                    [ "$overall" -gt 100 ] && overall=100
                    if [ "$done_total" -gt 0 ]; then
                        eta=$((el * (BYTES_TOTAL - done_total) / done_total))
                    else
                        eta=-1
                    fi

                    # 采样口径：带 xfr# 的行是 rsync 的「累计平均值」，混入会让最低速
                    # 变成平均值的回声；只有不带 xfr# 的中间行才是滑动窗口瞬时速率。
                    # 另外跳过前 2 秒（启动爬坡）和 0 值（缓冲区停顿）。
                    if [[ "$raw" != *"xfr#"* ]] && [ "$el" -ge 2 ]; then
                        bps=$(speed_to_bps "$LAST_SPEED")
                        if [ "$bps" -gt 0 ]; then
                            SPD_CNT=$((SPD_CNT + 1))
                            if [ -z "$SPD_MAX" ] || [ "$bps" -gt "$SPD_MAX" ]; then SPD_MAX=$bps; fi
                            if [ -z "$SPD_MIN" ] || [ "$bps" -lt "$SPD_MIN" ]; then SPD_MIN=$bps; fi
                        fi
                    fi

                    if [ "$now" != "$last_ts" ]; then      # 每秒最多落盘一次
                        last_ts=$now
                        set_status true copying "$DEV" "$TAG" "$DONE" "$PEND" \
                                   "$overall" "$LAST_SPEED" "$eta"
                    fi
                fi
            elif [[ "$raw" == *"|"* ]]; then
                # out-format 文件行：  <itemize>|<文件名>|<字节数>
                # %i 的第 2 个字符是文件类型：f=普通文件，d=目录、L=链接
                item="${raw%%|*}"
                rest="${raw#*|}"
                ilen="${rest##*|}"
                case "$ilen" in ''|*[!0-9]*) ilen=0 ;; esac
                if [ "${item:1:1}" = "f" ]; then
                    DONE=$((DONE + 1))
                    BYTES=$((BYTES + ilen))
                    if [ $((DONE % 5)) -eq 0 ]; then
                        set_status true copying "$DEV" "$TAG" "$DONE" "$PEND" \
                                   "$overall" "$LAST_SPEED" "$eta"
                    fi
                fi
            fi
        done
        eval "exec ${rfd}<&-" 2>/dev/null
        RC=0
        # 源设备跑了就别等它优雅退出：它在拿页缓存继续写，越早掐断越少浪费。
        # 一路 TERM → 3 秒 → KILL，和 cleanup_all 一个力度。
        if [ "$SRC_GONE" = "1" ] && [ -n "$RSPID" ]; then
            pkill -TERM -P "$RSPID" 2>/dev/null
            kill -TERM "$RSPID" 2>/dev/null
            local wi
            for wi in 1 2 3; do
                kill -0 "$RSPID" 2>/dev/null || break
                sleep 1
            done
            pkill -KILL -P "$RSPID" 2>/dev/null
            kill -KILL "$RSPID" 2>/dev/null
        fi
        # 两行分开记：输出流结束（read 读到 EOF）和 rsync 真正退出是两件事。
        # 如果只看到第一行、没有第二行，说明脚本在 wait 里被打断了。
        log "rsync 输出流结束，等待进程退出（pid=${RSPID:-无}）"
        if [ -n "$RSPID" ]; then
            wait "$RSPID" 2>/dev/null || RC=$?
        else
            RC=1
            log "rsync 未能启动（coproc 无 pid）"
        fi
        # 24 = rsync 自己的「传输中文件消失」退出码，语义正好对得上
        [ "$SRC_GONE" = "1" ] && RC=24
        log "rsync 进程已退出 rc=$RC"
        RSYNC_PID=""
        log "rsync 结束 $gl rc=$RC，本次实传 $((BYTES - run_start_bytes)) 字节 / $DONE 个（累计）"

        # 本组一旦出错就留下永久标记。以前只用最后一组的 RC 决定成败：
        # 跨月（多组）时，前一组的失败会被后一组的 rc=0 覆盖，整批按成功处理、
        # 记进 history、还去删源文件。
        if [ "$RC" -ne 0 ]; then
            ANYFAIL=1
            # rsync 自己点了名，就别猜。从它自己的日志里把出错的文件捞出来：
            #   ... rsync: [sender] read errors mapping "/vol00/.../DJI_x.MP4": Input/output error (5)
            #   ... DJI_x.MP4 failed verification -- update discarded (will try again).
            awk '
                {
                    if (match($0, /read errors mapping "[^"]*"/)) {
                        s = substr($0, RSTART + 20, RLENGTH - 21)
                        n = split(s, a, "/"); print a[n]
                    } else if ((i = index($0, " failed verification")) > 0) {
                        s = substr($0, 1, i - 1)
                        gsub(/^.*[^A-Za-z0-9._-]/, "", s)
                        if (s != "") print s
                    }
                }' "$rlog" 2>/dev/null | sort -u >> "$sup"
            [ -s "$sup" ] && log "rsync 报错涉及：$(sort -u "$sup" | tr '\n' ' ')"
        fi
        rm -f "$nlist"
    done < <( awk -F'\t' '{print $1 "\t" $2}' "$PLAN" | sort -u )

    # 拷贝阶段耗时与实测平均速率（不取 rsync 的估算，用自己记时更准）
    COPY_SECS=$(( $(date +%s) - COPY_START ))
    [ "$COPY_SECS" -lt 1 ] && COPY_SECS=1
    AVG_BPS=$((BYTES / COPY_SECS))
    log "拷贝阶段 ${COPY_SECS}s，平均 $(numfmt --to=iec "$AVG_BPS" 2>/dev/null || echo "$AVG_BPS")B/s，采样 $SPD_CNT 个"

    set_status true copying "$DEV" "$TAG" "$DONE" "$PEND" 100 "$LAST_SPEED" 0
    log "导入结束 /dev/$DEV：传输 $DONE 个文件，rsync rc=$RC（链路 $LINK）"

    # ---------- 逐文件校验 ----------
    # 无论 rsync 返回 0 还是非 0 都要校验。以前 rc≠0 直接 return，跳过了这一段，
    # 后果是：传输被 I/O 错误打断时，目标目录里留着「字节数已经等于源文件、内容
    # 却全零」的空壳（rsync 先按大小建文件再往里写）。这类文件下一轮会被库索引
    # 按「文件名+字节数」判定为已导入，从此永久跳过 —— 相册里就是个播不动的残片，
    # 而日志里只写着 rc=23，谁也想不到是哪个文件坏了。
    #
    # 判定一共四条，任何一条命中就判为不可信：
    #   1) rsync 自己点名报错的文件（--log-file 里 read errors / failed verification）；
    #   2) 字节数与源不符 —— 半截文件；
    #   3) mtime 与源不符（2 秒容差）—— rsync 写完最后一个字节才落时间戳，写满
    #      但没落下时间戳的文件 mtime 是「现在」；
    #   4) 源已经不在（设备中途掉线）时没法比时间，退回看「目标 mtime 是否落在本次
    #      运行的时间窗内」—— 1.0.16 就是栽在这里：设备在传输末尾掉了，第 3 条
    #      静默失效，文件靠「大小一致」混过校验，进了库就再也没被修过。
    #
    # 判定为坏的文件改名成 <名字>.bad，不直接删：用户可能开着「传完删源文件」，
    # 万一是别的原因误判，删掉就等于把素材真毁了。改名后既不命中库索引
    # （索引按名字+大小），也还能在文件管理器里手工抢救，下次插卡必然重传。
    local BAD=0 FIXED=0 vb vl vn vs vp dsz mtd mts gap badf why
    while IFS=$'\t' read -r vb vl vn vs; do
        [ -z "$vn" ] && continue
        vp="$DEST/$vb/$vn"
        if [ ! -f "$vp" ]; then
            BAD=$((BAD + 1)); log "校验缺失: $vp"
            continue
        fi
        badf=0; why=""
        if [ -f "$sup" ] && grep -qxF "$vn" "$sup" 2>/dev/null; then
            badf=1; why="rsync 报读取错误"
        fi
        dsz=$(stat -c %s "$vp" 2>/dev/null)
        if [ "$dsz" != "$vs" ]; then
            badf=1; why="${why:+$why；}大小 ${dsz:-?}≠源 $vs"
        else
            mtd=$(stat -c %Y "$vp" 2>/dev/null)
            mts=$(stat -c %Y "$vl/$vn" 2>/dev/null)
            if [ -n "$mtd" ] && [ -n "$mts" ]; then
                gap=$(( mtd - mts )); [ "$gap" -lt 0 ] && gap=$(( -gap ))
                if [ "$gap" -gt 2 ]; then
                    badf=1; why="${why:+$why；}时间戳与源相差 ${gap}s"
                fi
            elif [ -n "$mtd" ] && [ "$mtd" -ge "$((COPY_START - 2))" ]; then
                badf=1; why="${why:+$why；}源已消失且目标 mtime 落在本次运行窗口内"
            fi
        fi
        if [ "$badf" = "1" ]; then
            BAD=$((BAD + 1))
            if mv -f "$vp" "$vp.bad" 2>/dev/null; then
                FIXED=$((FIXED + 1))
                log "校验未通过（$why）: ${vn} → 已改名为 ${vn}.bad，下次插入会重新传输"
            else
                log "校验未通过（$why）：${vp} 无法改名 .bad，下次插入仍可能被跳过"
            fi
        elif [ -f "$vp.bad" ]; then
            rm -f "$vp.bad" 2>/dev/null    # 这次传完整了，上一轮留下的残件没有价值
        fi
    done < "$PLAN"

    if [ "$BAD" -ne 0 ]; then
        log "校验未通过：$BAD 个文件异常（已改名 $FIXED 个），本次不清理源文件"
    fi

    # PLAN 到这里就没用了，但下面的「删源」还要按它的清单去删卡上的同基名文件
    # （MP4/LRF/THM 共用基名）。以前这里直接 rm，紧接着的清理只能读到空文件 ——
    # 实测日志出现 `plan.XXXX.tsv: No such file or directory`，然后
    # 「已删除 0 个源文件」+「源 DCIM 仍有 2 个文件未删除」。
    # 先把清单落一份成 CLIST（列 = 源文件路径 + 字节数），删除逻辑只认这份。
    local CLIST="$STAGE/clean.$$.tsv"
    : > "$CLIST"
    local cb cleaf cname csz
    while IFS=$'\t' read -r cb cleaf cname csz; do
        [ -n "$cname" ] || continue
        printf '%s\t%s\n' "$cleaf/$cname" "$csz" >> "$CLIST"
    done < "$PLAN"
    [ -s "$SKIPLIST" ] && cat "$SKIPLIST" >> "$CLIST"
    rm -f "$PLAN" "$sup"

    if [ "$ANYFAIL" -ne 0 ] || [ "$BAD" -ne 0 ]; then
        # 前面某组失败、最后一组成功时，$RC 是 0；history 里照写 0 会让人以为
        # rsync 没报错。把「有任意一组失败」折算成 1 记下来。
        local RC_OUT="$RC" REASON
        [ "$ANYFAIL" -ne 0 ] && [ "$RC" -eq 0 ] && RC_OUT=1
        if [ "$SRC_GONE" = "1" ]; then
            REASON="源设备在传输途中断开（拔线/掉线），已中止；$BAD 个文件未完成"
        else
            REASON="rsync 返回 $RC_OUT，$BAD 个文件校验未通过"
        fi
        notify fail "device=$TAG（$DEV）" "reason=$REASON" "dest=$DEST" \
            "bad=$BAD" "elapsed=$(( $(date +%s) - PART_START ))"
        printf '{"ts":%s,"device":"%s","tag":"%s","link":"%s","new_files":%s,"total":%s,"dest":"%s","rc":%s,"bad":%s}\n' \
            "$(date +%s)" "$DEV" "$TAG" "$LINK" "$DONE" "$PEND" "$DEST" "$RC_OUT" "$BAD" >> "$HISTORY"
        [ "$OWN" = "1" ] && umount "$MP" 2>/dev/null
        return 1
    fi

    if [ "$del_src" = "true" ]; then
        if [ "$BAD" -ne 0 ]; then
            log "校验有异常，拒绝删除源文件（保护素材）"
        elif [ ! -d "$MP/DCIM" ]; then
            # 传输跑完、设备已经被拔掉/掉线（实测用户会等不及直接拔线）。
            # 这时既删不了也不该报「已删除 0 个」，说清楚就好。
            log "源设备已不在（拔线/掉线），跳过删除源文件"
        elif [ ! -s "$CLIST" ]; then
            log "源文件清单为空，跳过删除（本次没有可清理的文件）"
        else
            log "按配置清理已校验的源文件…"
            # 按「基名」清，而不是只删本体。DJI 一条视频在卡上是三个同级文件共用
            # 基名：MP4（本体）+ LRF（低码率代理）+ THM（缩略图）。旧逻辑把
            # THM/LRF/DAT 排除在外只删 MP4，结果是卡上留下一堆没有本体的附属
            # 文件 —— 相机相册仍按自己的数据库列出条目，点开播不了，屏幕上就是
            # 一排「带感叹号的占位图」，用户只会认为「勾了删除却没删干净」。
            #
            # 清单取「本次导入的（PLAN）+ 库里已有所以跳过的（SKIPLIST）」，
            # 判据与判重完全一致：只有确认目标库里有同名同字节数副本的基名才删。
            # CLIST 在上面的校验收尾处就已经落盘了 —— 那里紧跟着要删 PLAN，
            # 顺序反了就会读到不存在的文件（见上面的说明）。
            local cres cdel cfail
            cres=$(cleanup_src "$MP" "$CLIST")
            cdel="${cres% *}"; cfail="${cres#* }"
            log "已删除 $cdel 个源文件（含同基名的 LRF/THM/DAT 等附属文件），失败 ${cfail:-0} 个"
            # 删完落盘再报告：不 sync 的话清单可能还是删之前的状态
            sync
            log_src_left "$MP"
            rm -f "$CLIST"
            find "$MP/DCIM" -mindepth 1 -type d -empty -delete 2>>"$LOG"
        fi
    fi

    local ELAPSED FREE_AFTER
    ELAPSED=$(( $(date +%s) - PART_START ))
    FREE_AFTER=$(df -BG --output=avail "$DEST" 2>/dev/null | tail -n1 | tr -dc '0-9')

    printf '{"ts":%s,"device":"%s","tag":"%s","link":"%s","new_files":%s,"total":%s,"dest":"%s","rc":%s,"bytes":%s,"elapsed":%s,"copy_secs":%s,"avg_bps":%s,"max_bps":%s,"min_bps":%s,"layout":"%s"}\n' \
        "$(date +%s)" "$DEV" "$TAG" "$LINK" "$DONE" "$PEND" "$DEST" "$RC" "$BYTES" \
        "$ELAPSED" "$COPY_SECS" "$AVG_BPS" "${SPD_MAX:-0}" "${SPD_MIN:-0}" "$LAYOUT" >> "$HISTORY"

    notify success "device=$TAG（$DEV）" "link=$LINK" "files=$DONE" "bytes=$BYTES" \
        "dest=$DEST" "elapsed=$ELAPSED" "copy_secs=$COPY_SECS" \
        "avg=$AVG_BPS" "max=${SPD_MAX:-0}" "min=${SPD_MIN:-0}" "samples=$SPD_CNT" \
        "free=${FREE_AFTER:-?}" "bad=$BAD" "layout=$LAYOUT"

    if [ "$OWN" = "1" ]; then
        umount "$MP" 2>/dev/null || umount -l "$MP" 2>/dev/null
    fi

    # 校验有异常必须返回非 0。rsync 返回 0 只表示"没有 I/O 错误"，
    # 不保证每个文件都落到了目标；返回 0 会被 watcher 当作已完成记入 SEEN，
    # 那批没到位的文件就再也不会重试了。
    if [ "$BAD" -ne 0 ]; then
        log "/dev/$DEV 有 $BAD 个文件校验未通过，标记为待重试"
        return 1
    fi
    return 0
}

# ---------- 等分区枚举稳定 ----------
wait_partitions() {
    local pk="$1" i prev cur stable=0
    # 相机（DJI 等）常把 exFAT 直接格式化在整盘上（superfloppy，没有分区表），
    # /sys/block/sdX/ 下不会有 sdX1 这种分区目录。此时「分区数大于 0」的条件
    # 永远不成立，只能把 20 次循环耗满 —— 实测每次插入白等 20 秒，两块盘 40 秒，
    # 比一次 200MB 的传输还久。
    # 整盘本身带文件系统，就说明没有分区可言，直接返回。
    if [ -n "$(blkid -o value -s TYPE "/dev/$pk" 2>/dev/null)" ]; then
        return 0
    fi
    prev=$(ls -1 /sys/block/"$pk"/"$pk"* /sys/block/"$pk"/"${pk}p"* 2>/dev/null | wc -l)
    for i in $(seq 1 20); do
        sleep 1
        cur=$(ls -1 /sys/block/"$pk"/"$pk"* /sys/block/"$pk"/"${pk}p"* 2>/dev/null | wc -l)
        if [ "$cur" = "$prev" ] && [ "$cur" -gt 0 ]; then
            stable=$((stable + 1))
            [ "$stable" -ge 2 ] && return 0
        else
            stable=0
        fi
        prev="$cur"
    done
    return 0
}

# 弹出时必须用「当前」的设备名。
#
# 相机在传输结束或 USB 链路重置后会重新枚举，块设备名跟着变（实测 sdh → sdi）。
# 拿开头记下的 $PK 去写 /sys/block/sdh/device/delete 只会得到 No such file，
# 卡就一直挂在那儿不弹，用户以为应用没反应。
# 三级兜底：老名字还在就用它；否则按 sysfs 设备路径（同一个 USB 口位置不变）；
# 再不行按分区 UUID（USB 复位会换 host 号、路径也会变，UUID 不会变）。
resolve_disk_name() {  # $1=旧名 → 打印当前名字；找不到返回 1
    local old="$1" n p u
    [ -d "/sys/block/$old" ] && { printf '%s' "$old"; return 0; }
    if [ -n "${CUR_SYSFS:-}" ]; then
        for n in /sys/block/sd*; do
            [ -d "$n" ] || continue
            [ "$(realpath "$n/device" 2>/dev/null)" = "$CUR_SYSFS" ] || continue
            printf '%s' "${n##*/}"; return 0
        done
    fi
    for n in /sys/block/sd*; do
        [ -d "$n" ] || continue
        for p in "$n"/"${n##*/}"*; do
            [ -b "$p" ] || continue
            u=$(blkid -o value -s UUID "$p" 2>/dev/null)
            [ -n "$u" ] || continue
            case " ${DISK_UUIDS:-} " in
                *" $u "*) printf '%s' "${n##*/}"; return 0 ;;
            esac
        done
    done
    return 1
}

# ---------- 整块磁盘 ----------
process_disk() {
    local PK="$1"
    [ -d "/sys/block/$PK" ] || return 0

    local REMOVABLE TRAN
    REMOVABLE=$(cat "/sys/block/$PK/removable" 2>/dev/null || echo 0)
    TRAN=$(lsblk -no TRAN "/dev/$PK" 2>/dev/null | head -n1)
    if [ "$REMOVABLE" != "1" ] && [ "$TRAN" != "usb" ]; then
        log "/dev/$PK 不是 USB 可移动设备，跳过"
        return 0
    fi

    local tw0 tw
    tw0=$(date +%s)
    wait_partitions "$PK"
    tw=$(( $(date +%s) - tw0 ))
    LINK=$(usb_link "$PK")
    CUR_SYSFS=$(realpath "/sys/block/$PK/device" 2>/dev/null || true)
    log "处理可移动磁盘 /dev/$PK（removable=$REMOVABLE tran=${TRAN:-?} 枚举${tw}s 链路=$LINK）"

    local parts part prc=0
    parts=$(lsblk -lnpo NAME "/dev/$PK" 2>/dev/null | tail -n +2)
    [ -z "$parts" ] && parts="/dev/$PK"

    for part in $parts; do
        [ -b "$part" ] || continue
        # 必须接住返回值：过去这里直接调、丢弃结果，process_part 返回 1（校验
        # 未通过）也照样让 process_disk 成功返回，watcher 便把这块盘记入 SEEN，
        # 那批没到位的文件永远不会重试。
        process_part "$(basename "$part")" || prc=1
    done

    # 导入没成功就不弹卡：弹了以后 watcher 的重试和「下次插入会重传」都失去意义，
    # 用户还得自己拔插一次才知道到底哪儿出了问题。卡留在机器上，日志里能继续查。
    if [ "$EJECT" = "true" ] && [ "$prc" -eq 0 ]; then
        set_status true eject "" "" 0 0
        sync
        local p NOWPK
        for p in $parts; do
            findmnt -n "$p" >/dev/null 2>&1 && { umount "$p" 2>/dev/null || umount -l "$p" 2>/dev/null; }
        done
        sleep 1
        NOWPK=$(resolve_disk_name "$PK" 2>/dev/null || true)
        if [ -z "$NOWPK" ]; then
            log "弹出失败：/dev/$PK 已不在（设备被拔下或未重新枚举）"
        else
            [ "$NOWPK" != "$PK" ] && \
                log "设备名已由 /dev/$PK 变为 /dev/$NOWPK（重新枚举），按新名字弹出"
            if echo 1 > "/sys/block/$NOWPK/device/delete" 2>/dev/null; then
                log "已安全弹出 /dev/$NOWPK（链路 $LINK）"
            else
                log "弹出 /dev/$NOWPK 失败（可能被系统挂载服务占用）"
            fi
        fi
    elif [ "$EJECT" = "true" ]; then
        log "本次导入未完成，保留 /dev/$PK 不弹出，便于重试与排查"
    fi
    return "$prc"
}

# ---------- 主流程 ----------
DEV_ARG="${1:-}"

RC_FAIL=0
if [ -n "$DEV_ARG" ]; then
    process_disk "$DEV_ARG" || RC_FAIL=1
else
    FOUND=0
    for blk in /sys/block/sd*; do
        [ -d "$blk" ] || continue
        [ "$(cat "$blk/removable" 2>/dev/null)" = "1" ] || continue
        FOUND=1
        process_disk "$(basename "$blk")" || RC_FAIL=1
    done
    [ "$FOUND" = "0" ] && log "未发现可移动 USB 设备"
fi

set_status false idle "" "" 0 0
log "==== 任务结束 用时 $(( $(date +%s) - START_TS ))s ===="
if [ "$RC_FAIL" -ne 0 ]; then
    log "本次有分区未完成导入，交由 watcher 稍后重试"
    exit 1
fi
exit 0
