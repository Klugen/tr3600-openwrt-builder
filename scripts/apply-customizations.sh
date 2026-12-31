#!/usr/bin/env bash
set -euo pipefail

OPENWRT_DIR="${1:-./openwrt}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${2:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
ENABLE_CCACHE="${ENABLE_CCACHE:-true}"

OPENWRT_DIR="$(cd "${OPENWRT_DIR}" && pwd)"
REPO_ROOT="$(cd "${REPO_ROOT}" && pwd)"

echo "=== [1/6] Verify Cudy TR3600 v1 target in OpenWrt source ==="
FILOGIC_MK="${OPENWRT_DIR}/target/linux/mediatek/image/filogic.mk"
if [ ! -f "${FILOGIC_MK}" ]; then
	echo "ERROR: ${FILOGIC_MK} not found." >&2
	exit 1
fi

if ! grep -q "define Device/cudy_tr3600-v1" "${FILOGIC_MK}"; then
	echo "ERROR: Target 'cudy_tr3600-v1' not found in ${FILOGIC_MK}." >&2
	echo "Candidate 'tr3600' lines in filogic.mk:" >&2
	grep -in "tr3600" "${FILOGIC_MK}" >&2 || echo "  (none)" >&2
	echo "Please verify that your chosen OpenWrt branch or PR (#24581 for main / #24596 for openwrt-25.12) includes Cudy TR3600 v1." >&2
	exit 1
fi
echo "OK: Found Device/cudy_tr3600-v1 in filogic.mk"

echo "=== [2/6] Apply dual-boot kernel patch (999-ubi-add-configurable-rootdev.patch) ==="
PATCH_SRC="${REPO_ROOT}/patches/kernel/999-ubi-add-configurable-rootdev.patch"
if [ ! -f "${PATCH_SRC}" ]; then
	echo "ERROR: Missing patch file ${PATCH_SRC}" >&2
	exit 1
fi

KVER="$(sed -n 's/^KERNEL_PATCHVER:=//p' "${OPENWRT_DIR}/target/linux/mediatek/Makefile" | head -n 1 | tr -d '[:space:]')"
PATCH_DIR=""
if [ -n "${KVER}" ] && [ -d "${OPENWRT_DIR}/target/linux/mediatek/patches-${KVER}" ]; then
	PATCH_DIR="${OPENWRT_DIR}/target/linux/mediatek/patches-${KVER}"
elif [ -d "${OPENWRT_DIR}/target/linux/mediatek/patches-6.12" ]; then
	PATCH_DIR="${OPENWRT_DIR}/target/linux/mediatek/patches-6.12"
else
	PATCH_DIR="$(find "${OPENWRT_DIR}/target/linux/mediatek" -maxdepth 1 -type d -name 'patches-6.*' | sort -V | tail -n 1)"
fi
if [ -z "${PATCH_DIR}" ] || [ ! -d "${PATCH_DIR}" ]; then
	echo "ERROR: Could not locate mediatek kernel patches directory (KERNEL_PATCHVER=${KVER:-unknown})." >&2
	exit 1
fi
echo "Detected KERNEL_PATCHVER=${KVER:-unknown}; using patch directory: ${PATCH_DIR}"

GENERIC_PATCH_DIR="${OPENWRT_DIR}/target/linux/generic/patches-${KVER:-6.12}"
CHECK_DIRS=("${PATCH_DIR}")
[ -d "${GENERIC_PATCH_DIR}" ] && CHECK_DIRS+=("${GENERIC_PATCH_DIR}")

HAS_ROOTFS_VOL=0
HAS_BOOT_PARAM=0
if grep -rq "rootfs_volume" "${CHECK_DIRS[@]}" 2>/dev/null; then
	HAS_ROOTFS_VOL=1
fi
if grep -rq "boot_param\.c" "${CHECK_DIRS[@]}" 2>/dev/null; then
	HAS_BOOT_PARAM=1
fi

if [ "${HAS_ROOTFS_VOL}" -eq 1 ] && [ "${HAS_BOOT_PARAM}" -eq 1 ]; then
	echo "INFO: Upstream OpenWrt already includes ubi.rootfs_volume and boot_param.c patches; skipping duplicate copy."
