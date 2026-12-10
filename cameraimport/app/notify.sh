#!/bin/bash
# ============================================================
# 导入结果通知 —— 飞书 / 企业微信 / 钉钉 群机器人
#
#   notify.sh success device=47G-ab12 files=14 bytes=73200000000 \
#              dest=/vol1/1000/Photos/Camera/47G-ab12 elapsed=192 free=812
#   notify.sh fail    device=47G-ab12 reason="rsync 返回 23"
#   notify.sh skip    reason="剩余空间 8GB 低于阈值 10GB"
#   notify.sh test
#   notify.sh --raw "任意一段文本"
#
# 退出码永远是 0：通知失败绝不能拖垮导入任务。
# ============================================================
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

: "${CAM_ETC:?CAM_ETC 未设置}"
: "${CAM_VAR:?CAM_VAR 未设置}"

CONFIG="$CAM_ETC/config.json"
NLOG="$CAM_VAR/log/notify.log"
mkdir -p "$(dirname "$NLOG")" 2>/dev/null

nlog() { echo "[$(date '+%F %T')] $*" >> "$NLOG" 2>/dev/null; }

PYBIN=""
if command -v python3 >/dev/null 2>&1; then
    PYBIN=python3
elif command -v python >/dev/null 2>&1 && \
     python -c 'import sys; sys.exit(0 if sys.version_info.major==3 else 1)' >/dev/null 2>&1; then
    PYBIN=python
fi

# ---------- 读配置 ----------
get_notify_cfg() {  # key default
    local v=""
    if [ -n "$PYBIN" ]; then
        v=$("$PYBIN" - "$CONFIG" "$1" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    n = d.get("notify") or {}
    v = n.get(sys.argv[2], "")
    if isinstance(v, bool):
        v = "true" if v else "false"
    print("" if v is None else v)
except Exception:
    pass
PY
)
    fi
    [ -z "$v" ] && v="$2"
    printf '%s' "$v"
}

ENABLED=$(get_notify_cfg enabled false)
WEBHOOK=$(get_notify_cfg webhook "")
CHANNEL=$(get_notify_cfg channel auto)
SECRET=$(get_notify_cfg secret "")

# ---------- 参数解析 ----------
EVENT=""
RAW=""
declare -A KV=()
while [ $# -gt 0 ]; do
    case "$1" in
        --raw) RAW="${2:-}"; EVENT="raw"; shift ;;
        success|fail|skip|test) EVENT="$1" ;;
        *=*) KV["${1%%=*}"]="${1#*=}" ;;
        *) [ -z "$EVENT" ] && EVENT="raw" && RAW="$1" ;;
    esac
    shift
done
[ -z "$EVENT" ] && EVENT="test"

if [ "$ENABLED" != "true" ] && [ "$EVENT" != "test" ]; then
    exit 0
fi
if [ -z "$WEBHOOK" ]; then
    nlog "未配置 webhook，跳过通知（事件=$EVENT）"
    echo "未配置 webhook" >&2
    exit 0
fi

# 事件开关（importer 已判过，这里再判一次，防止直接调用时越权打扰）
ON_SUCCESS=$(get_notify_cfg on_success true)
ON_FAILURE=$(get_notify_cfg on_failure true)
ON_SKIP=$(get_notify_cfg on_skip false)
case "$EVENT" in
    success) [ "$ON_SUCCESS" = "true" ] || { nlog "on_success 已关闭，不发送"; exit 0; } ;;
    fail)    [ "$ON_FAILURE" = "true" ] || { nlog "on_failure 已关闭，不发送"; exit 0; } ;;
    skip)    [ "$ON_SKIP" = "true" ]    || { nlog "on_skip 已关闭，不发送"; exit 0; } ;;
esac

# ---------- 渠道自动识别 ----------
if [ "$CHANNEL" = "auto" ] || [ -z "$CHANNEL" ]; then
    case "$WEBHOOK" in
        *open.feishu.cn*|*larksuite*|*feishu*) CHANNEL="feishu" ;;
        *qyapi.weixin.qq.com*)                CHANNEL="wecom"  ;;
        *oapi.dingtalk.com*)                  CHANNEL="dingtalk" ;;
        *)                                    CHANNEL="feishu" ;;
    esac
