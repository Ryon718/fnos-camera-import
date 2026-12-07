#!/usr/bin/env python3
"""把源码与上架材料打成 cameraimport-src.tar.gz。

为什么要专门写打包：Linux 上权限位是真实生效的，而从 Windows 传过去的文件
在解压后会变成 644 —— cmd/main 不可执行，应用装上去起不来。这里对每个成员
显式写模式，解压即用。

用法：python mkdist.py [输出路径]
"""
import io
import os
import pathlib
import sys
import tarfile
import time

HERE = pathlib.Path(__file__).resolve().parent
SRC = HERE / "cameraimport"
OUT = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "dist" / "cameraimport-src.tar.gz"
TOP = "cameraimport-publish"
EXTRA = ["sign.sh", "PUBLISH.md", "DEV-APPLY.md", "build.py"]
SKIP_DIR = {"__pycache__", ".git"}
SKIP_PREFIX = ("_s_", "_t_", "_tmp")


def mode_for(rel, isdir):
    if isdir:
        return 0o755
    name = rel.rsplit("/", 1)[-1]
    if "/cmd/" in "/" + rel:      # 生命周期脚本必须可执行
        return 0o755
    if name.endswith(".sh"):
        return 0o755
    return 0o644


def normalize(data):
    """CRLF → LF。源码包会在 Linux 上解压并执行，带 \\r 的脚本跑不起来。"""
    if b"\x00" in data:
        return data
    try:
        data.decode("utf-8")
    except UnicodeDecodeError:
        return data
    return data.replace(b"\r\n", b"\n")


def add(t, path, arc):
    ti = tarfile.TarInfo(arc)
    ti.mode = mode_for(arc, path.is_dir())
    ti.uid = ti.gid = 0
    ti.uname = ti.gname = "root"
    ti.mtime = int(time.time())
    if path.is_dir():
        ti.type = tarfile.DIRTYPE
        t.addfile(ti)
        for c in sorted(path.iterdir()):
            if c.name in SKIP_DIR or c.name.startswith(SKIP_PREFIX):
                continue
            add(t, c, arc + "/" + c.name)
    else:
        data = normalize(path.read_bytes())
        ti.size = len(data)
        t.addfile(ti, io.BytesIO(data))


def main():
    if not SRC.is_dir():
        sys.exit("找不到源码目录 %s" % SRC)
    OUT.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(OUT, "w:gz", format=tarfile.GNU_FORMAT) as t:
        add(t, SRC, TOP + "/cameraimport")
        for f in EXTRA:
            p = HERE / f
            if p.exists():
                add(t, p, TOP + "/" + f)
            else:
                print("跳过缺失文件：%s" % f)
    print("已生成 %s（%.1f KB）" % (OUT, os.path.getsize(OUT) / 1024.0))


if __name__ == "__main__":
    main()