else
	cp -f "${PATCH_SRC}" "${PATCH_DIR}/999-ubi-add-configurable-rootdev.patch"
	echo "OK: Installed 999-ubi-add-configurable-rootdev.patch into ${PATCH_DIR}"
fi

echo "=== [3/6] Ensure dual-slot sysupgrade support in nand.sh ==="
NAND_SH="${OPENWRT_DIR}/package/base-files/files/lib/upgrade/nand.sh"
PLATFORM_SH="${OPENWRT_DIR}/target/linux/mediatek/filogic/base-files/lib/upgrade/platform.sh"

if grep -q "dual_boot.current_slot" "${NAND_SH}" 2>/dev/null || grep -q "dual_boot.current_slot" "${PLATFORM_SH}" 2>/dev/null; then
	echo "INFO: Upstream upgrade scripts already handle dual_boot.current_slot; skipping injection."
else
	python3 - "${NAND_SH}" <<'PYEOF'
import sys
from pathlib import Path

nand_path = Path(sys.argv[1])
text = nand_path.read_text(encoding="utf-8")

func_marker = "nand_upgrade_tar() {"
func_idx = text.find(func_marker)
if func_idx == -1:
    raise SystemExit("ERROR: Could not find nand_upgrade_tar() in nand.sh")

# Locate the end of nand_upgrade_tar() (next top-level closing brace)
end_idx = text.find("\n}\n", func_idx)
if end_idx == -1:
    raise SystemExit("ERROR: Could not locate end of nand_upgrade_tar() in nand.sh")

func_body = text[func_idx:end_idx + 3]

slot_select_hook = """
\tlocal dual_boot="$(cat /sys/module/boot_param/parameters/dual_boot 2>/dev/null)"
\tif [ "${dual_boot}" = "Y" ]; then
\t\tlocal upg_kern="$(cat /sys/module/boot_param/parameters/upgrade_kernel_part 2>/dev/null)"
\t\tlocal upg_root="$(cat /sys/module/boot_param/parameters/upgrade_rootfs_part 2>/dev/null)"
\t\t[ -n "${upg_kern}" ] && CI_KERNPART="${upg_kern}"
\t\t[ -n "${upg_root}" ] && CI_ROOTPART="${upg_root}"
\tfi
"""

slot_commit_hook = """
\tif [ "${dual_boot}" = "Y" ]; then
\t\tlocal upgrade_slot="$(cat /sys/module/boot_param/parameters/upgrade_image_slot 2>/dev/null)"
\t\t[ -z "${upgrade_slot}" ] && upgrade_slot="0"
\t\tmkdir -p /var/lock
\t\ttouch /var/lock/fw_printenv.lock
\t\tfw_setenv "dual_boot.current_slot" "${upgrade_slot}"
\t\tfw_setenv "dual_boot.slot_${upgrade_slot}_invalid" "0"
\tfi

\treturn 0"""

anchor_start = '\tlocal jffs2_markers="${CI_JFFS2_CLEAN_MARKERS:-0}"'
if anchor_start not in func_body:
    # Fallback to first line after tar_file/cmd locals
    anchor_start = '\tlocal cmd="${2:-cat}"'
if anchor_start not in func_body:
    raise SystemExit("ERROR: Could not find expected anchor inside nand_upgrade_tar()")

if "\treturn 0\n}" not in func_body:
    raise SystemExit("ERROR: Could not find 'return 0' at end of nand_upgrade_tar()")

patched_body = func_body.replace(anchor_start, anchor_start + "\n" + slot_select_hook, 1)
patched_body = patched_body.replace("\treturn 0\n}", slot_commit_hook + "\n}", 1)

new_text = text[:func_idx] + patched_body + text[end_idx + 3:]
nand_path.write_text(new_text, encoding="utf-8")
print("OK: Injected dual-slot upgrade hook into nand_upgrade_tar()")
PYEOF
	sh -n "${NAND_SH}"
	echo "OK: Verified syntax of patched nand.sh"
fi

echo "=== [3.5/6] Fix TR3600 v1 fan PWM pin in DTS (pwm1/Pin 7 -> pwm0/Pin 13) ==="
python3 - "${OPENWRT_DIR}/target/linux/mediatek/dts" <<'PYEOF'
import re
import sys
from pathlib import Path

