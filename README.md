# Cudy TR3600 v1 OpenWrt 云编译工程（原厂双分区 + Nikki/mihomo）

本项目用于在 **GitHub Actions** 上一键云编译适配 **Cudy TR3600 v1**（MediaTek MT7987B + MT7990 Wi-Fi 7）的 **OpenWrt 25.12 稳定分支** 固件（实测 Linux 6.12 无线稳定；也支持手动切换 `main`）：
- **保留原厂 U-Boot 与 A/B 双分区（Dual Image / NMBM）布局**，可直接从 Cudy 官方过渡固件升级，无需刷第三方 U-Boot。
- 内置双启动内核补丁 `999-ubi-add-configurable-rootdev.patch` 及双槽位 `sysupgrade` 升级钩子，并配有 **编译前配置校验** + **编译后内核二进制强校验门禁**（确保补丁真实编入镜像后才发布）。
- 预编译集成 **Nikki（mihomo 原生透明代理）** 与完整 `TProxy` / `TUN` 内核模块，方便直接承接树莓派上的 `mihomo` 配置。

---

## 预装功能与默认配置一览

- **默认后台地址**：`http://192.168.6.1`（避免与常见光猫/酒店 `192.168.1.1` 冲突）
- **主机名 / 时区 / 语言**：`TR3600` / `Asia/Taipei`（台湾 UTC+8） / 简体中文 + Argon 主题
- **核心代理组件**：`nikki`、`luci-app-nikki`、`luci-i18n-nikki-zh-cn`、`kmod-nft-tproxy`、`kmod-nft-socket`、`kmod-tun`、`kmod-inet-diag`（默认关闭防火墙硬件卸载，防止 TProxy 漏流量）
- **温度监控与风扇调速**：`kmod-hwmon-core`、`kmod-hwmon-pwmfan`、`luci-app-temp-status`（**状态 → 概览** 实时查看 CPU/Wi-Fi/2.5G 网口温度）、`luci-app-fancontrol`（已修正 DTS 绑定 TR3600 真实风扇引脚 `pwm0 / Pin 13` 实现原生 20kHz 多档 PWM 调速，并适配 `mdio_bus:01` 与主动低电平防悬空，首次开机默认启用 `auto` 60°C 停转 / 65°C 起转静音曲线）
- **USB 扩展**：
  - 手机/随身 Wi-Fi 共享网络：RNDIS、CDC_NCM、CDC_Ether、CDC_MBIM、QMI_WWAN、iPhone (`ipheth`)
  - 外接存储共享：`ext4` / `exfat` / `ntfs3` / `vfat` + `block-mount` + `Samba4`
- **运维与排查工具**：`luci-app-ttyd`（网页终端）、`uboot-envtools`、`ubi-utils`、`curl`、`nano`、`htop`、`openssh-sftp-server`、`tcpdump`、`iperf3`

---

## 目录结构

```text
.
├── .github/workflows/build-tr3600.yml          # GitHub Actions 云编译与 Release 发布工作流
├── configs/tr3600-v1.config                    # OpenWrt 精简 diffconfig 软件包配置
├── files/
│   ├── etc/fw_env.config                       # U-Boot 环境变量 UBI 卷映射 (/dev/ubi0_0)
│   └── etc/uci-defaults/99-tr3600-custom       # 首次开机默认配置 (IP/时区/语言/主题/防火墙)
├── patches/kernel/
│   └── 999-ubi-add-configurable-rootdev.patch  # Cudy 官方双启动内核补丁
└── scripts/
    ├── apply-customizations.sh                 # 拉取 feeds、注入双分区补丁与自定义 overlay
    ├── verify-config.sh                        # 编译前 Fail-Fast 配置项强校验
    └── verify-firmware.py                      # 编译后解包内核二进制强校验门禁
```

---

## 一、推送到 GitHub 并触发云编译

### 1. 在 GitHub 新建空仓库
登录 GitHub，新建一个仓库（例如 `tr3600-openwrt-builder`，公开或私有均可；**不要**勾选初始化 README / `.gitignore`）。

### 2. 推送本目录到你的 GitHub 仓库
在 Mac 终端执行（把 `<你的用户名>` 和 `<仓库名>` 替换成你的实际信息）：

```bash
cd "/Volumes/计宁的移动硬盘/tr3600-openwrt-builder"
git add .
git commit -m "Initial Cudy TR3600 v1 OpenWrt 25.12 + Nikki builder"
git remote add origin https://github.com/<你的用户名>/<仓库名>.git
git push -u origin main
```

