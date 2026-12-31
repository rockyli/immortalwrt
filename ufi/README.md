# 高通 410 上网棒构建

稳定维护分支 `ufi-v25.12.2` 已通过 `ufi-25.12-security` 合入 [ImmortalWrt openwrt-25.12](https://github.com/immortalwrt/immortalwrt/commit/8ad73ba681cad9344e94cd4ca2093d681fe28471)，发行标识为 25.12-SNAPSHOT，内核为 6.12.122。两份 feeds 配置锁定官方 25.12 维护分支的具体提交，OpenStick 保留原提交。[安全基线 `e3ed7061e8`](https://github.com/rockyli/immortalwrt/actions/runs/51862923383) 的两板四项 CI 已通过，UFI003C_MB_V02 的 SquashFS 已实测启动、蜂窝联网、软件源、Lua 和本机 HTTPS。UFI001C_MB_V01 的对应实机结果需另行记录。

官方上游为 immortalwrt/immortalwrt。设备分支 ufi-msm8916 从 x7780 锁定的社区提交 `7fe583d96eabe34efdc2f764a6f413a56e687eca` 起步。该提交的第二父提交 `a0863614715f843cea107748399b46f4e46df4b1` 用于对照官方源码。初版保留社区提交的完整历史和适配，便于复查改动；它包含其他 MSM8916 板型。

| PCB | profile | 镜像状态依据 |
| --- | --- | --- |
| UFI001C_MB_V01 | openstick-ufi001c | 6.12.85 的 SquashFS 已验证普通重启保留配置、LuCI 恢复出厂清除配置。25.12-SNAPSHOT `970ae5fdf0` 已用 Fastboot 首刷，遇到下述 AT1 占用问题。保留设置在线升级待实测。 |
| UFI003C_MB_V02 | openstick-ufi003 | 25.12.2 ext4 提交 `6e581b7252` 已用 Fastboot 首刷，实机确认可写 ext4、6.12.103 及蜂窝联网。SquashFS 提交 `0a8634a148` 已通过首刷、普通重启、LuCI 恢复出厂和蜂窝联网验收。 |

## SquashFS 首刷与在线升级

同一块板的 SquashFS 制品包含两种格式。首次迁移或现场恢复使用配套的 `*-squashfs-system.img` 和 `*-squashfs-boot.img`，分别写入 `rootfs` 和 `boot`。在线升级使用同板的 `*-squashfs-sysupgrade.tar`，选择保留设置。两块板的文件不能互换。首次刷写前必须确认分区布局已匹配。

**在线升级取决于设备当前运行的升级程序。** `25.12-SNAPSHOT`、`UFI-SQUASHFS-TS-v1`、目标包名和预检通过均不足以证明设备可以远程升级。只有在对应板型完成跨版本实机验收并核对起始版本后，才能将该组合用于无人值守设备。

| 设备当前系统 | 迁移或升级路径 |
| --- | --- |
| 旧 SquashFS（含 `e3ed7061e8`、`331c4d7dc1`）或同布局 ext4 | 在本地用 Fastboot 迁移一次，重新配置并授权 Tailscale。 |
| 早期试验版 `39f81c195c` | 仅有早期升级处理器，缺少内置 Tailscale。跳过此版，按首次迁移处理。 |
| [A 版 `efd914601a`](https://github.com/rockyli/immortalwrt/commit/efd914601ae908c2f92999426f5db0f4d0a118f4) 和 [B 版 `fe24cd83e2`](https://github.com/rockyli/immortalwrt/commit/fe24cd83e24b788776b85a219c40123ca15c163e) | 均内置 Tailscale，仍使用旧升级程序。现场用 Fastboot 迁移到含修复的版本，不要强制升级。 |
| 含[升级修复 `cfc3fba570`](https://github.com/rockyli/immortalwrt/commit/cfc3fba570e90cc69ccd01f62eba7373e249d885) 的 `ufi-v25.12.2` SquashFS | 从这个提交起内置修复程序。核对制品和运行版本后，用同板的后续 tar 进行现场保留设置验收。 |
| 原厂 Android、分区布局不符或无法确认 | 停止操作，先核实布局与适配方案。 |

**实测范围**　UFI003C 在 A 版临时挂载了上述提交的 `sysupgrade`、`stage2` 和 `platform.sh`，经 SSH 保留设置升级到 B。两段镜像回读摘要和 ROM 提交号均与 B 一致。升级后的首次启动和随后一次普通重启都能自动拨通蜂窝网络，原 Tailscale 节点、SSH 主机密钥、LuCI 证书和 12 项管理文件摘要均保持一致。临时挂载已随重启消失，B 自带的升级程序仍是旧版。

在设备上用 `cat /rom/usr/share/ufi/source.sha` 核对完整提交号，确认该提交包含上述修复。在源码仓库中可用 `git merge-base --is-ancestor cfc3fba570 <设备提交号>` 检查提交关系，返回 0 表示包含。若设备缺少提交号，或已自行替换升级脚本，先在现场核实。单看新包的提交号不能判断当前系统能否安全发起升级。

下一轮需要用内置修复的成品作起点，分别测试 UFI003C 和 UFI001C。UFI001C 目前仅完成离线升级回归。LuCI 上传、确认和升级全流程仍待实测。两块板均为单槽布局，写入中断时没有自动回滚。先在具备现场恢复条件的环境验收。

## 板级改动

- `target/linux/msm89xx/` 包含设备树、6.12 内核配置、memshare 补丁、内核模块和镜像配方。两板使用 msm8916-thwc-ufi001c 设备树，各自选择匹配的 modem、WCNSS 和 Wi-Fi NV 包。引导参数指定 /dev/mmcblk0p14。
- `package/kernel/` 的社区差异涉及 netdevices、USB 及无线模块定义。基线另带 power 按键、musl 兼容头及 openstick feed。同步上游时可用下列命令复核全部差异。
- `ufi/common.config` 选择 ext4、1024 MiB 根分区、LuCI、ModemManager、QRTR、rmtfs、OpenStick 初始化和扩容。两份 PCB 配置显式指定板型及三项固件包。基带包与每台设备自己的 NV 备份应分别保存。
- 对照的 x7780/immortalwrt-Actios 版本为 `89e77bc84e0cb4a15fd11c8fb14f91aba808b814`。本仓库编译检出的源码，用精简配置与六个固定 feed 构建；feed 锁按主源码提交时间选取，历史镜像的确切 feed 清单未知。

```sh
git diff --stat a0863614715f843cea107748399b46f4e46df4b1 7fe583d96eabe34efdc2f764a6f413a56e687eca
```

## 构建与更新

向 `ufi-v25.12.2` 或 `ufi-25.12-sysupgrade` 推送固件改动会启动 `UFI firmware · 25.12` 工作流，分别构建两块 PCB 的 ext4 和 SquashFS。制品按板型、格式和提交独立归档，包内附 `source.sha`、`SHA256SUMS`、manifest、配置、锁定的 feeds 和验包报告。CI 在镜像副本安装 PSG 依赖前后检查安全组件的版本和已装包数据库。具体维护提交以制品的 `source.sha` 为准。

`master` 跟踪 ImmortalWrt 官方 `master`，本系列的固件改动在 `ufi-v25.12.2` 上维护。采用下一条大版本时，从选定的官方正式标签建立候选分支，移植板级改动并按标签更新 feeds。构建、启动、USB 管理、Wi-Fi、蜂窝注册和数据通信逐项记录。单臂旁路脚本作为系统启动后的配置阶段独立验收。

## 蜂窝初始化与自动拨号

两块板的 ext4 和 SquashFS 共用初始化修复及拨号方案 F。自本分支的 `modemmanager 1.24.0-r10` 起，F 增加实验 D 的分组附着重试，启动时序不变。同步锁定的 feeds 后，在安装软件包前对 `feeds/openstick` 依次应用 `ufi/openstick-at1.patch` 和 `ufi/openstick-regmon.patch`。SquashFS 另加 `ufi/openstick-squashfs.patch`。

UFI001C 上曾在基带复位后出现 `NO_DEVICE`。AT 端口短暂消失时，旧初始化脚本向 `/dev/wwan0at1` 重定向写入 `AT+CPMS`，创建了同名普通文件，阻挡字符设备重新出现。恢复字符设备并重启 ModemManager 后，实机恢复拨号。两板共用的 `qmi-modem-410-init` 从 `1.1-r6` 起取消这次写入，沿用调制解调器的短信存储选择，保留原有等待时间。基带首次复位的原因仍待确认。

CI 用 `ufi/test-at1.sh` 模拟 AT1 缺失、中途消失、正常就绪和 QMI 超时。`ufi/test-regmon.sh` 回放注册和附着失败、日志过滤、状态抖动与停止条件。CI 校验补丁前后的脚本摘要，在成品镜像和安装 PSG 依赖后的副本中核对包版本、初始化脚本、开机链接、拨号脚本和状态解析函数。升级后在实机用 `test -c /dev/wwan0at1` 检查节点类型，用 `mmcli -L` 确认能枚举调制解调器，再验收拨号和管理通道回连。

- F 适用于设备为 `qcom-soc` 且未启用 `force_connection` 的 `modem` 接口。沿用原连接参数和自动连接开关。第一次直接调用 `simple-connect`，所有路径合计每轮最多拨四次。
- 首拨遇到 `MobileEquipment.NetworkTimeout` 时最多等 5 秒再试。第二或第三次拨号遇到该超时，由同一个 netifd 进程每 10 秒查询一次注册状态，接口保持 pending，等待注册本身不设时限。确认已注册到本地网络或允许的漫游网络后再拨。第三次超时且注册一直未变时冷却 60 秒。
- D 只匹配本次 `LC_ALL=C mmcli` 返回的完整 `Core.Failed` 分组附着错误，须同时包含 `Couldn't set packet service state` 和 QMI 错误 3 `Internal`。脚本不读取系统日志。其他 `Core.Failed`、额外输出或格式变化均不触发重试。升级 ModemManager 时须重新核对返回格式。
- 匹配后每 3 秒采样一次，单次等待窗口 60 秒。原调制解调器和 SIM 上连续两次采到 `registered`、同一允许的注册状态（`home` 或允许的 `roaming`）和 `attached`，且接口仍在等待连接，才补拨。每轮最多补拨两次。日志中可依次查找 `D matched=attach-internal`、`D attach-ready` 和下一次 `simple-connect`。窗口结束后不再发起此次补拨。
- 停用接口、关闭自动连接、已存在数据连接、SIM 不可用、注册被拒绝或持续无法读取状态时停止重试。恢复过程不循环禁用和启用 Modem。
- 每块板独立冷启动验收。用 `logread | grep 'UFI-F:'` 核对尝试次数和开机秒数，用 `ubus call network.interface.modem status` 确认 `up=true` 和 `wwan0`，再验证绑定该接口的连通性和 DNS。若前两次都超时，应先看到 `monitor begin`，注册后出现 `monitor ready` 及下一次拨号。首次或第二次成功时不会进入监控。无需安装旧版实验脚本。

## 升级包和软件源

两块板的 ext4 构建分别归档 Fastboot boot/system 镜像和解压后的 sysupgrade.tar。旧 x7780 及首版 351d5f293a8 没有此平台处理器，首次迁移使用已核对布局的 LK1ST Fastboot。后续版本可从带本处理器的 ext4 系统运行 `sysupgrade -T /tmp/固件.tar` 做无写入检查。CI 验证制包、ext4、完整性和负例，真机在线升级仍须单独实测。

处理器核对安装固件标识、运行设备树、根启动参数和历史记录的 14 个 eMMC 分区的标签、起点、容量。两块板共用 DT，软件标识不等同于物理丝印检测。实测两板 p14 起点均为 659456，UFI003C 容量为 6975455 个扇区，UFI001C 为 7073759。两板升级包分别绑定 PCB。布局或包校验失败返回 74，阻止普通 sysupgrade 强制刷入。进入 RAM 后再次检查，验证 rootfs 和 boot 内容并在写后回读。内核最后写入。单槽写入期间没有原子回滚。包内摘要用于检错，下载应核对可信构建产物的 SHA256SUMS。

使用 ImmortalWrt 25.12-SNAPSHOT 的 aarch64_generic 通用软件源，并按构建产物中的 apk-compatibility.txt 核对签名及示例依赖求解。官方没有该 MSM8916 target 的内核包仓库。更新里程碑时逐项核对用户态库 ABI。带 kmod 依赖的包需配套同次 CI 的模块；当前制品不发布完整私有 APK 仓库。

## SquashFS 远程升级验收

以下步骤仅供有现场恢复条件的测试使用。首次迁移按下节在手边完成，备好同板 Fastboot 恢复镜像和本机备份。在线升级只上传解压出的同板 SquashFS 升级 tar。不能上传制品 ZIP、单个 IMG 或 ext4 包。

1. 从可信构建下载包含 Tailscale 的对应 PCB 制品，核对 `source.sha` 和 `SHA256SUMS`。先在具备现场恢复条件的设备上测试，核对当前系统与目标版本、PCB 和实际分区。用 `sysupgrade -l` 检查网络、管理员密码文件、Dropbear、HTTPS 等备份范围。运行 `sysupgrade -b /tmp/ufi-backup.tar.gz`，把备份安全拷到设备外。备份含密钥和密码摘要，不要上传到公开位置。
2. SquashFS 自带 Tailscale 守护进程、CLI、TUN、ip-full 和 ss，不携带任何节点身份。首次迁移后在本机用 PSG 的 Tailscale 引导流程完成授权、管理防火墙和 SSH 监听。先确认普通重启后可从独立 Tailnet 客户端登录 SSH 及 HTTPS。OpenClash、Mihomo 和两个应用面板仍由 PSG 部署。确保 DNS 不依赖这些应用。保留设置只恢复备份内的文件，无法恢复其他应用本身。
3. LuCI 进入「系统 → 备份/升级」，上传正确的 tar，核对摘要，保留设置。SSH 方式先传到 `/tmp/ufi.tar`，运行 `sha256sum /tmp/ufi.tar` 与制品核对，再运行 `sysupgrade -T /tmp/ufi.tar`。校验返回 0 且已做好恢复准备时，执行 `sysupgrade /tmp/ufi.tar`。不使用强制选项。已部署 PSG 的 Tailnet 设备只接受标准保留配置升级，拒绝清空配置、外部恢复归档和复制整个可写层。
4. 升级会中断 SSH 和网络。保持供电。重连后检查板型、固件版本、挂载、旧密码或公钥、管理地址、证书指纹、Wi-Fi、拨号和 DNS。首次现场测试可在备份范围内外分别创建无敏感内容的标记，用 `sysupgrade -l` 确认范围。只有在范围内的标记应该保留。再普通重启一次，检查相同项目。不同版本之间应确认新版本号生效。
5. 检查器要求上传后可用内存至少 48 MiB、无 swap、除可写层外无其他绑定的 loop。配置归档使用标准 gzip，压缩后不超过 16 MiB、解压后不超过 32 MiB，保留设置时应包含 `etc/config/network` 和 `etc/shadow`。可先运行 `( . /lib/upgrade/platform.sh && ufi_sq_backup_ok /tmp/ufi-backup.tar.gz )` 检查归档，返回 0 表示通过。镜像预检本身不执行备份和写入。正式升级在断开会话前还会检查实际生成的备份。

首次跨版本验收以 `efd914601a` 为 A 版。从 B 版起，CI 将完整提交号写入 SquashFS，并核对它与制品中的 `source.sha` 一致。升级后运行 `cat /rom/usr/share/ufi/source.sha`，将结果与目标制品对照。A 版没有这个文件，可用 `grep '^DISTRIB_REVISION=' /rom/etc/openwrt_release` 核对起始版本。

远程模式检查已在线的节点、持久化状态路径、开机服务、独立 DNS 配置和 PSG 管理防火墙。使用默认的 LAN Dropbear 加 PSG 单独监听 Tailnet IPv4 的服务。检查真实归档中的节点状态、管理密钥、监听程序、配置和启动链接。目标包必须具备回连能力，且内置 Tailscale 版本不能低于设备的已装版本。若独立升级过 Tailscale，先检查目标版本。不要把备份恢复到另一台板子。

重启后由 procd 启动使用原状态文件的 tailscaled。PSG 监听程序随 tailscale0 就绪重新绑定 SSH。固件不会自动输入认证密钥、覆盖现有 ACL 或放开 WAN 管理。节点授权失效、运营商不可达、DNS 故障或掉电仍可能造成失联。正式异地升级前，先在手边用不同提交测试。核对原节点 ID 与地址、新启动 ID 及目标版本，再从授权客户端建立全新的 SSH 和 HTTPS 会话。断电重启及延迟注册后也应恢复。

CI 比对升级包与 Fastboot 镜像，用临时文件模拟清空及保留设置两种写入，另测板型、分区、归档与偏移错误。升级时在 RAM 再次核对目标和包，确认旧挂载和 loop 已释放。先写 p14，在新 SquashFS 末尾按 64 KiB 对齐放入配置备份或重置标记，再写 p12。启动时由 fstools 建立 F2FS，preinit 恢复备份。CI 不能证明设备释放挂载、启动和恢复连接的实际结果。

## SquashFS 首刷和恢复出厂验收

迁移前请跳过只用于测试升级机制、缺少棒端回连能力的 `39f81c195c`。旧版 SquashFS（包括 `e3ed7061e8` 和 `331c4d7dc1`）拒绝在线升级。首次迁移到支持升级的版本仍使用 Fastboot。只读系统和 F2FS 可写层共用该板现有的 p14/rootfs。刷写会覆盖当前系统、设置和本地凭据。保留本板已实测的 ext4 配对镜像和必要的个人配置，用于回退。

1. 核对 PCB 丝印、运行系统的 `/usr/share/ufi/pcb`、p12/p14 布局以及制品内两份镜像的 SHA-256。只连接待刷设备。使用同一制品的 `-squashfs-system.img` 和 `-squashfs-boot.img`，在 Fastboot 中依次写入 `rootfs` 和 `boot`，两步成功后再重启。
2. 首次启动核对 PCB、发行版 25.12-SNAPSHOT 和内核 6.12.122。运行 `awk '$2=="/rom" || $2=="/overlay" || $2=="/"' /proc/mounts`，应看到只读 SquashFS、可写 loop/F2FS 和合并后的 overlay 根。用 `df -h /overlay` 记录空间。
3. 创建 `/etc/ufi-reset-test`，普通重启后确认标记仍在。通过 LAN 登录 LuCI「系统 → 备份/升级」执行恢复出厂。重启后确认标记消失、固件版本一致、F2FS 可写层已挂载。恢复出厂会清除密码、SSH 公钥及已安装应用。
4. 在干净系统上验证 USB 管理、Wi-Fi DHCP、LuCI HTTPS、蜂窝注册、客户端经蜂窝上网、重启自动重连及 `apk update`。两块板分别记录实测结果。

2026-11-27 在 UFI003C_MB_V02 上实测了 [25.12.2 SquashFS 制品 `0a8634a148`](https://github.com/rockyli/immortalwrt/actions/runs/45958867959/artifacts/15183450445)。Fastboot 首刷后启动内核 6.12.103，`/rom` 为只读 SquashFS，`/overlay` 为可写 F2FS，约有 3.2 GiB 可用。普通重启后启动 ID 已变化，标记文件仍在。通过 LuCI 恢复出厂后，标记和管理员密码均已清除，F2FS 可写层重新挂载，管理页面可访问，蜂窝网络正常。PSG 2.4.10 部署另行验收。

## 两块板的出厂网络配置

LAN 管理地址为 `192.168.4.1/24`。上网棒为 USB 和 Wi-Fi 接入的客户端分配 DHCP 地址，沿用 dnsmasq 的起点 100、数量 150，即 `192.168.4.100` 至 `192.168.4.249`。XR30 的 USB 上联网口可从该地址池取址，XR30 自己的 LAN 继续使用 `192.168.10.0/24`。

默认 2.4 GHz 热点 `ImmortalWrt` 使用 WPA2-PSK，出厂密码为 `1234567890`。上述默认值在生成新配置时应用。保留配置升级的设备继续使用恢复的网络、DHCP 和无线设置。

## PSG 安装前提与真机验收

每个板型的构建分别检查最终 manifest 和 system.img 的 APK 安装数据库。四个模块包 tun、inet-diag、nft-tproxy、netlink-diag 均须依赖镜像内 kernel 包的精确 ABI。CI 使用镜像自带的 apk 刷新签名索引，对已固定 SHA-256 的 OpenClash 0.48.002 APK、PSG v2.4.5 依赖、ss、Tailscale 和其 LuCI 面板进行一次联合安装模拟。失败详情在对应板的 apk-compatibility.txt。SquashFS 自带 ss 和 Tailscale，ext4 使用届时官方源的可解版本，报告记录实际求解结果。

| 板型 | 改动前的真机软件检查 | 新版 TUN / TPROXY / OpenClash 与 Mihomo / Tailscale |
| --- | --- | --- |
| UFI003C_MB_V02 | 6.12.85 官方源刷新成功。OpenClash 0.48.002、Tailscale 1.104.1-r1 缺 kmod-tun，ss 6.18.0-r2 缺 kmod-netlink-diag，PSG 还要求另两个模块。 | 待刷机实测 |
| UFI001C_MB_V01 | 尚无同项实测 | 待刷机实测 |

刷入各自镜像后分别记录板型、源码提交、内核 ABI、包版本及下列结果。完成 PSG 软件安装后用 ip-full 临时创建 TUN 设备；nft 只检查事务，不添加生效规则：

```sh
cat /usr/share/ufi/pcb
uname -r
apk list --installed --manifest | grep -E '^(kernel|kmod-(tun|inet-diag|netlink-diag|nft-tproxy)|tailscale|ss|luci-app-openclash) '
test -c /dev/net/tun && ip tuntap add dev psg-test0 mode tun && ip tuntap del dev psg-test0 mode tun
nft --check -f - <<'NFT'
table ip psg_verify_tproxy {
    chain test {
        type filter hook prerouting priority mangle; policy accept;
        meta l4proto { tcp, udp } tproxy to :7893 accept
    }
}
NFT
```

配置有效的 OpenClash 配置文件并启动服务后，记录 /etc/init.d/openclash status、实际核心进程（clash 或 mihomo）和监听端口（ss -lntup）。启动 Tailscale 后，记录 /etc/init.d/tailscale status 与 tailscale status --json 的 BackendState；分别标明服务是否启动、节点是否已授权上线。公开验收记录只保留结果，省略订阅、节点地址及认证信息。

## LuCI、OpenClash 和 HTTPS 的新版验收

两块板使用同一源码提交和 `ufi/feeds.conf` 锁定的 feeds，在构建时配套安装 ucode、libucode、ucode-mod-lua、luci-base、luci-lua-runtime、luci-compat。SquashFS 内置 Tailscale 核心和 CLI，ext4 仍由部署阶段安装。两种格式都由 PSG 提供 Tailscale 面板、OpenClash 和 Mihomo。CI 检查出厂镜像的 manifest、已装包数据库和核心文件。CI 在每块板的 system.img 副本上加载 Lua 模块，再安装 PSG v2.4.5 的依赖、面板和固定版本的 OpenClash APK，复查运行库版本、Lua 模块加载、Tailscale 版本与实际菜单路径。此处使用 OpenClash 0.48.002 作兼容性基线；后续新发布的插件和核心还需在部署时验证。该安装跳过包脚本；登录、服务状态和网络访问按下表在硬件上验收。

uHTTPd 首次启动时通过设备自身的随机源生成密钥和自签证书。首次连接请从设备本地核对证书指纹。已有监听地址和已有证书可随保留配置升级恢复。请在干净首次启动的两台设备上做证书独立性检查。

| 板型 | 此前真机结果 | 新版首次启动 | 部署 PSG v2.4.5 后 | 重启后 |
| --- | --- | --- | --- | --- |
| UFI001C_MB_V01 | 核心正常，Lua ABI 不匹配使菜单缺失。原镜像仅 HTTP；手动补装和配置后 HTTPS 可用。 | 待验 | 待验 | 待验 |
| UFI003C_MB_V02 | 本项待独立验证 | 待验 | 待验 | 待验 |

每阶段记录板型和固件提交，执行以下检查。期望 Lua 输出 `object`，回环 HTTPS 返回 2xx 或 3xx。首次启动时若尚无 curl，可在设备上用 `openssl s_client`，配合下方命令读取 HTTP 状态行。

```sh
cat /usr/share/ufi/pcb
ucode -e 'print(type(require("lua")), "\n")'
printf 'GET / HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n' |
    openssl s_client -quiet -connect 127.0.0.1:443 2>/dev/null | head -n 1
openssl x509 -inform DER -in /etc/uhttpd.crt -noout -fingerprint -sha256
openssl x509 -inform DER -in /etc/uhttpd.crt -pubkey -noout | sha256sum
```

1. 比较两板的证书指纹和公钥摘要，应分别不同；同一板重启前后应相同。保留私钥在设备本地。
2. 首次启动及重启后，从 LAN 客户端通过 `https://192.168.4.1/` 进入 LuCI 登录页。
3. 部署 PSG 并启用有效的 OpenClash 配置后，用已登录会话打开「服务 → OpenClash」，确认概览显示 Mihomo 正在运行；记录当前软件源面板提供的 Tailscale 菜单路径，并确认页面可打开。用获准的 Tailnet 客户端经设备 Tailnet 地址访问 HTTPS 登录页，重启后复测两面板及 Tailnet。
4. 每阶段核对生效的防火墙规则，确认蜂窝接口归属 WAN，WAN 入站拒绝且无管理端口放行。使用能到达该 WAN 的外部测试端验证 TCP 80/443 无法访问（同时覆盖可用的 IPv4 和 IPv6）；用 WAN 入站计数或抓包确认探测确实抵达设备。运营商 NAT 导致的不可达单独记录为外部探测未验证。
