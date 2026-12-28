#!/bin/bash
# ci/ip810n/build-boot-img.sh
#
# 在干净的 linux-7.3.6 树上重放 ip810n（Hi3798MV320）boot.img 的构建：
#   打板级补丁 -> 装自写驱动 -> 生成全功能配置 -> 影音驱动模块化
#   -> 编 Image + modules -> 编 DTB -> 打包 legacy uImage -> 补齐到分区大小
#
# 同时产出：
#   <pack>-<rel>-<size>.img     可直接刷写 boot 分区的定长 uImage
#   boot-raw.img                未补齐的 uImage（排障用）
#   board.dtb / board.pp.dts    DTB 与预处理后的 dts
#   kernel.config / kernel.release
#   modules-<pack>-<rel>.tar.gz 与 boot.img 配套的 .ko 集合
#   SHA256SUMS
#
# 环境变量（都有默认值）：
#   KTREE           必填，干净 linux-7.3.6 源码树
#   OUT             可选，out-of-tree 构建目录，默认 $PWD/out-ip810n
#   MODE            mod | int，默认 mod（影音驱动做成 .ko，Image 才能塞进 15MiB 读窗）
#   LOCALVERSION    CONFIG_LOCALVERSION 原样写入，默认见下
#   MODULE_UNLOAD   0 | 1，默认 0（与现装内核一致：模块不可卸载）
#   JOBS            make -j，默认 nproc
#   PACK_NAME       产物前缀，默认 ip810n-boot-mac
#   PART_SIZE       boot 分区补齐字节数，默认 62914560（60MiB）
#   KEEP_BUILD      1 保留中间目录
#   FORCE           1 允许在已打过补丁的树上重跑（默认拒绝，要求干净树）

set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BOARD="$REPO_ROOT/board"
DRI="$REPO_ROOT/drivers"
PATCHES="$REPO_ROOT/patches"
BUILD_CONFIG="$REPO_ROOT/config/arm64-7.3.6-usb-full.config"

KTREE=${KTREE:?需要设置 KTREE 指向干净的 linux-7.3.6 源码树}
OUT=${OUT:-$PWD/out-ip810n}
MODE=${MODE:-mod}
LOCALVERSION=${LOCALVERSION:-7.3.6-hg680kd-arm64-ip810n-emmc-intphy-mod}
MODULE_UNLOAD=${MODULE_UNLOAD:-0}
JOBS=${JOBS:-$(nproc)}
PACK_NAME=${PACK_NAME:-ip810n-boot-mac}
PART_SIZE=${PART_SIZE:-62914560}
KEEP_BUILD=${KEEP_BUILD:-0}

CROSS=${CROSS_COMPILE:-aarch64-linux-gnu-}
export PATH="$(dirname "$(command -v "${CROSS}gcc")"):$PATH"

WORK=$(mktemp -d)
finish() {
    rc=$?
    if [ "$rc" -ne 0 ] && [ -n "${ARTIFACT_DIR:-}" ]; then
        mkdir -p "$ARTIFACT_DIR/logs" 2>/dev/null && cp -a "$WORK"/. "$ARTIFACT_DIR/logs/" 2>/dev/null || true
    fi
    [ "$KEEP_BUILD" = 1 ] && echo "中间目录保留在 $WORK" || rm -rf "$WORK"
    exit "$rc"
}
trap finish EXIT

say() { printf '\n== %s\n' "$*"; }

[ -d "$KTREE/include" ] || { echo "KTREE 不像内核树: $KTREE" >&2; exit 1; }
[ -f "$BUILD_CONFIG" ] || { echo "缺基础 config" >&2; exit 1; }
mkdir -p "$OUT"

# 这棵树如果已经跑过本脚本，补丁会判成 reversed，硬打会留一堆 .rej，
# 所以默认要求干净树；确实要在原地重跑时设 FORCE=1。
if [ -e "$KTREE/drivers/media/platform/hi3798mv320-vdec-core.c" ] && [ "${FORCE:-0}" != 1 ]; then
    cat >&2 <<'EOM'
