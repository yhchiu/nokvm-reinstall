"""Fast, non-privileged tests. No command here can reformat or reboot."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / 'bin/nokvm-reinstall'


def run(*args, env=None):
    return subprocess.run(args, cwd=ROOT, env=env, capture_output=True, text=True)


class ExtendedTests(unittest.TestCase):
    def test_rpm_plans_advertise_backend(self):
        for distro in ('almalinux9', 'rocky9'):
            r = run(str(CLI), 'target', 'plan', '--distro', distro)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn('DNF installroot', r.stdout)
            self.assertNotIn('plan only', r.stdout)

    def test_rpm_bootstrap_cannot_write_unmounted_host_directory(self):
        with tempfile.TemporaryDirectory() as d:
            r = run(str(CLI), 'target', 'bootstrap', '--distro', 'almalinux9', '--root', d)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('mounted block filesystem', r.stderr)
            self.assertEqual(list(Path(d).iterdir()), [])

    def test_empty_bootstrap_requirement_rejects_existing_target_files(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'lost+found').mkdir()
            (Path(d) / 'etc').mkdir()
            installer = (ROOT / 'targets/installer.sh').read_text()
            helper = 'require_empty_target() {' + installer.split('require_empty_target() {', 1)[1].split('\n}\n', 1)[0] + '\n}'
            src = f'source "{ROOT}/lib/common.sh"; ROOT_DIR="{d}"; {helper}; require_empty_target' 
            # Keep this test nonprivileged: isolate the pure helper's function.
            r = run('bash', '-euc', src)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('not empty', r.stderr)

    def test_rpm_runtime_builder_refuses_unpinned_image(self):
        with tempfile.TemporaryDirectory() as d:
            r = run(str(ROOT / 'tools/build-rpm-runtime.sh'), '--distro', 'rocky9',
                    '--image', 'rockylinux:9', '--output', str(Path(d)/'runtime.tar'))
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('digest is mandatory', r.stderr)
            self.assertFalse((Path(d)/'runtime.tar').exists())
            pinned = 'a' * 64
            r = run(str(ROOT / 'tools/build-rpm-runtime.sh'), '--distro', 'rocky9',
                    '--image', f'example.com/evil@sha256:{pinned}',
                    '--output', str(Path(d)/'runtime.tar'))
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('official library/rockylinux repository', r.stderr)

    def test_rpm_repo_package_gpgcheck_guard(self):
        with tempfile.TemporaryDirectory() as d:
            repo = Path(d) / 'etc/yum.repos.d'
            repo.mkdir(parents=True)
            conf = repo / 'example.repo'
            base = f'source "{ROOT}/lib/common.sh"; source "{ROOT}/targets/rpm.sh"; nr_rpm_repos_verified "{d}"'
            conf.write_text('[baseos]\ngpgcheck=1\nrepo_gpgcheck=0\n')
            self.assertEqual(run('bash', '-euc', base).returncode, 0)
            conf.write_text('[baseos]\ngpgcheck=0\n')
            result = run('bash', '-euc', base)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('Unsigned repository policy', result.stderr)

    def test_bridge_rollback_restores_exact_bytes_and_refuses_symlinks(self):
        with tempfile.TemporaryDirectory() as d:
            state = Path(d) / 'state'
            state.mkdir()
            conf = Path(d) / 'interfaces'
            expected = '# before\nauto lo\niface lo inet loopback\n'
            (state / 'interfaces.before').write_text(expected)
            conf.write_text('auto vmbr0\n')
            cmd = f'source "{ROOT}/lib/bridge.sh"; nr_bridge_restore_files "{state}" "{conf}"'
            r = run('bash', '-euc', cmd)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(conf.read_text(), expected)
            conf.unlink()
            conf.symlink_to(state / 'interfaces.before')
            r = run('bash', '-euc', cmd)
            self.assertNotEqual(r.returncode, 0)
            self.assertEqual((state / 'interfaces.before').read_text(), expected)

    def test_proxmox_bridge_invalid_timeout(self):
        # Fail before running any modification, even if not on Debian 13.
        # Timeout validation is intentionally not first in the current script;
        # this test ensures the command does not silently succeed.
        result = run(str(CLI), 'proxmox', 'bridge-apply', '--timeout', 'forever')
        self.assertNotEqual(result.returncode, 0)

    def test_proxmox_rollback_script_requires_pending_marker(self):
        source = (ROOT / 'targets/proxmox-bridge-rollback.sh').read_text()
        self.assertIn('bridge.pending', source)
        self.assertIn('flock -x', source)
        self.assertIn('interfaces.before', (ROOT / 'lib/bridge.sh').read_text())
        self.assertIn('ifreload -a', source)
        self.assertIn('nr_bridge_restore_files', source)
        proxmox = (ROOT / 'targets/proxmox.sh').read_text()
        for part in ('OnActiveSec=', 'OnBootSec=60s', 'BRIDGE_BOOT_TIMER', 'SSH_CONNECTION',
                     'bridge-confirm', 'bridge-rollback', 'nr_confirm'):
            self.assertIn(part, proxmox)

    def test_takeover_live_requires_multiple_independent_approvals(self):
        for name in ('live-prepare', 'live-execute'):
            r = run(str(CLI), 'entry', 'takeover', name)
            self.assertNotEqual(r.returncode, 0, f'{name} unexpectedly permitted')
        r = run(str(CLI), 'entry', 'takeover', 'live-execute',
                '--experimental-live', '--oob-confirmed')
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('NOKVM_ENABLE_LIVE_TAKEOVER', r.stderr)

    def test_takeover_c_helper_static_compiles_and_self_tests(self):
        if not subprocess.run(['sh', '-c', 'command -v cc >/dev/null'], capture_output=True).returncode == 0:
            self.skipTest('C compiler not installed')
        with tempfile.TemporaryDirectory() as d:
            binary = Path(d) / 'takeover-helper'
            r = run('cc', '-O2', '-Wall', '-Wextra', '-Werror', '-static',
                    str(ROOT / 'entry/takeover-init.c'), '-o', str(binary))
            if r.returncode and 'cannot find' in r.stderr:
                self.skipTest('static libc not installed')
            self.assertEqual(r.returncode, 0, r.stderr)
            r = run(str(binary), '--self-test')
            self.assertEqual(r.returncode, 0, r.stderr)
            r = run(str(binary))
            self.assertEqual(r.returncode, 2, 'Helper MUST reject non-PID1 execution')

    def test_build_rescue_requires_runtime_sha_if_supplied(self):
        # The actual prepare command is intentionally NOT called on the host.
        source = (ROOT / 'rescue/build.sh').read_text()
        self.assertIn('nr_sha256 "$NR_RPM_RUNTIME" "$NR_RPM_SHA"', source)
        self.assertIn('stage_rpm_runtime "$root"', source)
        self.assertIn('linux-firmware-none', source)
        self.assertIn('efibootmgr openssl', source)
        self.assertIn('gzip xz zstd', source)
        installer = (ROOT / 'targets/installer.sh').read_text()
        self.assertIn('Acquire::ForceIPv4=true', installer)
        self.assertIn('Acquire::Queue-Mode=access', installer)
        self.assertIn('install -m 644 /etc/resolv.conf', installer)
        self.assertIn('e2fsprogs', installer)
        rpm = (ROOT / 'targets/rpm.sh').read_text()
        self.assertIn('ssh-keygen -A', rpm)
        self.assertIn('ca-certificates dnf iproute', rpm)
        self.assertIn('hostonly=no', rpm)
        self.assertIn('/etc/kernel/cmdline', rpm)
        self.assertIn('dracut did not write an initramfs', rpm)
        self.assertIn('ln -sfn /proc/self/fd /dev/fd', (ROOT / 'rescue/init').read_text())
        self.assertIn('ata_piix', (ROOT / 'rescue/init').read_text())
        self.assertIn('sd_mod', (ROOT / 'rescue/init').read_text())
        self.assertIn('reboot -f', (ROOT / 'rescue/init').read_text())
        self.assertIn('autorelabel', rpm)
        self.assertIn('mount --bind /sys/firmware/efi/efivars', installer)
        self.assertIn('grub-install --target=x86_64-efi --efi-directory=/boot/efi --removable', installer)
        e2e = (ROOT / 'tests/qemu-install-e2e.sh').read_text()
        self.assertIn('sync && umount -R /mnt/target && sync', e2e)
        self.assertIn('initramfs-*.img', installer)
        self.assertIn('mount --rbind "$ROOT_DIR"', rpm)
        self.assertIn('mac-address=%s', rpm)
        self.assertIn('console=ttyS0,115200n8', rpm)
        self.assertIn('etc/dnf/vars', rpm)
        self.assertIn('BLS kernel path is not under /boot', rpm)
        self.assertIn('EFI/BOOT/BOOTX64.EFI', rpm)
        self.assertIn('fs-uuid --set=root', rpm)
        self.assertIn('nofail,x-systemd.device-timeout=10', rpm)
        self.assertIn('Kernel cmdline is incomplete', rpm)
        self.assertIn('getent ahostsv4 ${DNS_HOST}', e2e)
        self.assertIn("grep -qx 'DNS_OK'", e2e)
        self.assertIn('NOKVM_FIRMWARE', e2e)
        self.assertIn('EFI_RESCUE_OK', e2e)
        build = (ROOT / 'rescue/build.sh').read_text()
        self.assertIn('NOKVM_RESCUE_WORK', build)
        self.assertIn('NOKVM_RESCUE_BOOT', build)
        self.assertIn('Side build: host GRUB was not modified', build)
        self.assertIn('Refusing to arm a rescue that is not staged in /boot/nokvm-rescue', build)
        self.assertIn('does not match the pinned checksum', build)
        self.assertIn('--reproducible', build)
        self.assertIn('gzip -n', build)
        self.assertIn('sort -z', build)
        self.assertIn('SOURCE_DATE_EPOCH', build)
        self.assertIn('NOKVM_RESCUE_HOSTKEY', build)
        self.assertIn('NOKVM_RESCUE_ROOT_HASH', build)
        pin = (ROOT / 'rescue/alpine-minirootfs-3.24.4-x86_64.tar.gz.sha256').read_text(encoding='utf-8')
        self.assertIn(
            'cdaa38cb8de3537967ee5b6c9b6cd00cc962da2b018e6eea48696bb274923012',
            pin,
        )
        self.assertIn('alpine-minirootfs-3.24.4-x86_64.tar.gz', pin)
        repro = (ROOT / 'tests/repro-rescue.sh').read_text(encoding='utf-8')
        self.assertIn('REPRO_RESCUE_OK', repro)
        self.assertIn('REPRO_HOSTKEY_DIFFERS', repro)
        self.assertIn('SOURCE_DATE_EPOCH', repro)

    def test_apk_special_mode_fallback_is_exact(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            db = root / 'lib/apk/db'
            db.mkdir(parents=True)
            (db / 'installed').write_text(
                'C:pkg\nF:bin\nR:mount\na:0:0:4755\n'
                'R:link\na:0:0:777\n'
                'F:usr/bin\nR:wall\na:0:5:2755\n'
            )
            tool = root / 'bin'
            tool.mkdir()
            mount = tool / 'mount'
            mount.write_text('mount')
            mount.chmod(0o755)
            link = tool / 'link'
            link.symlink_to('mount')
            wall_dir = root / 'usr/bin'
            wall_dir.mkdir(parents=True)
            wall = wall_dir / 'wall'
            wall.write_text('wall')
            wall.chmod(0o755)
            log = root / 'apk.log'
            log.write_text(
                'WARNING: mount: failed to preserve bin/mount: permission\n'
                'WARNING: util: failed to preserve usr/bin/wall: permission\n'
            )
            helper = (
                f'source "{ROOT}/lib/common.sh"; '
                f'nr_apk_transaction_ok 2 "{log}" && '
                f'nr_apk_restore_special_modes "{root}"'
            )
            r = run('bash', '-euc', helper)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(mount.stat().st_mode & 0o7777, 0o4755)
            self.assertEqual(wall.stat().st_mode & 0o7777, 0o2755)
            self.assertTrue(link.is_symlink())
            denied = log.with_name('bad.log')
            denied.write_text('ERROR: unable to select packages:\n')
            bad = run('bash', '-euc', f'source "{ROOT}/lib/common.sh"; nr_apk_transaction_ok 1 "{denied}"')
            self.assertNotEqual(bad.returncode, 0)

    def test_qemu_scripts_stay_on_ephemeral_disks(self):
        interrupt = (ROOT / 'tests/qemu-interrupt.sh').read_text()
        remote = (ROOT / 'tests/qemu-remote-install.sh').read_text()
        e2e = (ROOT / 'tests/qemu-install-e2e.sh').read_text()
        for text in (interrupt, remote, e2e):
            self.assertIn('YES_ON_EPHEMERAL_DISK', text)
            self.assertNotIn('/dev/sda', text)
        self.assertIn('INTERRUPT_NOT_INSTALLED', interrupt)
        self.assertIn('cp -a --sparse=always', remote)
        self.assertIn('debian13-remote-install.sh', remote)
        self.assertIn('NEXT_ENTRY_CLEAR', remote)
        self.assertIn('Authenticated to', remote)
        self.assertIn('truncate -s 512M', e2e)
        self.assertIn('targets/rpm.sh', e2e)
        self.assertIn('SCRIPT_OVERLAY_OK', e2e)
        self.assertIn('^orphan_file,^metadata_csum_seed', e2e)
        proxmox = (ROOT / 'tests/qemu-proxmox.sh').read_text()
        kexec = (ROOT / 'tests/qemu-kexec.sh').read_text()
        live = (ROOT / 'tests/qemu-takeover-live.sh').read_text()
        for text in (proxmox, kexec, live):
            self.assertIn('YES_ON_EPHEMERAL_DISK', text)
            self.assertNotIn('/dev/sda', text)
        self.assertIn('BRIDGE_REBOOT_ROLLBACK_OK', proxmox)
        self.assertIn('PROXMOX_PACKAGES_INSTALLED', proxmox)
        self.assertIn('SSH never dropped after', proxmox)
        self.assertIn('not an automatic one-shot GRUB rollback', kexec)
        self.assertIn('KEXEC_TOOLS_OK', kexec)
        self.assertIn('kexec_load_disabled=0', kexec)
        self.assertIn('system_reset', kexec)
        self.assertIn('KEXEC_RESET_OK', kexec)
        product = (ROOT / 'entry/kexec.sh').read_text()
        self.assertIn("--command-line='rdinit=/init kexec_load_disabled=0'", product)
        self.assertIn('I_ACCEPT_UNRECOVERABLE_PID1_FAILURE', live)
        self.assertIn('TAKEOVER_REBOOT_OK', live)
        self.assertIn('Live takeover stays experimental', live)
        takeover = (ROOT / 'entry/takeover-live.sh').read_text(encoding='utf-8')
        self.assertIn('Insufficient RAM', takeover)
        helper = (ROOT / 'entry/takeover-init.c').read_text(encoding='utf-8')
        self.assertIn('RB_AUTOBOOT', helper)
        self.assertIn('SIGTERM', helper)


if __name__ == '__main__':
    unittest.main()
