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

## 五、审核说明（可直接粘贴）

审核员最可能卡住的是「手上没有运动相机，无法验证」。所以第二段专门给了**不需要相机的
替代验证方法**（任意 U 盘 + `DCIM/` 目录即可复现），这一条能显著降低被退回的概率。

```text
【功能】把 USB 接入的相机 / 读卡器 / U 盘中的素材自动备份到指定目录，交给飞牛相册扫描
入库。按拍摄年月归档（YYYY-MM/），不依赖容易错乱的 mtime。默认不删除源文件；只有用户
显式开启「导入后删除源文件」且逐文件字节数比对全部一致时才清理。导入结果可推送到飞书 /
企业微信 / 钉钉机器人。

【测试环境】fnOS 1.2.1202（os_min_version 即按此设置，未在更低版本验证）。已在 DJI Osmo
Action 5 Pro 上完成「安装 → 首次导入 → 增量导入（已存在则跳过）→ 逐字节校验 → 安全弹出
→ 卸载」全流程，素材为 13.77GB 单文件，与源文件字节数完全一致。

【无相机时的验证方法】不需要相机：任意 U 盘或读卡器，根目录建 DCIM/ 子目录，放入任意
.mp4 文件，插入 NAS 的 USB 口即可复现完整流程（识别 → 进度与速度 → 归档到 YYYY-MM/ →
自动弹出）。应用只要求「块设备 + exFAT/FAT32 + 含 DCIM 目录」，与设备品牌无关。

【依赖】rsync、python3，均为飞牛系统自带。缺失时安装阶段即中止并提示，不会留下半装状态。

【为什么需要 root】需要挂载/卸载 USB 分区、按用户所选账号 chown 导入的文件、在用户开启
「导入后删除源文件」时删除相机内的文件。这些都无法以普通用户完成。

【权限与网络】界面通过飞牛统一网关（unix socket app.sock）访问，复用系统登录态；HTTP 服务
仅监听 127.0.0.1 供本机健康检查，不对局域网暴露。不安装 udev 规则、不写 systemd 单元、不
改 crontab，采用内置轮询守护进程，随应用启停。卸载只删除程序目录，@appdata 内的配置与
日志保留，相册中的素材永不删除。

【验证步骤】① 安装后打开界面，选择用户与目标目录并保存（只需一次）；② 相机「设置 → 传输」
选「U 盘模式」，用自带快充线接入 NAS 的 USB 口（MTP/媒体设备模式不产生块设备，无法识别；
无人机与手机建议改用读卡器）；③ 界面出现设备名、进度、实时速度、剩余时间，结束后按
YYYY-MM/ 归档并自动安全弹出；④ 相册「添加文件夹」指向该目录即可看到素材；⑤ 通知功能需
自建机器人 webhook，截图中的地址与密钥均为打码后的值。
```

**字段限制 500 字时的正式版（462 字，含换行）**

```text
把 USB 接入的相机 / 读卡器 / U 盘里的素材自动备份到指定目录并交给飞牛相册，按 YYYY-MM 归档；默认不删源文件，开启后仍需逐文件字节数一致才清理；导入结果可推飞书 / 企微 / 钉钉。

无相机也能验证：任意 U 盘根目录建 DCIM/，放一个 mp4，插入 NAS 的 USB 口即可复现「识别 → 进度与速度 → 归档 → 自动弹出」全流程。应用只要求块设备 + exFAT/FAT32 + DCIM 目录，不限设备品牌。

已在 fnOS 1.2.1202 与 DJI Osmo Action 5 Pro 实测 13.77GB 单文件：安装、首次导入、增量跳过、校验、弹出、卸载全通过。

需 root 的原因：挂载/卸载 USB 分区、chown 导入文件、用户开启删源时删除相机内文件。界面走飞牛网关 unix socket 复用登录态，HTTP 仅监听 127.0.0.1；不装 udev、不写 systemd，卸载后系统无残留，相册素材永不删除。依赖系统自带 rsync 与 python3。
```

**再短一档（约 260 字，被拒时换这个）**

