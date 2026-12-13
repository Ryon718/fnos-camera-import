#!/usr/bin/env python3
"""相机素材自动导入 —— 配置后端（仅用标准库，不依赖 pip）

只做四件事：读写配置、浏览目录、展示状态、写触发文件。
真正的挂载/拷贝/弹出由同目录的 importer.sh 完成（watcher.sh 负责唤起）。
"""
import glob
import ipaddress
import json
import os
import posixpath
import socket
import socketserver
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse, urlsplit, urlunsplit

ETC = os.environ.get("CAM_ETC", "/var/apps/cameraimport/etc")
VAR = os.environ.get("CAM_VAR", "/var/apps/cameraimport/var")
APPDEST = os.environ.get("CAM_APPDEST", os.path.dirname(os.path.abspath(__file__)))
PORT = int(os.environ.get("CAM_PORT") or 8199)

# 统一网关：请求会带 /app/{appname} 前缀，转发到 target/app.sock
APPNAME = os.environ.get("CAM_APPNAME", "cameraimport")
PREFIX = "/app/" + APPNAME
SOCKET_PATH = os.environ.get("CAM_SOCKET", "")

CONFIG_PATH = os.path.join(ETC, "config.json")
STATUS_PATH = os.path.join(VAR, "status.json")
HISTORY_PATH = os.path.join(VAR, "history.jsonl")
LOG_PATH = os.path.join(VAR, "log", "importer.log")
WATCH_LOG_PATH = os.path.join(VAR, "log", "watcher.log")
NOTIFY_LOG_PATH = os.path.join(VAR, "log", "notify.log")
TRIGGER = os.path.join(VAR, "trigger")
NOTIFY_TRIGGER = os.path.join(VAR, "notify-test")

WWW = os.path.join(APPDEST, "www")
INDEX = os.path.join(WWW, "index.html")

ALLOW_PREFIX = ("/vol",)
CHANNELS = ("feishu", "wecom", "dingtalk")

DEFAULT_CONFIG = {
    "enabled": True,
    "owner_uid": 1000,
    "dest_path": "/vol1/1000/Photos/Camera",
    "include_lrf": False,
    "layout": "month",
    "delete_source": False,
    "eject_after": True,
    "skip_when_low_space": 10,
    # 按卡指定保存位置的映射：{"<分区UUID>": {"dest": "/vol1/...", "label": "...", "ts": 0}}
    # 用户的诉求是「不同设备进不同目录」。不去猜厂商型号（Pocket 3 和 Mavic 都
    # 报 DJI，型号串经常是空的），而是认每张卡唯一的分区 UUID、由用户点一次
    # 指定。没记录的卡一律落到默认 dest_path。
    "devices": {},
    "notify": {
        "enabled": False,
        "channel": "feishu",
        "webhook": "",
        "secret": "",
        "on_success": True,
        "on_failure": True,
        "on_skip": False,
    },
}


# ---------------- 配置 ----------------
def load_config():
    cfg = json.loads(json.dumps(DEFAULT_CONFIG))
    if os.path.exists(CONFIG_PATH):
        try:
            with open(CONFIG_PATH, "r", encoding="utf-8") as f:
                cfg.update(json.load(f))
        except Exception:
            pass
    cfg.setdefault("notify", {})
    return cfg


def save_config(cfg):
    os.makedirs(ETC, exist_ok=True)
    tmp = CONFIG_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)
    os.replace(tmp, CONFIG_PATH)
    try:
        os.chmod(CONFIG_PATH, 0o600)
    except OSError:
        pass


def _clean_notify(raw):
    raw = raw if isinstance(raw, dict) else {}
    ch = str(raw.get("channel", "feishu")).strip().lower()
    if ch not in CHANNELS:
        ch = "feishu"
    url = str(raw.get("webhook", "")).strip()
    if url and not url.startswith(("http://", "https://")):
        raise ValueError("webhook 必须以 http:// 或 https:// 开头")
    return {
        "enabled": bool(raw.get("enabled", False)),
        "channel": ch,
        "webhook": url,
        "secret": str(raw.get("secret", "")).strip(),
        "on_success": bool(raw.get("on_success", True)),
        "on_failure": bool(raw.get("on_failure", True)),
        "on_skip": bool(raw.get("on_skip", False)),
    }


