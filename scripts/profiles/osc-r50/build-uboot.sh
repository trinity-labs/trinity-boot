#!/bin/sh
# Separate output: preserves the proven USB diagnostic build.
set -eu
base=${1:?Usage: build-uboot.sh prepared-source-directory output-directory}
dest=${2:?Output directory required}
export CROSS_COMPILE=aarch64-none-elf-
export BL31="$base/sources/rkbin/bin/rk35/rk3568_bl31_v1.46.elf"
export ROCKCHIP_TPL="$base/sources/rkbin/bin/rk35/rk3566_ddr_1056MHz_v1.26.bin"
out="$base/build-emmc-rollback"
cd "$base/sources/u-boot"
make O="$out" radxa-zero-3-rk3566_defconfig
recovery="setenv dfu_alt_info 'kernel ram 0x02000000 0x08000000;dtb ram 0x12000000 0x00100000;initramfs ram 0x20000000 0x10000000'; dfu 0 ram 0"
# U-Boot, not the build shell, must expand this address.
# shellcheck disable=SC2016
previous='sysboot mmc 0:1 any ${pxefile_addr_r} /extlinux/previous.conf'
boot="bootmeth order extlinux; setenv boot_targets mmc0; bootflow scan -lb; $previous; setenv boot_targets mmc1; bootflow scan -lb; $recovery"
alt="$previous; bootmeth order extlinux; setenv boot_targets mmc1; bootflow scan -lb; $recovery"
scripts/config --file "$out/.config" \
 --enable ROCKCHIP_MASKROM_IMAGE --enable CMD_DFU --enable DFU_RAM \
 --disable DFU_MMC --disable DFU_MTD --disable DFU_NAND --disable DFU_SF \
 --disable CMD_ROCKUSB --disable USB_FUNCTION_ROCKUSB --disable CMD_USB_MASS_STORAGE \
 --set-val BOOTDELAY 2 --set-str BOOTCOMMAND "$boot" \
 --enable BOOTCOUNT_LIMIT --enable BOOTCOUNT_FS --disable BOOTCOUNT_GENERIC \
 --enable WDT --enable WATCHDOG --enable WATCHDOG_AUTOSTART --enable DESIGNWARE_WATCHDOG \
 --set-val WATCHDOG_TIMEOUT_MSECS 60000 --enable CMD_WDT \
 --enable CMD_SYSBOOT --enable FAT_WRITE --set-val SYS_BOOTCOUNT_ADDR 0x00b00000 \
 --set-str SYS_BOOTCOUNT_FS_INTERFACE mmc --set-str SYS_BOOTCOUNT_FS_DEVPART 0:1 \
 --set-str SYS_BOOTCOUNT_FS_NAME /boot/failures \
 --set-val BOOTCOUNT_BOOTLIMIT 2 --set-str BOOTCOUNT_ALTBOOTCMD "$alt"
make O="$out" olddefconfig
make O="$out" -j4
mkdir -p "$dest"
cp "$out/u-boot-rockchip.bin" "$dest/"
cp "$out/.config" "$dest/u-boot-rollback.config"
