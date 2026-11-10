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

    def test_interface_rejects_shell_metacharacters(self):
        self.assertEqual(0, bash('nr_safe_iface eno1').returncode)
        self.assertNotEqual(0, bash("nr_safe_iface 'eth0;reboot'").returncode)

    def test_cidr(self):
        self.assertEqual(0, bash('nr_cidr 192.0.2.10/24').returncode)
        self.assertNotEqual(0, bash('nr_cidr 192.0.2.10/33').returncode)
        self.assertEqual('255.255.255.0', bash('nr_prefix_netmask 24').stdout.strip())
        self.assertEqual('255.255.255.254', bash('nr_prefix_netmask 31').stdout.strip())