这棵源码树已经打过补丁/装过驱动了，请换一棵干净的 linux-7.3.6 重新解压：

  tar -xJf linux-7.3.6.tar.xz -C <目录>

确认要在原地重跑就加 FORCE=1（补丁结果可能不可靠）。
EOM
    exit 1
fi

# --------------------------------------------------------------------------
say "1/7 打板级补丁"
# --------------------------------------------------------------------------
cd "$KTREE"

apply() {
    local name="$1" pf="$PATCHES/$1" logf="$WORK/patch-$1.log"
    [ -f "$pf" ] || { echo "缺补丁 $name" >&2; return 1; }
    # 判定顺序：先看正向 dry-run——能干净打上就真打；若报 reversed 说明已打过。
    # 反向 dry-run 放在最后，因为多个补丁改同一文件时反向匹配不上，会误判。
    if patch -p1 --dry-run --forward --batch -F2 -i "$pf" </dev/null >"$logf" 2>&1; then
        if ! patch -p1 --forward --batch -F2 -i "$pf" </dev/null >>"$logf" 2>&1; then
            echo "FAILED  $name（dry-run 通过但实打失败）" >&2
            tail -20 "$logf" >&2; return 1
        fi
        echo "OK      $name"; return 0
    fi
    if grep -q 'Reversed (or previously applied) patch detected' "$logf" \
       && ! grep -qE 'Hunk #[0-9]+ FAILED' "$logf"; then
        echo "ALREADY $name"; return 0
    fi
    if patch -p1 -R --dry-run -F0 -i "$pf" </dev/null >/dev/null 2>&1 \
       || patch -p1 -R --dry-run -F3 -i "$pf" </dev/null >/dev/null 2>&1; then
        echo "ALREADY $name"; return 0
    fi
    echo "FAILED  $name"; tail -20 "$logf" >&2; return 1
}

for p in \
    0002-USB-xhci-Hi3798MV320-diagnostic.patch \
    0003-MMC-Hi3798MV320-read-only-diagnostic.patch \
    0004-NET-hix5hd2-try-Hi3798MV320-GMAC.patch \
    0005-CLK-hisi-register-Hi3798MV320-reset-controller-7.3.patch \
    0006-Bluetooth-Realtek-RTL8761BTV-serdev.patch \
    0007-Bluetooth-btrtl-support-RTL8761BTV-VAT-ROM.patch \
    0008-PM-Hi3798MV320-TSENSOR-and-CPU-PWM.patch \
    0009-CLK-hisi-initialize-reset-controller-7.3.patch \
    0012-media-add-Hi3798MV320-vdec.patch \
    0013-media-add-Hi3798MV320-vdec-NEON.patch \
    0014-drm-add-Hi3798MV320-vdp.patch \
    0021-drm-hi3798mv320-native-hdmi.patch \
    0015-ALSA-add-Hi3798MV320-AIAO.patch \
    0016-media-add-Hi3798MV320-jpgd.patch \
    0020-media-add-Hi3798MV320-venc.patch \
    0017-drm-lima-handle-shared-pp-irq-once.patch \
    0018-drm-lima-match-pp-broadcast-to-job.patch \
    0019-drm-lima-rearm-shared-pp-broadcast-irq.patch \
    0023-NET-hix5hd2-internal-FE-PHY-autodetect.patch \
    0024-NET-hix5hd2-mv320-eth-clock-and-internal-phy.patch ; do
    apply "$p"
done

# --------------------------------------------------------------------------
say "2/7 安装自写驱动源码"
# --------------------------------------------------------------------------
install -m644 "$DRI/xhci-hi3798mv320.c"                  "$KTREE/drivers/usb/host/"

# eMMC 恢复可写：去掉 FORCE_READ_ONLY
sed -e 's/host->mmc->caps2 |= MMC_CAP2_FORCE_READ_ONLY | MMC_CAP2_BOOTPART_NOACC;/host->mmc->caps2 |= MMC_CAP2_BOOTPART_NOACC;/' \
    "$DRI/sdhci-hi3798mv320.c" > "$WORK/sdhci-hi3798mv320-rw.c"