# ---------------- 凭据脱敏 ----------------
# webhook 地址本身就是凭据：飞书的 token 在路径最后一段，企业微信和钉钉在
# ?key= 参数里，拿到就能往群里发任意消息。secret 更直接，是加签密钥。
# 这些值过去是原样回传到页面上的：打开设置页、屏幕被别人扫一眼、随手截个图
# 发群里，凭据就泄了；按 F12 看接口响应也一样。现在改成读接口一律不回明文，
# 页面只显示打码值，真要修改必须重新粘贴完整值。
MASK_CHAR = "\u2022"
MASK = MASK_CHAR * 8


def mask_webhook(url):
    """保留到能认出是哪个机器人，token 部分打码。"""
    u = str(url or "")
    if not u:
        return ""
    try:
        p = urlsplit(u)
    except ValueError:
        return MASK
    segs = p.path.split("/")
    # 凭据要么在路径末段（飞书 hook token），要么在查询串里（企微 key、钉钉
    # access_token）。有查询串时末段只是 send 这类固定路由，打了码反而让人
    # 以为地址坏了，所以只打凭据所在的那一处。
    if not p.query and segs and segs[-1]:
        last = segs[-1]
        segs[-1] = (last[:4] + MASK) if len(last) > 4 else MASK
    return urlunsplit((p.scheme, p.netloc, "/".join(segs), MASK if p.query else "", ""))


def public_config(cfg):
    """给前端的副本，不含任何凭据明文。"""
    out = json.loads(json.dumps(cfg))
    src = cfg.get("notify") or {}
    n = out.get("notify") or {}
    n["webhook"] = mask_webhook(src.get("webhook", ""))
    n["webhook_set"] = bool(str(src.get("webhook", "")).strip())
    n["secret"] = ""
    n["secret_set"] = bool(str(src.get("secret", "")).strip())
    out["notify"] = n
    return out


