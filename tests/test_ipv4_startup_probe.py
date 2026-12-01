"""Exercise the router startup precheck without requiring a network connection."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from test_partial_reload import ROOT, SSCONFIG_PATH, extract_shell_function


HUAWEI = "http://connectivitycheck.platform.hicloud.com/generate_204"
XIAOMI = "http://connect.rom.miui.com/generate_204"
WAN_BASE = ROOT / "fancyss/scripts/ss_base.sh"
FUNCTIONS = "\n".join(extract_shell_function(WAN_BASE, name) for name in (
    "fss_wan_configured_ifaces", "fss_wan_default_ipv4_ifaces",
)) + "\n" + "\n".join(extract_shell_function(SSCONFIG_PATH, name) for name in (
    "ipv4_probe_wan_iface", "ipv4_probe_dns_servers", "ipv4_probe_resolve_host",
    "check_internet4", "check_internet",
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
        wan0_dns) printf '%s\n' "${wan0_dns:-}" ;;
        wan1_dns) printf '%s\n' "${wan1_dns:-}" ;;
    esac
}
ip() {
    [ "$*" = "-4 route show default" ] || exit 90
    printf '%s\n' "$routes"
}
run() {
    if [ "$1" = "dnsclient" ]; then
        shift
        server=""
        host=""
        for arg do
            case "$arg" in
                @*) server="${arg#@}" ;;
                *) host="$arg" ;;
            esac
        done
        printf '%s %s\n' "$server" "$host" >> dns_queries
        [ -n "${dns_ok_server:-}" ] && [ "$server" = "$dns_ok_server" ] || return 1
        case "$host" in
            *hicloud.com) printf '%s\n' "${dns_ip_first:-}" ;;
            *miui.com) printf '%s\n' "${dns_ip_second:-}" ;;
            *) return 1 ;;
        esac
        return 0
    fi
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
              skip=False, expected_rc=0, wan0_dns="", wan1_dns="", resolv_lines="",
              fail_closed="0", dns_ok_server="", dns_ip_first="", dns_ip_second=""):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("pings", "curl_args", "dns_queries"):
                (root / name).touch()
            resolv = root / "resolv.dnsmasq"
            if resolv_lines:
                resolv.write_text(resolv_lines, encoding="utf-8")
            busybox = os.environ.get("FSS_TEST_BUSYBOX")
            shell = [busybox, "ash"] if busybox else ["/bin/sh"]
            result = subprocess.run(
                [*shell, "-c", FUNCTIONS + "\n" + FIXTURE], cwd=root,
                env=dict(os.environ, routes=routes, ping_ok=ping_ok, first=first,
                         second=second, ss_basic_nonetcheck="1" if skip else "0",
                         PING4_RET="", wan0_dns=wan0_dns, wan1_dns=wan1_dns,
                         IPV4_PROBE_RESOLV_FILE=str(resolv),
                         FSS_FAIL_CLOSED_RESTART=fail_closed,
                         dns_ok_server=dns_ok_server, dns_ip_first=dns_ip_first,
                         dns_ip_second=dns_ip_second),
                capture_output=True, text=True, timeout=5,
            )
            self.assertEqual(result.returncode, expected_rc, result.stdout + result.stderr)
            return (result.stdout, (root / "pings").read_text().splitlines(),
                    (root / "curl_args").read_text().splitlines(),
                    (root / "dns_queries").read_text().splitlines())

    def curl_args(self, iface, url, resolve=None):
        args = ["curl-fancyss", "-q", "-4", "-s", "--noproxy", "*", "--interface", "if!" + iface]
        if resolve:
            args.extend(["--resolve", resolve])
        args.extend(["--connect-timeout", "2", "--max-time", "3", "-o", "/dev/null", "-w", "%{http_code}", url])
        return args

    def test_ping_success_skips_http(self):
        log, pings, curl, dns = self.probe(ping_ok="119.29.29.29")
        self.assertEqual(pings, ["223.5.5.5", "119.29.29.29"])
        self.assertIn("9.011 ms", log)
        self.assertEqual(curl, [])
        self.assertEqual(dns, [])

    def test_icmp_blocked_http_204_on_selected_wan(self):
        log, pings, curl, _ = self.probe(first="204:0")
        self.assertEqual(len(pings), 5)
        self.assertEqual(curl, self.curl_args("ppp1", HUAWEI))
        self.assertIn("HTTP 204", log)

    def test_fail_closed_restart_resolves_via_wan_dns_and_skips_router_ipset(self):
        log, _, curl, dns = self.probe(
            first="204:0",
            wan0_dns="127.0.0.1 8.8.8.8 202.96.134.133",
            resolv_lines="server=/example.com/198.51.100.9\nserver=198.51.100.53#53\n",
            fail_closed="1",
            dns_ok_server="223.5.5.5",
            dns_ip_first="198.51.100.20",
        )
        self.assertEqual(
            dns,
            [
                "202.96.134.133 connectivitycheck.platform.hicloud.com",
                "198.51.100.53 connectivitycheck.platform.hicloud.com",
                "223.5.5.5 connectivitycheck.platform.hicloud.com",
            ],
        )
        self.assertEqual(
            curl,
            self.curl_args("ppp1", HUAWEI, "connectivitycheck.platform.hicloud.com:80:198.51.100.20"),
        )
        self.assertIn("HTTP 204", log)

    def test_second_endpoint_recovers_on_ethernet_wan(self):
        log, _, curl, _ = self.probe(second="204:0", routes="default via 192.0.2.1 dev eth0")
        self.assertEqual(curl, self.curl_args("eth0", HUAWEI) + self.curl_args("eth0", XIAOMI))
        self.assertIn("curl=28", log)
        self.assertIn("HTTP 204", log)

    def test_offline_portal_and_incomplete_responses_stop_startup(self):
        for first, second in [("000:28", "000:6"), ("302:0", "200:0"), ("204:18", "511:0")]:
            with self.subTest(first=first, second=second):
                log, _, curl, _ = self.probe(first=first, second=second, expected_rc=42)
                self.assertEqual(curl, self.curl_args("ppp1", HUAWEI) + self.curl_args("ppp1", XIAOMI))
                self.assertIn("closed flag", log)

    def test_no_wan_route_does_not_probe_another_interface(self):
        for routes in ("", "default dev tun11"):
            with self.subTest(routes=routes):
                log, _, curl, dns = self.probe(routes=routes, first="204:0", expected_rc=42)
                self.assertEqual(curl, [])
                self.assertEqual(dns, [])
                self.assertIn("WAN 默认路由", log)

    def test_explicit_skip_bypasses_both_probes(self):
        _, pings, curl, dns = self.probe(skip=True, expected_rc=1)
        self.assertEqual((pings, curl, dns), ([], [], []))


if __name__ == "__main__":
    unittest.main()