if grep -q FORCE_READ_ONLY "$WORK/sdhci-hi3798mv320-rw.c"; then
    echo "eMMC RW 改写失败：sdhci-hi3798mv320.c 里没有预期的那行" >&2
    exit 1
fi
install -m644 "$WORK/sdhci-hi3798mv320-rw.c"  "$KTREE/drivers/mmc/host/sdhci-hi3798mv320.c"

install -m644 "$DRI/crg-hi3798mv320-reset.c"  "$KTREE/drivers/clk/hisilicon/"
install -m644 "$DRI/hisilicon,hi3798mv320-jpgd.h" "$KTREE/include/dt-bindings/clock/"
install -m644 "$DRI/hi3798mv320-thermal.c"    "$KTREE/drivers/thermal/"
install -m644 "$DRI/hi3798mv320-cpu-regulator.c" "$KTREE/drivers/regulator/"
install -m644 "$DRI/hi3798mv320-vdec.c"       "$KTREE/drivers/media/platform/hi3798mv320-vdec-core.c"
install -m644 "$DRI/hi3798mv320-vdec-neon.S" "$DRI/hi3798mv320-vdec-cabac.h" \
              "$DRI/hi3798mv320-tiled.h" "$DRI/hi3798mv320-vdh.h" "$KTREE/drivers/media/platform/"
install -m644 "$DRI/hi3798mv320-tiled.h"      "$KTREE/drivers/gpu/drm/"
install -m644 "$DRI"/hi3798mv320-{vdp.c,hdmi.c,hdmi.h} "$KTREE/drivers/gpu/drm/"
install -m644 "$DRI/hi3798mv320-aiao.c"       "$KTREE/sound/drivers/"
install -m644 "$DRI/hi3798mv320-jpgd.c"       "$KTREE/drivers/media/platform/"
install -m644 "$DRI"/hi3798mv320-venc{.c,-r002.h} "$KTREE/drivers/media/platform/"

drm_makefile="$KTREE/drivers/gpu/drm/Makefile"
sed -i '/^obj-$(CONFIG_DRM_HI3798MV320_VDP)/d; /^obj-$(CONFIG_DRM_LIMA)/i obj-$(CONFIG_DRM_HI3798MV320_VDP) += hi3798mv320-drm.o' "$drm_makefile"

for k in "config MMC_SDHCI_HI3798MV320" "config DRM_HI3798MV320_VDP" "config SND_HI3798MV320_AIAO" \
         "config VIDEO_HI3798MV320_VDEC" "config VIDEO_HI3798MV320_JPGD" "config VIDEO_HI3798MV320_VENC" \
         "config USB_XHCI_HI3798MV320" "config HI3798MV320_THERMAL" "config COMMON_CLK_HI3798MV320_RESET"; do
    grep -rqF "$k" "$KTREE/drivers" "$KTREE/sound" "$KTREE/arch" "$KTREE/include" 2>/dev/null \
        || { echo "Kconfig 缺失: $k" >&2; exit 1; }
done
echo "Kconfig 就位检查通过"

# --------------------------------------------------------------------------
say "3/7 生成全功能配置"
# --------------------------------------------------------------------------
cp "$BUILD_CONFIG" "$OUT/.config"
CMDLINE=$(tr -d '\n' < "$BOARD/cmdline.txt")
CFG=("$KTREE/scripts/config" --file "$OUT/.config")