dts_dir = Path(sys.argv[1])
tr3600_dts_files = sorted(dts_dir.glob("*cudy*tr3600*.dts"))
if not tr3600_dts_files:
    raise SystemExit(f"ERROR: No *cudy*tr3600*.dts found in {dts_dir}")

dts_path = tr3600_dts_files[0]
text = dts_path.read_text(encoding="utf-8")

# Discover exact pinctrl label for pwm-pins (pwm0 / Pin 13) across mt7987*.dtsi
pwm0_label = None
for dtsi in sorted(dts_dir.glob("mt7987*.dtsi")):
    content = dtsi.read_text(encoding="utf-8", errors="ignore")
    m = re.search(r"(\w+)\s*:\s*pwm-pins\s*\{", content)
    if m:
        pwm0_label = m.group(1)
        break
if not pwm0_label:
    pwm0_label = "pwm_pins"
print(f"Detected pwm0 pinctrl label: &{pwm0_label} (editing {dts_path.name})")

changed = False
if re.search(r"pwms\s*=\s*<&pwm\s+0\s+50000", text):
    print("INFO: DTS already uses <&pwm 0 50000 ...>; skipping pwms channel patch.")
else:
    new_text, count = re.subn(r"pwms\s*=\s*<&pwm\s+1\s+50000", "pwms = <&pwm 0 50000", text)
    if count == 0:
        raise SystemExit(f"ERROR: Could not find 'pwms = <&pwm 1 50000' in {dts_path}")
    text = new_text
    changed = True
    print(f"OK: Patched fan pwms channel 1 -> 0 ({count} occurrence)")

if re.search(rf"pinctrl-0\s*=\s*<&{re.escape(pwm0_label)}>", text):
    print(f"INFO: DTS already references <&{pwm0_label}>; skipping pinctrl patch.")
else:
    new_text, count = re.subn(r"pinctrl-0\s*=\s*<&pwm1_pins>", f"pinctrl-0 = <&{pwm0_label}>", text)
    if count == 0:
        # Also handle inline pwm1_pins reference in &pwm block
        new_text, count = re.subn(r"&pwm1_pins\b", f"&{pwm0_label}", text)
    if count == 0:
        raise SystemExit(f"ERROR: Could not find '&pwm1_pins' reference in {dts_path}")
    text = new_text
    changed = True
    print(f"OK: Patched pwm pinctrl &pwm1_pins -> &{pwm0_label} ({count} occurrence)")

if changed:
    dts_path.write_text(text, encoding="utf-8")
PYEOF

echo "=== [4/6] Configure feeds (Nikki / mihomo & Argon theme) ==="
FEEDS_CONF="${OPENWRT_DIR}/feeds.conf.default"
if ! grep -q "nikkinikki-org/OpenWrt-nikki" "${FEEDS_CONF}"; then
	echo "src-git nikki https://github.com/nikkinikki-org/OpenWrt-nikki.git;main" >> "${FEEDS_CONF}"
	echo "OK: Added nikki feed"
fi

pushd "${OPENWRT_DIR}" >/dev/null
./scripts/feeds update -a
./scripts/feeds install -a

ARGON_DIR="${OPENWRT_DIR}/package/luci-theme-argon"
rm -rf "${ARGON_DIR}"
git clone --depth 1 https://github.com/jerrykuku/luci-theme-argon.git "${ARGON_DIR}"
echo "OK: Cloned jerrykuku/luci-theme-argon into package/luci-theme-argon"

clone_pkg() {
	local url="$1"
	local name="$2"
	local dest="${OPENWRT_DIR}/package/${name}"
	rm -rf "${dest}"
	git clone --depth 1 "${url}" "${dest}"
	if ! find "${dest}" -maxdepth 2 -name Makefile -exec grep -q "BuildPackage" {} + 2>/dev/null; then
		echo "ERROR: Cloned ${url} into ${dest}, but no OpenWrt package Makefile was found." >&2
		exit 1
	fi
	echo "OK: Cloned ${url} into package/${name}"
}

