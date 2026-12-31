#!/usr/bin/env python3
"""
Post-build binary verification gate for Cudy TR3600 v1 OpenWrt sysupgrade firmware.

Verifies that:
1. The sysupgrade tar contains board 'cudy_tr3600-v1', kernel FIT image, and SquashFS rootfs.
2. The decompressed Linux kernel binary inside the FIT image contains all symbols
   introduced by 999-ubi-add-configurable-rootdev.patch (ubi.rootfs_volume + boot_param.*).
3. The SquashFS rootfs contains /etc/fw_env.config (/dev/ubi0_0), dual-boot nand.sh hook,
   99-tr3600-custom first-boot script, and Nikki (mihomo) packages.
"""

import argparse
import io
import lzma
import os
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import zlib
from pathlib import Path

FDT_MAGIC = 0xD00DFEED
FDT_BEGIN_NODE = 0x00000001
FDT_END_NODE = 0x00000002
FDT_PROP = 0x00000003
FDT_NOP = 0x00000004
FDT_END = 0x00000009

REQUIRED_KERNEL_SYMBOLS = [
    b"rootfs_volume",
    b"no_default_rootdev",
    b"boot_param",
    b"dual_boot",
    b"boot_image_slot",
    b"upgrade_image_slot",
    b"upgrade_kernel_part",
    b"upgrade_rootfs_part",
    b"boot_kernel_part",
    b"boot_rootfs_part",
    b"env_part",
    b"rootfs_data_part",
    b"reset_boot_count",
]


def align4(val: int) -> int:
    return (val + 3) & ~3


def extract_fit_payloads(fit_bytes: bytes) -> tuple[bytes, str, bytes | None]:
    """Parse FDT FIT image and return (kernel_data, compression_type, fdt_data)."""
    if len(fit_bytes) < 40:
        raise ValueError("Kernel FIT image is too small")

    magic, totalsize, off_dt_struct, off_dt_strings = struct.unpack(">IIII", fit_bytes[:16])
    if magic != FDT_MAGIC:
        raise ValueError(f"Kernel image is not a valid FDT/FIT image (magic=0x{magic:08x})")

    pos = off_dt_struct
    node_stack: list[str] = []
    kernel_data: bytes | None = None
    kernel_comp: str = "none"
    fdt_data: bytes | None = None

    while pos < len(fit_bytes):
        (token,) = struct.unpack(">I", fit_bytes[pos : pos + 4])
        pos += 4

        if token == FDT_BEGIN_NODE:
            end_name = fit_bytes.index(b"\x00", pos)
            name = fit_bytes[pos:end_name].decode("ascii", errors="replace")
            pos = align4(end_name + 1)
            node_stack.append(name)
        elif token == FDT_END_NODE:
            if node_stack:
                node_stack.pop()
        elif token == FDT_PROP:
            prop_len, nameoff = struct.unpack(">II", fit_bytes[pos : pos + 8])
            pos += 8
            prop_val = fit_bytes[pos : pos + prop_len]
            pos = align4(pos + prop_len)

            str_end = fit_bytes.index(b"\x00", off_dt_strings + nameoff)
            prop_name = fit_bytes[off_dt_strings + nameoff : str_end].decode("ascii", errors="replace")

            # Match /images/kernel-1 and /images/fdt-1
            if len(node_stack) >= 3 and node_stack[1] == "images":
                if node_stack[2].startswith("kernel"):
                    if prop_name == "data":
                        kernel_data = prop_val
                    elif prop_name == "compression":
                        kernel_comp = prop_val.rstrip(b"\x00").decode("ascii", errors="replace")
                elif node_stack[2].startswith("fdt") and prop_name == "data":
                    fdt_data = prop_val
        elif token == FDT_NOP:
            continue
        elif token == FDT_END:
            break
        else:
            raise ValueError(f"Unexpected FDT token 0x{token:08x} at offset 0x{pos - 4:x}")

    if kernel_data is None:
        raise ValueError("Could not find /images/kernel* data property in FIT image")

    return kernel_data, kernel_comp, fdt_data


