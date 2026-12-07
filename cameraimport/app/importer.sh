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
LOCK="$CAM_VAR/run.lock"
NOTIFY_BIN="${CAM_APPDEST}/notify.sh"
START_TS=$(date +%s)

mkdir -p "$CAM_VAR/log" "$STAGE"

log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

PYBIN=""
if command -v python3 >/dev/null 2>&1; then
    PYBIN=python3
elif command -v python >/dev/null 2>&1 && \
     python -c 'import sys; sys.exit(0 if sys.version_info.major==3 else 1)' >/dev/null 2>&1; then
    PYBIN=python
fi

# 同一时刻只跑一个实例。
# 这里必须用 -w 等待，不能用 -n 立即退出：watcher 处理完一块盘会紧接着处理
# 下一块（相机内置存储与 SD 卡同时出现），上一实例刚结束、锁尚未释放的瞬间，
# -n 会让第二块直接退出；而过去这里还 exit 0，watcher 便当成"已处理"记入
# SEEN，结果是 SD 卡一个文件都没导进，界面却显示"空闲"。
exec 9>"$LOCK" 2>/dev/null || { log "无法打开锁文件 $LOCK"; exit 1; }
if ! flock -w 90 9; then
    log "等待 90 秒仍未取得锁（另一实例仍在运行），本次跳过，稍后重试"
    exit 75        # EX_TEMPFAIL：告知 watcher 这是可重试的临时失败
fi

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

if [ ! -f "$CONFIG" ]; then
    log "缺少配置文件 $CONFIG"
    exit 1
fi

ENABLED=$(get_cfg enabled true)
[ "$ENABLED" = "true" ] || { log "自动导入已停用"; exit 0; }

DEST=$(get_cfg dest_path "/vol1/1000/Photos/Camera")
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
DEST_UID=$(printf '%s' "$DEST" | sed -n 's#^/vol[0-9][0-9]*/\([0-9][0-9]*\)/.*#\1#p')
if [ -n "$DEST_UID" ] && [ "$DEST_UID" != "$OWNER_UID" ]; then
    log "警告：目标 $DEST 位于 uid=$DEST_UID 的目录下，但所有者将设为 uid=$OWNER_UID"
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
    "$NOTIFY_BIN" "$ev" "$@" 9>&- >>"$LOG" 2>&1 || true
}

