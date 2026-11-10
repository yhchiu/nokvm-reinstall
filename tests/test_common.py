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