def verify_dtb_fan_pwm0(fdt_bytes: bytes | None) -> list[str]:
    """Verify compiled DTB binds /pwm-fan to PWM channel 0 (Pin 13 / pwm0)."""
    errors: list[str] = []
    if not fdt_bytes or len(fdt_bytes) < 40:
        return ["Missing or invalid /images/fdt-1 DTB inside kernel FIT"]

    magic, _, off_dt_struct, off_dt_strings = struct.unpack(">IIII", fdt_bytes[:16])
    if magic != FDT_MAGIC:
        return [f"Invalid DTB magic 0x{magic:08x}"]

    pos = off_dt_struct
    node_stack: list[str] = []
    fan_pwms: bytes | None = None

    while pos < len(fdt_bytes):
        (token,) = struct.unpack(">I", fdt_bytes[pos : pos + 4])
        pos += 4
        if token == FDT_BEGIN_NODE:
            end_name = fdt_bytes.index(b"\x00", pos)
            name = fdt_bytes[pos:end_name].decode("ascii", errors="replace")
            pos = align4(end_name + 1)
            node_stack.append(name)
        elif token == FDT_END_NODE:
            if node_stack:
                node_stack.pop()
        elif token == FDT_PROP:
            prop_len, nameoff = struct.unpack(">II", fdt_bytes[pos : pos + 8])
            pos += 8
            prop_val = fdt_bytes[pos : pos + prop_len]
            pos = align4(pos + prop_len)
            str_end = fdt_bytes.index(b"\x00", off_dt_strings + nameoff)
            prop_name = fdt_bytes[off_dt_strings + nameoff : str_end].decode("ascii", errors="replace")
            if len(node_stack) == 2 and node_stack[1] == "pwm-fan" and prop_name == "pwms":
                fan_pwms = prop_val
        elif token == FDT_NOP:
            continue
        elif token == FDT_END:
            break

    if not fan_pwms or len(fan_pwms) < 12:
        return ["Could not find /pwm-fan/pwms property in compiled DTB"]

    cells = struct.unpack(f">{len(fan_pwms) // 4}I", fan_pwms)
    pwm_channel = cells[1]
    if pwm_channel == 0:
        print(f"  [OK]   DTB /pwm-fan uses PWM channel 0 (Pin 13 / pwm0), period={cells[2]} ns")
    else:
        print(f"  [FAIL] DTB /pwm-fan uses PWM channel {pwm_channel} (expected 0 / Pin 13)", file=sys.stderr)
        errors.append(f"DTB /pwm-fan uses wrong PWM channel {pwm_channel} (expected 0 / Pin 13)")
    return errors


def decompress_kernel(data: bytes, compression: str) -> bytes:
    comp = compression.lower()
    if comp == "none" or not comp:
        return data
    if comp == "lzma":
        return lzma.LZMADecompressor(format=lzma.FORMAT_ALONE).decompress(data)
    if comp == "xz":
        return lzma.LZMADecompressor(format=lzma.FORMAT_XZ).decompress(data)
    if comp == "gzip":
        return zlib.decompress(data, 16 + zlib.MAX_WBITS)
    raise ValueError(f"Unsupported kernel compression: {compression}")


def open_sysupgrade_tar(firmware_bytes: bytes) -> tarfile.TarFile:
    """Open standard OpenWrt sysupgrade tar or Cudy-wrapped image containing a tar."""
    try:
        return tarfile.open(fileobj=io.BytesIO(firmware_bytes), mode="r:*")
    except tarfile.ReadError:
        ustar_pos = firmware_bytes.find(b"ustar")
        if ustar_pos < 257:
            raise ValueError("File is neither a standard tar archive nor a wrapped sysupgrade tar")
        return tarfile.open(fileobj=io.BytesIO(firmware_bytes[ustar_pos - 257 :]), mode="r:")