fi

# ---------- 文案 ----------
fmt_bytes() {
    awk -v b="${1:-0}" 'BEGIN{
        split("B KB MB GB TB", u, " "); i=1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        printf ((i>2 && b<10) ? "%.1f %s" : "%.0f %s"), b, u[i]
    }'
}
# 字节/秒 -> 人读速率
fmt_speed() {
    awk -v b="${1:-0}" 'BEGIN{
        if (b <= 0) { print ""; exit }
        split("B/s KB/s MB/s GB/s", u, " "); i=1
        while (b >= 1024 && i < 4) { b /= 1024; i++ }
        printf ((b < 10) ? "%.2f %s" : ((b < 100) ? "%.1f %s" : "%.0f %s")), b, u[i]
    }'
}
fmt_dur() {
    local s
    s=$(printf '%s' "${1:-0}" | tr -dc '0-9')
    [ -z "$s" ] && s=0
    if   [ "$s" -ge 3600 ]; then printf '%d 小时 %d 分' $((s/3600)) $((s%3600/60))
    elif [ "$s" -ge 60   ]; then printf '%d 分 %d 秒' $((s/60)) $((s%60))
    else printf '%d 秒' "$s"; fi
}

dev_label() {
    if [ -n "${KV[device]:-}" ]; then printf '%s' "${KV[device]}"; else printf '相机'; fi
}

case "$EVENT" in
    success)
        # 数值参数做一次净化，避免异常输入把文案搞崩
        num_or_zero() { case "${1:-}" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$1" ;; esac; }
        ELAPSED_N=$(num_or_zero "${KV[elapsed]:-}")
        CSECS=$(num_or_zero "${KV[copy_secs]:-}")
        SAMPLES=$(num_or_zero "${KV[samples]:-}")

        # 耗时为本次分区全过程；括号里单独给出纯拷贝时间（不含挂载/预扫/校验）
        DUR_TXT=$(fmt_dur "$ELAPSED_N")
        if [ "$CSECS" -gt 0 ] && [ "$ELAPSED_N" -gt "$CSECS" ]; then
            DUR_TXT="$DUR_TXT（其中传输 $(fmt_dur "$CSECS")）"
        fi

        MSG="✅ 素材导入完成
设备：$(dev_label)
新增：${KV[files]:-0} 个文件，共 $(fmt_bytes "${KV[bytes]:-0}")
耗时：$DUR_TXT"

        # 速度行：均速取「实际字节 ÷ 传输耗时」，峰值/最低取 rsync 的瞬时采样
        AVG_TXT=$(fmt_speed "${KV[avg]:-0}")
        if [ -n "$AVG_TXT" ]; then
            SPD="均速 $AVG_TXT"
            if [ "$SAMPLES" -ge 3 ]; then
                MAX_TXT=$(fmt_speed "${KV[max]:-0}")
                MIN_TXT=$(fmt_speed "${KV[min]:-0}")
                [ -n "$MAX_TXT" ] && SPD="$SPD · 峰值 $MAX_TXT"
                [ -n "$MIN_TXT" ] && SPD="$SPD · 最低 $MIN_TXT"
            fi
            MSG="$MSG
速度：$SPD"
        fi

        # 链路速率跟速度放在一起：用户看到「均速 38MB/s」时，下一行就告诉他
        # 这是 USB 2.0 造成的，不用再猜是不是应用的问题。
        case "${KV[link]:-}" in
            480Mbps)   MSG="$MSG
链路：USB 2.0（480Mbps）" ;;
            5000Mbps)  MSG="$MSG
链路：USB 3.0（5Gbps）" ;;
            10000Mbps) MSG="$MSG
链路：USB 3.1（10Gbps）" ;;
            未知|"") ;;
            *)         MSG="$MSG
链路：${KV[link]}" ;;
        esac

        MSG="$MSG
