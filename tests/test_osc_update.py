import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import contextlib

SCRIPT = Path(__file__).resolve().parents[1] / 'scripts/profiles/osc-r50/update.py'
spec = importlib.util.spec_from_file_location('osc_update', SCRIPT)
u = importlib.util.module_from_spec(spec)
spec.loader.exec_module(u)


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.key = self.root / 'key'
        self.pub = self.root / 'pub'
        subprocess.run(['openssl', 'genpkey', '-algorithm', 'ED25519', '-out', str(self.key)], check=True)
        subprocess.run(['openssl', 'pkey', '-in', str(self.key), '-pubout', '-out', str(self.pub)], check=True)
        self.bundle = self.root / 'bundle'
        self.bundle.mkdir()
        for n in u.FILES:
            (self.bundle / n).write_bytes(('new-' + n).encode())
        self.data = dict(schema=1, arch='aarch64', board='radxa,zero-3w', kernel='7.3.10-0-lts',
                         alpine='3.25.1', revision=1, tag=u.PREFIX + '7.3.10-0-lts-r1',
                         files={n: dict(size=(self.bundle/n).stat().st_size, sha256=u.sha(self.bundle/n)) for n in u.FILES})
        self.sign()

    def tearDown(self):
        self.tmp.cleanup()

    def sign(self):
        u.write_json(self.bundle / 'manifest.json', self.data)
        subprocess.run(['openssl', 'pkeyutl', '-sign', '-inkey', str(self.key), '-rawin',
                        '-in', str(self.bundle/'manifest.json'), '-out', str(self.bundle/'manifest.sig')], check=True)

    def test_signed_bundle(self):
        self.assertEqual(u.manifest(self.bundle, self.pub), self.data)
        u.verify_files(self.bundle, self.data)

    def test_tampered_signature(self):
        with (self.bundle/'manifest.json').open('ab') as f:
            f.write(b' ')
        with self.assertRaises(subprocess.CalledProcessError):
            u.manifest(self.bundle, self.pub)

    def test_wrong_architecture_even_if_signed(self):
        self.data['arch'] = 'x86_64'
        self.sign()
        with self.assertRaises(RuntimeError):
            u.manifest(self.bundle, self.pub)

    def test_unexpected_path_even_if_signed(self):
        self.data['files']['../../etc/shadow'] = self.data['files']['Image']
        self.sign()
        with self.assertRaises(RuntimeError):
            u.manifest(self.bundle, self.pub)

    def test_corrupt_image(self):
        (self.bundle/'Image').write_bytes(b'wrong')
        with self.assertRaises(RuntimeError):
            u.verify_files(self.bundle, self.data)

    def test_symlink_artifact(self):
        (self.bundle/'Image').rename(self.root/'image')
        (self.bundle/'Image').symlink_to(self.root/'image')
        with self.assertRaises(RuntimeError):
            u.verify_files(self.bundle, self.data)

    def test_select_default_not_recovery(self):
        boot = self.root / 'boot'
        (boot/'extlinux').mkdir(parents=True)
        (boot/'extlinux/extlinux.conf').write_text('DEFAULT chosen\nLABEL recovery\n LINUX /wrong\nLABEL chosen\n LINUX /boot/Image\n INITRD /boot/initramfs-alpine-data\n FDT /boot/osc-r50.dtb\n APPEND modloop=/boot/modloop-lts\n')
        with patch.object(u, 'BOOT', boot):
            self.assertEqual(u.selected_files()['Image'], boot/'boot/Image')

    def test_mount_restored_when_operation_fails(self):
        with patch.object(u, 'mounts', return_value={'/test': ('dev', 'xfs', ['ro'])}), patch.object(u, 'run') as run:
            with self.assertRaises(ValueError):
                with u.writable(Path('/test')):
                    raise ValueError('injected')
            self.assertEqual([x.args for x in run.call_args_list], [
                ('mount', '-o', 'remount,rw', Path('/test')),
                ('mount', '-o', 'remount,ro', Path('/test'))])

    def test_boot_validation_has_no_display_dependency_cycle(self):
        # Display starts AFTER boot-success/watchdog in OSC. Validate must be
        # independent of it, including its transitive audio/engine/UI users.
        service = (SCRIPT.parent/'osc-boot-validate.initd').read_text()
        deps = service.split('depend()', 1)[1].split('}', 1)[0]
        for forbidden in ('livi-display', 'livi-audio', 'livi-engine', 'livi-ui', 'watchdog'):
            self.assertNotIn(forbidden, deps)

    def test_retirement_keeps_both_referenced_generations(self):
        boot, state = self.root/'boot', self.root/'state'
        (boot/'extlinux').mkdir(parents=True)
        state.mkdir()
        generations = [boot/'boot/releases'/(u.PREFIX + f'7.3.10-0-lts-r{i}') for i in range(3)]
        for directory in generations:
            directory.mkdir(parents=True)
            for name in u.FILES:
                (directory/name).write_text(name)
        for name in u.FILES:
            (boot/'boot'/name).write_text('legacy-' + name)
        def config(directory):
            d = '/' + directory.relative_to(boot).as_posix()
            return f'DEFAULT alpine\nLABEL alpine\n LINUX {d}/Image\n INITRD {d}/initramfs-alpine-data\n FDT {d}/osc-r50.dtb\n APPEND modloop={d}/modloop-lts\n'
        (boot/'extlinux/extlinux.conf').write_text(config(generations[2]))
        (boot/'extlinux/previous.conf').write_text(config(generations[1]))
        with patch.object(u, 'BOOT', boot), patch.object(u, 'STATE', state), \
             patch.object(u, 'writable', side_effect=lambda p: contextlib.nullcontext()):
            u.retire_obsolete()
        self.assertFalse(generations[0].exists())
        for directory in generations[1:]:
            self.assertTrue(all((directory/n).exists() for n in u.FILES))
        for name in u.FILES:
            self.assertFalse((boot/'boot'/name).exists())
            self.assertEqual((state/'legacy-boot-backup'/name).read_text(), 'legacy-' + name)

    def test_discovery_uses_arm_refs_skips_drafts_and_sorts_numerically(self):
        state = self.root/'state'
        state.mkdir()
        seen = []
        chosen = u.PREFIX + '7.3.10-0-lts-r10'
        data = dict(self.data, tag=chosen, revision=10)
        def fetch(url, dest, limit, expected=None):
            seen.append(url)
            dest.parent.mkdir(parents=True, exist_ok=True)
            if '/git/matching-refs/' in url:
                payload = [dict(ref='refs/tags/'+u.PREFIX+'7.3.10-0-lts-r'+str(i)) for i in (2, 10, 11)]
            elif '/releases/tags/' in url:
                payload = dict(tag_name=url.rsplit('/',1)[1], draft=url.endswith('-r11'), prerelease=False)
            elif url.endswith('manifest.json'):
                payload = data
            else:
                dest.write_bytes(b'placeholder')
                return
            dest.write_text(json.dumps(payload))
        original_read = Path.read_text
        def read(p, *a, **k):
            return '3.25.1' if str(p) == '/etc/alpine-release' else original_read(p, *a, **k)
        with patch.object(u, 'STATE', state), patch.object(u, 'fetch', fetch), \
             patch.object(u, 'manifest', return_value=data), patch.object(Path, 'read_text', read):
            directory, actual = u.remote_bundle()
        self.assertEqual(directory.name, chosen)
        self.assertEqual(actual, data)
        self.assertFalse(any('/releases?' in url or 'dom0' in url for url in seen))
        self.assertFalse(any('/releases/download/' in url and '-r11/' in url for url in seen))

    def test_failed_copy_keeps_old_selector(self):
        boot, state = self.root/'boot', self.root/'state'
        (boot/'extlinux').mkdir(parents=True)
        state.mkdir()
        old = 'DEFAULT alpine\nLABEL alpine\n LINUX /boot/Image\n INITRD /boot/initramfs-alpine-data\n FDT /boot/osc-r50.dtb\n APPEND modloop=/boot/modloop-lts\n'
        (boot/'extlinux/extlinux.conf').write_text(old)
        (boot/'boot').mkdir()
        for n in u.FILES:
            (boot/'boot'/n).write_text('old')
        original_read = Path.read_text
        def read(p, *a, **k):
            if str(p) == '/etc/alpine-release':
                return '3.25.1'
            return original_read(p, *a, **k)
        with patch.object(u, 'BOOT', boot), patch.object(u, 'STATE', state), \
             patch.object(u, 'writable', side_effect=lambda p: contextlib.nullcontext()), \
             patch.object(u, 'run'), patch.object(u, 'bootloader_check'), patch.object(Path, 'read_text', read), \
             patch.object(u.shutil, 'copyfile', side_effect=OSError('injected disk failure')):
            with self.assertRaises(OSError):
                u.apply(self.bundle, self.data)
        self.assertEqual((boot/'extlinux/extlinux.conf').read_text(), old)
        self.assertFalse((state/'pending.json').exists())
        self.assertFalse((boot/'boot/releases'/self.data['tag']).exists())


if __name__ == '__main__':
    unittest.main()
