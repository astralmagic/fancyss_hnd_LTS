"""Exercise the router startup precheck without requiring a network connection."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from test_partial_reload import SSCONFIG_PATH, extract_shell_function


HUAWEI = "http://connectivitycheck.platform.hicloud.com/generate_204"
XIAOMI = "http://connect.rom.miui.com/generate_204"
FUNCTIONS = "\n".join(extract_shell_function(SSCONFIG_PATH, name) for name in (
    "ipv4_probe_wan_iface", "check_internet4", "check_internet",
))
FIXTURE = r"""
echo_date() { echo "$*"; }
close_in_five() { echo "closed $1"; exit 42; }
check_internet6_pre() { INTERNET6=0; }
ping() {
    echo "$5" >> pings
    [ "$5" = "$ping_ok" ] || return 1
    echo 'round-trip min/avg/max = 9.011/9.011/9.011 ms'
}
nvram() {
    case "$2" in
        wan0_ifname) echo eth0 ;;
        wan1_pppoe_ifname) echo ppp1 ;;
    esac
}
ip() {
    [ "$*" = "-4 route show default" ] || exit 90
    printf '%s\n' "$routes"
}
run() {
    for arg do printf '%s\n' "$arg" >> curl_args; done
    case "$arg" in
        *hicloud.com/*) result=$first ;;
        *miui.com/*) result=$second ;;
        *) return 91 ;;
    esac
    printf '%s' "${result%:*}"
    return "${result#*:}"
}
check_internet
"""


class IPv4StartupProbeTests(unittest.TestCase):
    def probe(self, *, ping_ok="", first="000:28", second="000:28",
              routes="default dev tun11\ndefault via 192.0.2.1 dev ppp1\ndefault dev eth0",
              skip=False, expected_rc=0):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("pings", "curl_args"):
                (root / name).touch()
            busybox = os.environ.get("FSS_TEST_BUSYBOX")
            shell = [busybox, "ash"] if busybox else ["/bin/sh"]
            result = subprocess.run(
                [*shell, "-c", FUNCTIONS + "\n" + FIXTURE], cwd=root,
                env=dict(os.environ, routes=routes, ping_ok=ping_ok, first=first,
                         second=second, ss_basic_nonetcheck="1" if skip else "0",
                         PING4_RET=""), capture_output=True, text=True, timeout=5,
            )
            self.assertEqual(result.returncode, expected_rc, result.stdout + result.stderr)
            return (result.stdout, (root / "pings").read_text().splitlines(),
                    (root / "curl_args").read_text().splitlines())

    def curl_args(self, iface, url):
        return ["curl-fancyss", "-q", "-4", "-s", "--noproxy", "*", "--interface",
                "if!" + iface, "--connect-timeout", "2", "--max-time", "3",
                "-o", "/dev/null", "-w", "%{http_code}", url]

    def test_ping_success_skips_http(self):
        log, pings, curl = self.probe(ping_ok="119.29.29.29")
        self.assertEqual(pings, ["223.5.5.5", "119.29.29.29"])
        self.assertIn("9.011 ms", log)
        self.assertEqual(curl, [])

    def test_icmp_blocked_http_204_on_selected_wan(self):
        log, pings, curl = self.probe(first="204:0")
        self.assertEqual(len(pings), 5)
        self.assertEqual(curl, self.curl_args("ppp1", HUAWEI))
        self.assertIn("HTTP 204", log)

    def test_second_endpoint_recovers_on_ethernet_wan(self):
        log, _, curl = self.probe(second="204:0", routes="default via 192.0.2.1 dev eth0")
        self.assertEqual(curl, self.curl_args("eth0", HUAWEI) + self.curl_args("eth0", XIAOMI))
        self.assertIn("curl=28", log)
        self.assertIn("HTTP 204", log)

    def test_offline_portal_and_incomplete_responses_stop_startup(self):
        for first, second in [("000:28", "000:6"), ("302:0", "200:0"), ("204:18", "511:0")]:
            with self.subTest(first=first, second=second):
                log, _, curl = self.probe(first=first, second=second, expected_rc=42)
                self.assertEqual(curl, self.curl_args("ppp1", HUAWEI) + self.curl_args("ppp1", XIAOMI))
                self.assertIn("closed flag", log)

    def test_no_wan_route_does_not_probe_another_interface(self):
        for routes in ("", "default dev tun11"):
            with self.subTest(routes=routes):
                log, _, curl = self.probe(routes=routes, first="204:0", expected_rc=42)
                self.assertEqual(curl, [])
                self.assertIn("WAN 默认路由", log)

    def test_explicit_skip_bypasses_both_probes(self):
        _, pings, curl = self.probe(skip=True, expected_rc=1)
        self.assertEqual((pings, curl), ([], []))


if __name__ == "__main__":
    unittest.main()
