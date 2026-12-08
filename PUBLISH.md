# 上架飞牛应用中心：操作清单

官方流程：**开发 → 测试 → 签名打包 → 开发者中心上传 → 审核 → 发布上线**。
未签名的包（`fnpack build --nosign`）上传会被直接拒收，只能本地手动安装。

---

## 一、上架前已处理的三处

### 1. 应用名已去掉品牌词

`display_name` 现在是 **相机素材自动导入**，开发者署名 `maintainer` 为实际维护者。品牌只在 `desc` 的兼容性说明里出现（"适配 DJI Osmo 系列及其它 U 盘模式相机"），既不弱化适用范围，也不会因为名字带商标被卡。

**注意**：`appname` 始终是 `cameraimport`，改名只动 `display_name` 和 `app/ui/config` 里的 `title`。一旦改了 `appname`，飞牛会当成另一个应用，用户原有配置和数据都不再关联。

### 2. 端口暴露面已收敛

HTTP 服务只监听 `127.0.0.1:8199`，**不对局域网开放**。界面全部走飞牛网关的 unix socket（复用系统登录态）。审核说明里可以直接写这一点。

### 3. `run-as: root` 的理由要写清楚

`config/privilege` 用的是 `run-as: root`。这是必需项——要挂载 USB 分区、`chown` 到指定用户、按配置删除相机内文件，没有 root 做不了。审核说明里必须主动解释，别等审核来问。

---

## 二、签名打包（在飞牛上做）

```bash
# 工具（一次性）
curl -o /usr/local/bin/fnpack https://static2.fnnas.com/fnpack/fnpack-1.3.4-linux-amd64
chmod +x /usr/local/bin/fnpack
fnpack cert --help          # 确认支持签名
openssl version

# 签名 + 打包（生成的包在脚本所在目录）
bash sign.sh
```

脚本会自动：检查 openssl/fnpack → 校验证书是否能导入 → 补齐 `cmd/*` 和 `*.sh` 的执行位 → `fnpack build`（带 `-key`/`-crt`，不加 `--nosign`）→ 确认包内有 `META-INF/signature.json`、`checksums.json`、`developer.crt`。

**没有证书时脚本会停下来，并打印生成 CSR 的完整命令。** 私钥 `developer.key` 只留在 `~/fpk-sign/`，权限 600，永远不进项目目录、不进包里、不外发。

---

## 三、开发者中心提交

**账号已获批（2026-12-08），证书已签发并导入成功**（证书 ID `6314543487`，开发者 ID `dev_d8ca3ce77a`，有效期至 2027-12-08）。以下是完整流程，供换机或换证时重做：

1. 生成私钥与 CSR（在飞牛上，私钥不离开这台机器）：

   ```bash
   mkdir -p ~/fpk-sign && chmod 700 ~/fpk-sign && cd ~/fpk-sign
   openssl req -new -newkey rsa:2048 -nodes -keyout developer.key \
     -out developer.csr -subj "/CN=fnOS Development/O=fnOS/OU=P1"
   chmod 600 developer.key
   ```

   ⚠ 飞牛的 `/home/<用户>` 是 `root:root 0755`，普通用户连 mkdir 都不行。建不了就改用
   `/vol1/$(id -u)/.fpk-sign`（`sign.sh` 已会自动兜底到这个位置）。

2. 登录 https://developer.fnnas.com/console → 证书管理 → 上传 `developer.csr` → 下载签发的证书，存成 `~/fpk-sign/developer.crt`。

3. 把源码传到 NAS，签名打包：

   ```bash
   scp -P 28916 -r cameraimport sign.sh admin@<NAS>:/home/admin/fpk-src/
   ssh -P 28916 admin@<NAS> 'cd ~/fpk-src && bash sign.sh'
   ```

   脚本会自己检查 fnpack/openssl、补执行位、导入证书、`fnpack build` 带签名，并逐项确认包内有 `META-INF/signature.json`、`checksums.json`、`developer.crt`。缺任何一项都会停下，不会把半成品交给你上传。

4. 先在本机装一遍签名包（升级路径也要试）：`appcenter-cli install-fpk cameraimport.fpk`。

5. 开发者中心 → 创建应用 → 上传 `.fpk`，等解析完成（解析失败不会进审核队列，常见原因是 `appname` 不一致、缺文件、签名不匹配）。

6. 填商店截图（见第四节）、详情页文案（见第七节）、审核说明（见第五节）。

7. 提交审核 → **审核通过后还要点「发布上线」**，否则用户搜不到。

---

## 四、截图清单

审核要求「真实界面和核心流程」，不要用占位图。建议 6 张：

| # | 画面 | 说明 |
|---|---|---|
| 1 | 主界面整体 | 显示设备接入状态、进度条、速度/剩余时间 |
| 2 | 运行中（有速度） | 展示 `36.41MB/s`、`预计剩余 37 分 27 秒` |
| 3 | 设置区上半 | 导入用户、目标目录、目录结构（含"实际落盘"示例） |
| 4 | 设置区下半 | LRF 开关、安全弹出、删除源文件（配红色警示） |
| 5 | 通知配置 | 渠道选择 + 加签字段 + 「发测试」按钮 |
| 6 | 导入记录 | 时间 / 设备 / 新增 / 均速 表格 |

手机推送效果可以额外补一张，作为功能佐证。

---

## 五、审核说明草稿（可直接粘贴）