full=(
  MMC MMC_BLOCK MMC_SDHCI MMC_SDHCI_PLTFM MMC_SDHCI_HI3798MV320 CMDLINE_PARTITION
  EXT4_FS EXT4_FS_POSIX_ACL EXT4_FS_SECURITY EFI_PARTITION PARTITION_ADVANCED MSDOS_PARTITION VFAT_FS NLS_UTF8 NLS_CODEPAGE_437 NLS_ISO8859_1
  F2FS_FS F2FS_FS_COMPRESSION F2FS_FS_ZSTD SQUASHFS SQUASHFS_ZSTD SQUASHFS_XZ
  ISO9660_FS JOLIET NTFS3_FS EXFAT_FS FUSE_FS OVERLAY_FS BINFMT_MISC TMPFS TMPFS_POSIX_ACL TMPFS_XATTR
  BLOCK MISC_FILESYSTEMS FILE_LOCKING MULTIUSER NETWORK_FILESYSTEMS NLS_UCS2_UTILS LOCKD SUNRPC
  NFS_FS NFS_V3 NFS_V4 NFS_V4_1 CIFS 9P_FS NET_9P
  NAMESPACES NET_NS PID_NS IPC_NS UTS_NS USER_NS CGROUPS MEMCG MEMCG_SWAP CGROUP_PIDS CGROUP_DEVICE
  CGROUP_FREEZER CGROUP_CPUACCT CGROUP_BPF CPUSETS BLK_CGROUP BLK_DEV_THROTTLING SECCOMP SECCOMP_FILTER
  POSIX_MQUEUE SYSVIPC KEYS SWAP ZRAM ZSWAP
  NET_CORE NF_CONNTRACK NF_CONNTRACK_NETLINK NF_NAT_MASQUERADE NF_DEFRAG_IPV4 NF_DEFRAG_IPV6
  BRIDGE BRIDGE_NETFILTER VETH DUMMY MACVLAN MACVTAP IPVLAN VLAN_8021Q BONDING TUN NET_SCHED
  NET_CLS_ACT NET_SCH_HTB NET_SCH_FQ_CODEL NET_SCH_INGRESS NET_ACT_MIRRED
  NETFILTER NF_TABLES NF_TABLES_INET NF_TABLES_IPV4 NF_TABLES_IPV6 NF_TABLES_ARP NF_NAT NF_NAT_REDIRECT
  NFT_CT NFT_COUNTER NFT_MASQ NFT_NAT NFT_REDIR NFT_LOG NFT_QUEUE NFT_LIMIT NFT_REJECT NFT_FIB
  NETFILTER_XTABLES NETFILTER_XTABLES_LEGACY IP_NF_IPTABLES_LEGACY IP6_NF_IPTABLES_LEGACY
  NETFILTER_XT_MATCH_ADDRTYPE NETFILTER_XT_MATCH_CONNTRACK NETFILTER_XT_MATCH_IPVS
  NETFILTER_XT_MATCH_MARK NETFILTER_XT_MATCH_COMMENT NETFILTER_XT_MATCH_MULTIPORT
  NETFILTER_XT_MATCH_STATE NETFILTER_XT_MATCH_LIMIT NETFILTER_XT_MATCH_RECENT
  NETFILTER_XT_MATCH_TCPMSS NETFILTER_XT_MATCH_OWNER NETFILTER_XT_MARK
  NETFILTER_XT_NAT NETFILTER_XT_TARGET_REDIRECT NETFILTER_XT_TARGET_MASQUERADE
  NETFILTER_XT_TARGET_MARK NETFILTER_XT_TARGET_LOG NETFILTER_XT_TARGET_TCPMSS
  IP_NF_IPTABLES IP_NF_FILTER IP_NF_NAT IP_NF_TARGET_MASQUERADE IP_NF_TARGET_REDIRECT
  IP_NF_MANGLE IP_NF_RAW IP_NF_SECURITY IP_NF_ARPTABLES
  IP6_NF_IPTABLES IP6_NF_FILTER IP6_NF_MANGLE IP6_NF_RAW IP6_NF_NAT IP6_NF_TARGET_MASQUERADE
  WIREGUARD PPP PPP_ASYNC PPP_DEFLATE PPPOE PPPOX IPV6 IPV6_SIT
  USB_NET_DRIVERS USB_USBNET MII USB_RTL8152 USB_RTL8150 USB_NET_AX88179_178A USB_NET_AX8817X
  USB_NET_CDCETHER USB_NET_CDC_NCM USB_NET_CDC_MBIM USB_NET_CDC_SUBSET USB_NET_RNDIS_HOST
  USB_NET_ASIX USB_NET_SR9700 USB_NET_SMSC75XX USB_NET_SMSC95XX USB_NET_DM9601 USB_NET_PLUSB
  USB_NET_NET1080 USB_NET_ZAURUS USB_NET_GL620A USB_NET_MCS7830 USB_NET_LAN78XX USB_NET_CH9200
  USB USB_XHCI_HCD USB_XHCI_PLATFORM USB_XHCI_HI3798MV320 USB_STORAGE USB_UAS
  USB_ACM USB_SERIAL USB_SERIAL_FTDI_SIO USB_SERIAL_PL2303 USB_SERIAL_CP210X USB_SERIAL_CH341
  USB_SERIAL_OPTION USB_SERIAL_CH343 USB_SERIAL_GENERIC
  INPUT_EVDEV HID_GENERIC USB_HID USB_HIDDEV SND_USB_AUDIO
  HIX5HD2_GMAC PHYLIB HWMON
)

