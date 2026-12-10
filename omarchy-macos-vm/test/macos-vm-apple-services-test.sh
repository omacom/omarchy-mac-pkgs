#!/bin/bash
set -euo pipefail

package=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
script=$package/bin/omarchy-macos-vm-apple-services
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

export TEST_TMP="$test_tmp"
export APPLE_SERVICES_SCRIPT="$script"

python3 -B - <<'PY'
import hashlib
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import pwd
import tempfile
import unittest
from unittest import mock

SCRIPT = Path(os.environ['APPLE_SERVICES_SCRIPT'])
LOADER = importlib.machinery.SourceFileLoader('apple_services', str(SCRIPT))
SPEC = importlib.util.spec_from_loader(LOADER.name, LOADER)
MOD = importlib.util.module_from_spec(SPEC)
LOADER.exec_module(MOD)


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def write_stub(path, content):
    path.write_text('#!/bin/bash\n' + content + '\n')
    path.chmod(0o755)


class AppleServicesTests(unittest.TestCase):
    def setUp(self):
        self.td = Path(tempfile.mkdtemp(dir=os.environ['TEST_TMP']))
        self.stub_bin = self.td / 'bin'
        self.stub_bin.mkdir()
        self.calls = self.td / 'calls'
        self.calls.write_text('')

        self.src = self.td / 'old-root'
        self.src_home = self.src / 'home'
        self.host = self.td / 'host'
        self.host.mkdir()

        self.diag_rel = '/var/lib/omvm/uid1-v3/omvm-uid1-diagnostic'
        self.seeds_rel = '/var/lib/omvm/uid1-v3/seeds.bin'
        self.backend_rel = '/var/lib/omvm/fairplay-v23/omvm-fairplay-linux'
        self.cache_rel = '/var/lib/omvm/fairplay-assets-20261112'
        self.old_ko_rel = '/var/lib/omvm/uid1-v3/omvm-uid1-provider.ko'
        self.update_m1n1_rel = '/etc/default/update-m1n1'
        self.boot_rel = '/boot/efi/m1n1/boot.bin'

        for rel, data, mode in [
            (self.diag_rel, b'diag-bin', 0o755),
            (self.seeds_rel, b's' * 32, 0o600),
            (self.backend_rel, b'backend-bin', 0o755),
            (self.cache_rel + '/asset.bin', b'asset-bytes', 0o644),
            (self.old_ko_rel, b'old-ko-bytes', 0o644),
            (self.update_m1n1_rel, b'DTBS="/var/lib/omvm/aes-snapshot/*.dtb"\n', 0o644),
            ('/var/lib/omvm/aes-snapshot/board.dtb', b'dtb-bytes', 0o644),
            (self.boot_rel, b'reviewed-boot-bin', 0o644),
            ('/var/lib/aurora-sep-keybag.bin', b'keybag', 0o600),
            ('/var/lib/aurora-sep-refkey.bin', b'refkey', 0o600),
            ('/var/lib/omvm/identity/macos/sep-pub.pem', b'pubkey', 0o644),
            ('/etc/modprobe.d/apple-sep.conf', b'options apple_sep xart_writes=1\n', 0o644),
        ]:
            p = Path(str(self.src) + rel)
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(data)
            p.chmod(mode)

        sep_conf = Path(str(self.src) + '/etc/omvm/sep-identity.conf')
        sep_conf.parent.mkdir(parents=True, exist_ok=True)
        sep_conf.write_text('SEP_IDENTITY_PUBLIC_KEY=/var/lib/omvm/identity/macos/sep-pub.pem\nSEP_IDENTITY_ALLOW_UID=1000\n')

        old_manifest = {
            'version': 1,
            'allow_uid': 1000,
            'provider': {
                'kernel': '7.2.11-15vmapple-1-ARCH',
                'module': {'path': self.old_ko_rel, 'sha256': sha256_bytes(b'old-ko-bytes')},
                'diagnostic': {'path': self.diag_rel, 'sha256': sha256_bytes(b'diag-bin')},
                'seeds': {'path': self.seeds_rel, 'sha256': sha256_bytes(b's' * 32)},
                'boot': {'path': self.boot_rel, 'sha256': sha256_bytes(b'reviewed-boot-bin')},
                'update_m1n1': {'path': self.update_m1n1_rel, 'sha256': sha256_bytes(b'DTBS="/var/lib/omvm/aes-snapshot/*.dtb"\n')},
            },
            'backend': {'path': self.backend_rel, 'sha256': sha256_bytes(b'backend-bin')},
            'cache': {'path': self.cache_rel, 'files': {'asset.bin': sha256_bytes(b'asset-bytes')}},
            'vms': {},
        }
        mpath = Path(str(self.src) + '/etc/omvm/apple-helpers.json')
        mpath.write_text(json.dumps(old_manifest))

        user_id_dir = self.src_home / 'alice/.config/omvm/apple-services/identity-issued'
        user_id_dir.mkdir(parents=True)
        for name in ('chain.pem', 'pub.pem', 'root.pem'):
            (user_id_dir / name).write_bytes(name.encode())
        (user_id_dir.parent / 'identity-provider.json').write_text(json.dumps({
            'certificate_chain': 'identity-issued/chain.pem',
            'public_key': 'identity-issued/pub.pem',
            'trust_root': 'identity-issued/root.pem',
        }))

        old_sep_ko = Path(str(self.src) + '/usr/lib/modules/7.2.11-15-4-ARCH/kernel/drivers/soc/apple/apple-sep.ko')
        old_sep_ko.parent.mkdir(parents=True, exist_ok=True)
        old_sep_ko.write_bytes(b'old-sep-ko')
        old_qemu = Path(str(self.src) + '/usr/local/bin/qemu-legacy')
        old_qemu.parent.mkdir(parents=True, exist_ok=True)
        write_stub(old_qemu, 'echo "apple-fairplay-pci"')
        xml_dir = self.src_home / 'alice/.config/libvirt/qemu'
        xml_dir.mkdir(parents=True)
        (xml_dir / 'macos.xml').write_text(
            '<domain><devices><emulator>/usr/local/bin/qemu-legacy</emulator>'
            '<hostdev/><cmdline>identity=on apple-fairplay-pci</cmdline></devices></domain>'
        )

        share_dir = self.host / 'usr/lib/omvm/share'
        share_dir.mkdir(parents=True)
        (share_dir / 'sep-identity-provider.py').write_text('#!/usr/bin/env python3\n')
        (share_dir / 'omvm-sep-identity.service').write_text('[Unit]\nDescription=SEP\n')
        (self.host / 'usr/lib/qemu-vmapple/qemu-bundle/usr/local/share/qemu').mkdir(parents=True)
        (self.host / 'home/alice').mkdir(parents=True)

        self.pkg_ko = self.host / 'usr/lib/omvm-apple-services/omvm-uid1-provider.ko'
        self.pkg_ko.parent.mkdir(parents=True, exist_ok=True)
        self.pkg_ko.write_bytes(b'packaged-uid1-ko')

        self.pkg_qemu = self.host / 'usr/lib/omvm-apple-services/qemu-system-aarch64'
        write_stub(self.pkg_qemu, 'echo "apple-fairplay-pci"')
        (self.pkg_qemu.parent / 'qemu-bundle').symlink_to(self.host / 'usr/lib/qemu-vmapple/qemu-bundle')

        self.support = self.host / 'usr/share/omvm/apple-services-support.json'
        self.support.parent.mkdir(parents=True)
        self.support.write_text(json.dumps(
            {'schema': 1, 'default': 'unsupported', 'models': {'apple,j314c': 'experimental'}}))

        self.dt_dir = self.td / 'dt'
        (self.dt_dir / 'soc/crypto@39b060000').mkdir(parents=True)
        (self.dt_dir / 'compatible').write_bytes(b'apple,j314c\0apple,t6001\0apple,arm-platform\0')
        (self.dt_dir / 'soc/crypto@39b060000/status').write_bytes(b'okay\0')
        self.board_dir = self.td / 'board-39b060000.crypto'
        (self.board_dir / 'of_node').mkdir(parents=True)
        (self.board_dir / 'of_node/status').write_bytes(b'okay\0')

        write_stub(self.stub_bin / 'systemctl', 'echo "systemctl $*" >>"$TEST_CALLS"')
        write_stub(self.stub_bin / 'depmod', 'echo "depmod $*" >>"$TEST_CALLS"')
        write_stub(self.stub_bin / 'ldd', 'echo "ldd $*" >>"$TEST_CALLS"')
        write_stub(self.stub_bin / 'pacman', 'echo "pacman $*" >>"$TEST_CALLS"')
        write_stub(self.stub_bin / 'update-m1n1', 'echo "update-m1n1 $*" >>"$TEST_CALLS"; printf "reviewed-boot-bin" > "$1"')
        write_stub(self.stub_bin / 'modinfo', """
echo "modinfo $*" >>"$TEST_CALLS"
if [[ $1 == -F && $2 == vermagic ]]; then
  if [[ $3 == *old-root* ]]; then
    echo "${TEST_OLD_KO_VERMAGIC:-7.2.11-15vmapple-1-ARCH SMP preempt mod_unload aarch64}"
  else
    echo "${TEST_PKG_KO_VERMAGIC:-7.2.11-15-4-ARCH SMP preempt mod_unload aarch64}"
  fi
elif [[ $1 == -F && $2 == parm && $3 == apple_sep ]]; then
  echo "${TEST_APPLE_SEP_PARM:-parm:           refkey_attest_acl:bool}"
elif [[ $1 == -F && $2 == parm ]]; then
  echo "parm:           refkey_attest_acl:bool"
elif [[ $1 == -n && $2 == apple_sep ]]; then
  echo "/nonexistent/apple-sep.ko"
fi
""")

    def run_as_alice(self, argv, extra_env=None):
        env = {
            'PATH': f'{self.stub_bin}:{os.environ["PATH"]}',
            'TEST_CALLS': str(self.calls),
            'OMARCHY_MACOS_VM_ROOT': str(self.host),
            'OMVM_SHARE': str(self.host / 'usr/lib/omvm/share'),
            'OMVM_APPLE_UID1_KO': str(self.pkg_ko),
            'OMVM_APPLE_QEMU': str(self.pkg_qemu),
            'OMVM_AES_BOARD_DIR': str(self.board_dir),
            'OMVM_DEVICE_TREE': str(self.dt_dir),
        }
        if extra_env:
            env.update(extra_env)
        alice = pwd.struct_passwd(('alice', 'x', 1000, 1000, '', '/home/alice', '/bin/bash'))
        buf = io.StringIO()
        MOD.reboot_reasons.clear()
        with mock.patch.dict(os.environ, env, clear=False), \
             mock.patch.object(MOD.os, 'geteuid', return_value=0), \
             mock.patch.object(MOD.os, 'chown'), \
             mock.patch.object(MOD.os, 'fchown'), \
             mock.patch.object(MOD.platform, 'release', return_value='7.2.11-15-4-ARCH'), \
             mock.patch.object(MOD.pwd, 'getpwnam', return_value=alice), \
             mock.patch.object(MOD.sys, 'argv', ['omarchy-macos-vm-apple-services', *argv]), \
             mock.patch('sys.stdout', buf):
            MOD.main()
        return buf.getvalue()

    def test_unified_import_and_status(self):
        um1 = self.host / 'etc/default/update-m1n1'
        um1.parent.mkdir(parents=True, exist_ok=True)
        um1.write_text('DTBS="/var/lib/omvm/aes-snapshot/*.dtb"\n')
        (um1.parent / 'update-m1n1.pre-apple-services-20261120').write_text('export LC_ALL=C\n')

        out = self.run_as_alice([
            'import', str(self.src), '--user', 'alice',
            '--os-uuid', '11111111-2222-3333-4444-555555555555',
        ])
        self.assertIn('Imported.', out)

        tpl = json.loads((self.host / 'etc/omvm/apple-helpers.template.json').read_text())
        prov = tpl['provider']
        self.assertEqual(prov['kernel'], '7.2.11-15-4-ARCH')
        self.assertEqual(prov['module'], {
            'path': str(self.pkg_ko),
            'sha256': sha256_bytes(b'packaged-uid1-ko'),
        })
        self.assertEqual(prov['boot'], {'mode': 'native-dt'})
        self.assertNotIn('update_m1n1', prov)

        self.assertEqual(Path(str(self.host) + self.diag_rel).read_bytes(), b'diag-bin')
        self.assertEqual(Path(str(self.host) + self.seeds_rel).read_bytes(), b's' * 32)
        self.assertEqual(Path(str(self.host) + self.backend_rel).read_bytes(), b'backend-bin')
        self.assertEqual(Path(str(self.host) + self.cache_rel + '/asset.bin').read_bytes(), b'asset-bytes')
        self.assertFalse(Path(str(self.host) + self.old_ko_rel).exists())
        self.assertFalse((self.host / 'usr/lib/modules/7.2.11-15-4-ARCH/updates/apple-sep.ko').exists())

        self.assertEqual(um1.read_text(), 'export LC_ALL=C\n')
        calls_text = self.calls.read_text()
        self.assertNotIn('update-m1n1', calls_text)
        self.assertNotIn('depmod', calls_text)
        self.assertNotIn('ldd', calls_text)
        self.assertNotIn('pacman', calls_text)

        modprobe = (self.host / 'etc/modprobe.d/omvm-apple-sep.conf').read_text()
        self.assertIn('os_uuid_hi=', modprobe)
        self.assertIn('os_uuid_lo=', modprobe)
        self.assertIn('systemctl enable omvm-sep-identity.service', calls_text)

        (self.host / 'run/omvm-identity').mkdir(parents=True)
        (self.host / 'run/omvm-identity/sep.sock').write_text('')
        (self.host / 'dev').mkdir(parents=True)
        (self.host / 'dev/omvm-uid1-provider').write_text('')
        (self.host / 'etc/omvm/apple-helpers.json').write_text(json.dumps({
            'vms': {'macos': {'identifier': {'path': '/x', 'sha256': '0' * 64}}},
        }))

        status_out = self.run_as_alice(['status'])
        self.assertIn('Apple Services tier:    experimental', status_out)
        self.assertIn('imported prerequisites: yes', status_out)
        self.assertIn('AES boot image / DT:    yes (native DT)', status_out)
        self.assertIn('apple-services ready:   yes', status_out)

        tpl_path = self.host / 'etc/omvm/apple-helpers.template.json'
        tpl['provider']['boot'] = {}
        tpl_path.write_text(json.dumps(tpl))
        empty_boot_status = self.run_as_alice(['status'])
        self.assertIn('AES boot image staged:  no', empty_boot_status)
        self.assertIn('apple-services ready:   no', empty_boot_status)

        del tpl['provider']['boot']
        tpl_path.write_text(json.dumps(tpl))
        omitted_boot_status = self.run_as_alice(['status'])
        self.assertIn('AES boot image / DT:    yes (native DT)', omitted_boot_status)

    def test_stale_update_m1n1_without_backup_is_removed_and_clean_untouched(self):
        um1 = self.host / 'etc/default/update-m1n1'
        um1.parent.mkdir(parents=True, exist_ok=True)
        um1.write_text('DTBS="/var/lib/omvm/aes-snapshot/*.dtb"\n')

        self.run_as_alice([
            'import', str(self.src), '--user', 'alice',
            '--os-uuid', '11111111-2222-3333-4444-555555555555',
        ])
        self.assertFalse(um1.exists())

        um1.write_text('export LC_ALL=C\n')
        os.utime(um1, (1000000, 1000000))
        self.run_as_alice([
            'import', str(self.src), '--user', 'alice',
            '--os-uuid', '11111111-2222-3333-4444-555555555555',
        ])
        self.assertEqual(um1.read_text(), 'export LC_ALL=C\n')
        self.assertEqual(int(um1.stat().st_mtime), 1000000)

    def test_packaged_ko_wrong_vermagic_fails_without_fallback(self):
        with self.assertRaisesRegex(MOD.Failure, 'vermagic'):
            self.run_as_alice(
                ['import', str(self.src), '--user', 'alice', '--os-uuid', '11111111-2222-3333-4444-555555555555'],
                extra_env={'TEST_PKG_KO_VERMAGIC': '7.2.11-15-3-ARCH SMP preempt mod_unload aarch64'},
            )
        self.assertFalse(Path(str(self.host) + self.old_ko_rel).exists())

    def test_legacy_fallbacks_when_packaged_artifacts_and_native_dt_absent(self):
        self.pkg_ko.unlink()
        self.pkg_qemu.unlink()
        (self.dt_dir / 'soc/crypto@39b060000/status').write_bytes(b'disabled\0')
        (self.board_dir / 'of_node/status').write_bytes(b'disabled\0')

        out = self.run_as_alice(
            ['import', str(self.src), '--user', 'alice', '--os-uuid', '11111111-2222-3333-4444-555555555555'],
            extra_env={
                'TEST_OLD_KO_VERMAGIC': '7.2.11-15-4-ARCH SMP preempt mod_unload aarch64',
                'TEST_APPLE_SEP_PARM': 'parm:           other_param:bool',
            },
        )
        self.assertIn('Imported.', out)
        tpl = json.loads((self.host / 'etc/omvm/apple-helpers.template.json').read_text())
        self.assertEqual(tpl['provider']['module']['path'], self.old_ko_rel)
        self.assertEqual(tpl['provider']['boot']['path'], self.boot_rel)
        self.assertIn('update_m1n1', tpl['provider'])
        self.assertTrue((self.host / 'usr/lib/modules/7.2.11-15-4-ARCH/updates/apple-sep.ko').is_file())
        self.assertTrue(self.pkg_qemu.is_file())
        calls_text = self.calls.read_text()
        self.assertIn('update-m1n1', calls_text)
        self.assertIn('depmod 7.2.11-15-4-ARCH', calls_text)
        self.assertIn('ldd ', calls_text)

    def test_unsupported_macs_change_nothing_and_only_enable_fails(self):
        (self.dt_dir / 'compatible').write_bytes(b'apple,j316c\0apple,t6001\0apple,arm-platform\0')
        before = sorted(str(p) for p in self.host.rglob('*'))
        for argv in (['import', str(self.src), '--user', 'alice',
                      '--os-uuid', '11111111-2222-3333-4444-555555555555'],
                     ['repin'], ['status']):
            with self.subTest(cmd=argv[0]):
                self.assertEqual(self.run_as_alice(argv).strip(), MOD.UNSUPPORTED)
        with self.assertRaisesRegex(MOD.Failure, "Apple Services aren't available on this Mac yet"):
            self.run_as_alice(['enable', 'macos', '--uuid', '11111111-2222-3333-4444-555555555555'])
        self.assertEqual(sorted(str(p) for p in self.host.rglob('*')), before)
        self.assertEqual(self.calls.read_text(), '')

    def test_support_table_decides_the_tier(self):
        self.assertEqual(self.with_env(MOD.board_tier), 'experimental')
        override = self.td / 'support.json'
        override.write_text(json.dumps({'schema': 1, 'default': 'unsupported',
                                        'models': {'apple,j316c': 'experimental'}}))
        (self.dt_dir / 'compatible').write_bytes(b'apple,j316c\0apple,t6001\0')
        self.assertEqual(self.with_env(MOD.board_tier), 'unsupported')
        self.assertEqual(self.with_env(MOD.board_tier, OMVM_APPLE_SERVICES_SUPPORT=str(override)), 'experimental')
        for table in ({'schema': 2, 'models': {'apple,j316c': 'experimental'}},
                      {'schema': 1, 'models': {'apple,j316c': 7}},
                      ['apple,j316c'], 'not json'):
            with self.subTest(table=table):
                override.write_text(table if isinstance(table, str) else json.dumps(table))
                self.assertEqual(self.with_env(MOD.board_tier, OMVM_APPLE_SERVICES_SUPPORT=str(override)),
                                 'unsupported')
        override.write_text(json.dumps({'schema': 1, 'default': 'experimental', 'models': {}}))
        self.assertEqual(self.with_env(MOD.board_tier, OMVM_APPLE_SERVICES_SUPPORT=str(override)), 'experimental')
        self.support.unlink()
        (self.dt_dir / 'compatible').write_bytes(b'apple,j314c\0apple,t6001\0')
        self.assertEqual(self.with_env(MOD.board_tier), 'unsupported')

    def with_env(self, fn, **extra):
        env = {'OMARCHY_MACOS_VM_ROOT': str(self.host), 'OMVM_DEVICE_TREE': str(self.dt_dir),
               'OMVM_APPLE_SERVICES_SUPPORT': '', **extra}
        with mock.patch.dict(os.environ, env, clear=False):
            return fn()

    def import_unified(self):
        self.run_as_alice(['import', str(self.src), '--user', 'alice',
                           '--os-uuid', '11111111-2222-3333-4444-555555555555'])
        (self.host / 'run/omvm-identity').mkdir(parents=True)
        (self.host / 'run/omvm-identity/sep.sock').write_text('')
        (self.host / 'dev').mkdir(parents=True)
        (self.host / 'dev/omvm-uid1-provider').write_text('')
        (self.host / 'etc/omvm/apple-helpers.json').write_text(json.dumps({
            'provider': json.loads((self.host / 'etc/omvm/apple-helpers.template.json').read_text())['provider'],
            'vms': {'macos': {'identifier': {'path': '/x', 'sha256': '0' * 64}}},
        }))

    def test_kernel_update_shows_a_stale_pin_and_enable_points_to_repin(self):
        self.import_unified()
        self.assertIn('UID1 module pin:        yes', self.run_as_alice(['status']))
        self.pkg_ko.write_bytes(b'packaged-uid1-ko-rebuilt')
        out = self.run_as_alice(['status'])
        self.assertIn('UID1 module pin:        no (the packaged UID1 module changed since it was pinned '
                      '(kernel update); run: omarchy-macos-vm apple-services repin)', out)
        self.assertIn('apple-services ready:   no', out)
        with self.assertRaisesRegex(MOD.Failure, 'run omarchy-macos-vm apple-services repin first'):
            self.run_as_alice(['enable', 'macos', '--uuid', '11111111-2222-3333-4444-555555555555'])

    def test_repin_runs_omvms_refresh_then_reports_status(self):
        self.import_unified()
        installer = self.host / 'usr/lib/omvm/share/install-apple-helpers.py'
        log = self.td / 'installer-args'
        installer.write_text('import sys\nopen(%r, "w").write(" ".join(sys.argv[1:]))\n'
                             'print("UID1 provider re-pinned to linux-aurora")\n' % str(log))
        out = self.run_as_alice(['repin'])
        self.assertEqual(log.read_text(), '--refresh')
        self.assertIn('UID1 provider re-pinned to linux-aurora', out)
        self.assertIn('apple-services ready:   yes', out)
        installer.write_text('import sys\nprint("UID1 provider not re-pinned: not owned")\nsys.exit(1)\n')
        with self.assertRaisesRegex(MOD.Failure, 'was not re-pinned'):
            self.run_as_alice(['repin'])

    def test_repin_is_refused_before_import(self):
        with self.assertRaisesRegex(MOD.Failure, 'import the Apple services first'):
            self.run_as_alice(['repin'])

    def test_missing_device_tree_compatible_is_refused(self):
        (self.dt_dir / 'compatible').unlink()
        with self.assertRaisesRegex(MOD.Failure, "Apple Services aren't available on this Mac yet"):
            self.run_as_alice(['enable', 'macos', '--uuid', '11111111-2222-3333-4444-555555555555'])


if __name__ == '__main__':
    unittest.main(verbosity=2)
PY
