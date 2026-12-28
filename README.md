# ip810n-boot

IP810N（Hi3798MV320 / 4×A55 / 2G+32G eMMC / 内置百兆 PHY / 双 USB）的 Debian 12 内核 boot 镜像构建仓库。

仓库自带全部板级内容，不需要任何本地内核树：打补丁、装驱动、生成配置、编译、打包、补齐分区，全部由 `build.sh` 完成；GitHub Actions 只是把它跑在云端。

## 目录

```text
.github/workflows/build-boot-img.yml   CI：取内核源码 → build.sh → 出 Artifact
board/                                 板级 dts（含完整包含链）、cmdline.txt、分区表
config/arm64-7.3.6-usb-full.config     内核配置基底
drivers/                               自写驱动源（xHCI / SDHCI / CRG / VDEC / VDP / HDMI / AIAO / JPGD / VENC）
patches/                               20 个板级补丁，按固定顺序应用
scripts/pack_arm64.py                  把 Image + DTB 打成 legacy uImage
build.sh                               全部构建逻辑
```

## 用 GitHub Actions 编

1. 在 GitHub 新建空仓库（建议 public，Actions 免费额度不限）。
2. 推送本仓库：

```bash
cd ip810n-boot
git remote add origin git@github.com:<你的账号>/ip810n-boot.git
git push -u origin main
```

3. 打开 `Actions` → `build-boot-img` → `Run workflow`，参数留默认。
4. 30–60 分钟后在 `Artifacts` 下载 `boot-img-<run_number>.zip`。

手动运行可改的参数：

| 输入 | 默认 | 说明 |
| --- | --- | --- |
| `mode` | `mod` | 影音驱动做成 `.ko`，`Image` 才压得进 u-boot 的 15MiB 读取窗。`int` 全部内建，必超窗，只用来验证补丁阶段 |
| `localversion` | `7.3.6-hg680kd-arm64-ip810n-emmc-intphy-mod` | 原样写入 `CONFIG_LOCALVERSION` |
| `module_unload` | `false` | 现装内核是 `# CONFIG_MODULE_UNLOAD is not set`，保持一致 |
| `pack_name` | `ip810n-boot-mac` | 产物名前缀 |

## 产物

- `ip810n-boot-mac-60M.img` — 62914560 字节定长 uImage，整块写 boot 分区
- `ip810n-boot-mac-raw.img` — 未补齐的原始 uImage
- `board.dtb`、`board.pp.dts` — 实际进镜像的 DTB 与预处理结果
- `kernel.config`、`kernel.release`
- `modules-ip810n-boot-mac-<release>.tar.gz` — 配套 `.ko`（`mode=mod`）
- `SHA256SUMS`

## 刷写

分区顺序来自 `board/cmdline.txt` 的 `blkdevparts`，boot 是第 15 个分区：

```bash
# 设备上
dd if=/dev/mmcblk0p15 of=/root/boot-backup.img bs=1M        # 先备份
dd if=ip810n-boot-mac-60M.img of=/dev/mmcblk0p15 bs=1M conv=fsync
sync
```

装模块（release 换成实际值）：

```bash
sudo tar -xzf modules-ip810n-boot-mac-<release>.tar.gz -C /lib/modules
sudo depmod -a <release>
sudo reboot
```

重启后检查：

```bash
uname -r
ip -br addr                 # eth0 应有固定 MAC 20:be:b4:34:68:51，百兆 Link Up
ls /dev/video*              # video0
dmesg | grep -iE 'FEPHY|xhci-hi3798mv320'
```

## 本地编

```bash
sudo apt-get install -y build-essential gcc-aarch64-linux-gnu bison flex \
     libssl-dev libelf-dev bc kmod cpio xz-utils device-tree-compiler python3
curl -LO https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.6.tar.xz
tar -xJf linux-7.3.6.tar.xz -C /tmp

KTREE=/tmp/linux-7.3.6 OUT=/tmp/out ARTIFACT_DIR=/tmp/art ./build.sh
```

`build.sh` 的环境变量：`KTREE`（必填）、`OUT`、`MODE`、`LOCALVERSION`、`MODULE_UNLOAD`、`JOBS`、`PACK_NAME`、`PART_SIZE`、`ARTIFACT_DIR`、`KEEP_BUILD`、`FORCE`。

要求**干净的内核源码树**：检测到已打过补丁会直接拒绝并提示重新解压；确实要原地重跑加 `FORCE=1`。

## 说明

- 编译用的命令是 `make Image modules`，DTB 不走 `make dtbs`，而是自己 `cpp` + `dtc` 预处理 `board/*.dts`，再和 `Image` 一起塞进 `pack_arm64.py` 生成的 legacy uImage（AArch64 跳板把 dtb 放进 `x0`，然后跳 `Image`）。
- 模块包和 boot.img 必须配套：`kernelrelease` 要和设备上 `/lib/modules/<release>/` 同名，否则 `modprobe` 报 `Invalid module format`。
- `CONFIG_MODULE_UNLOAD` 默认关闭，等于模块加载后无法卸载，probe 失败只能重启重试。
- `board/` 里的 dts 把内置百兆 PHY 的复位挂到了 `CRG 0x0cc bit5`（`reset-names` 第三项 `phy`），这是内置 PHY 能通的关键；同时固定了 MAC，避免每次开机 DHCP 地址漂移。