> **功能**：自动把 USB 接入的相机素材备份到指定目录，交给飞牛相册扫描入库。按拍摄年月归档，逐文件比对字节数通过后才允许清理源文件；导入结果可推送到飞书/企业微信/钉钉机器人。
>
> **测试环境**：fnOS 1.2.1202（`os_min_version` 即按此设置，未在更低版本验证）；DJI Osmo Action 5 Pro 经 USB-C 直连 NAS，已完成「安装 → 首次导入 → 增量导入 → 校验通过 → 卸载」全流程。
>
> **依赖**：`rsync`、`python3`（飞牛系统自带）。缺少时安装阶段会明确提示并中止，不会留下半装状态。
>
> **为什么需要 root**：需要挂载/卸载 USB 分区、把文件 `chown` 给用户选择的账号、在用户开启「导入后删除源文件」时删除相机内的文件。这些操作无法以普通用户完成。
>
> **权限收敛**：用户界面通过飞牛统一网关（unix socket `app.sock`）访问，复用系统登录态；HTTP 服务仅监听 `127.0.0.1` 回环，仅供本机健康检查，不对局域网暴露。不安装 udev 规则、不写 systemd 单元，采用内置轮询守护进程，卸载后系统无残留。
>
> **验证步骤**：① 安装后打开界面，选择用户与目标目录并保存；② 将相机设为「文件传输」模式接入 NAS 的 USB 口；③ 界面出现设备与实时速度，结束后目标目录按 `YYYY-MM/` 生成；④ 在相册中「添加文件夹」指向该目录即可看到素材；⑤ 卸载后确认 `/var/apps/cameraimport` 之外的系统位置没有残留。

---

## 六、详情页文案（可直接粘贴）

**一句话简介**（列表页，约 40 字）

> 相机插上 NAS 的 USB 口，素材自动备份进相册。不拔卡、不开电脑、不用 Docker。

**功能点**

> - **接入即备份**：插上相机 3 秒内开始，无需点任何按钮
> - **按拍摄年月归档**：从文件名取日期，不依赖可能错乱的修改时间
> - **实时进度**：字节级进度、瞬时速度、预计剩余时间
> - **完成后通知**：飞书 / 企业微信 / 钉钉群机器人，支持加签
> - **不会误删**：逐文件比对字节数全部一致才允许清理源文件，且默认关闭
> - **自动跳过代理文件**：`.LRF` / `.LRV` 低码率副本不进相册，避免每段视频两条

**使用说明**

> 1. 安装后打开应用，选择「导入用户」和「目标目录」并保存（只需一次）
> 2. 相机屏幕 → 设置（齿轮）→ 连接 / USB → **USB 模式** → 选「文件传输」
> 3. 用数据线接到 NAS 的 USB 口，界面会显示实时进度、速度与剩余时间
> 4. 传输完成后设备自动安全弹出，此时才拔线
> 5. 在飞牛相册「添加文件夹」指向该目录，素材即出现在相册中

**注意事项**

> - ⚠ **必须先切「文件传输」模式**：相机屏幕 → 设置 → 连接 / USB → USB 模式 → 文件传输。MTP / 媒体设备模式不产生块设备，NAS 无法识别；无人机、手机多为 MTP，请改用读卡器
> - 这条前提同样写进了 `manifest` 的 `desc`（应用中心「应用介绍」会原样显示），不要只依赖详情页
> - **请用数据线**，充电线常只有 USB 2.0 线芯，速度会限制在 30–40MB/s；USB 3.0 链路可达 100MB/s 以上
> - 传输过程中不要拔线、不要点「立即导入一次」、不要覆盖安装，否则会打断当前文件
> - 重复插卡不会重复传输：已完整的文件按「文件名 + 字节数」跳过

**兼容性**（同样适用于详情页）

> 已实测 DJI Osmo Action 5 Pro。判断其它设备能否使用只需一条：插上后 `lsblk` 是否多出一个 `sdX`，分区为 exFAT/FAT32，且内部有 `DCIM` 目录。

---

## 七、后续更新

每次发版重复：改 `manifest` 的 `version` 和 `changelog` → `bash sign.sh` → 开发者中心上传新版本 → 审核 → 发布。

版本号必须递增，否则解析阶段就会失败。商店的更新说明可以直接用 `manifest` 里的 `changelog`，但建议压成两三条要点，别整段贴。

**证书一年一换**（本次到 2027-12-08）。到期前后新的签名包会被拒绝，需要重新走第三节的 CSR → 签发流程；旧版本已安装的不受影响，但没法再发新版本。

## 八、签名实测记录（2026-12-08）

`fnpack 1.3.4` + 本次证书，在飞牛本机跑通：

```
Imported developer certificate. You can now package apps with fnpack.
Packing successfully. The output file cameraimport.fpk can be found in the working directory.
  ✓ META-INF/signature.json
  ✓ META-INF/checksums.json
  ✓ META-INF/developer.crt
  ✓ cmd/main
```

包体 84,619 字节，逐项核对：

| 检查项 | 值 |
|---|---|
| `manifest` 的 `checksum` | `1a8eea21f186f10c377d130da4f30e5e` |
| `app.tgz` 实际 MD5 | `1a8eea21f186f10c377d130da4f30e5e` ✓ |
| `signature.json` 算法 | `RSA-SHA256` |
| 证书指纹 | `9c27c1ce…`，与开发者中心签发的一致 |
| 内层所有文件权限 | `755`（Windows 打包常见的 666 问题不再存在） |

两个坑记在这里：`fnpack cert import` 会往 `$HOME/.config` 写证书，家目录不可写就报
`mkdir /home/admin/.config: permission denied` —— `sign.sh` 现在给它指定自带的 HOME；
`appcenter-cli install-fpk` 需要 root，admin 身份会 `dial unix /run/trim_app_cgi/rpcbroker: permission denied`，
只能在 root 终端或应用中心界面装。
