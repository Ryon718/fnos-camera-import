#!/usr/bin/env python3
"""从源码目录直接生成 fnOS 应用包（.fpk），不依赖 fnpack。

为什么不再用 fnpack：
  1) 它是 Windows 上的 exe，NTFS 没有 POSIX 权限位，打出来的包里 cmd/* 全是
     0666，装到飞牛上 cmd/main 不可执行，应用起不来；
  2) 未签名的 Go 单文件 exe 会被 360 之类按启发式判成木马直接拦掉。

包格式（已对着 fnpack 的产物逐字节核对过）：
  外层 cameraimport.fpk = gzip 压缩的 tar，成员：
      app.tgz             内层 gzip tar，应用代码本体
      cmd/                生命周期脚本，0755
      config/             privilege / resource，0644
      ICON.PNG            64x64
      ICON_256.PNG        256x256
      LICENSE
      manifest            键值对，key 右填充到 22 列再写 "= "，末行为 checksum
      wizard/             安装向导（空目录）
  checksum = MD5(app.tgz)，必须与实际字节一致，否则安装器拒包。

用法：python build.py [输出路径]
"""
import hashlib
import io
import os
import sys
import tarfile
import time

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "cameraimport")
OUT = sys.argv[1] if len(sys.argv) > 1 else "cameraimport.fpk"
KEY_WIDTH = 22                  # fnpack 的 manifest 对齐宽度
INNER_EXTRA = ["config"]        # fnpack 除 app/ 之外还会塞进 app.tgz 的目录

# 不能进包的东西。__pycache__ 尤其危险：只要在打包前跑过一次 py_compile
# 或起过一次服务，它就会出现，而且会被原样打进 app.tgz（几十 KB 的垃圾，
# 还会让包体积每次都不一样）。靠"记得手动删"不可靠，这里从源头排除。
SKIP_NAMES = {"__pycache__", ".DS_Store", ".git", ".gitignore", ".gitattributes"}
SKIP_SUFFIX = (".pyc", ".pyo", ".swp")


def _skip(name):
    return name in SKIP_NAMES or name.endswith(SKIP_SUFFIX) or name.startswith("._")


def mode_for(name, is_dir):
    if is_dir:
        return 0o755
    if name.startswith("cmd/") or name.endswith((".sh", ".py")):
        return 0o755
    return 0o644


def normalize(data):
    """把 CRLF 收敛成 LF。

    .gitattributes 已经强制 LF，但这条是最后一道保险：在 Windows 上用记事本
    之类改过文件、或从别处拷进来，可能带回 CRLF。而 cmd/main 的第一行是
    `#!/bin/bash`，带 \\r 就变成 `#!/bin/bash\\r`，Linux 上直接
    "bad interpreter: No such file or directory"，应用装完起不来。

    判断依据：含 NUL 字节或不是合法 UTF-8 的，视为二进制原样保留。
    """
    if b"\x00" in data:
        return data
    try:
        data.decode("utf-8")
    except UnicodeDecodeError:
        return data
    return data.replace(b"\r\n", b"\n")


def add_path(tar, full, arcname):
    """把一个文件或目录（含子项）加进 tar，权限按规则写死。"""
    # 入口处就判断：顶层遍历（build_app_tgz 直接 listdir 调进来）不经过
    # 下面的子项过滤，只在循环里判断会漏掉目录条目本身。
    if _skip(arcname.rsplit("/", 1)[-1]):
        return
    is_dir = os.path.isdir(full)
    ti = tar.gettarinfo(full, arcname=arcname)
    ti.mode = mode_for(arcname, is_dir)
    ti.uid = ti.gid = 0
    ti.uname = ti.gname = "root"
    ti.mtime = int(time.time())
    if is_dir:
        tar.addfile(ti)
        for child in sorted(os.listdir(full)):
            if _skip(child):
                continue
            add_path(tar, os.path.join(full, child), arcname + "/" + child)
    else:
        with open(full, "rb") as f:
            data = normalize(f.read())
        ti.size = len(data)
        tar.addfile(ti, io.BytesIO(data))


def build_app_tgz():
    """内层包：app/ 下的内容平铺成顶层，外加 config/。"""
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz", format=tarfile.GNU_FORMAT) as t:
        base = os.path.join(ROOT, "app")
        for child in sorted(os.listdir(base)):
            add_path(t, os.path.join(base, child), child)
        for extra in INNER_EXTRA:
            d = os.path.join(ROOT, extra)
            if os.path.isdir(d):
                add_path(t, d, extra)
    return buf.getvalue()


def build_manifest(app_tgz):
    with open(os.path.join(ROOT, "manifest"), "r", encoding="utf-8") as f:
        lines = f.read().strip().splitlines()

    pairs = []
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        if k == "checksum":
            continue
        pairs.append((k, v.strip()))

    pairs.append(("checksum", hashlib.md5(app_tgz).hexdigest()))
    return "".join("%-*s= %s\n" % (KEY_WIDTH, k, v) for k, v in pairs)


def main():
    if not os.path.isdir(ROOT):
        sys.exit("找不到源码目录 %s" % ROOT)

    app_tgz = build_app_tgz()
    manifest = build_manifest(app_tgz)

    def add_blob(t, name, data, mode):
        ti = tarfile.TarInfo(name)
        ti.size = len(data)
        ti.mode = mode
        ti.uid = ti.gid = 0
        ti.uname = ti.gname = "root"
        ti.mtime = int(time.time())
        t.addfile(ti, io.BytesIO(data))

    tmp = OUT + ".tmp"
    with tarfile.open(tmp, "w:gz", format=tarfile.GNU_FORMAT) as t:
        add_blob(t, "app.tgz", app_tgz, 0o644)

        lic = os.path.join(ROOT, "LICENSE")
        if os.path.isfile(lic):
            with open(lic, "rb") as f:
                add_blob(t, "LICENSE", f.read(), 0o644)

        for d in ("cmd", "config"):
            add_path(t, os.path.join(ROOT, d), d)

        for icon in ("ICON.PNG", "ICON_256.PNG"):
            p = os.path.join(ROOT, icon)
            if os.path.isfile(p):
                with open(p, "rb") as f:
                    add_blob(t, icon, f.read(), 0o644)

        add_blob(t, "manifest", manifest.encode("utf-8"), 0o644)

        wiz = os.path.join(ROOT, "wizard")
        if os.path.isdir(wiz):
            add_path(t, wiz, "wizard")
        else:
            ti = tarfile.TarInfo("wizard")
            ti.type = tarfile.DIRTYPE
            ti.mode = 0o755
            ti.uid = ti.gid = 0
            ti.uname = ti.gname = "root"
            ti.mtime = int(time.time())
            t.addfile(ti)

    os.replace(tmp, OUT)
    print("已生成 %s（%.1f KB）" % (OUT, os.path.getsize(OUT) / 1024.0))
    for line in manifest.splitlines():
        if line.startswith(("appname", "version", "checksum")):
            print("  " + line)


if __name__ == "__main__":
    main()
