# 相机素材自动导入

飞牛 fnOS 原生应用。相机插上 NAS 的 USB 口就自动备份到相册，不用拔卡、不用开电脑、不用装 Docker。

```
相机 ──USB-C──> 飞牛 NAS ──自动──> /vol1/<uid>/Photos/Camera/2026-12/
                                        ↓
                              飞牛相册「添加文件夹」即可见
```

## 它替代的手动流程

拔卡 → 找读卡器 → 插电脑 → 拷到本地 → 传到 NAS → 等相册扫描。

插上相机后什么也不用做，传完推一条通知到手机。

## 功能

- **接入即备份**：轮询 `/sys/block` 发现相机分区，不安装 udev 规则、不写 systemd 单元，卸载后系统无残留
- **按拍摄年月归档**：从 `DJI_20261205…` 这类文件名取日期，不依赖可能错乱的 mtime；可切换为按日期或不分子目录
- **不会误删**：逐文件比对字节数，全部一致才允许清理；「导入后删除源文件」默认关闭
- **实时进度**：字节级进度、瞬时传输速度、预计剩余时间
- **完成通知**：飞书 / 企业微信 / 钉钉群机器人，支持 HMAC 加签
- **跳过代理文件**：默认排除 `.LRF` / `.LRV` / `.SRT` / `.THM`，避免相册里每段视频出现高清+低清两条

## 兼容性

**已实测**：DJI Osmo Action 5 Pro（USB 直连 NAS，`File-Stor_Gadget` 标准大容量存储）。

判断其它设备能否使用，只看三条：

| 条件 | 说明 |
|---|---|
| 块设备，不是 MTP | 插上后 `lsblk` 能看到 `sdX` |
| 分区为 exFAT / FAT32 | 代码只认 `exfat` / `vfat` / `msdos` |
| 分区内有 `DCIM` 目录 | 相机与读卡器都满足 |

一条命令自测（插上前后各跑一次，对比多了什么）：

```bash
lsblk -o NAME,SIZE,FSTYPE,TRAN,LABEL,MOUNTPOINT | grep -v loop
```

- 多出 `sdX` 且 `FSTYPE` 是 `exfat`/`vfat` → 可用
- 什么都没多出来 → MTP 设备，改用读卡器

**相机屏幕上必须选「文件传输」。** Pocket 3/4、Action 系列插上后会弹「是否连接电脑」，选「仅充电」不会出现块设备，界面会一直显示「设备未接入」。

无人机直连多为 MTP，用读卡器即可。

## 安装

应用暂未上架应用中心，需手动安装：

```bash
# 应用中心 → 手动安装 → 选择 cameraimport.fpk
# 或命令行
appcenter-cli install-fpk cameraimport.fpk
```

依赖系统自带的 `rsync` 与 `python3`（飞牛默认具备），不需要额外的运行时或容器。

## 配置

| 项 | 说明 |
|---|---|
| 导入用户 | 决定文件所有者，并自动同步目标目录的 `/vol<盘>/<uid>/` 前缀 |
| 目标目录 | 必须位于 `/vol` 下 |
| 目录结构 | 按年月 `2026-12/`（默认）、按日期 `2026-12-05/`、不分子目录 |
| 包含 LRF 代理文件 | 默认关闭。相机本机回放需要它，相册不需要 |
| 导入后删除源文件 | 默认关闭。仅在校验全部通过时生效 |
| 低空间阈值 | 目标剩余空间低于该值时跳过一次导入并通知 |

导入后目录形如：

```
/vol1/1000/Photos/Camera/
├── 2026-12/
│   ├── DJI_20261205104117_0001_D.MP4
│   └── DJI_20261206103438_0003_D.MP4
└── 2026-11/
```

相册端不需要任何「导入」动作：**相册 → 文件夹管理 → 添加文件夹**，指向该目录即可，新文件会自动入库。

## 通知

三家机器人都支持，界面里选通道、填 webhook 后点「发测试」验证。

- 飞书：群设置 → 群机器人 → 自定义机器人，密钥填在 `secret`
- 企业微信：群机器人 → 添加 → 复制 Webhook 地址
- 钉钉：群设置 → 智能群助手 → 自定义，安全设置选「加签」，密钥填在 `secret`