setopts() {
    local s
    for s in "${full[@]}"; do "${CFG[@]}" --enable "$s" >/dev/null 2>&1 || true; done
    for s in VIRTUALIZATION KVM BT BT_BREDR BT_LE BT_HCIUART BT_HCIUART_SERDEV BT_HCIUART_RTL \
             BT_HCIUART_3WIRE RFKILL BTRTL_NEW; do
        "${CFG[@]}" --enable "$s" >/dev/null 2>&1 || true
    done
    "${CFG[@]}" --set-str CMDLINE "$CMDLINE" \
                --set-str INITRAMFS_SOURCE '' \
                --set-str LOCALVERSION "$LOCALVERSION" \
                --set-str EXTRA_FIRMWARE '' --set-str EXTRA_FIRMWARE_DIR '' \
                --enable CMDLINE_FORCE --enable BLK_DEV_INITRD --enable MODULES >/dev/null 2>&1 || true
    if [ "$MODULE_UNLOAD" = 1 ]; then
        "${CFG[@]}" --enable MODULE_UNLOAD --enable MODULE_FORCE_UNLOAD >/dev/null 2>&1 || true
    else
        "${CFG[@]}" --disable MODULE_FORCE_UNLOAD --disable MODULE_UNLOAD >/dev/null 2>&1 || true
    fi
}

kbuild=(make -C "$KTREE" O="$OUT" ARCH=arm64 CROSS_COMPILE="$CROSS")
for pass in 1 2 3 4 5 6; do
    setopts
    "${kbuild[@]}" olddefconfig >"$WORK/olddefconfig-$pass.log" 2>&1
done

grep -E '^CONFIG_(LOCALVERSION|MODULES|MODULE_UNLOAD|CMDLINE_FORCE|MMC_SDHCI_HI3798MV320|HIX5HD2_GMAC|VIDEO_HI3798MV320_VDEC|DRM_HI3798MV320_VDP|SND_HI3798MV320_AIAO)=' "$OUT/.config"

# --------------------------------------------------------------------------
if [ "$MODE" = mod ]; then
say "4/7 影音驱动模块化（JPGD/VENC 改 tristate）"
# --------------------------------------------------------------------------
python3 - "$KTREE" <<'EOF'
import re, sys
kf = sys.argv[1] + "/drivers/media/platform/Kconfig"
s = open(kf).read()
changed = 0
for name in ("VIDEO_HI3798MV320_JPGD", "VIDEO_HI3798MV320_VENC"):
    pat = re.compile(r'(config ' + name + r'\n)\tbool ("[^"]*")\n((?:\t[^\n]*\n)*)')
    m = pat.search(s)
    if not m:
        print("MISS", name); continue
    body = m.group(3)
    body = body.replace("COMMON_CLK_HI3798MV320_RESET=y", "COMMON_CLK_HI3798MV320_RESET")
    body = body.replace("VIDEO_DEV=y", "VIDEO_DEV")
    body = body.replace("V4L_MEM2MEM_DRIVERS=y", "V4L_MEM2MEM_DRIVERS")
    s = s[:m.start()] + m.group(1) + "\ttristate " + m.group(2) + "\n" + body + s[m.end():]
    changed += 1
