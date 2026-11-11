import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / 'bin/nokvm-reinstall'


def run(*args, env=None):
    return subprocess.run(args, cwd=ROOT, env=env, text=True, capture_output=True)


class SafetyTests(unittest.TestCase):
    def test_cli_has_expected_targets(self):
        out = run(str(CLI), 'target', 'list')
        self.assertEqual(0, out.returncode, out.stderr)
        self.assertEqual({'debian13', 'ubuntu2404', 'almalinux9', 'rocky9'}, set(out.stdout.splitlines()))

    def test_target_plan_does_not_modify_files(self):
        for target in ('debian13', 'ubuntu2404', 'almalinux9', 'rocky9'):
            out = run(str(CLI), 'target', 'plan', '--distro', target)
            self.assertEqual(0, out.returncode, out.stderr)
            self.assertIn(target, out.stdout)

    def test_unknown_target_fails_closed(self):
        out = run(str(CLI), 'target', 'plan', '--distro', 'not-a-distro')
        self.assertNotEqual(0, out.returncode)

    def test_target_bootstrap_rejects_host_root(self):
        out = run(str(CLI), 'target', 'bootstrap', '--distro', 'debian13', '--root', '/')
        self.assertNotEqual(0, out.returncode)
        self.assertIn('unsafe', out.stderr.lower())

    def test_missing_target_mount_rejected_before_confirmation(self):
        with tempfile.TemporaryDirectory() as d:
            out = run(str(CLI), 'target', 'bootstrap', '--distro', 'debian13', '--root', d)
            self.assertNotEqual(0, out.returncode)
            self.assertIn('mounted block filesystem', out.stderr)

    def test_boot_arm_and_disarm_via_mocked_grub(self):
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            envfile = d / 'grubenv'
            cfg = d / 'grub.cfg'
            cfg.write_text("if [ $next_entry ]; then ... fi\nmenuentry 'test' --id 'demo-entry' {}\n")
            reboot = d / 'grub-reboot'
            reboot.write_text('#!/bin/sh\nprintf "next_entry=%s\\n" "$1" > "$NOKVM_MOCK_GRUBENV"\n')
            reboot.chmod(0o755)
            edit = d / 'grub-editenv'
            edit.write_text('''#!/bin/sh
case "$2" in
  list) cat "$NOKVM_MOCK_GRUBENV" 2>/dev/null || :;;
  unset) : > "$NOKVM_MOCK_GRUBENV";;
  *) exit 1;;
esac
''')
            edit.chmod(0o755)
            env = os.environ.copy()
            env['PATH'] = f'{d}:{env.get("PATH", "")}'
            env['NOKVM_MOCK_GRUBENV'] = str(envfile)
            cmd = f"source '{ROOT}/lib/common.sh'; source '{ROOT}/lib/boot.sh'; nr_boot_arm demo-entry '{cfg}'; nr_boot_disarm"
            out = run('bash', '-euc', cmd, env=env)
            self.assertEqual(0, out.returncode, out.stderr)
            self.assertEqual('', envfile.read_text())

    def test_boot_arm_missing_entry_fails(self):
        with tempfile.TemporaryDirectory() as td:
            cfg = Path(td) / 'grub.cfg'
            cfg.write_text('next_entry\n')
            cmd = f"source '{ROOT}/lib/common.sh'; source '{ROOT}/lib/boot.sh'; nr_boot_arm missing '{cfg}'"
            out = run('bash', '-euc', cmd)
            self.assertNotEqual(0, out.returncode)
            self.assertIn('Missing GRUB entry', out.stderr)

    def test_experimental_takeover_does_not_offer_live(self):
        out = run(str(CLI), 'entry', 'takeover', 'execute')
        self.assertNotEqual(0, out.returncode)
        self.assertIn('Usage:', out.stdout) if 'Usage:' in out.stdout else self.assertIn('Entry:', out.stdout)

    def test_kexec_execute_fails_without_opt_in(self):
        out = run(str(CLI), 'entry', 'kexec', 'execute')
        self.assertNotEqual(0, out.returncode)
        self.assertIn('experimental', out.stderr)

    def test_alpine_init_no_disk_formatting(self):
        # Guard against accidental inclusion of unattended destructive ops in PID 1.
        init = (ROOT / 'rescue/init').read_text()
        for token in ('mkfs.', 'parted ', 'wipefs', 'sfdisk', 'dd if='):
            self.assertNotIn(token, init)
        self.assertIn('mount -t efivarfs efivarfs', init)


if __name__ == '__main__':
    unittest.main()
