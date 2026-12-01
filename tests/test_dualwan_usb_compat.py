"""Regression tests for USB WAN / Dual-WAN (wan1) and Fail-Closed IPv4 egress checks."""
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from test_partial_reload import ROOT, SSCONFIG_PATH, extract_shell_function


SS_BASE_PATH = ROOT / "fancyss" / "scripts" / "ss_base.sh"
SS_BASE_DNS_PATH = ROOT / "fancyss" / "scripts" / "ss_base_dns.sh"
ASP_PATH = ROOT / "fancyss" / "webs" / "Module_shadowsocks.asp"

BASE_WAN_FUNCTIONS = "\n".join(
    extract_shell_function(SS_BASE_PATH, name)
    for name in (
        "__valid_ip",
        "fss_is_valid_wan_ipv4",
        "fss_wan_configured_ifaces",
        "fss_wan_default_ipv4_ifaces",
        "fss_wan_unit_order",
        "fss_filter_valid_dns_list",
        "fss_get_active_wan_dns_raw",
        "fss_get_iface_ipv4",
        "fss_get_active_wan_ipaddr_with_src",
        "fss_get_active_wan_ipaddr",
        "fss_get_active_wan_realip_with_src",
        "fss_get_active_wan_netmask",
    )
)

SSCONFIG_WAN_FUNCTIONS = "\n".join(
    extract_shell_function(SSCONFIG_PATH, name)
    for name in (
        "refresh_runtime_context",
        "ipv4_probe_wan_iface",
        "ipv4_probe_dns_servers",
        "ipv4_probe_resolve_host",
        "check_internet6_pre",
        "detect_chn_public_ip_url",
        "check_chn_public_ip",
        "get_wan0_cidr",
    )
)

SMARTDNS_WAN_FUNCTIONS = "\n".join(
    extract_shell_function(SS_BASE_DNS_PATH, name)
    for name in (
        "smartdns_get_wan_dns_raw",
        "smartdns_get_isp_dns_slot",
    )
)


def run_sh(script: str, *, cwd: Path, env: dict | None = None) -> subprocess.CompletedProcess:
    busybox = os.environ.get("FSS_TEST_BUSYBOX")
    shell = [busybox, "ash"] if busybox else ["/bin/sh"]
    full_env = dict(os.environ)
    if env:
        full_env.update(env)
    return subprocess.run(
        [*shell, "-c", script],
        cwd=cwd,
        env=full_env,
        capture_output=True,
        text=True,
        timeout=10,
    )


def nvram_mock(values: dict[str, str]) -> str:
    cases = []
    for key, val in values.items():
        escaped = val.replace("'", "'\"'\"'")
        cases.append(f"        {key}) printf '%s\\n' '{escaped}' ;;")
    body = "\n".join(cases)
    return f"""
nvram() {{
    [ "$1" = "get" ] || return 0
    case "$2" in
{body}
    esac
}}
"""


RT_BE58_GO_USB_NVRAM = {
    "wan_unit": "1",
    "wan0_primary": "0",
    "wan1_primary": "1",
    "wan0_state_t": "4",
    "wan1_state_t": "2",
    "wan0_ifname": "eth1",
    "wan0_gw_ifname": "eth1",
    "wan0_ipaddr": "0.0.0.0",
    "wan0_netmask": "0.0.0.0",
    "wan0_dns": "",
    "wan0_dns_r": "10.0.0.1",
    "wan0_realip_ip": "",
    "wan1_ifname": "eth2",
    "wan1_gw_ifname": "eth2",
    "wan1_ipaddr": "192.168.0.129",
    "wan1_netmask": "255.255.255.0",
    "wan1_dns": "192.168.0.1",
    "wan1_dns_r": "192.168.0.1",
    "wan1_realip_ip": "223.104.82.190",
    "wan_dns": "192.168.0.1",
    "wan_ipaddr": "192.168.0.129",
    "usb_modem_act_dev": "eth2",
    "lan_ipaddr": "192.168.50.1",
}