目录：${KV[dest]:-未知}"
        case "${KV[layout]:-}" in
            month) MSG="$MSG
（按拍摄年月分子文件夹）" ;;
            day)   MSG="$MSG
（按拍摄日期分子文件夹）" ;;
        esac
        [ -n "${KV[bad]:-}" ] && [ "${KV[bad]}" != "0" ] && \
            MSG="$MSG
异常：${KV[bad]} 个文件校验未通过，未清理源文件"
        [ -n "${KV[free]:-}" ] && [ "${KV[free]}" != "?" ] && MSG="$MSG
剩余：${KV[free]} GB"
        ;;
    fail)
        MSG="❌ 素材导入失败
设备：$(dev_label)
原因：${KV[reason]:-未知错误}
目录：${KV[dest]:-未确定}"
        [ -n "${KV[elapsed]:-}" ] && MSG="$MSG
已耗时：$(fmt_dur "${KV[elapsed]}")"
        ;;
    skip)
        MSG="⚠️ 本次导入已跳过
原因：${KV[reason]:-未知}"
        ;;
    test)
        MSG="🔔 通知测试
相机素材自动导入已能向此群推送消息。
时间：$(date '+%F %T')"
        ;;
    raw)
        MSG="$RAW"
        ;;
esac

# ---------- 构造请求（含飞书/钉钉加签） ----------
if [ -z "$PYBIN" ]; then
    nlog "缺少 python3，无法发送通知（事件=$EVENT）"
    exit 0
fi

REQ=$("$PYBIN" - "$CHANNEL" "$WEBHOOK" "$SECRET" "$MSG" <<'PY' 2>/dev/null
import sys, json, time, hmac, hashlib, base64, urllib.parse
channel, webhook, secret, text = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
url = webhook
body = {}
if channel == "feishu":
    body = {"msg_type": "text", "content": {"text": text}}
    if secret:
        ts = str(int(time.time()))
        key = f"{ts}\n{secret}".encode()
        sign = base64.b64encode(hmac.new(key, b"", hashlib.sha256).digest()).decode()
        body["timestamp"] = ts
        body["sign"] = sign
elif channel in ("wecom", "dingtalk"):
    body = {"msgtype": "text", "text": {"content": text}}
    if channel == "dingtalk" and secret:
        ts = str(int(time.time() * 1000))
        key = secret.encode()
        msg = f"{ts}\n{secret}".encode()
        sign = urllib.parse.quote_plus(base64.b64encode(hmac.new(key, msg, hashlib.sha256).digest()).decode())
        url = f"{webhook}&timestamp={ts}&sign={sign}"
else:
    body = {"msgtype": "text", "text": {"content": text}}
print(url)
print(json.dumps(body, ensure_ascii=False))
PY
)

if [ -z "$REQ" ]; then
    nlog "构造请求失败，事件=$EVENT"
    exit 0
fi

URL=$(printf '%s' "$REQ" | head -n1)
BODY=$(printf '%s' "$REQ" | tail -n +2)

if [ "${CAM_NOTIFY_DEBUG:-}" = "1" ]; then
    printf 'URL : %s\nBODY: %s\n' "$URL" "$BODY" >&2
fi

RESP=$(curl -sS -m 10 -H 'Content-Type: application/json' -d "$BODY" "$URL" 2>&1)
CURL_RC=$?

if [ "$CURL_RC" -ne 0 ]; then
    nlog "发送失败 rc=$CURL_RC：$RESP"
    exit 0
fi

OK=$(printf '%s' "$RESP" | "$PYBIN" -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    print("bad"); raise SystemExit
c = d.get("errcode", d.get("code", d.get("StatusCode", 0)))
if c is None: c = 0
print("ok" if int(c) == 0 else "err")
' 2>/dev/null)

if [ "$OK" = "ok" ]; then
    nlog "发送成功 channel=$CHANNEL event=$EVENT"
else
    nlog "发送被拒绝 channel=$CHANNEL event=$EVENT resp=$RESP"
    echo "机器人返回：$RESP" >&2
fi
exit 0