def verify_rootfs(root_bytes: bytes, intermediate_mode: bool) -> list[str]:
    errors: list[str] = []
    unsquashfs = shutil.which("unsquashfs")

    if unsquashfs:
        with tempfile.TemporaryDirectory() as tmpdir:
            sq_path = Path(tmpdir) / "root.squashfs"
            sq_path.write_bytes(root_bytes)

            listing = subprocess.check_output(
                [unsquashfs, "-lc", "-d", "", str(sq_path)], text=True, stderr=subprocess.PIPE
            )
            files_set = {
                line.strip().removeprefix("squashfs-root").lstrip("/")
                for line in listing.splitlines()
                if line.strip()
            }

            def check_file(path: str, required: bool = True) -> bool:
                rel = path.lstrip("/")
                present = rel in files_set
                status = "OK" if present else ("FAIL" if required else "SKIP")
                print(f"  [{status}] rootfs file: /{rel}")
                if required and not present:
                    errors.append(f"Missing required rootfs file: /{rel}")
                return present

            if check_file("/etc/fw_env.config"):
                fw_env = subprocess.check_output(
                    [unsquashfs, "-cat", str(sq_path), "etc/fw_env.config"],
                    text=True,
                    stderr=subprocess.PIPE,
                )
                if "/dev/ubi0_0" in fw_env:
                    print(f"  [OK]   /etc/fw_env.config -> {fw_env.strip()}")
                else:
                    errors.append(f"Unexpected /etc/fw_env.config content: {fw_env.strip()}")

            if check_file("/lib/upgrade/nand.sh"):
                nand_sh = subprocess.check_output(
                    [unsquashfs, "-cat", str(sq_path), "lib/upgrade/nand.sh"],
                    text=True,
                    stderr=subprocess.PIPE,
                )
                if "dual_boot.current_slot" in nand_sh:
                    print("  [OK]   /lib/upgrade/nand.sh contains dual_boot.current_slot hook")
                else:
                    errors.append("/lib/upgrade/nand.sh missing dual_boot.current_slot hook")

            if not intermediate_mode:
                check_file("/etc/uci-defaults/99-tr3600-custom")
                check_file("/usr/bin/mihomo")
                if any("nikki" in f for f in files_set):
                    print("  [OK]   Nikki / luci-app-nikki files present in rootfs")
                else:
                    errors.append("Missing Nikki / luci-app-nikki files in rootfs")
                if any("temp-status" in f for f in files_set):
                    print("  [OK]   luci-app-temp-status files present in rootfs")
                else:
                    errors.append("Missing luci-app-temp-status files in rootfs")
                if check_file("/usr/bin/fancontrol"):
                    fanctl = subprocess.check_output(
                        [unsquashfs, "-cat", str(sq_path), "usr/bin/fancontrol"],
                        text=True,
                        stderr=subprocess.PIPE,
                    )
                    if "mdio_bus:01" in fanctl:
                        print("  [OK]   /usr/bin/fancontrol patched for TR3600 mdio_bus:01 sensor")
                    else:
                        errors.append("/usr/bin/fancontrol missing TR3600 mdio_bus:01 sensor patch")
                    if 'write_file "$path" 2' in fanctl:
                        print("  [OK]   /usr/bin/fancontrol patched for active-low pwm1_enable=2")
                    else:
                        errors.append("/usr/bin/fancontrol missing pwm1_enable=2 patch")
    else:
        print("  [INFO] unsquashfs not available; running compressed XZ stream scan fallback")
        corpus = bytearray()
        idx = 0
        while True:
            idx = root_bytes.find(b"\xfd7zXZ\x00", idx)
            if idx == -1:
                break
            try:
                corpus.extend(lzma.LZMADecompressor().decompress(root_bytes[idx : idx + 262144]))
            except Exception:
                pass
            idx += 6

        required_markers = [b"/dev/ubi0_0 0 0x80000 0x80000 1", b"dual_boot.current_slot"]
        if not intermediate_mode:
            required_markers.extend(
                [b"192.168.6.1", b"Asia/Taipei", b"nikki", b"temp-status", b"fancontrol", b"mdio_bus:01"]
            )

        for marker in required_markers:
            if marker in corpus:
                print(f"  [OK]   rootfs marker found: {marker.decode('utf-8', errors='replace')}")
            else:
                errors.append(f"Missing rootfs marker: {marker.decode('utf-8', errors='replace')}")

    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description="Verify compiled Cudy TR3600 v1 sysupgrade firmware.")
    parser.add_argument("firmware", type=Path, help="Path to sysupgrade.bin firmware image")
    parser.add_argument(
        "--intermediate",
        action="store_true",
        help="Verify Cudy intermediate firmware (skip custom uci-defaults and Nikki checks)",
    )
    args = parser.parse_args()

    if not args.firmware.is_file():
        print(f"ERROR: Firmware file not found: {args.firmware}", file=sys.stderr)
        return 1

    fw_bytes = args.firmware.read_bytes()
    print(f"=== Verifying firmware: {args.firmware.name} ({len(fw_bytes) / (1024 * 1024):.2f} MiB) ===")

    errors: list[str] = []

    with open_sysupgrade_tar(fw_bytes) as tf:
        names = tf.getnames()
        board_dirs = [n.split("/")[0] for n in names if n.startswith("sysupgrade-")]
        if not board_dirs:
            print("ERROR: No sysupgrade-* directory found inside archive", file=sys.stderr)
            return 1
        board_dir = board_dirs[0]
        print(f"  [OK]   Archive board dir: {board_dir}")

        ctrl = tf.extractfile(f"{board_dir}/CONTROL").read().decode("utf-8", errors="replace").strip()
        print(f"  [OK]   CONTROL: {ctrl}")
        if "cudy_tr3600-v1" not in ctrl:
            errors.append(f"Unexpected CONTROL board identifier: {ctrl}")

        kernel_fit = tf.extractfile(f"{board_dir}/kernel").read()
        root_sqfs = tf.extractfile(f"{board_dir}/root").read()

    kern_mib = len(kernel_fit) / (1024 * 1024)
    root_mib = len(root_sqfs) / (1024 * 1024)
    print(f"  [INFO] Kernel FIT size : {kern_mib:.2f} MiB ({len(kernel_fit)} bytes)")
    print(f"  [INFO] RootFS size     : {root_mib:.2f} MiB ({len(root_sqfs)} bytes)")
    if root_mib > 29.0:
        print(f"  [WARN] RootFS size ({root_mib:.2f} MiB) exceeds default 29.5 MiB slot volume; UBI will dynamically resize if free LEBs allow.")

    print("=== Checking 999-ubi-add-configurable-rootdev.patch symbols in kernel binary ===")
    kdata, kcomp, fdt_data = extract_fit_payloads(kernel_fit)
    decompressed_kernel = decompress_kernel(kdata, kcomp)
    print(f"  [OK]   Decompressed kernel ({kcomp}): {len(decompressed_kernel) / (1024 * 1024):.2f} MiB")

    for sym in REQUIRED_KERNEL_SYMBOLS:
        if sym in decompressed_kernel:
            print(f"  [OK]   kernel symbol: {sym.decode()}")
        else:
            print(f"  [FAIL] kernel symbol missing: {sym.decode()}", file=sys.stderr)
            errors.append(f"Missing kernel patch symbol: {sym.decode()}")

    if not args.intermediate:
        print("=== Checking compiled DTB /pwm-fan hardware channel ===")
        errors.extend(verify_dtb_fan_pwm0(fdt_data))

    print("=== Checking rootfs dual-boot & customization markers ===")
    errors.extend(verify_rootfs(root_sqfs, intermediate_mode=args.intermediate))

    if errors:
        print("\nVERIFICATION FAILED:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print("\n=== ALL FIRMWARE BINARY CHECKS PASSED ===")
    return 0


if __name__ == "__main__":
    sys.exit(main())