open(kf, "w").write(s)
print("kconfig changed", changed)
sys.exit(0 if changed == 2 else 1)
EOF

for f in "$KTREE/drivers/media/platform/hi3798mv320-jpgd.c" \
         "$KTREE/drivers/media/platform/hi3798mv320-venc.c"; do
    sed -i 's/^builtin_platform_driver(/module_platform_driver(/' "$f"
    grep -q 'MODULE_LICENSE' "$f" || \
        printf '\nMODULE_DESCRIPTION("Hi3798MV320 media accelerator");\nMODULE_LICENSE("GPL");\n' >> "$f"
done

pcm="$KTREE/sound/core/pcm_native.c"
grep -q 'EXPORT_SYMBOL_GPL(snd_pcm_drain_done)' "$pcm" || \
    printf '\nEXPORT_SYMBOL_GPL(snd_pcm_drain_done);\n' >> "$pcm"

for s in VIDEO_HI3798MV320_VDEC DRM_HI3798MV320_VDP SND_HI3798MV320_AIAO \
         VIDEO_HI3798MV320_JPGD VIDEO_HI3798MV320_VENC; do
    "${CFG[@]}" --module "$s" >/dev/null 2>&1 || { echo "置 =m 失败: $s" >&2; exit 1; }
done
"${kbuild[@]}" olddefconfig >"$WORK/olddefconfig-mod.log" 2>&1
grep -E '^CONFIG_(VIDEO_HI3798MV320_VDEC|DRM_HI3798MV320_VDP|SND_HI3798MV320_AIAO|VIDEO_HI3798MV320_JPGD|VIDEO_HI3798MV320_VENC)=' "$OUT/.config"
else
say "4/7 跳过模块化（MODE=int，影音驱动内建）"
fi

# --------------------------------------------------------------------------
say "5/7 编译 Image + modules"
# --------------------------------------------------------------------------
"${kbuild[@]}" -j"$JOBS" \
    SOURCE_DATE_EPOCH=1764547200 \
    KBUILD_BUILD_TIMESTAMP='2026-12-26 00:00:00 UTC' \
    KBUILD_BUILD_USER=hg680kd KBUILD_BUILD_HOST=build KBUILD_BUILD_VERSION=1 \
    Image modules 2>&1 | tee "$WORK/build.log" | tail -20

REL=$("${kbuild[@]}" -s kernelrelease)
IMG="$OUT/arch/arm64/boot/Image"
[ -f "$IMG" ] || { echo "没编出 Image" >&2; exit 1; }
echo "kernelrelease = $REL"
echo "Image         = $(stat -c %s "$IMG") bytes"

# 分区补齐后的镜像里，uImage 头之后是 shim + dtb + Image，总长要留在 15MiB 读窗内
if [ "$(stat -c %s "$IMG")" -gt 15728640 ]; then
    echo "Image 超过 u-boot 15MiB 读窗，MODE=mod 才能压进窗口" >&2
    exit 1
fi

# --------------------------------------------------------------------------
say "6/7 编 DTB 并打包 uImage"
# --------------------------------------------------------------------------
DTC="$OUT/scripts/dtc/dtc"
if [ ! -x "$DTC" ]; then
    "${kbuild[@]}" scripts_dtc >"$WORK/dtc-build.log" 2>&1 || true
fi
[ -x "$DTC" ] || DTC=$(command -v dtc) || { echo "没有可用的 dtc" >&2; exit 1; }

DTS="$BOARD/hi3798mv320-ip810n-arm64-emmc-media-intphy.dts"
REL_DIR="$WORK/release"
mkdir -p "$REL_DIR"