# ---------- 状态 ----------
# pct/speed/eta 由 rsync 的 progress2 提供，便于界面显示真实速率与剩余时间
set_status() {  # running phase device tag done total pct speed eta
    printf '{"running":%s,"phase":"%s","device":"%s","tag":"%s","done":%s,"total":%s,"pct":%s,"speed":"%s","eta":%s,"ts":%s}\n' \
        "$1" "$2" "$3" "$4" "${5:-0}" "${6:-0}" "${7:-0}" "${8:-}" "${9:-0}" "$(date +%s)" > "$STATUS"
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

    if [ ! -d "$MP/DCIM" ]; then
        log "/dev/$DEV 无 DCIM 目录，跳过"
        [ "$OWN" = "1" ] && umount "$MP" 2>/dev/null
        return 0
    fi

    local UUID SIZE TAG
    UUID=$(blkid -o value -s UUID "/dev/$DEV" 2>/dev/null | head -c 8)
    SIZE=$(blockdev --getsize64 "/dev/$DEV" 2>/dev/null)
    TAG="$(( ${SIZE:-0} / 1073741824 ))G-${UUID:-x}"   # 只用于通知里标识设备，不进目录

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
    mkdir -p "$STAGE"
    local PLAN="$STAGE/plan.$$.tsv"
    : > "$PLAN"
    local full name leaf bucket tgt size
    while IFS=$'\t' read -r full size; do
        [ -z "$full" ] && continue
        name="${full##*/}"
        leaf="${full%/*}"
        bucket=$(file_bucket "$name" "$full")
        tgt="$DEST/$bucket/$name"
        # 已存在且大小一致 → 已经导入过，不进本次队列
        if [ -f "$tgt" ] && [ "$(stat -c %s "$tgt" 2>/dev/null)" = "$size" ]; then
            continue
        fi
        printf '%s\t%s\t%s\t%s\n' "$bucket" "$leaf" "$name" "$size" >> "$PLAN"
    done < <(find "$MP/DCIM" -type f ! -iname '*.THM' ! -iname '*.DAT' \
                ${FEX[@]+"${FEX[@]}"} -printf '%p\t%s\n' 2>/dev/null)

    local PEND BYTES_TOTAL
    PEND=$(awk 'END{print NR}' "$PLAN")
    [ -z "$PEND" ] && PEND=0
    BYTES_TOTAL=$(awk -F'\t' '{s+=$4} END{print s+0}' "$PLAN")
    [ -z "$BYTES_TOTAL" ] && BYTES_TOTAL=0

    if [ "$PEND" -eq 0 ]; then
        log "/dev/$DEV 无新增素材（源 $TOTAL 个，已全部导入过），跳过"
        rm -f "$PLAN"
        [ "$OWN" = "1" ] && umount "$MP" 2>/dev/null
        set_status false idle "" "" 0 0
        return 0
    fi

    log "开始导入 /dev/$DEV ($TAG)：源 $TOTAL 个，待传 $PEND 个，布局=$LAYOUT，目标=$DEST"
    set_status true copying "$DEV" "$TAG" 0 "$PEND" 0 "" -1

    local DONE=0 BYTES=0 RC=0 raw item rest ilen
    local COPY_START COPY_SECS AVG_BPS
    local SPD_MAX="" SPD_MIN="" SPD_CNT=0 bps
    local LAST_SPEED="" last_ts=0 now
    local cur_bytes done_total overall eta el run_start_bytes
    COPY_START=$(date +%s)

    # 按 (目标子目录, 源子目录) 分组，每组一次 rsync。
    # 源根用叶子目录、文件名只写 basename，rsync 就会把文件平铺到目标下，
    # 不会带出 CAM_001/ 这一层。
    local gb gl nlist destdir
    while IFS=$'\t' read -r gb gl; do
        [ -z "$gl" ] && continue
        nlist="$STAGE/list.$$.txt"
        awk -F'\t' -v b="$gb" -v l="$gl" '$1==b && $2==l {print $3}' "$PLAN" > "$nlist"
        if [ ! -s "$nlist" ]; then
            rm -f "$nlist"
            continue
        fi

        destdir="$DEST/$gb"
        mkdir -p "$destdir"
        chown "$OWNER_UID:$OWNER_GID" "$destdir" 2>/dev/null

        # 不要用 --ignore-existing：它的语义是"目标存在就跳过"，不看完整性。
        # 上次传输中断会留下大小不对的半截文件（--partial 会保留），校验因此
        # 失败、触发重试，而 --ignore-existing 在重试时照样跳过它，永远修不好。
        # 用 rsync 默认的 quick check（大小 + mtime，mtime 由 -t 保留）：
        # 完整的文件照样跳过，不完整的会重传，新文件正常传输。
        run_start_bytes=$BYTES
        exec 8< <( exec 9>&-; rsync -rt --partial --no-inc-recursive \
                           --info=progress2 --chown="$OWNER_UID:$OWNER_GID" \
                           "${EX[@]}" --files-from="$nlist" --out-format='%i|%n|%l' \
                           "$gl/" "$destdir/" 2>>"$LOG" \
                   | tr '\r' '\n'; echo "__RC=${PIPESTATUS[0]}" )
        # 注意：不能用 `IFS='|' read` 之后再判断行内是否含 |，那样 | 已被切走，
        # 判断恒为假（这个坑让 v1.0.2 的计数一直是 0）。整行读入再自己拆。
        while IFS= read -r raw <&8; do
            case "$raw" in
                __RC=*) RC="${raw#__RC=}"; continue ;;
                "") continue ;;
            esac

            if [[ "$raw" == *"%"* && "$raw" == *"/s"* ]]; then
                # progress2 行：  1,234,567  45%   12.34MB/s    0:02:10
                # 首列的字节数是本组内的已传量，加上前面几组的 run_start_bytes
                # 就是整体进度——多组（跨月）时百分比也不会来回跳。
                if [[ "$raw" =~ ^[[:space:]]*([0-9,]+)[[:space:]]+([0-9]+)%[[:space:]]+([0-9.]+[[:space:]]*[KkMmGg]?B/s)[[:space:]]+([0-9]+:[0-9:]+) ]]; then
                    cur_bytes="${BASH_REMATCH[1]//,/}"
                    LAST_SPEED="${BASH_REMATCH[3]// /}"
                    now=$(date +%s)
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
        exec 8<&-
        rm -f "$nlist"
    done < <( exec 9>&-; awk -F'\t' '{print $1 "\t" $2}' "$PLAN" | sort -u )

    # 拷贝阶段耗时与实测平均速率（不取 rsync 的估算，用自己记时更准）
    COPY_SECS=$(( $(date +%s) - COPY_START ))
    [ "$COPY_SECS" -lt 1 ] && COPY_SECS=1
    AVG_BPS=$((BYTES / COPY_SECS))
    log "拷贝阶段 ${COPY_SECS}s，平均 $(numfmt --to=iec "$AVG_BPS" 2>/dev/null || echo "$AVG_BPS")B/s，采样 $SPD_CNT 个"

    set_status true copying "$DEV" "$TAG" "$DONE" "$PEND" 100 "$LAST_SPEED" 0
    log "导入结束 /dev/$DEV：传输 $DONE 个文件，rsync rc=$RC"

    if [ "$RC" -ne 0 ]; then
        notify fail "device=$TAG" "reason=rsync 返回 $RC，请查看日志" "dest=$DEST" \
            "elapsed=$(( $(date +%s) - PART_START ))"
        printf '{"ts":%s,"device":"%s","tag":"%s","new_files":%s,"total":%s,"dest":"%s","rc":%s}\n' \
            "$(date +%s)" "$DEV" "$TAG" "$DONE" "$PEND" "$DEST" "$RC" >> "$HISTORY"
        rm -f "$PLAN"
        [ "$OWN" = "1" ] && umount "$MP" 2>/dev/null
        return 1
    fi

    # 逐文件校验：全部到位且字节数一致，才允许清理源文件
    local BAD=0 vb vl vn vs vp
    while IFS=$'\t' read -r vb vl vn vs; do
        [ -z "$vn" ] && continue
        vp="$DEST/$vb/$vn"
        if [ ! -f "$vp" ]; then
            BAD=$((BAD + 1)); log "校验缺失: $vp"
        elif [ "$(stat -c %s "$vp" 2>/dev/null)" != "$vs" ]; then
            BAD=$((BAD + 1)); log "校验大小不符: $vp"
        fi
    done < "$PLAN"

    if [ "$BAD" -ne 0 ]; then
        log "校验未通过：$BAD 个文件异常，本次不清理源文件"
    fi
    rm -f "$PLAN"

    if [ "$del_src" = "true" ]; then
        if [ "$BAD" -eq 0 ]; then
            log "按配置清理已校验的源文件…"
            find "$MP/DCIM" -type f ! -iname '*.THM' ! -iname '*.DAT' \
                 ${FEX[@]+"${FEX[@]}"} -delete 2>>"$LOG"
            find "$MP/DCIM" -type d -empty -delete 2>>"$LOG"
        else
            log "校验有异常，拒绝删除源文件（保护素材）"
        fi
    fi

    local ELAPSED FREE_AFTER
    ELAPSED=$(( $(date +%s) - PART_START ))
    FREE_AFTER=$(df -BG --output=avail "$DEST" 2>/dev/null | tail -n1 | tr -dc '0-9')

    printf '{"ts":%s,"device":"%s","tag":"%s","new_files":%s,"total":%s,"dest":"%s","rc":%s,"bytes":%s,"elapsed":%s,"copy_secs":%s,"avg_bps":%s,"max_bps":%s,"min_bps":%s,"layout":"%s"}\n' \
        "$(date +%s)" "$DEV" "$TAG" "$DONE" "$PEND" "$DEST" "$RC" "$BYTES" \
        "$ELAPSED" "$COPY_SECS" "$AVG_BPS" "${SPD_MAX:-0}" "${SPD_MIN:-0}" "$LAYOUT" >> "$HISTORY"

    notify success "device=$TAG（$DEV）" "files=$DONE" "bytes=$BYTES" \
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

    wait_partitions "$PK"
    log "处理可移动磁盘 /dev/$PK（removable=$REMOVABLE tran=${TRAN:-?}）"

    local parts part
    parts=$(lsblk -lnpo NAME "/dev/$PK" 2>/dev/null | tail -n +2)
    [ -z "$parts" ] && parts="/dev/$PK"

    for part in $parts; do
        [ -b "$part" ] || continue
        process_part "$(basename "$part")"
    done

    if [ "$EJECT" = "true" ]; then
        set_status true eject "" "" 0 0
        sync
        local p
        for p in $parts; do
            findmnt -n "$p" >/dev/null 2>&1 && { umount "$p" 2>/dev/null || umount -l "$p" 2>/dev/null; }
        done
        sleep 1
        if echo 1 > "/sys/block/$PK/device/delete" 2>/dev/null; then
            log "已安全弹出 /dev/$PK"
        else
            log "弹出 /dev/$PK 失败（可能被系统挂载服务占用）"
        fi
    fi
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
