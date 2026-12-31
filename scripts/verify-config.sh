#!/usr/bin/env bash
set -euo pipefail

OPENWRT_DIR="${1:-./openwrt}"
CONFIG_FILE="${OPENWRT_DIR}/.config"

if [ ! -f "${CONFIG_FILE}" ]; then
	echo "ERROR: .config not found at ${CONFIG_FILE}" >&2
	exit 1
fi

REQUIRED_SYMBOLS=(
	"CONFIG_TARGET_mediatek=y"
	"CONFIG_TARGET_mediatek_filogic=y"
	"CONFIG_TARGET_mediatek_filogic_DEVICE_cudy_tr3600-v1=y"
	"CONFIG_PACKAGE_uboot-envtools=y"
	"CONFIG_PACKAGE_ubi-utils=y"
	"CONFIG_PACKAGE_kmod-hwmon-core=y"
	"CONFIG_PACKAGE_kmod-hwmon-pwmfan=y"
	"CONFIG_PACKAGE_luci-app-temp-status=y"
	"CONFIG_PACKAGE_luci-app-fancontrol=y"
	"CONFIG_PACKAGE_luci=y"
	"CONFIG_LUCI_LANG_zh_Hans=y"
	"CONFIG_PACKAGE_luci-i18n-base-zh-cn=y"
	"CONFIG_PACKAGE_nikki=y"
	"CONFIG_PACKAGE_luci-app-nikki=y"
	"CONFIG_PACKAGE_luci-i18n-nikki-zh-cn=y"
	"CONFIG_PACKAGE_kmod-nft-tproxy=y"
	"CONFIG_PACKAGE_kmod-tun=y"
	"CONFIG_PACKAGE_kmod-inet-diag=y"
	"CONFIG_PACKAGE_kmod-usb-net-rndis=y"
	"CONFIG_PACKAGE_kmod-usb-net-cdc-ncm=y"
	"CONFIG_PACKAGE_kmod-usb-storage=y"
	"CONFIG_PACKAGE_kmod-fs-ext4=y"
	"CONFIG_PACKAGE_kmod-fs-exfat=y"
	"CONFIG_PACKAGE_kmod-fs-ntfs3=y"
	"CONFIG_PACKAGE_luci-app-samba4=y"
	"CONFIG_PACKAGE_luci-app-ttyd=y"
	"CONFIG_PACKAGE_luci-theme-argon=y"
	"CONFIG_PACKAGE_curl=y"
	"CONFIG_PACKAGE_nano=y"
	"CONFIG_PACKAGE_htop=y"
	"CONFIG_PACKAGE_openssh-sftp-server=y"
)

echo "=== Verifying OpenWrt .config required symbols ==="
MISSING=0
for sym in "${REQUIRED_SYMBOLS[@]}"; do
	if grep -qx "${sym}" "${CONFIG_FILE}"; then
		echo "  [OK]   ${sym}"
	else
		echo "  [MISS] ${sym}" >&2
		MISSING=$((MISSING + 1))
	fi
done

if [ "${MISSING}" -gt 0 ]; then
	echo "ERROR: ${MISSING} required config symbol(s) were not enabled after 'make defconfig'." >&2
	echo "Diagnostic LUCI_LANG / zh-cn entries in .config:" >&2
	grep -E 'LUCI_LANG|zh-cn|nikki' "${CONFIG_FILE}" | head -n 30 >&2 || true
	echo "Aborting before full compilation to save build time." >&2
	exit 1
fi

echo "=== All ${#REQUIRED_SYMBOLS[@]} required symbols verified ==="