```text
把 USB 接入的相机 / 读卡器素材自动备份到指定目录并交给飞牛相册，按年月归档；默认不删源文件，开启后仍需逐文件字节一致才清理。

无相机可验证：任意 U 盘建 DCIM/ 放一个 mp4，插上即可复现「识别 → 进度 → 归档 → 弹出」。

已实测 fnOS 1.2.1202 + DJI Action 5 Pro 的 13.77GB 单文件全流程通过。需 root 是为挂载/卸载 USB、chown、删源；界面走网关 unix socket，HTTP 仅监听 127.0.0.1；不装 udev、不写 systemd，卸载无残留。
```
**字段有长度限制时的精简版（约 300 字）**

```text
把 USB 接入的相机/读卡器素材自动备份到指定目录并交给飞牛相册，按年月归档，默认不删源文件
（开启后也需逐文件字节数比对一致才清理）。

已在 fnOS 1.2.1202 + DJI Osmo Action 5 Pro 实测 13.77GB 单文件，安装/导入/增量跳过/校验/
弹出/卸载全流程通过。无相机时可替代验证：任意 U 盘建 DCIM/ 目录放一个 mp4，插上即可复现。

依赖系统自带 rsync 与 python3。需 root 是为挂载/卸载 USB、chown、以及用户开启删源时删除
相机内文件。界面走飞牛网关 unix socket，HTTP 仅监听 127.0.0.1；不装 udev、不写 systemd，
卸载后系统无残留，相册素材永不删除。
```

---

## 六、详情页文案（可直接粘贴）

**先分清两块内容的来源**（实测确认）：

| 位置 | 来源 | 能力 |
|---|---|---|
| 应用中心列表卡片 + 本地详情页正文 | `manifest` 的 `desc` | **纯文本，不解析换行也不解析 `\n` 转义**，写进去的反斜杠会原样显示 |
| 已上架应用的「应用介绍」 | 开发者中心填的字段 | 富文本：截图轮播 + 编号列表，多行正常显示（参考飞牛音乐页面） |

所以 `desc` 只写一句话，长文案全部放开发者中心。

### 6.1 `manifest` 的 `desc`（当前值，约 80 字）

```
相机插上 NAS 的 USB 口就自动备份进相册，按拍摄年月归档，不用拔卡、不开电脑。相机端在「设置 → 传输」里选「U 盘模式」，用自带快充线连到 NAS 即可。
```

### 6.2 开发者中心「应用介绍」字段

按飞牛音乐那种「一句话 + 编号列表」的排版，直接粘（换行会被保留）：

```
飞牛原生应用。相机用 USB 接上 NAS，素材自动备份进相册目录，不用拔卡、不开电脑、不装 Docker。

1. 接入即备份：插上相机数秒内开始，按拍摄年月归档，不依赖容易错乱的修改时间；
2. 使用前提：在相机「设置 → 传输」里选「U 盘模式」（DJI 机型同页还有实时投屏、无线追播，选错不会出现磁盘），再用相机自带的快充线连到 NAS；MTP 模式不产生块设备，无法识别，无人机与手机多为 MTP，请改用读卡器；
3. 关于速度：USB 2.0 链路实测约 38MB/s，建议接 USB 3.0 接口并使用数据线，通常可达 100MB/s 以上；
4. 不会误删：默认不删除相机内的文件，逐文件比对字节数全部一致才允许清理；导入结果可推送飞书、企业微信、钉钉。
```

### 6.3 其余可直接粘的字段

**更新说明（1.0.16）**

```
传输中断后不会再留下被永久跳过的空壳文件：改为字节数与时间戳双重校验，不完整的改名为 .bad 等下次重传；相机重新连接（设备名变化）后仍能正常弹出；日志、界面与完成通知记录 USB 链路速率，便于判断速度上限是接口还是卡本身。导入失败时不再自动弹出设备。
```

**兼容性**

```
已实测 DJI Osmo Action 5 Pro。判断其它设备能否使用只需一条：插上后 lsblk 能多出一个 sdX，分区为 exFAT/FAT32，且内部有 DCIM 目录。
```

**审核说明**见第五节。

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