成功通知示例：

```
✅ 素材导入完成
设备：238G-3765（sdh）
新增：8 个文件，共 81 GB
耗时：38 分 12 秒（其中传输 37 分 30 秒）
速度：均速 35.8 MB/s · 峰值 41.2 MB/s · 最低 12.6 MB/s
目录：/vol1/1000/Photos/Camera
剩余：793 GB
（按拍摄年月分子文件夹）
```

成功通知只在**有新增文件**时发送，避免每次插线都收到「新增 0 个」。

## 工作原理

```
cmd/main          start/stop/status，拉起 watcher 与 web
app/watcher.sh    每 3 秒扫描 /sys/block，按 UUID 去重，调用 importer
app/importer.sh   只读挂载 → 生成导入计划 → rsync → 逐文件校验 → 通知
app/notify.sh     三家机器人，含 HMAC 加签
app/server.py     纯标准库 HTTP 服务，只监听 127.0.0.1，界面走飞牛网关
```

几个刻意的设计：

- **不用 udev**。udev 环境有 60 秒超时、且有进程组被清理的风险，改成内置轮询更可控，也不会在系统升级后失效。
- **按 UUID 分层去重**。相机插入时内置存储与 SD 卡会同时出现，两边都有 `DCIM`，用 UUID 区分比用挂载点稳定。
- **`--no-inc-recursive`**。不加这个参数，rsync 会在传输中才发现更多文件，百分比会倒退。
- **速度只采滑动窗口值**。rsync 输出里带 `xfr#` 的行是「自起始的累计平均」，混进采样会让最低速度变成平均值的回声。

日志在 `/var/apps/cameraimport/var/log/`（`app.log`、`importer.log`、`notify.log`）。

## 权限说明

`config/privilege` 声明 `run-as: root`，只有三件事需要它：

1. 挂载/卸载 `/dev/sdX` 分区
2. 把文件 `chown` 给用户选择的账号
3. 用户主动开启「导入后删除源文件」时删除卡上文件

除此之外服务以普通用户运行。界面通过飞牛统一网关（unix socket）接入并复用系统登录态，HTTP 服务只监听 `127.0.0.1`，不对局域网暴露任何接口。

## 常见问题

**插上没反应？** 先在相机屏幕上选「文件传输」，再跑上面的 `lsblk` 命令确认有块设备。

**速度只有 30–40 MB/s？** 大概率是 USB 2.0 链路。很多 PD 充电线内部只有 USB 2.0 线芯，外观与数据线一样。换 USB 3.0 线或换到蓝色 USB 口，正常应在 90–150 MB/s。

**重复插卡会重复传吗？** 不会。rsync 按大小与 mtime 比对，已完整的文件直接跳过；上次中断留下的半截文件会被重新传输并修复（这类文件如果跳过，校验会一直失败）。

**相册里看不到？** 需要先在相册「文件夹管理」添加该目录，应用不会主动通知相册。

**界面空白？** 入口走网关 `/app/cameraimport/`，检查 `/var/apps/cameraimport/var/log/app.log` 是否有 `listening on unix:` 那行。

## 开发与打包

```
cameraimport/     应用本体（manifest、config/、cmd/、app/）
build.py          生成 .fpk（纯标准库实现，不依赖 fnpack）
mkdist.py         生成源码包，显式写入权限位
sign.sh           在 Linux 上签名打包（上架用）
PUBLISH.md        上架清单与审核说明
DEV-APPLY.md      开发者账号申请说明
```

```bash
python build.py                      # → cameraimport.fpk
python mkdist.py                     # → dist/cameraimport-src.tar.gz
bash sign.sh                         # 需要 fnpack 与开发者证书
```

`build.py` 不用 `fnpack` 是有原因的：fnpack 在 Windows 上打出的包，**两层 tar 里的文件权限全是 666**，`cmd/main` 不可执行，装上去应用起不来。这里改为对每个 tar 成员显式写模式，并重算 `manifest` 里的 `checksum`（即 `MD5(app.tgz)`）。

## 许可

MIT