# ---------------- 环境探测 ----------------
def list_users():
    """uid>=1000 的普通用户 + /vol*/<uid> 目录补全"""
    users = {}
    try:
        with open("/etc/passwd", "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                parts = line.strip().split(":")
                if len(parts) < 7:
                    continue
                name, _, uid, gid, _, home, _ = parts[:7]
                try:
                    uid_i = int(uid)
                except ValueError:
                    continue
                if 1000 <= uid_i < 65534:
                    users[uid_i] = {"uid": uid_i, "gid": int(gid), "name": name}
                    users[uid_i]["home"] = home
    except OSError:
        pass

    for vol in glob.glob("/vol[0-9]*"):
        try:
            entries = os.listdir(vol)
        except OSError:
            continue
        for d in entries:
            if d.isdigit() and os.path.isdir(os.path.join(vol, d)):
                uid_i = int(d)
                users.setdefault(uid_i, {"uid": uid_i, "gid": uid_i, "name": "用户 %d" % uid_i})
    return sorted(users.values(), key=lambda x: x["uid"])


def list_volumes():
    vols = []
    for v in sorted(glob.glob("/vol[0-9]*")):
        try:
            st = os.statvfs(v)
            total = st.f_blocks * st.f_frsize
            free = st.f_bavail * st.f_frsize
        except OSError:
            total = free = 0
        vols.append({"path": v, "label": os.path.basename(v), "total": total, "free": free})
    return vols


def _read_text(path):
    with open(path, "r", encoding="utf-8", errors="ignore") as f:
        return f.read().strip()


def app_version():
    """包 manifest 里的 version，写在侧栏底部 —— 出问题时报版本号最省事。

    manifest 不在程序目录里：实测安装后程序平铺在 /vol1/@appcenter/<app>/，
    而 manifest 被放在 /var/apps/<app>/manifest。这里把两种布局都试一遍，
    都没有就返回空串（界面上不显示版本，不影响功能）。
    """
    app = os.environ.get("CAM_APPNAME") or APPNAME
    for p in (os.path.join(os.path.dirname(APPDEST), "manifest"),
              os.path.join("/var/apps", app, "manifest"),
              os.path.join(APPDEST, "manifest")):
        try:
            with open(p, "r", encoding="utf-8") as f:
                for line in f:
                    if "=" not in line:
                        continue
                    k, v = line.split("=", 1)
                    # 安装后的 manifest 是 `version               = 1.0.16` 这种
                    # 对齐格式（fnpack 生成），不能按 "version=" 直接找。
                    if k.strip() == "version":
                        return v.strip()
        except Exception:
            continue
    return ""


def read_status():
    if os.path.exists(STATUS_PATH):
        try:
            with open(STATUS_PATH, "r", encoding="utf-8") as f:
                st = json.load(f)
            # 心跳判定。status.json 只由 importer 写，没有任何外部监督者。
            # importer 一旦被 kill 或异常消失，这里会一直读到它留下的最后一帧
            # running=true，界面就永远停在某个百分比上，看着像卡死。
            # 90 秒没有任何更新（importer 每 2 秒至少写一次心跳）即判定为异常中止，
            # 如实告诉用户进程已经没了，而不是继续假装在跑。
            if st.get("running"):
                ts = st.get("ts") or 0
                if ts and (time.time() - ts) > 90:
                    st["running"] = False
                    st["phase"] = "stale"
                    st["speed"] = ""
                    st["eta"] = 0
            return st
        except Exception:
            pass
    return {"running": False}


def read_history(limit=30):
    if not os.path.exists(HISTORY_PATH):
        return []
    out = []
    try:
        with open(HISTORY_PATH, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    out.append(json.loads(line))
                except Exception:
                    pass
    except OSError:
        return []
    return out[-limit:][::-1]


def _usb_speed(block_dir):
    """/sys/block/sdX 接入的 USB 链路速率（Mbps）。

    /sys/block/sdX/device 是 SCSI 节点，speed 文件在更上层的 USB 设备节点里，
    逐层往上找第一个带 speed 的目录。相机插在 USB 2.0 口上就只有 480Mbps，
    传输速度会掉一半 —— 界面上直接显示，用户不用去翻日志猜。
    """
    p = os.path.realpath(os.path.join(block_dir, "device"))
    while p and p != "/":
        sp = os.path.join(p, "speed")
        if os.path.isfile(sp):
            try:
                return _read_text(sp)
            except Exception:
                return ""
        p = os.path.dirname(p)
    return ""


def _uuid_map():
    """设备名 → 分区 UUID。

    优先读 /dev/disk/by-uuid 的符号链接：不依赖 PATH 里有没有 blkid。
    实测非 root 用户的 PATH 里没有 /usr/sbin，直接调 blkid 会 "command not found"，
    结果所有设备都拿不到 UUID —— 界面就会一直显示「这张卡没有单独指定」，
    用户点了指定也记不住。拿不到时才退回 blkid，并带上绝对路径再试一次。
    """
    m = {}
    try:
        for p in glob.glob("/dev/disk/by-uuid/*"):
            try:
                dev = os.path.realpath(p)
            except OSError:
                continue
            m[os.path.basename(dev)] = os.path.basename(p)
    except OSError:
        pass
    return m


def _dev_uuid(dev, umap=None):
    name = os.path.basename(dev)
    if umap and name in umap:
        return umap[name]
    for exe in ("blkid", "/usr/sbin/blkid", "/sbin/blkid", "/usr/bin/blkid"):
        try:
            r = subprocess.run([exe, "-o", "value", "-s", "UUID", dev],
                               capture_output=True, text=True, timeout=3)
            if r.returncode == 0 and r.stdout.strip():
                return r.stdout.strip()
        except Exception:
            continue
    return ""


def connected_devices(cfg=None):
    cfg = cfg or load_config()
    bound_map = cfg.get("devices") or {}
    default_dest = cfg.get("dest_path") or ""
    umap = _uuid_map()
    devs = []
    for d in glob.glob("/sys/block/sd*"):
        try:
            if _read_text(os.path.join(d, "removable")) != "1":
                continue
            model = _read_text(os.path.join(d, "device", "model"))
            size = int(_read_text(os.path.join(d, "size"))) * 512
            sp = _usb_speed(d)
            name = os.path.basename(d)
            # 先找分区（sdX1/sdX2…），整盘没有分区表时再看整盘本身
            uuid = ""
            for p in sorted(glob.glob(os.path.join(d, name + "*"))):
                pu = _dev_uuid("/dev/" + os.path.basename(p), umap)
                if pu:
                    uuid = pu
                    break
            if not uuid:
                uuid = _dev_uuid("/dev/" + name, umap)
            entry = bound_map.get(uuid) or {}
            devs.append({
                "name": name,
                "model": model,
                "size": size,
                "link": (sp + "Mbps") if sp else "",
                "uuid": uuid,
                "uuid_short": uuid[:8],
                "bound": bool(uuid and uuid in bound_map),
                "dest": entry.get("dest") or default_dest,
                "label": entry.get("label") or "",
            })
        except Exception:
            continue
    return devs


def _human(n):
    try:
        n = float(n or 0)
    except Exception:
        return ""
    for u in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or u == "TB":
            return ("%d%s" % (n, u)) if u in ("B", "KB") else ("%.0f%s" % (n, u))
        n /= 1024.0
    return ""


def known_devices(cfg=None, live=None):
    """见过的所有卡（不只是单独指定过目录的）。

    以前「改回默认」= 把 config.devices 里那条删掉，于是这张卡在界面上彻底
    消失，想再指定一次只能把它重新插上 —— 明明 UUID 早就记下来过。
    现在导入时顺手把「见过」记进 var/devices.tsv（追加一行，不碰 config，
    避免和 /api/config 的写入抢），这里把它和当前插着的、以及 config 里的
    指定合并成一张表：谁出现过就能在界面上给谁指定目录。
    """
    cfg = cfg or load_config()
    assigned = cfg.get("devices") or {}
    default_dest = cfg.get("dest_path") or ""
    rows = {}
    try:
        with open(os.path.join(VAR, "devices.tsv"), "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.rstrip("\n").split("\t")
                u = (parts[0] or "").strip()
                if not u or len(u) > 64:
                    continue
                try:
                    size = int(parts[1])
                except Exception:
                    size = 0
                try:
                    ts = int(parts[2])
                except Exception:
                    ts = 0
                prev = rows.get(u)
                if not prev or ts >= prev["ts"]:
                    rows[u] = {"uuid": u, "size": size, "ts": ts}
    except Exception:
        pass
    # 正插着的也算 —— 刚格式化过、还没导入过的卡也要能立刻指定目录
    for d in (live or []):
        u = d.get("uuid") or ""
        if not u:
            continue
        prev = rows.get(u) or {}
        rows[u] = {"uuid": u, "size": d.get("size") or prev.get("size") or 0,
                   "ts": int(time.time()) if not prev else prev["ts"]}
    # 早期版本指定过、但 devices.tsv 里还没有的卡，也要留在表里
    for u, a in assigned.items():
        if u and u not in rows:
            rows[u] = {"uuid": u, "size": 0, "ts": a.get("ts") or 0}
    out = []
    for u, r in rows.items():
        a = assigned.get(u) or {}
        label = a.get("label") or ""
        if not label:
            # 和导入日志里的写法一致（容量 + UUID 前 8 位），这样取消指定前后
            # 列表上那行名字不会突然从 3765-616 变成 3765-6162
            label = ("%s · %s" % (_human(r["size"]), u[:8])).strip(" ·") if r["size"] else u[:8]
        out.append({
            "uuid": u,
            "label": label,
            "size": r["size"],
            "dest": a.get("dest") or "",
            "assigned": bool(a.get("dest")),
            "fallback": default_dest,
            "ts": max(r["ts"], a.get("ts") or 0),
        })
    out.sort(key=lambda x: -x["ts"])
    return out


def tail(path, n):
    if not os.path.exists(path):
        return "(暂无日志)"
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as f:
            return "".join(f.readlines()[-n:])
    except Exception as e:
        return "读取失败: %s" % e


# ---------------- HTTP ----------------
class Handler(BaseHTTPRequestHandler):
    server_version = "cameraimport/1.0"

    def log_message(self, fmt, *args):
        # 不往 stderr 刷访问日志，只记录错误
        pass

    # --- helpers ---
    def _json(self, obj, code=200):
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _text(self, text, code=200, ctype="text/plain; charset=utf-8"):
        data = text.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _private_client(self):
        try:
            ip = ipaddress.ip_address(self.client_address[0].split("%")[0])
        except ValueError:
            return False
        return ip.is_private or ip.is_loopback

    def _body(self):
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            return {}
        if n <= 0 or n > 4 * 1024 * 1024:
            return {}
        try:
            return json.loads(self.rfile.read(n).decode("utf-8") or "{}")
        except Exception:
            return {}

    def _guard(self):
        # 只允许内网访问：本应用以 root 运行，绝不能直接暴露到公网
        if not self._private_client():
            self._json({"ok": False, "error": "仅允许内网访问"}, 403)
            return False
        return True

    # --- routes ---
    @staticmethod
    def _strip(path):
        """把网关前缀剥掉，让同一套路由既服务 /app/cameraimport/* 也服务 /*
        返回 (路由路径, 是否经由网关)"""
        via = path == PREFIX or path.startswith(PREFIX + "/")
        if path == PREFIX or path == PREFIX + "/":
            return "/", via
        if path.startswith(PREFIX + "/"):
            return path[len(PREFIX):], via
        return path, via

    def do_GET(self):
        if not self._guard():
            return
        u = urlparse(self.path)
        path, via_gw = self._strip(u.path)
        qs = parse_qs(u.query)

        if path in ("/", "/index.html"):
            if not os.path.exists(INDEX):
                return self._text("前端文件缺失：%s" % INDEX, 500)
            try:
                html = _read_file_text(INDEX)
            except OSError as e:
                return self._text("读取失败: %s" % e, 500)
            # 注入 <base>：前端全部用相对路径请求，端口直连与网关前缀都能对上
            base = '<base href="%s/">' % (PREFIX if via_gw else "")
            if "<head>" in html:
                html = html.replace("<head>", "<head>\n" + base, 1)
            return self._text(html, 200, "text/html; charset=utf-8")

        if path == "/api/config":
            return self._json({
                "config": public_config(load_config()),
                "users": list_users(),
                "volumes": list_volumes(),
            })

        if path == "/api/status":
            cfg = load_config()
            devs = connected_devices(cfg)
            return self._json({
                "status": read_status(),
                "devices": devs,
                "known": known_devices(cfg, devs),
                "history": read_history(),
                "config": public_config(cfg),
                "version": app_version(),
            })

        if path == "/api/log":
            # 三个日志文件分开取。以前是把「导入日志 + 守护日志」拼成一个字符串
            # 返回，守护日志接在后面 —— 用户想看一眼导入进度，得先把几百行守护
            # 日志翻过去；而每 2~5 秒的自动刷新又把人正在读的位置冲掉。
            which = (qs.get("which") or ["importer"])[0]
            try:
                lines = max(1, min(5000, int((qs.get("lines") or ["300"])[0])))
            except ValueError:
                lines = 300
            fmap = {
                "importer": LOG_PATH,
                "watcher": WATCH_LOG_PATH,
                "notify": NOTIFY_LOG_PATH,
            }
            if which not in fmap:
                return self._json({"ok": False, "error": "未知日志类型"}, 400)
            fp = fmap[which]
            size, mtime = 0, 0
            try:
                st = os.stat(fp)
                size, mtime = st.st_size, int(st.st_mtime)
            except OSError:
                pass
            return self._json({
                "which": which,
                "log": tail(fp, lines),
                "size": size,
                "mtime": mtime,
                "lines": lines,
            })

        if path == "/api/notify-log":
            return self._json({"log": tail(NOTIFY_LOG_PATH, 100)})

        if path == "/api/browse":
            raw = (qs.get("path") or ["/vol1"])[0]
            # URL 路径用 posix 语义，os.path.normpath 在 Windows 上会变成反斜杠
            p = posixpath.normpath(unquote(raw))
            if not p.startswith(ALLOW_PREFIX):
                return self._json({"path": p, "dirs": [], "error": "只能在 /vol 下浏览"}, 400)
            if not os.path.isdir(p):
                return self._json({"path": p, "dirs": [], "error": "目录不存在"})
            try:
                dirs = sorted(
                    d for d in os.listdir(p)
                    if os.path.isdir(os.path.join(p, d)) and not d.startswith(".")
                )
            except PermissionError:
                return self._json({"path": p, "dirs": [], "error": "无权限"})
            return self._json({"path": p, "dirs": dirs})

        if path == "/api/health":
            return self._json({"ok": True})

        return self._json({"ok": False, "error": "not found"}, 404)

    def do_POST(self):
        if not self._guard():
            return
        u = urlparse(self.path)
        path, _ = self._strip(u.path)
        body = self._body()

        if path == "/api/config":
            cfg = load_config()
            if "enabled" in body:
                cfg["enabled"] = bool(body["enabled"])
            if "owner_uid" in body:
                try:
                    cfg["owner_uid"] = int(body["owner_uid"])
                except (TypeError, ValueError):
                    return self._json({"ok": False, "error": "owner_uid 非法"}, 400)
            if "dest_path" in body:
                p = str(body["dest_path"]).strip().rstrip("/")
                if not p.startswith(ALLOW_PREFIX) or ".." in p:
                    return self._json({"ok": False, "error": "目标目录必须在 /vol 下"}, 400)
                cfg["dest_path"] = p
            for key in ("include_lrf", "delete_source", "eject_after"):
                if key in body:
                    cfg[key] = bool(body[key])
            if "layout" in body:
                v = str(body["layout"]).strip().lower()
                if v not in ("month", "day", "flat"):
                    return self._json({"ok": False, "error": "目录布局只能是 month / day / flat"}, 400)
                cfg["layout"] = v
            if "skip_when_low_space" in body:
                try:
                    cfg["skip_when_low_space"] = max(0, int(body["skip_when_low_space"]))
                except (TypeError, ValueError):
                    return self._json({"ok": False, "error": "空间阈值非法"}, 400)
            if "notify" in body:
                raw = dict(body.get("notify") or {})
                old = cfg.get("notify") or {}
                # 前端拿到的是打码值，原样提交回来就说明用户没动过，沿用旧值，
                # 否则会把 "https://.../hook/ab12••••••••" 当成真地址存进去。
                if MASK_CHAR in str(raw.get("webhook") or ""):
                    raw["webhook"] = old.get("webhook", "")
                if raw.get("webhook") is None:
                    raw["webhook"] = ""
                # secret 从不回传，前端没碰过这个框时会提交 null（而不是空串），
                # 只有 null 才表示"保持不变"；提交空串是用户主动清空。
                if raw.get("secret") is None:
                    raw["secret"] = old.get("secret", "")
                try:
                    cfg["notify"] = _clean_notify(raw)
                except ValueError as e:
                    return self._json({"ok": False, "error": str(e)}, 400)
            cfg.pop("webhook", None)
            save_config(cfg)
            return self._json({"ok": True, "config": public_config(cfg)})

        if path == "/api/device":
            # 给「某一张卡」单独指定目录（或改回默认）。
            # 单独做一个接口而不是塞进 /api/config：这个动作是「针对当前插着的
            # 那张卡」的一次性操作，和保存整页设置是两件事，混在一起容易在用户
            # 只改了一处时把别的设置一起覆盖。
            cfg = load_config()
            uuid = str(body.get("uuid") or "").strip()
            if (not uuid) or len(uuid) > 64 or any(c in uuid for c in " \t/\\"):
                return self._json({"ok": False, "error": "设备标识非法"}, 400)
            devices = dict(cfg.get("devices") or {})
            dest = str(body.get("dest") or "").strip()
            if dest:
                dest = posixpath.normpath(dest).rstrip("/")
                if not dest.startswith(ALLOW_PREFIX) or ".." in dest:
                    return self._json({"ok": False, "error": "目录必须在 /vol 下"}, 400)
                devices[uuid] = {
                    "dest": dest,
                    "label": str(body.get("label") or "")[:40],
                    "ts": int(time.time()),
                }
            else:
                devices.pop(uuid, None)      # 传空目录 = 改回默认目录
            cfg["devices"] = devices
            save_config(cfg)
            return self._json({"ok": True, "config": public_config(cfg)})

        if path == "/api/action":
            act = body.get("type")
            os.makedirs(VAR, exist_ok=True)
            if act == "scan":
                with open(TRIGGER, "w") as f:
                    f.write(str(int(time.time())))
                return self._json({"ok": True, "msg": "已触发，几秒后刷新"})
            if act == "test_notify":
                with open(NOTIFY_TRIGGER, "w") as f:
                    f.write(str(int(time.time())))
                return self._json({"ok": True, "msg": "已请求发送测试消息"})
            if act == "clear_history":
                open(HISTORY_PATH, "w").close()
                return self._json({"ok": True})
            return self._json({"ok": False, "error": "未知操作"}, 400)

        return self._json({"ok": False, "error": "not found"}, 404)


def _read_file_text(path):
    with open(path, "r", encoding="utf-8") as f:
        return f.read()


# socketserver 的 Unix 系列只在支持 AF_UNIX 的平台上定义（Linux 有，Windows 没有）
if hasattr(socketserver, "ThreadingUnixStreamServer"):

    class _UnixHTTPServer(socketserver.ThreadingUnixStreamServer):
        """让 BaseHTTPRequestHandler 跑在 Unix Socket 上（统一网关的接入点）"""

        daemon_threads = True
        allow_reuse_address = True
        request_queue_size = 64

        def get_request(self):
            request, _ = super().get_request()
            return request, ("127.0.0.1", 0)   # handler 需要一个 client_address 元组

        def server_bind(self):
            socketserver.UnixStreamServer.server_bind(self)
            self.server_name = "localhost"
            self.server_port = 0
else:
    _UnixHTTPServer = None


def main():
    os.makedirs(os.path.join(VAR, "log"), exist_ok=True)
    os.makedirs(ETC, exist_ok=True)
    if not os.path.exists(CONFIG_PATH):
        save_config(load_config())

    servers = []

    if SOCKET_PATH and _UnixHTTPServer is not None:
        try:
            d = os.path.dirname(SOCKET_PATH)
            if d:
                os.makedirs(d, exist_ok=True)
            if os.path.exists(SOCKET_PATH):
                os.remove(SOCKET_PATH)
            u = _UnixHTTPServer(SOCKET_PATH, Handler)
            try:
                os.chmod(SOCKET_PATH, 0o666)
            except OSError:
                pass
            servers.append(u)
            print("listening on unix:%s  (gateway prefix %s)" % (SOCKET_PATH, PREFIX), flush=True)
        except Exception as e:
            print("unix socket 监听失败：%s" % e, flush=True)
    elif SOCKET_PATH:
        print("当前平台不支持 Unix Socket，跳过网关监听", flush=True)

    # 只监听回环：界面的所有访问都走飞牛网关的 unix socket（含系统登录态校验），
    # 这里的 TCP 仅用于本机排障（curl 127.0.0.1:8199/api/health），不对局域网暴露。
    try:
        t = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
        t.daemon_threads = True
        servers.append(t)
        print("listening on 127.0.0.1:%d (loopback only)" % PORT, flush=True)
    except OSError as e:
        print("端口 %d 监听失败：%s（不影响网关访问）" % (PORT, e), flush=True)

    if not servers:
        print("没有任何可用监听方式，退出", flush=True)
        raise SystemExit(1)

    for s in servers:
        threading.Thread(target=s.serve_forever, daemon=True).start()

    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        pass
    finally:
        for s in servers:
            try:
                s.shutdown()
                s.server_close()
            except Exception:
                pass


if __name__ == "__main__":
    main()
