#!/bin/bash
# ============================================================
# 在飞牛(NAS)上给 fpk 签名打包
#
#   bash sign.sh                 # 用同目录下的 cameraimport/
#   bash sign.sh /path/to/src    # 指定源码目录
#
# 为什么要单独一个脚本：开发者中心只接收「用当前开发者证书签名」的包，
# fnpack build --nosign 出来的包上传会被直接拒收。而签名需要 openssl 和
# 支持 cert 子命令的 fnpack —— Windows 上那个 exe 会被杀软拦、也没法保留
# POSIX 权限位，所以放在飞牛的 Debian 环境里做最省事。
# ============================================================
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${1:-$HERE/cameraimport}"

die() { echo "× $*" >&2; exit 1; }
ok()  { echo "  ✓ $*"; }

# ---------- 签名材料放哪 ----------
# 默认 $HOME/fpk-sign。但飞牛上 /home/<用户> 是 root:root 0755，普通用户
# 连 mkdir 都做不到（家目录下只有 .ssh 是自己能写的），所以创建失败时自动
# 退到数据卷 /vol<盘>/<uid>/.fpk-sign —— 那是用户自己的卷，权限 700 即可。
SIGN_DIR="${SIGN_DIR:-$HOME/fpk-sign}"
if ! mkdir -p "$SIGN_DIR" 2>/dev/null; then
    SIGN_DIR="/vol1/$(id -u)/.fpk-sign"
    mkdir -p "$SIGN_DIR" 2>/dev/null || die "无法创建签名目录（$HOME/fpk-sign 与 $SIGN_DIR 都不可写）"
fi
chmod 700 "$SIGN_DIR" 2>/dev/null || true
KEY="$SIGN_DIR/developer.key"
CRT="$SIGN_DIR/developer.crt"
CSR="$SIGN_DIR/developer.csr"

# fnpack 会把导入的证书写到 $HOME/.config/fnpack 下。飞牛的家目录不可写（见上），
# 直接跑会报 "create certificate directory: mkdir /home/admin/.config: permission
# denied"。这里给它一个自带的、权限收紧的 HOME，只在调用 fnpack 时生效。
FPK_HOME="${FPK_HOME:-$SIGN_DIR/.home}"
mkdir -p "$FPK_HOME" 2>/dev/null || die "无法创建 fnpack 配置目录：$FPK_HOME"

# ---------- 前置检查 ----------
command -v fnpack  >/dev/null 2>&1 || die "缺少 fnpack：curl -o /usr/local/bin/fnpack https://static2.fnnas.com/fnpack/fnpack-1.3.4-linux-amd64 && chmod +x /usr/local/bin/fnpack"
command -v openssl >/dev/null 2>&1 || die "缺少 openssl（apt install -y openssl）"
[ -d "$SRC" ]                       || die "找不到源码目录：$SRC"

fnpack cert --help >/dev/null 2>&1 || die "当前 fnpack 不支持 cert 子命令，需要换支持签名的版本"

# ---------- 没有签名材料就给出完整指引 ----------
if [ ! -f "$KEY" ] || [ ! -f "$CRT" ]; then
    cat <<EOF
还没有签名材料。按顺序做这四步（只需一次）：

  1) 生成私钥和 CSR：
     cd "$SIGN_DIR"
     openssl req -new -newkey rsa:2048 -nodes -keyout developer.key \\
       -out developer.csr -subj "/CN=fnOS Development/O=fnOS/OU=P1"
     chmod 600 developer.key

  2) 把 developer.csr 上传到开发者中心申请证书：
     https://developer.fnnas.com/console

  3) 下载签发的证书，保存为：
     $CRT

  4) 回到本脚本所在目录重新执行：
     bash sign.sh

⚠ 只上传 developer.csr。developer.key 是私钥，不要外发、不要放进项目或包里。
EOF
    exit 1
fi

# ---------- 权限位：从 Windows 传过来的源码经常丢掉执行位 ----------
# 丢了的话 cmd/main 在飞牛上不可执行，应用装了也起不来。
chmod 755 "$SRC"/cmd/* 2>/dev/null || true
chmod 755 "$SRC"/app/*.sh "$SRC"/app/*.py 2>/dev/null || true
find "$SRC" -type d -exec chmod 755 {} + 2>/dev/null || true

# ---------- 导入证书 ----------
echo "==> 校验签名证书"
HOME="$FPK_HOME" fnpack cert import -key "$KEY" -crt "$CRT" \
    || die "证书导入失败。若上面写的是 permission denied，检查 $FPK_HOME 是否可写；若是 mismatch，说明私钥与证书不是一对"
HOME="$FPK_HOME" fnpack cert status || true

# ---------- 打包 ----------
echo
echo "==> 签名打包"
cd "$HERE"
rm -f ./*.fpk 2>/dev/null || true
# fnpack 直接把源码目录打进去，不做任何过滤。只要在这台机器上起过一次
# server.py（哪怕只是为了测一个接口），app/ 下就会长出 __pycache__/，
# 然后被原样打进门包：多出二十几 KB、每次体积都不一样，还带着本机的
# Python 版本号。本地 build.py 有白名单过滤，fnpack 没有，只能在这里清。
find "$SRC" -name '__pycache__' -type d -prune -exec rm -rf {} + 2>/dev/null || true
find "$SRC" \( -name '*.pyc' -o -name '*.pyo' -o -name '.DS_Store' \) -delete 2>/dev/null || true
HOME="$FPK_HOME" fnpack build --key "$KEY" --cert "$CRT" --directory "$SRC" || die "fnpack build 失败"

FPK=$(ls -t ./*.fpk 2>/dev/null | head -1 || true)
[ -n "$FPK" ] || die "没有生成 .fpk，检查 fnpack 输出"

# ---------- 验证签名确实进包了 ----------
echo
echo "==> 检查包内签名"
LIST=$(tar tzf "$FPK")
for f in META-INF/signature.json META-INF/checksums.json META-INF/developer.crt; do
    printf '%s\n' "$LIST" | grep -qx "$f" || die "包内缺少 $f —— 签名没有生效，别拿去上传"
    ok "$f"
done
printf '%s\n' "$LIST" | grep -qx 'cmd/main' || die "包内缺少 cmd/main"
ok "cmd/main"

echo
echo "完成：$(pwd)/${FPK#./}"
echo
cat <<EOF
下一步：
  1) 先把签名包装到本机验证一遍（升级路径也要试）：
       appcenter-cli install-fpk "$(pwd)/${FPK#./}"
  2) 到开发者中心创建应用、上传这个包、填截图和审核说明
  3) 审核通过后记得点「发布上线」，否则不会对所有用户可见
EOF