clone_pkg "https://github.com/gSpotx2f/luci-app-temp-status.git" "luci-app-temp-status"
clone_pkg "https://github.com/zkcaryq/luci-app-fancontrol.git" "luci-app-fancontrol"

echo "=== [4.5/6] Patch luci-app-fancontrol for TR3600 (mdio_bus:01 & active-low pwm1_enable=2) ==="
FANCTL_BIN="$(find "${OPENWRT_DIR}/package/luci-app-fancontrol" -path '*/usr/bin/fancontrol' -type f | head -n 1)"
if [ -z "${FANCTL_BIN}" ] || [ ! -f "${FANCTL_BIN}" ]; then
	echo "ERROR: Could not find usr/bin/fancontrol inside package/luci-app-fancontrol" >&2
	exit 1
fi
python3 - "${FANCTL_BIN}" <<'PYEOF'
import sys
from pathlib import Path

p = Path(sys.argv[1])
text = p.read_text(encoding="utf-8")

# 1. Support TR3600 2.5G PHY hwmon name mdio_bus:01 (with mdio_bus:07 fallback)
old_eth = "\tpath=\"$(temp_path_by_hwmon_name 'mdio_bus:07')\""
new_eth = "\tpath=\"$(temp_path_by_hwmon_name 'mdio_bus:01')\"; [ -n \"$path\" ] || path=\"$(temp_path_by_hwmon_name 'mdio_bus:07')\""
if "mdio_bus:01" not in text:
    if old_eth not in text:
        raise SystemExit("ERROR: Could not find mdio_bus:07 sensor lookup in fancontrol")
    text = text.replace(old_eth, new_eth, 1)

# 2. Keep pwm1_enable=2 (pwm_enable_reg_enable) so Pin 13 (pwm0) actively drives 0 ns LOW when stopped
old_en = '\t[ -n "$path" ] && write_file "$path" 1 || true'
new_en = '\t[ -n "$path" ] && { write_file "$path" 2 || write_file "$path" 1 || true; }'
if old_en not in text:
    raise SystemExit("ERROR: Could not find pwm1_enable write in set_manual_control()")
text = text.replace(old_en, new_en, 1)

# 3. Ensure startup/off state immediately applies policy=user_space and pwm1_enable=2
old_off = '\t\tif is_uint "$current_pwm_percent" && [ "$current_pwm_percent" -gt 0 ]; then'
new_off = '\t\tif { is_uint "$current_pwm_percent" && [ "$current_pwm_percent" -gt 0 ]; } || [ "$(read_file "$(pwm_enable_path)")" != "2" ] || [ "$(read_file "$(thermal_policy_path)")" != "user_space" ]; then'
if old_off not in text:
    raise SystemExit("ERROR: Could not find off-state check in auto_once()")
text = text.replace(old_off, new_off, 1)

p.write_text(text, encoding="utf-8")
print("OK: Patched fancontrol for TR3600 (mdio_bus:01 + pwm1_enable=2)")
PYEOF
sh -n "${FANCTL_BIN}"
echo "OK: Verified syntax of patched ${FANCTL_BIN}"

echo "=== [5/6] Install custom rootfs overlay files ==="
rm -rf "${OPENWRT_DIR}/files"
mkdir -p "${OPENWRT_DIR}/files"
cp -a "${REPO_ROOT}/files/." "${OPENWRT_DIR}/files/"
chmod 0644 "${OPENWRT_DIR}/files/etc/fw_env.config"
chmod 0755 "${OPENWRT_DIR}/files/etc/uci-defaults/99-tr3600-custom"
echo "OK: Installed files/ overlay (fw_env.config, 99-tr3600-custom)"

echo "=== [6/6] Apply diffconfig and run make defconfig ==="
cp -f "${REPO_ROOT}/configs/tr3600-v1.config" "${OPENWRT_DIR}/.config"
if [ "${ENABLE_CCACHE}" != "true" ]; then
	sed -i.bak '/^CONFIG_CCACHE=/d' "${OPENWRT_DIR}/.config"
	rm -f "${OPENWRT_DIR}/.config.bak"
fi
make defconfig
popd >/dev/null

echo "=== Customizations applied successfully ==="
