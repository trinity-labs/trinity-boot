#!/usr/bin/env python3
"""Signed OSC ARM boot releases. No partitioning, firmware flashing or auto reboot."""
import argparse
import contextlib
import fcntl
import gzip
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
import urllib.error

REPO = "trinity-labs/trinity-boot"
PREFIX = "kernel-osc-r50-aarch64-"
FILES = ("Image", "initramfs-alpine-data", "modloop-lts", "osc-r50.dtb")
BOOT = Path("/media/OSC-BOOT")
ROOT = Path("/media/OSC-ROOT")
STATE = Path("/var/lib/trinity/osc-boot")
KEY = Path("/etc/trinity/osc-boot.pub")
APPEND = ("console=ttyS2,1500000n8 autodetect_serial=no "
          "earlycon=uart8250,mmio32,0xfe660000 panic=10 watchdog.open_timeout=120 "
          "modules=dw_wdt,sdhci-of-dwcmshc,mmc_block,xfs,vfat,loop,squashfs "
          "rootflags=size=70% loglevel=4")


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def run(*args, **kwargs):
    return subprocess.run([str(x) for x in args], check=True, **kwargs)


def sha(path):
    with Path(path).open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def atomic(path, data, mode=0o600):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".new")
    require(not tmp.is_symlink() and not path.is_symlink(), "Symlink destination refused")
    with tmp.open("wb") as f:
        os.chmod(tmp, mode)
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    fd = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write_json(path, data):
    atomic(path, (json.dumps(data, sort_keys=True, indent=2) + "\n").encode())