class DualWanUsbCompatTests(unittest.TestCase):
    def test_wan1_usb_realip_and_wan_ip_succeed_locally_during_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            chnroute = root / "chnroute.txt"
            chnroute.write_text("223.104.0.0/16\n", encoding="utf-8")
            fns = SSCONFIG_WAN_FUNCTIONS.replace("/koolshare/ss/rules/chnroute.txt", str(chnroute))
            script = (
                BASE_WAN_FUNCTIONS
                + "\n"
                + fns
                + nvram_mock(RT_BE58_GO_USB_NVRAM)
                + r"""
echo_date() { printf '%s\n' "$*"; }
close_in_five() { echo "CLOSED:$1"; exit 42; }
ip() {
    if [ "$1" = "-4" ] && [ "$2" = "route" ]; then
        printf 'default via 192.168.0.1 dev eth2\n'
    fi
}
run() { echo "UNEXPECTED_RUN:$*" >> calls; return 99; }
FSS_FAIL_CLOSED_RESTART=1
ss_basic_mode=7
REMOTE_IP_OUT=""
check_chn_public_ip
"""
            )
            res = run_sh(script, cwd=root)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertFalse((root / "calls").exists(), "should not invoke curl/dns when wan1_realip_ip is cached")
            self.assertIn("223.104.82.190", res.stdout)
            self.assertIn("nvram: wan1_realip_ip", res.stdout)
            self.assertIn("192.168.0.129", res.stdout)
            self.assertNotIn("0.0.0.0", res.stdout)

    def test_fail_closed_without_realip_resolves_via_wan1_dns_and_binds_eth2(self):
        nv = dict(RT_BE58_GO_USB_NVRAM, wan1_realip_ip="", wan0_realip_ip="198.51.100.9")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            chnroute = root / "chnroute.txt"
            chnroute.write_text("223.104.0.0/16\n", encoding="utf-8")
            fns = SSCONFIG_WAN_FUNCTIONS.replace("/koolshare/ss/rules/chnroute.txt", str(chnroute))
            script = (
                BASE_WAN_FUNCTIONS
                + "\n"
                + fns
                + nvram_mock(nv)
                + r"""
echo_date() { printf '%s\n' "$*"; }
close_in_five() { echo "CLOSED:$1"; exit 42; }
ip() {
    if [ "$1" = "-4" ] && [ "$2" = "route" ]; then
        printf 'default via 192.168.0.1 dev eth2\n'
    fi
}
run() {
    if [ "$1" = "dnsclient" ]; then
        shift
        server=""
        host=""
        for a do
            case "$a" in
                @*) server="${a#@}" ;;
                *) host="$a" ;;
            esac
        done
        printf '%s %s\n' "$server" "$host" >> dns_log
        if [ "$server" = "192.168.0.1" ] && [ "$host" = "ip.clang.cn" ]; then
            printf '120.24.10.20\n'
            return 0
        fi
        return 1
    fi
    printf '%s\n' "$*" >> curl_log
    printf '223.104.82.190\n'
    return 0
}
FSS_FAIL_CLOSED_RESTART=1
IPV4_PROBE_RESOLV_FILE="/nonexistent"
ss_basic_mode=7
REMOTE_IP_OUT=""
check_chn_public_ip
"""
            )
            res = run_sh(script, cwd=root)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            dns_lines = (root / "dns_log").read_text(encoding="utf-8").splitlines()
            curl_lines = (root / "curl_log").read_text(encoding="utf-8").splitlines()
            self.assertEqual(dns_lines, ["192.168.0.1 ip.clang.cn"])
            self.assertEqual(len(curl_lines), 1)
            self.assertIn("--interface if!eth2", curl_lines[0])
            self.assertIn("--resolve ip.clang.cn:443:120.24.10.20", curl_lines[0])
            self.assertIn("223.104.82.190", res.stdout)
            self.assertIn("192.168.0.129", res.stdout)

    def test_check_chn_public_ip_all_probes_failed_fail_closed_warns_while_cold_start_aborts(self):
        nv = dict(RT_BE58_GO_USB_NVRAM, wan1_realip_ip="")
        for fail_closed, expected_rc in (("1", 0), ("0", 42)):
            with self.subTest(fail_closed=fail_closed), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                script = (
                    BASE_WAN_FUNCTIONS
                    + "\n"
                    + SSCONFIG_WAN_FUNCTIONS
                    + nvram_mock(nv)
                    + f"""
echo_date() {{ printf '%s\\n' "$*"; }}
close_in_five() {{ echo "CLOSED:$1"; exit 42; }}
ip() {{
    if [ "$1" = "-4" ] && [ "$2" = "route" ]; then
        printf 'default via 192.168.0.1 dev eth2\\n'
    fi
}}
run() {{ return 1; }}
FSS_FAIL_CLOSED_RESTART={fail_closed}
IPV4_PROBE_RESOLV_FILE="/nonexistent"
REMOTE_IP_OUT="null"
check_chn_public_ip
"""
                )
                res = run_sh(script, cwd=root)
                self.assertEqual(res.returncode, expected_rc, res.stdout + res.stderr)
                if fail_closed == "1":
                    self.assertIn("跳过本次归属检查", res.stdout)
                    self.assertNotIn("CLOSED:", res.stdout)
                else:
                    self.assertIn("CLOSED:flag", res.stdout)

    def test_wan_ipaddr_falls_back_to_default_usb_iface_when_nvram_is_zero(self):
        nv = dict(
            RT_BE58_GO_USB_NVRAM,
            wan0_ipaddr="0.0.0.0",
            wan1_ipaddr="0.0.0.0",
            wan_ipaddr="0.0.0.0",
            wan1_ifname="usb0",
            wan1_gw_ifname="usb0",
            usb_modem_act_dev="usb0",
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            script = (
                BASE_WAN_FUNCTIONS
                + nvram_mock(nv)
                + r"""
ip() {
    if [ "$1" = "-4" ] && [ "$2" = "route" ]; then
        printf 'default dev tun11\ndefault via 192.168.42.129 dev usb0\n'
    elif [ "$1 $2 $5" = "-4 addr tun11" ]; then
        printf '    inet 10.8.0.2/24 scope global tun11\n'
    elif [ "$1" = "-4" ] && [ "$2" = "addr" ] && [ "$5" = "usb0" ]; then
        printf '33: usb0: <UP>\n    inet 192.168.42.50/24 brd 192.168.42.255 scope global usb0\n'
    fi
}
ifconfig() { return 1; }
fss_get_active_wan_ipaddr_with_src
"""
            )
            res = run_sh(script, cwd=root)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertEqual(res.stdout.strip(), "192.168.42.50|iface usb0")

    def test_refresh_runtime_context_and_cidr_use_active_wan1(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            script = (
                BASE_WAN_FUNCTIONS
                + "\n"
                + SSCONFIG_WAN_FUNCTIONS
                + nvram_mock(RT_BE58_GO_USB_NVRAM)
                + r"""
dbus() { :; }
ip() {
    if [ "$1" = "-4" ] && [ "$2" = "route" ]; then
        printf 'default via 192.168.0.1 dev eth2\n'
    fi
}
THREAD=2
ss_basic_version_local="3.6.6"
refresh_runtime_context
printf 'ISP_DNS1=%s\nISP_DNS2=%s\nWAN_IPADDR=%s\nCIDR=%s\n' \
    "$ISP_DNS1" "$ISP_DNS2" "$WAN_IPADDR" "$(get_wan0_cidr)"
"""
            )
            res = run_sh(script, cwd=root)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("ISP_DNS1=192.168.0.1", res.stdout)
            self.assertIn("WAN_IPADDR=192.168.0.129", res.stdout)
            self.assertIn("CIDR=192.168.0.129/24", res.stdout)

    def test_smartdns_wan_dns_skips_stale_wan0_dns_r_when_wan1_active(self):
        for with_base in (True, False):
            for case_name, overrides, expected in (
                ("wan1_dns_direct", {}, "192.168.0.1"),
                (
                    "wan_dns_before_stale_wan0_dns_r",
                    {"wan1_dns": "", "wan1_dns_r": "", "wan_dns": "172.16.0.53", "wan0_dns_r": "10.0.0.1"},
                    "172.16.0.53",
                ),
            ):
                with self.subTest(with_base=with_base, case=case_name), tempfile.TemporaryDirectory() as tmp:
                    nv = dict(RT_BE58_GO_USB_NVRAM, **overrides)
                    prefix = BASE_WAN_FUNCTIONS + "\n" if with_base else ""
                    script = (
                        prefix
                        + SMARTDNS_WAN_FUNCTIONS
                        + nvram_mock(nv)
                        + """
ip() { printf 'default via 192.168.0.1 dev eth2\\n'; }
smartdns_get_wan_dns_raw
"""
                    )
                    res = run_sh(script, cwd=Path(tmp))
                    self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                    self.assertEqual(res.stdout.strip(), expected)

    def test_ipv4_probe_wan_iface_supports_usb_modem_and_ecmp_multipath(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ecmp_routes = (
                "default\n"
                "\tnexthop via 192.168.0.1 dev eth2 weight 1\n"
                "\tnexthop via 10.0.0.1 dev eth1 weight 3\n"
            )
            for name, nv_overrides, routes, expected in (
                ("ecmp_multipath", {}, ecmp_routes, "eth2"),
                (
                    "usb_modem_act_dev",
                    {"wan1_ifname": "", "wan1_gw_ifname": "", "usb_modem_act_dev": "usb0"},
                    "default via 192.168.42.129 dev usb0",
                    "usb0",
                ),
                ("reject_vpn", {}, "default dev tun11", ""),
            ):
                with self.subTest(case=name):
                    nv = dict(RT_BE58_GO_USB_NVRAM, **nv_overrides)
                    script = (
                        BASE_WAN_FUNCTIONS + "\n" + SSCONFIG_WAN_FUNCTIONS
                        + nvram_mock(nv)
                        + f"""
ip() {{ printf '%s\\n' '{routes}'; }}
ipv4_probe_wan_iface
"""
                    )
                    res = run_sh(script, cwd=root)
                    self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                    self.assertEqual(res.stdout.strip(), expected)

    def test_check_internet6_pre_handles_eth1_eth2_br0_and_rejects_ula(self):
        cases = (
            (
                "usb_eth2_multiline",
                "dhcp6",
                "19: eth0: <UP> master br0\n    link/ether aa:bb:cc:dd:ee:ff\n"
                "33: eth2: <UP>\n    link/ether 5c:4d:bf:b2:4e:19\n"
                "    inet 192.168.0.129/24 brd 192.168.0.255 scope global eth2\n"
                "       valid_lft forever preferred_lft forever\n"
                "    inet6 2409:8a00:1234::10/64 scope global dynamic\n",
                0,
                "1",
            ),
            (
                "br0_pd_only",
                "dhcp6",
                "25: br0: <UP>\n    inet 192.168.50.1/24 scope global br0\n"
                "    inet6 240e:3b0:1234::1/64 scope global\n",
                0,
                "1",
            ),
            (
                "br0_ula_only_rejected",
                "dhcp6",
                "25: br0: <UP>\n    inet6 fd12:3456:789a::1/64 scope global\n",
                1,
                "0",
            ),
            (
                "ipv6_disabled",
                "disabled",
                "33: eth2: <UP>\n    inet6 2409:8a00:1234::10/64 scope global\n",
                1,
                "0",
            ),
        )
        for name, v6_svc, ip_out, expected_rc, expected_flag in cases:
            with self.subTest(case=name), tempfile.TemporaryDirectory() as tmp:
                nv = dict(RT_BE58_GO_USB_NVRAM, ipv6_service=v6_svc)
                script = (
                    BASE_WAN_FUNCTIONS
                    + "\n"
                    + SSCONFIG_WAN_FUNCTIONS
                    + nvram_mock(nv)
                    + f"""
ip() {{
    if [ "$1" = "addr" ]; then
        cat <<'EOF'
{ip_out}
EOF
    elif [ "$1" = "-4" ] && [ "$2" = "route" ]; then
        printf 'default via 192.168.0.1 dev eth2\\n'
    fi
}}
check_internet6_pre
rc=$?
printf 'INTERNET6=%s\\n' "$INTERNET6"
exit "$rc"
"""
                )
                res = run_sh(script, cwd=Path(tmp))
                self.assertEqual(res.returncode, expected_rc, res.stdout + res.stderr)
                self.assertIn(f"INTERNET6={expected_flag}", res.stdout)

    def test_asp_isp_dns_js_selects_active_wan1_over_stale_wan0_dns_r(self):
        asp_text = ASP_PATH.read_text(encoding="utf-8")
        m = re.search(
            r"(var isp_wan_unit='<% nvram_get\(\"wan_unit\"\); %>';.*?var isp_dns_2=isp_dns_list\[1\];)",
            asp_text,
            re.S,
        )
        self.assertIsNotNone(m, "expected active-WAN ISP DNS JS block in Module_shadowsocks.asp")
        snippet = m.group(1)

        node = shutil.which("node") or shutil.which("node.exe")
        if not node:
            self.skipTest("node not installed")

        for case_name, nv, expected_1, expected_2 in (
            ("wan1_active_usb", RT_BE58_GO_USB_NVRAM, "192.168.0.1", ""),
            ("wan1_missing_flags", dict(RT_BE58_GO_USB_NVRAM, wan_unit="", wan0_primary="", wan1_primary=""), "192.168.0.1", ""),
            (
                "wan1_fallback_to_wan_dns",
                dict(RT_BE58_GO_USB_NVRAM, wan1_dns="", wan1_dns_r="", wan_dns="114.114.114.114 223.5.5.5"),
                "114.114.114.114",
                "223.5.5.5",
            ),
            (
                "wan0_active_wired",
                dict(RT_BE58_GO_USB_NVRAM, wan_unit="0", wan0_primary="1", wan1_primary="0", wan0_dns="202.96.134.133 202.96.128.86"),
                "202.96.134.133",
                "202.96.128.86",
            ),
            (
                "all_invalid_defaults_alidns",
                dict(RT_BE58_GO_USB_NVRAM, wan0_dns="0.0.0.0", wan0_dns_r="127.0.0.1", wan1_dns="0.0.0.0", wan1_dns_r="", wan_dns=""),
                "223.5.5.5",
                "223.6.6.6",
            ),
        ):
            with self.subTest(case=case_name):
                rendered = re.sub(
                    r'<%\s*nvram_get\("([^"]+)"\);\s*%>',
                    lambda match: nv.get(match.group(1), ""),
                    snippet,
                )
                js = rendered + "\nconsole.log(JSON.stringify([isp_dns_1 || '', isp_dns_2 || '']));\n"
                proc = subprocess.run([node, "-e", js], capture_output=True, text=True, timeout=5)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertEqual(proc.stdout.strip(), f'["{expected_1}","{expected_2}"]')


if __name__ == "__main__":
    unittest.main()