"${CROSS}gcc" -E -P -nostdinc -undef -D__DTS__ -x assembler-with-cpp \
    -I "$(dirname "$DTS")" -I "$BOARD" -I "$KTREE/include" \
    -I "$KTREE/arch/arm64/boot/dts/hisilicon" \
    "$DTS" -o "$REL_DIR/board.pp.dts"
"$DTC" -I dts -O dtb -p 0 -o "$REL_DIR/board.dtb" "$REL_DIR/board.pp.dts" 2>"$REL_DIR/dtc.log" \
    || { cat "$REL_DIR/dtc.log" >&2; exit 1; }

cp "$IMG" "$REL_DIR/Image"
cp "$OUT/.config" "$REL_DIR/kernel.config"
printf '%s\n' "$REL" > "$REL_DIR/kernel.release"
cp "$DTS" "$REL_DIR/"

python3 "$REPO_ROOT/scripts/pack_arm64.py" \
    --image "$REL_DIR/Image" --dtb "$REL_DIR/board.dtb" \
    --out "$REL_DIR" --name boot.img >/dev/null

RAW=$(stat -c %s "$REL_DIR/boot.img")
echo "boot.img(未补齐) = $RAW bytes (u-boot 读取上限 15728640)"
[ "$RAW" -le 15728640 ] || { echo "超过 u-boot 30720 块读取上限" >&2; exit 1; }

cp "$REL_DIR/boot.img" "$REL_DIR/boot-raw.img"
truncate -s "$PART_SIZE" "$REL_DIR/boot.img"
echo "boot.img(补齐)   = $(stat -c %s "$REL_DIR/boot.img") bytes"
echo "board.dtb        = $(stat -c %s "$REL_DIR/board.dtb") bytes"

# --------------------------------------------------------------------------
say "7/7 打模块包并汇总"
# --------------------------------------------------------------------------
if [ "$MODE" = mod ]; then
    "${kbuild[@]}" -j"$JOBS" INSTALL_MOD_PATH="$WORK/stage" modules_install >"$WORK/modinst.log" 2>&1 \
        || { tail -20 "$WORK/modinst.log" >&2; exit 1; }
    # 去掉 modules_install 顺手生成的 build/source 软链，保留 depmod 产物
    rm -f "$WORK/stage/lib/modules/$REL/build" "$WORK/stage/lib/modules/$REL/source"
    tar -czf "$REL_DIR/modules-$PACK_NAME-$REL.tar.gz" -C "$WORK/stage/lib/modules" "$REL"
    echo "modules = $(stat -c %s "$REL_DIR/modules-$PACK_NAME-$REL.tar.gz") bytes, $(tar -tzf "$REL_DIR/modules-$PACK_NAME-$REL.tar.gz" | grep -c '\.ko$') 个 .ko"
else
    echo "MODE=int：不产出模块包"
fi

FINAL="$WORK/final"
mkdir -p "$FINAL"
cp "$REL_DIR/boot.img"        "$FINAL/$PACK_NAME-60M.img"
cp "$REL_DIR/boot-raw.img"    "$FINAL/$PACK_NAME-raw.img"
cp "$REL_DIR/board.dtb"       "$FINAL/"
cp "$REL_DIR/board.pp.dts"    "$FINAL/"
cp "$REL_DIR/kernel.config"   "$FINAL/"
cp "$REL_DIR/kernel.release"  "$FINAL/"
cp "$REL_DIR/dtc.log"         "$FINAL/"
[ -f "$REL_DIR/modules-$PACK_NAME-$REL.tar.gz" ] && cp "$REL_DIR/modules-$PACK_NAME-$REL.tar.gz" "$FINAL/"

( cd "$FINAL" && sha256sum * > SHA256SUMS && cat SHA256SUMS )

DEST=${ARTIFACT_DIR:-$(dirname "$OUT")/out}
mkdir -p "$DEST"
cp -a "$FINAL/." "$DEST/"
echo "产物已放到 $DEST"