def manifest(directory, key=KEY):
    directory = Path(directory)
    raw = directory / "manifest.json"
    require(raw.stat().st_size < 32768, "Oversize manifest")
    run("openssl", "pkeyutl", "-verify", "-pubin", "-inkey", key,
        "-rawin", "-in", raw, "-sigfile", directory / "manifest.sig",
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    data = json.loads(raw.read_text())
    require(data["schema"] == 1 and data["arch"] == "aarch64"
            and data["board"] == "radxa,zero-3w", "Wrong architecture/board/schema")
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+-[0-9]+-lts", data["kernel"]), "Invalid kernel")
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", data["alpine"]), "Invalid Alpine version")
    require(type(data["revision"]) is int and data["revision"] > 0, "Invalid revision")
    require(data["tag"] == PREFIX + data["kernel"] + "-r" + str(data["revision"]), "Invalid release tag")
    require(set(data["files"]) == set(FILES), "Unexpected/missing boot files")
    for spec in data["files"].values():
        require(type(spec["size"]) is int and 0 < spec["size"] < 256 * 1024**2, "Invalid size")
        require(re.fullmatch("[0-9a-f]{64}", spec["sha256"]), "Invalid checksum")
    return data


def verify_files(directory, data):
    for name in FILES:
        p = Path(directory) / name
        require(p.is_file() and not p.is_symlink(), f"Missing or symlink: {name}")
        require(p.stat().st_size == data["files"][name]["size"]
                and sha(p) == data["files"][name]["sha256"], f"Corrupt artifact: {name}")


def cpio_files(path):
    # Parse the native mkinitfs newc archive without extracting privileged paths.
    data = gzip.decompress(Path(path).read_bytes())
    require(len(data) < 256 * 1024**2, "Oversize initramfs")
    pos, result = 0, {}
    while pos + 110 <= len(data):
        h = data[pos:pos + 110]
        require(h[:6] in (b"070701", b"070702"), "Unsupported initramfs archive")
        size, namesize = int(h[54:62], 16), int(h[94:102], 16)
        pos += 110
        name = data[pos:pos + namesize - 1].decode()
        pos = (pos + namesize + 3) & ~3
        if name == "TRAILER!!!":
            break
        result[name.removeprefix("./")] = data[pos:pos + size]
        pos = (pos + size + 3) & ~3
    return result


def audit_build(source, kernel):
    image = (source / "Image").read_bytes()
    require(image[56:60] == b"ARM\x64", "Not a raw ARM64 Linux Image")
    require(b'Linux version ' + kernel.encode() + b' ' in image, 'Kernel Image version mismatch')
    dtb = source / "osc-r50.dtb"
    require(dtb.read_bytes()[:4] == b"\xd0\x0d\xfe\xed", "Not a device tree")
    require(b"radxa,zero-3w\0" in dtb.read_bytes(), "Wrong device tree board")
    init = cpio_files(source / "initramfs-alpine-data")
    require("init" in init and b"apkovl" in init["init"] and b".boot_repository" in init["init"],
            "Native Alpine data-disk discovery missing")
    require(not any(x in init for x in ("init.alpine", "boot-validation.img")), "Diagnostic initramfs refused")
    for name in ("xfs", "mmc_block", "sdhci-of-dwcmshc", "dw_wdt", "squashfs", "vfat"):
        require(any(f"/{name}.ko" in p and f"/{kernel}/" in p for p in init), f"Initramfs lacks {name}/{kernel}")
    with tempfile.TemporaryDirectory(prefix="osc-modloop-") as temp:
        run("unsquashfs", "-no-progress", "-processors", "1", "-d", Path(temp) / "root",
            source / "modloop-lts", stdout=subprocess.DEVNULL)
        modules = Path(temp) / "root/modules" / kernel
        require((modules / "modules.dep").is_file(), "modloop kernel mismatch")
        for name in ("aic8800_bsp", "aic8800_fdrv", "aic8800_btlpm", "u_ether", "usb_f_ecm"):
            matches = list(modules.rglob(name + ".ko*"))
            require(len(matches) == 1, f"Missing/ambiguous driver {name}")
            raw = matches[0].read_bytes()
            if matches[0].suffix == ".gz":
                raw = gzip.decompress(raw)
            require(b"vermagic=" + kernel.encode() + b" " in raw, f"Driver ABI mismatch: {name}")
        require(any((Path(temp) / "root/modules/firmware").rglob("fmacfw*.bin")), "Radio firmware missing")


def build(args):
    source, dest = Path(args.from_boot), Path(args.output)
    require(not dest.exists(), "Output exists; releases are immutable")
    audit_build(source, args.kernel)
    dest.mkdir(parents=True)
    for name in FILES:
        shutil.copyfile(source / name, dest / name)
    data = dict(schema=1, arch="aarch64", board="radxa,zero-3w", kernel=args.kernel,
                alpine=args.alpine, revision=args.revision,
                tag=PREFIX + args.kernel + "-r" + str(args.revision),
                files={n: dict(size=(dest / n).stat().st_size, sha256=sha(dest / n)) for n in FILES})
    write_json(dest / "manifest.json", data)
    run("openssl", "pkeyutl", "-sign", "-inkey", args.signing_key, "-rawin",
        "-in", dest / "manifest.json", "-out", dest / "manifest.sig")
    print(json.dumps({"status": "built", "tag": data["tag"], "output": str(dest)}))


def mounts():
    return {p[1]: (p[0], p[2], p[3].split(","))
            for line in Path("/proc/mounts").read_text().splitlines() if (p := line.split())}


def host_check():
    require(os.geteuid() == 0 and platform.machine() == "aarch64", "OSC ARM root required")
    require(b"radxa,zero-3w\0" in Path("/proc/device-tree/compatible").read_bytes(), "Wrong hardware")
    m = mounts()
    for path, fs in ((BOOT, "vfat"), (ROOT, "xfs"), (Path("/media/OSC-DATA"), "xfs"), (Path("/"), "tmpfs")):
        require(str(path) in m and m[str(path)][1] == fs, f"Data-disk mount missing: {path}")
    require((BOOT / "apks/aarch64/APKINDEX.tar.gz").is_file(), "Native boot APK repository missing")
    require((BOOT / "apks/.boot_repository").is_file(), "Native boot marker missing")
    require((ROOT / "OSC-R50.apkovl.tar.gz").is_file(), "LBU archive missing")


@contextlib.contextmanager
def writable(path):
    ro = "ro" in mounts()[str(path)][2]
    if ro:
        run("mount", "-o", "remount,rw", path)
    try:
        yield
        os.sync()
    finally:
        if ro:
            run("mount", "-o", "remount,ro", path)


def status(state, **extra):
    result = dict(state=state, time=int(time.time()), **extra)
    write_json(STATE / "status.json", result)
    print(json.dumps(result), flush=True)


def fetch(url, dest, limit, expected=None):
    dest = Path(dest)
    if expected and dest.is_file() and dest.stat().st_size == limit and sha(dest) == expected:
        return
    require(url.startswith("https://"), "HTTPS required")
    temp = dest.with_name(dest.name + ".part")
    dest.parent.mkdir(parents=True, exist_ok=True)
    # Partial file is never accepted. Retry on the next invocation, no busy loop.
    req = urllib.request.Request(url, headers={"User-Agent": "TRINITY-OSC-Boot/1"})
    with urllib.request.urlopen(req, timeout=30) as reply, temp.open("wb") as f:
        require(reply.url.startswith("https://"), "Insecure redirect")
        count = 0
        while chunk := reply.read(1024 * 1024):
            count += len(chunk)
            require(count <= limit, "Download exceeds permitted size")
            f.write(chunk)
        f.flush()
        os.fsync(f.fileno())
    if expected:
        require(count == limit and sha(temp) == expected, "Download checksum mismatch")
    os.replace(temp, dest)


def remote_bundle():
    # Xen releases contain thousands of APK assets. Ask only for OSC tag refs,
    # then fetch the small metadata record of the selected ARM release.
    index = STATE / "tags.json"
    fetch(f"https://api.github.com/repos/{REPO}/git/matching-refs/tags/{PREFIX}", index, 1024**2)
    tags = []
    for ref in json.loads(index.read_text()):
        tag = ref['ref'].removeprefix('refs/tags/')
        match = re.fullmatch(re.escape(PREFIX) + r"([0-9]+)\.([0-9]+)\.([0-9]+)-([0-9]+)-lts-r([0-9]+)", tag)
        if match:
            tags.append((tuple(map(int, match.groups())), tag))
    require(tags, "No OSC ARM release tag")
    for _, tag in sorted(tags, reverse=True):
        directory = STATE / "downloads" / tag
        release_file = directory / 'release.json'
        try:
            fetch(f'https://api.github.com/repos/{REPO}/releases/tags/{tag}', release_file, 65536)
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                continue  # A tag can exist before its release is published.
            raise
        release = json.loads(release_file.read_text())
        if release['draft'] or release['prerelease']:
            continue
        require(release['tag_name'] == tag, 'Release/tag mismatch')
        url = f"https://github.com/{REPO}/releases/download/{tag}/"
        fetch(url + "manifest.json", directory / "manifest.json", 32768)
        fetch(url + "manifest.sig", directory / "manifest.sig", 256)
        data = manifest(directory)
        require(data["tag"] == tag, "Release/manifest mismatch")
        if data["alpine"] != Path("/etc/alpine-release").read_text().strip():
            continue
        for name, spec in data["files"].items():
            fetch(url + name, directory / name, spec["size"], spec["sha256"])
        return directory, data
    raise RuntimeError("No release compatible with the installed Alpine version")


def selected_files():
    text = (BOOT / "extlinux/extlinux.conf").read_text()
    return config_files(text)


def config_files(text):
    # Resolve only the DEFAULT entry, never accidentally attest a recovery entry.
    default = re.search(r"(?mi)^DEFAULT\s+(\S+)", text)
    require(default, "No default boot entry")
    entry = None
    for section in re.split(r"(?mi)^LABEL\s+", text)[1:]:
        if section.splitlines()[0].strip() == default[1]:
            entry = section
            break
    require(entry, "Default boot entry missing")
    paths = {}
    for name, directive in (("Image", "LINUX"), ("initramfs-alpine-data", "INITRD"), ("osc-r50.dtb", "FDT")):
        match = re.search(r"(?mi)^\s*" + directive + r"\s+(\S+)", entry)
        require(match, f"Missing {directive}")
        paths[name] = BOOT / match[1].lstrip("/")
    modloop = re.search(r"\bmodloop=(\S+)", entry)
    require(modloop, "Missing modloop boot argument")
    paths["modloop-lts"] = BOOT / modloop[1].lstrip("/")
    for path in paths.values():
        require(path.resolve().is_relative_to(BOOT.resolve()), "Boot path outside BOOT")
    return paths


def attest(directory):
    data = manifest(directory)
    verify_files(directory, data)
    require(platform.release() == data["kernel"], "Running kernel mismatch")
    paths = selected_files()
    actual_modloop = next((x.split('=', 1)[1] for x in Path('/proc/cmdline').read_text().split()
                           if x.startswith('modloop=')), None)
    require(actual_modloop == '/' + paths['modloop-lts'].relative_to(BOOT).as_posix(),
            'Running modloop is not the selected generation')
    for name in FILES:
        require(sha(paths[name]) == data["files"][name]["sha256"], f"Selected boot file differs: {name}")
    require(Path("/sys/class/net/wlan0").exists(), "Wi-Fi interface missing")
    require(Path("/sys/class/bluetooth/hci0").exists(), "Bluetooth controller missing")
    run("sshd", "-t")
    require(Path("/etc/alpine-release").read_text().strip() == data["alpine"], "Alpine mismatch")
    return dict(tag=data["tag"], manifest_sha256=sha(Path(directory) / "manifest.json"),
                kernel=platform.release(), boot_id=Path("/proc/sys/kernel/random/boot_id").read_text().strip(),
                time=int(time.time()), checks=["data-disk", "boot-files", "kernel", "wlan0", "hci0", "sshd"])


def bootloader_check():
    bootloader = json.loads(Path('/etc/trinity/osc-bootloader.json').read_text())
    require(bootloader['recovery'] == 'emmc-previous-v1', 'eMMC automatic fallback is required')
    with open('/dev/mmcblk0', 'rb') as device:
        device.seek(32768)
        require(hashlib.sha256(device.read(bootloader['size'])).hexdigest() == bootloader['sha256'],
                'Installed U-Boot differs from validated fallback build')


def apply(directory, data):
    require(not (STATE / "pending.json").exists(), "An update is pending reboot/validation; validate or rollback first")
    rejected = STATE / 'rejected.json'
    require(not rejected.exists() or json.loads(rejected.read_text())['tag'] != data['tag'],
            'This candidate failed; publish a corrected revision instead of retrying automatically')
    require(data["alpine"] == Path("/etc/alpine-release").read_text().strip(), "Alpine migration requires a separate APK/cache release")
    verify_files(directory, data)
    bootloader_check()
    selected = selected_files()
    dest = BOOT / "boot/releases" / data["tag"]
    if selected["Image"].parent == dest and all(sha(selected[n]) == data["files"][n]["sha256"] for n in FILES):
        status("current", tag=data["tag"], reboot_required=False)
        return
    require(not dest.exists(), "Target boot generation already exists; inspect before retry")
    needed = sum(x["size"] for x in data["files"].values()) + 8 * 1024**2
    require(shutil.disk_usage(BOOT).free > needed, "Insufficient BOOT space; keeping the working generation")
    # Persist configuration before touching the boot selector. Never alter APKs or U-Boot.
    with writable(ROOT):
        run("lbu", "commit")
    old = (BOOT / "extlinux/extlinux.conf").read_bytes()
    old_text = old.decode()
    previous_name = re.search(r"(?mi)^DEFAULT\s+(\S+)", old_text)[1]
    old_entry = next(x for x in re.split(r"(?mi)^LABEL\s+", old_text)[1:]
                     if x.splitlines()[0].strip() == previous_name)
    previous = "LABEL previous\n" + "\n".join(old_entry.splitlines()[1:]) + "\n"
    previous = re.sub(r"\s+osc_boot=\S+", "", previous)
    previous = re.sub(r"(?m)^(\s*APPEND .*)$", r"\1 osc_boot=rollback", previous)
    prefix = "/boot/releases/" + data["tag"]
    config = (f"DEFAULT alpine\nTIMEOUT 20\nLABEL alpine\n    MENU LABEL OSC ARM {data['kernel']}\n"
              f"    LINUX {prefix}/Image\n    INITRD {prefix}/initramfs-alpine-data\n"
              f"    FDT {prefix}/osc-r50.dtb\n    APPEND {APPEND} modloop={prefix}/modloop-lts osc_boot={data['tag']}\n" + previous)
    recovery = "DEFAULT previous\nTIMEOUT 0\n" + previous
    pending = dict(tag=data["tag"], bundle=str(directory), previous_config=old_text,
                   previous_kernel=platform.release(),
                   previous_files={n: sha(selected[n]) for n in FILES},
                   boot_id=Path("/proc/sys/kernel/random/boot_id").read_text().strip())
    with writable(BOOT):
        dest.mkdir(parents=True)
        try:
            for name in FILES:
                shutil.copyfile(Path(directory) / name, dest / name)
            verify_files(dest, data)
            os.sync()
            atomic(BOOT / 'extlinux/previous.conf', recovery.encode())
            write_json(STATE / "pending.json", pending)
            atomic(BOOT / 'boot/failures', b'\xbd\x01\x00\x01')
            atomic(BOOT / "extlinux/extlinux.conf", config.encode())
        except BaseException:
            atomic(BOOT / "extlinux/extlinux.conf", old)
            (STATE / "pending.json").unlink(missing_ok=True)
            shutil.rmtree(dest)
            raise
    status("prepared", tag=data["tag"], reboot_required=True)


def validate():
    pending_file = STATE / "pending.json"
    if not pending_file.exists():
        status("no-pending-update")
        return
    pending = json.loads(pending_file.read_text())
    require(pending["boot_id"] != Path("/proc/sys/kernel/random/boot_id").read_text().strip(), "Reboot not yet performed")
    if 'osc_boot=rollback' in Path('/proc/cmdline').read_text().split():
        require(platform.release() == pending['previous_kernel'], 'Fallback kernel mismatch')
        paths = config_files(pending['previous_config'])
        for n in FILES:
            require(sha(paths[n]) == pending['previous_files'][n], f'Fallback file changed: {n}')
        require(Path('/sys/class/net/wlan0').exists() and Path('/sys/class/bluetooth/hci0').exists(),
                'Fallback radio interfaces missing')
        run('sshd', '-t')
        with writable(BOOT):
            atomic(BOOT / 'extlinux/extlinux.conf', pending['previous_config'].encode())
        os.replace(pending_file, STATE / 'rejected.json')
        status('rolled-back-automatically', rejected_tag=pending['tag'], reboot_required=False)
        return
    require('osc_boot=' + pending['tag'] in Path('/proc/cmdline').read_text().split(),
            'Candidate boot marker missing')
    receipt = attest(Path(pending["bundle"]))
    write_json(STATE / "validated.json", receipt)
    os.replace(pending_file, STATE / "previous.json")
    status("validated", tag=receipt["tag"], reboot_required=False)
    try:
        retire_obsolete()
    except Exception as exc:
        # A failed cleanup must not turn a verified boot into a watchdog loop.
        status('validated', tag=receipt['tag'], reboot_required=False, cleanup_warning=str(exc))


def retire_obsolete():
    # Keep the current generation and its known-good predecessor on BOOT.
    # Cleanup runs only AFTER successful boot validation, never before staging.
    keep = set(selected_files().values())
    previous = BOOT / 'extlinux/previous.conf'
    if previous.exists():
        keep.update(config_files(previous.read_text()).values())
    with writable(BOOT):
        for directory in (BOOT / 'boot/releases').glob(PREFIX + '*'):
            if directory.is_dir() and not directory.is_symlink() and not any(p.parent == directory for p in keep):
                require(set(p.name for p in directory.iterdir()) == set(FILES), 'Unexpected generation contents; cleanup refused')
                shutil.rmtree(directory)
        legacy = [BOOT / 'boot' / n for n in FILES]
        if all(p.is_file() for p in legacy) and not any(p in keep for p in legacy):
            archive = STATE / 'legacy-boot-backup'
            archive.mkdir(exist_ok=True)
            for p in legacy:
                shutil.copyfile(p, archive / p.name)
                require(sha(p) == sha(archive / p.name), 'Legacy backup verification failed')
            os.sync()
            for p in legacy:
                p.unlink()


def rollback():
    path = STATE / "pending.json"
    if not path.exists():
        path = STATE / "previous.json"
    require(path.exists(), "No saved previous boot selector")
    saved = json.loads(path.read_text())
    with writable(BOOT):
        atomic(BOOT / "extlinux/extlinux.conf", saved["previous_config"].encode())
    os.replace(path, STATE / "rolled-back.json")
    status("rollback-prepared", reboot_required=True)


def publish(args):
    directory = Path(args.bundle)
    data = manifest(directory, Path(args.public_key))
    verify_files(directory, data)
    receipt = json.loads(Path(args.receipt).read_text())
    require(receipt["manifest_sha256"] == sha(directory / "manifest.json")
            and receipt["tag"] == data["tag"] and receipt["kernel"] == data["kernel"]
            and set(receipt["checks"]) == {"data-disk", "boot-files", "kernel", "wlan0", "hci0", "sshd"},
            "Matching hardware validation receipt required")
    tag = data["tag"]
    existing = subprocess.run(["gh", "release", "view", tag, "--repo", REPO], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    require(existing.returncode != 0, "Release already exists; do not overwrite validated assets")
    run("gh", "release", "create", tag, "--repo", REPO, "--draft", "--latest=false",
        "--target", args.commit, "--title", f"OSC ARM64 {data['kernel']} r{data['revision']}",
        "--notes", "Signed OSC-R50 boot set. Alpine data-disk; U-Boot and installed packages unchanged. "
        "Validated on OSC hardware: kernel, selected boot files, XFS data-disk, Wi-Fi/BT presence, SSH configuration. "
        "Requires validated U-Boot eMMC previous-version fallback. SD/USB remains last-resort recovery.")
    run("gh", "release", "upload", tag, "--repo", REPO,
        *[directory / n for n in (*FILES, "manifest.json", "manifest.sig")])
    # Verify GitHub actually received the expected bytes before making the release public.
    with tempfile.TemporaryDirectory(prefix="osc-published-") as temp:
        run("gh", "release", "download", tag, "--repo", REPO, "--dir", temp)
        require(manifest(Path(temp), Path(args.public_key)) == data, "Uploaded manifest mismatch")
        verify_files(Path(temp), data)
    run("gh", "release", "edit", tag, "--repo", REPO, "--draft=false", "--latest=false")
    print(f"https://github.com/{REPO}/releases/tag/{tag}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    b = sub.add_parser("build", help="Assemble and sign prepared ARM boot artifacts; never compile on OSC")
    for name in ("from-boot", "output", "kernel", "alpine", "signing-key"):
        b.add_argument("--" + name, required=True)
    b.add_argument("--revision", type=int, default=1)
    p = sub.add_parser("publish")
    for name in ("bundle", "public-key", "receipt", "commit"):
        p.add_argument("--" + name, required=True)
    for name in ("check", "apply", "attest"):
        s = sub.add_parser(name)
        s.add_argument("--bundle", type=Path)
        if name == "attest":
            s.add_argument("--output", type=Path, required=True)
    sub.add_parser("validate")
    sub.add_parser("rollback")
    args = parser.parse_args()
    if args.action == "build":
        return build(args)
    if args.action == "publish":
        return publish(args)
    host_check()
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    with open("/run/trinity-boot-update.flock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.action == "validate":
            return validate()
        if args.action == "rollback":
            return rollback()
        directory, data = (args.bundle, manifest(args.bundle)) if args.bundle else remote_bundle()
        verify_files(directory, data)
        if args.action == "apply":
            apply(directory, data)
        elif args.action == "attest":
            write_json(args.output, attest(directory))
            status("attested", tag=data["tag"])
        else:
            if (STATE / 'pending.json').exists():
                status('prepared', tag=data['tag'], reboot_required=True)
                return
            current = all(sha(selected_files()[n]) == data["files"][n]["sha256"] for n in FILES)
            status("current" if current else "available", tag=data["tag"], reboot_required=False)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(f"OSC boot update refused: {exc}", file=sys.stderr)
        sys.exit(1)
