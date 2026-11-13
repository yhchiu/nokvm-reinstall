import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def bash(expr):
    return subprocess.run(["bash", "-euc", f"source '{ROOT}/lib/common.sh'; {expr}"], capture_output=True, text=True)


class CommonTests(unittest.TestCase):
    def test_ip_validation(self):
        for ip in ("192.0.2.1", "0.0.0.0", "255.255.255.255"):
            self.assertEqual(0, bash(f'nr_ipv4 {ip}').returncode)
        for ip in ("1.2.3.999", "10.1.2", "1.2.3.4;echo unsafe", "1..2.3"):
            self.assertNotEqual(0, bash(f'nr_ipv4 "{ip}"').returncode)

    def test_mac_validation(self):
        self.assertEqual(0, bash('nr_safe_mac 52:54:00:ab:12:34').returncode)
        self.assertNotEqual(0, bash('nr_safe_mac wrong').returncode)

    def test_interface_rejects_shell_metacharacters(self):
        self.assertEqual(0, bash('nr_safe_iface eno1').returncode)
        self.assertNotEqual(0, bash("nr_safe_iface 'eth0;reboot'").returncode)

    def test_onlink_gateway(self):
        for address, gateway in [('192.0.2.12/24', '192.0.2.1'), ('10.0.0.1/30', '10.0.0.2')]:
            self.assertEqual(0, bash(f'nr_gateway_onlink {address} {gateway}').returncode)
        for address, gateway in [('192.0.2.12/24', '198.51.100.1'),
                                 ('203.0.113.10/32', '203.0.113.1'),
                                 ('203.0.113.10/24', '203.0.113.10')]:
            self.assertNotEqual(0, bash(f'nr_gateway_onlink {address} {gateway}').returncode)

    def test_cidr(self):
        self.assertEqual(0, bash('nr_cidr 192.0.2.10/24').returncode)
        self.assertNotEqual(0, bash('nr_cidr 192.0.2.10/33').returncode)
        self.assertEqual('255.255.255.0', bash('nr_prefix_netmask 24').stdout.strip())
        self.assertEqual('255.255.255.254', bash('nr_prefix_netmask 31').stdout.strip())

    def test_confirm_keeps_the_second_line_when_a_child_reads_stdin(self):
        script = r"""
set -euo pipefail
root=$1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf 'BOOTSTRAP debian13 /dev/sda1\nINSTALL-GRUB /dev/sda\n' > "$tmp/confirm"
printf 'eaten-by-child\n' > "$tmp/stdin"
exec 3<"$tmp/confirm" <"$tmp/stdin"
# shellcheck disable=SC1090
source "$root/lib/common.sh"
nr_confirm 'BOOTSTRAP debian13 /dev/sda1'
read -r stolen
test "$stolen" = eaten-by-child
nr_confirm 'INSTALL-GRUB /dev/sda'
echo CONFIRM_OK
"""
        result = subprocess.run(
            ['bash', '-c', script, 'confirm-test', str(ROOT)],
            capture_output=True, text=True)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('CONFIRM_OK', result.stdout)

    def test_confirm_isolate_hides_stdin_from_children(self):
        script = r"""
set -euo pipefail
root=$1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf 'BOOTSTRAP debian13 /dev/sda1\nINSTALL-GRUB /dev/sda\n' > "$tmp/confirm"
printf 'eaten-by-child\n' > "$tmp/stdin"
exec 3<"$tmp/confirm" <"$tmp/stdin"
# shellcheck disable=SC1090
source "$root/lib/common.sh"
nr_confirm_isolate
if read -r stolen; then
    printf 'child still saw stdin: %s\n' "$stolen" >&2
    exit 1
fi
nr_confirm 'BOOTSTRAP debian13 /dev/sda1'
nr_confirm 'INSTALL-GRUB /dev/sda'
echo ISOLATE_OK
"""
        result = subprocess.run(
            ['bash', '-c', script, 'confirm-test', str(ROOT)],
            capture_output=True, text=True)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('ISOLATE_OK', result.stdout)
