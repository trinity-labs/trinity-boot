#!/bin/sh
set -eu
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
umask 022
cd /mnt/DATA-LABS/trinity-kernel/osc-r50
exec 9>prepare.lock
flock -n 9 || exit 0
base=$PWD
repo=https://dl-cdn.alpinelinux.org/alpine/v3.25/main
arm_apk() {
    apk --arch aarch64 --keys-dir /usr/share/apk/keys/aarch64 --repositories-file /dev/null --no-cache -X "$repo" "$@"
}
arm_apk list --available linux-lts >index.txt
v=$(sed -n 's/^linux-lts-\([0-9.]*-r[0-9]*\) aarch64 .*/\1/p' index.txt)
echo "$v" | grep -Eq '^7\.3\.[0-9]+-r[0-9]+$'
k=$(echo "$v" | sed 's/-r/-/')-lts
test ! -d "kernel-$k-r1" || exit 0
work=$(mktemp -d "$base/build.XXXXXX")
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir arm init
arm_apk fetch "linux-lts=$v" "linux-lts-dev=$v"
for f in ./*.apk; do
    apk --keys-dir /usr/share/apk/keys/aarch64 extract --destination arm "$f"
done
test -d "arm/lib/modules/$k"
cmp arm/boot/dtbs-lts/rockchip/rk3566-radxa-zero-3w.dtb "$base/toolchain/base.dtb"
cp -a "$base/toolchain/host" host
cat >host/build <<'BUILD'
set -e
cd /k
export ARCH=arm64 CROSS_COMPILE=aarch64-none-elf-
gcc -O2 -Iscripts/include scripts/basic/fixdep.c -o scripts/basic/fixdep
gcc -O2 -Iscripts/include -Iscripts/include scripts/mod/{modpost,file2alias,sumversion,symsearch}.c -o scripts/mod/modpost
gcc -O2 -Iscripts/include scripts/genksyms/{genksyms,lex.lex,parse.tab}.c -o scripts/genksyms/genksyms
g++ "-DPLUGIN_VERSION=\"$1\"" -shared -fPIC -fno-rtti -I$(aarch64-none-elf-gcc -print-file-name=plugin)/include scripts/gcc-plugins/latent_entropy_plugin.c -o scripts/gcc-plugins/latent_entropy_plugin.so
for dir in /usb-network /aic8800; do
make -j3 M=$dir modules
done
BUILD
cp -a "$base/toolchain/aic8800" "$base/toolchain/usb-network" host/
cp -a "arm/usr/src/linux-headers-$k" host/k
chroot host /bin/bash /build "${v%-r*}"
gzip -dc ../source/initramfs-alpine-data >boot.cpio
(cd init && cpio -idmu <../boot.cpio)
unsquashfs -no-progress -processors 2 -d squash ../source/modloop-lts
old=7.3.10-0-lts
mkdir -p prepared
python3 - <<'PY'
import zlib,pathlib
d=pathlib.Path('arm/boot/vmlinuz-lts').read_bytes()
raw=zlib.decompress(d[d.index(b'\x1f\x8b\x08'):],31)
assert raw[56:60]==b'ARM\x64'
pathlib.Path('prepared/Image').write_bytes(raw)
PY
cp ../source/osc-r50.dtb prepared/
mkdir -p host/extra
cp host/usb-network/*.ko host/aic8800/*/*.ko host/extra/
chroot host /bin/sh -c 'aarch64-none-elf-strip --strip-debug /extra/*.ko'
mkdir -p full/lib/modules
cp -a arm/lib/modules/$k full/lib/modules/
rm -f full/lib/modules/$k/build full/lib/modules/$k/vmlinuz
cp -a host/extra full/lib/modules/$k/
depmod -b full -e -E host/k/Module.symvers "$k" 2>symbols.log
if grep '/extra/' symbols.log; then exit 1; fi
mv init/usr/lib/modules/$old old-init
python3 - <<'PY'
from pathlib import Path
import shutil
base, = Path("full/lib/modules").iterdir()
dest=Path("init/usr/lib/modules")/base.name
for f in Path("old-init").rglob("*"):
 if f.is_file() and (".ko" in f.name or f.name in ["modules.order","modules.builtin","modules.builtin.modinfo"]):
  p=f.relative_to("old-init")
  (dest/p).parent.mkdir(exist_ok=True,parents=True)
  shutil.copy2(base/p,dest/p)
PY
depmod -b init "$k"
(cd init && find . -print0 | cpio -0 -o -H newc > ../boot.cpio)
gzip -6c boot.cpio >prepared/initramfs-alpine-data
mv squash/modules/firmware full/lib/modules/
mksquashfs full/lib prepared/modloop-lts -processors 2 -noappend -no-progress -comp xz
update-kernel.sh --arch aarch64 build --from-boot prepared --output signed --kernel "$k" --alpine 3.25.1 --revision 1 --signing-key /root/.config/trinity-boot/osc-boot.key
mv signed "../kernel-$k-r1"
echo "Ready for OSC hardware validation: $k"