### 3. 启动云编译
1. 打开你的 GitHub 仓库页面，点击顶部 **Actions**。
2. 左侧选择 **Build Cudy TR3600 v1 OpenWrt**。
3. 点击右侧 **Run workflow**（默认稳定分支 `openwrt-25.12`、PR 自动检测 `auto`：若上游已合入则直接用纯官方源码，未合入时 `openwrt-25.12` 自动拉取官方 PR `#24596`，`main` 自动拉取 `#24581`），点击绿色按钮开始编译。
4. 观察进度：
   - 前 5~10 分钟会执行 `Apply TR3600 dual-boot patches...` 和 `Verify .config (Fail-Fast)`，全部绿勾说明目标机型与所有包配置正确；
   - 全量编译约需 1~2 小时（后续有 ccache 会显著加快）；
   - 编译完成后会自动执行 `Verify compiled firmware binary`，验证 `999-ubi-add-configurable-rootdev.patch` 的 13 项内核符号与 Nikki 已真实编入固件；
   - 全部通过后，在仓库右侧 **Releases** 页面下载 `openwrt-*-cudy_tr3600-v1-squashfs-sysupgrade.bin` 与 `sha256sums.txt`。

---

## 二、安全刷机与备份步骤（强烈建议按顺序执行）

### 第 1 步：从原厂系统刷入 Cudy 过渡固件
1. 登录 Cudy 原厂管理后台 → 系统升级 / 固件更新。
2. 上传 Cudy 官方过渡固件 `cudy_tr3600-v1-sysupgrade_260715.bin` 并等待重启。

### 第 2 步：进入过渡固件，第一时间备份关键 MTD 分区（必做！）
用网线连路由器 LAN 口，SSH 登录过渡固件（默认 `root@192.168.1.1`，无密码），先备份以下 5 个关键底层分区（包含引导、`Factory` 无线校准数据、`bdinfo` MAC 地址）：

```sh
mkdir -p /tmp/backup
dd if=/dev/mtd1 of=/tmp/backup/mtd1_BL2.bin
dd if=/dev/mtd2 of=/tmp/backup/mtd2_backup.bin
dd if=/dev/mtd3 of=/tmp/backup/mtd3_Factory.bin
dd if=/dev/mtd4 of=/tmp/backup/mtd4_bdinfo.bin
dd if=/dev/mtd5 of=/tmp/backup/mtd5_FIP.bin
ls -lh /tmp/backup/
```

然后在你的 Mac 终端把备份拉到本地保存：
```bash
scp -O root@192.168.1.1:/tmp/backup/*.bin ~/Desktop/TR3600_mtd_backup/
```

### 第 3 步：刷入云编译生成的正式固件
1. 核对下载固件的 SHA256：
   ```bash
   shasum -a 256 openwrt-*-cudy_tr3600-v1-squashfs-sysupgrade.bin
   ```
2. 登录过渡固件的 LuCI 网页 → **系统 → 备份与升级 → 刷写新的固件**。
3. 上传云编译生成的 `sysupgrade.bin`，**务必取消勾选“保留配置”**，点击继续刷写并耐心等待 2~3 分钟重启。
4. 重启后通过 **`http://192.168.6.1`** 访问新的 OpenWrt 后台，第一时间设置 `root` 密码并配置 Wi-Fi。

---

## 三、从树莓派 4 迁移 mihomo 配置到 Nikki

1. 打开 OpenWrt 后台 → **服务 → Nikki**。
2. 在配置管理中上传或粘贴你树莓派 4 上原有的 `mihomo` `config.yaml`。
3. 内存与性能建议：
   - TR3600 内存小于树莓派 4，建议将大型 `.yaml` / `text` 规则集替换为 mihomo 原生二进制 **`.mrs`** 格式（`format: mrs`），可大幅降低内存占用并加快启动。
   - 本固件默认已关闭防火墙硬件卸载（`flow_offloading_hw=0`），确保 Nikki 的 TProxy / TUN 透明代理规则正常生效。

---

## 四、双槽位核验与回滚说明

刷入并开机后，可在 SSH 中检查当前槽位与双启动参数：
```sh
cat /proc/cmdline
fw_printenv | grep dual_boot
ls /sys/module/boot_param/parameters/
```

如需手动切换回另一槽位（例如刚刷完想切回另一槽位的过渡固件）：
```sh
# 假设当前在 slot 0，切回 slot 1（先确认 slot_1_invalid 为 0）
fw_setenv dual_boot.current_slot 1
reboot
```
*(注意：两个槽位共享 `rootfs_data`，跨版本回切后如出现界面或配置异常，可在 SSH 中执行 `firstboot -y && reboot` 重置用户数据区。)*
