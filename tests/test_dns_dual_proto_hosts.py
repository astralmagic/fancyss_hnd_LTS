from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BASE_SH = ROOT / "fancyss/scripts/ss_base.sh"
SSCONFIG = ROOT / "fancyss/ss/ssconfig.sh"
DNSMASQ_POSTCONF = ROOT / "fancyss/ss/rules/dnsmasq.postconf"


def extract_shell_functions(path: Path, *names: str) -> str:
    lines = path.read_text(encoding="utf-8").splitlines()
    blocks = []
    for name in names:
        start = None
        for idx, line in enumerate(lines):
            if line.startswith(f"{name}() {{") or line.startswith(f"{name}(){{"):
                start = idx
                break
        if start is None:
            raise AssertionError(f"Function {name} not found in {path}")
        block = []
        for line in lines[start:]:
            block.append(line)
            if line == "}":
                blocks.append("\n".join(block))
                break
        else:
            raise AssertionError(f"Function {name} did not terminate in {path}")
    return "\n\n".join(blocks)


def run_bash(script: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    return subprocess.run(
        ["bash", "-e", "-c", script],
        capture_output=True,
        text=True,
        env=merged_env,
    )


class DualProtocolSocketCheckTests(unittest.TestCase):
    def setUp(self):
        self.funcs = extract_shell_functions(
            BASE_SH,
            "fss_listening_socket_inodes",
            "fss_port_listened_by_bins",
            "fss_port_listened_by_bins_proto",
            "detect_running_status3",
        )

    def test_netstat_checks_both_tcp_and_udp_with_bind_addr_and_owner(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            (root / "proc/net").mkdir(parents=True)
            (bin_dir / "pidof").write_text("#!/bin/sh\necho 100\n")
            (bin_dir / "pidof").chmod(0o755)
            netstat_path = bin_dir / "netstat"
            netstat_path.chmod(0o755) if netstat_path.exists() else None

            def check_case(netstat_out: str, cmd: str) -> int:
                netstat_path.write_text(f"#!/bin/sh\ncat <<'EOF'\n{netstat_out}\nEOF\n")
                netstat_path.chmod(0o755)
                res = run_bash(
                    self.funcs + "\n" + cmd,
                    env={
                        "PATH": f"{bin_dir}:{os.environ['PATH']}",
                        "FSS_PROC_ROOT": str(root / "proc"),
                    },
                )
                return res.returncode

            # UDP-only must FAIL when requiring both
            udp_only = "udp        0      0 :::7913                 :::*                                100/smartdns"
            self.assertEqual(check_case(udp_only, "fss_port_listened_by_bins_proto 7913 udp '::' smartdns"), 0)
            self.assertNotEqual(check_case(udp_only, "fss_port_listened_by_bins_proto 7913 tcp '::' smartdns"), 0)
            self.assertNotEqual(check_case(udp_only, "fss_port_listened_by_bins_proto 7913 both '::' smartdns"), 0)

            # TCP-only must FAIL when requiring both
            tcp_only = "tcp6       0      0 :::7913                 :::*                    LISTEN      100/smartdns"
            self.assertEqual(check_case(tcp_only, "fss_port_listened_by_bins_proto 7913 tcp '::' smartdns"), 0)
            self.assertNotEqual(check_case(tcp_only, "fss_port_listened_by_bins_proto 7913 both '::' smartdns"), 0)

            # Split ownership (UDP owned by smartdns, TCP owned by dnsmasq) must FAIL for smartdns
            split_owner = (
                "udp6       0      0 :::53                   :::*                                100/smartdns\n"
                "tcp6       0      0 :::53                   :::*                    LISTEN      200/dnsmasq"
            )
            self.assertNotEqual(check_case(split_owner, "fss_port_listened_by_bins_proto 53 both '::' smartdns"), 0)

            # Wrong bind address (127.0.0.1 when :: expected, or :: when 127.0.0.1 expected) must FAIL
            loopback_both = (
                "udp        0      0 127.0.0.1:10086         0.0.0.0:*                           100/smartdns\n"
                "tcp        0      0 127.0.0.1:10086         0.0.0.0:*               LISTEN      100/smartdns"
            )
            self.assertEqual(check_case(loopback_both, "fss_port_listened_by_bins_proto 10086 both '127.0.0.1' smartdns"), 0)
            self.assertNotEqual(check_case(loopback_both, "fss_port_listened_by_bins_proto 10086 both '::' smartdns"), 0)

            wildcard_both = (
                "udp6       0      0 :::7913                 :::*                                100/chinadns-ng\n"
                "tcp6       0      0 :::7913                 :::*                    LISTEN      100/chinadns-ng"
            )
            self.assertEqual(check_case(wildcard_both, "fss_port_listened_by_bins_proto 7913 both '::' chinadns-ng"), 0)
            self.assertNotEqual(check_case(wildcard_both, "fss_port_listened_by_bins_proto 7913 both '127.0.0.1' chinadns-ng"), 0)

            # IPv4-only 0.0.0.0:7913 must FAIL when requiring IPv6 wildcard :: / [::],
            # while passing when 0.0.0.0 is explicitly requested.
            ipv4_only_both = (
                "udp        0      0 0.0.0.0:7913            0.0.0.0:*                           100/smartdns\n"
                "tcp        0      0 0.0.0.0:7913            0.0.0.0:*               LISTEN      100/smartdns"
            )
            self.assertEqual(check_case(ipv4_only_both, "fss_port_listened_by_bins_proto 7913 both '0.0.0.0' smartdns"), 0)
            self.assertNotEqual(check_case(ipv4_only_both, "fss_port_listened_by_bins_proto 7913 both '::' smartdns"), 0)
            self.assertNotEqual(check_case(ipv4_only_both, "fss_port_listened_by_bins_proto 7913 both '[::]' smartdns"), 0)

            # Mixed IPv6 UDP + IPv4-only TCP must FAIL when requiring :: on both protocols
            mixed_v4_tcp_v6_udp = (
                "udp6       0      0 :::7913                 :::*                                100/smartdns\n"
                "tcp        0      0 0.0.0.0:7913            0.0.0.0:*               LISTEN      100/smartdns"
            )
            self.assertNotEqual(check_case(mixed_v4_tcp_v6_udp, "fss_port_listened_by_bins_proto 7913 both '::' smartdns"), 0)

    def test_proc_fallback_checks_both_protocols_and_bind_addr(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "proc/net").mkdir(parents=True)
            (root / "proc/101/fd").mkdir(parents=True)
            (root / "proc/202/fd").mkdir(parents=True)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            # Firmware netstat without PID/program column
            (bin_dir / "netstat").write_text("#!/bin/sh\necho 'udp 0 0 :::7913 :::* -'\n")
            (bin_dir / "netstat").chmod(0o755)
            (bin_dir / "pidof").write_text(
                "#!/bin/sh\n"
                '[ "$1" = smartdns ] && echo 101\n'
                '[ "$1" = blocker ] && echo 202\n'
                "exit 0\n"
            )
            (bin_dir / "pidof").chmod(0o755)

            # 7913 = 0x1EE9, 10086 = 0x2766
            (root / "proc/net/udp6").write_text(
                "sl local_address rem_address st tx_queue rx_queue tr tm->when retrnsmt uid timeout inode\n"
                "0: 00000000000000000000000000000000:1EE9 00000000000000000000000000000000:0000 07 0:0 0:0 0 0 0 9001\n"
            )
            (root / "proc/net/tcp6").write_text(
                "sl local_address rem_address st tx_queue rx_queue tr tm->when retrnsmt uid timeout inode\n"
                "0: 00000000000000000000000000000000:1EE9 00000000000000000000000000000000:0000 0A 0:0 0:0 0 0 0 9002\n"
            )
            (root / "proc/net/udp").write_text(
                "sl local_address rem_address st tx_queue rx_queue tr tm->when retrnsmt uid timeout inode\n"
                "0: 0100007F:2766 00000000:0000 07 0:0 0:0 0 0 0 9101\n"
                "1: 00000000:1EE9 00000000:0000 07 0:0 0:0 0 0 0 9201\n"
            )
            (root / "proc/net/tcp").write_text(
                "sl local_address rem_address st tx_queue rx_queue tr tm->when retrnsmt uid timeout inode\n"
                "0: 0100007F:2766 00000000:0000 0A 0:0 0:0 0 0 0 9102\n"
                "1: 00000000:1EE9 00000000:0000 0A 0:0 0:0 0 0 0 9202\n"
            )
            # Initially smartdns owns UDP 7913 (9001), blocker owns TCP 7913 (9002) -> conflict!
            (root / "proc/101/fd/3").symlink_to("socket:[9001]")
            (root / "proc/202/fd/3").symlink_to("socket:[9002]")
            # Loopback 10086 owned by smartdns on both UDP and TCP
            (root / "proc/101/fd/4").symlink_to("socket:[9101]")
            (root / "proc/101/fd/5").symlink_to("socket:[9102]")
            # IPv4-only wildcard 0.0.0.0:7913 owned by smartdns on both UDP and TCP (must NOT satisfy ::)
            (root / "proc/101/fd/7").symlink_to("socket:[9201]")
            (root / "proc/101/fd/8").symlink_to("socket:[9202]")

            env = {
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "FSS_PROC_ROOT": str(root / "proc"),
            }
            script = self.funcs + """
usleep() { :; }
echo_date() { :; }
close_in_five() { return 1; }
# Single-protocol conflict on 7913 must reject :: even though IPv4 0.0.0.0:7913 is bound on both
fss_port_listened_by_bins_proto 7913 both '0.0.0.0' smartdns || exit 9
! fss_port_listened_by_bins_proto 7913 both '::' smartdns || exit 10
! detect_running_status3 smartdns 7913 0 1 both '::' || exit 11
# Loopback 10086 passes for 127.0.0.1 but fails for ::
fss_port_listened_by_bins_proto 10086 both 127.0.0.1 smartdns || exit 12
! fss_port_listened_by_bins_proto 10086 both '::' smartdns || exit 13
# Transfer TCP 7913 ownership to smartdns -> now passes
"""
            res = run_bash(script, env=env)
            self.assertEqual(res.returncode, 0, res.stderr)

            (root / "proc/202/fd/3").unlink()
            (root / "proc/101/fd/6").symlink_to("socket:[9002]")
            res2 = run_bash(
                self.funcs + """
usleep() { :; }
echo_date() { :; }
close_in_five() { return 1; }
detect_running_status3 smartdns 7913 0 1 both '::'
""",
                env=env,
            )
            self.assertEqual(res2.returncode, 0, res2.stderr)


class UnifiedLocalHostsTests(unittest.TestCase):
    def test_extracts_precedence_dualstack_and_rejects_unsupported_directives(self):
        funcs = extract_shell_functions(SSCONFIG, "generate_runtime_hosts_file", "prepare_chng_hosts")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            etc = root / "etc"
            etc.mkdir()
            addn_ok = root / "extra_hosts"
            addn_big = root / "adblock_hosts"

            (etc / "hosts").write_text(
                "# Router primary hosts\n"
                "127.0.0.1 localhost.localdomain localhost\n"
                "192.168.50.1 router.asus.com www.asusrouter.com asusrouter.com. RT-AX86U\n"
                "fd00::1 router.asus.com\n"
                "0.0.0.0 blocked.example\n"
                ":: blocked6.example\n"
                "999.1.1.1 invalid.ip\n"
            )
            (etc / "hosts.dnsmasq").write_text(
                "192.168.50.99 router.asus.com\n"  # DHCP spoof attempt: must lose to /etc/hosts
                "192.168.50.88 findasus.local\n"  # must lose to dnsmasq.conf address=
                "192.168.50.20 nas.lan. desktop\n"
                "fd00::20 nas.lan\n"
            )
            addn_ok.write_text(
                "192.168.50.77 nas.lan\n"  # must lose to hosts.dnsmasq
                "192.168.50.30 printer.lan\n"
            )
            # Oversized (>256 KB) adblock file must be skipped
            addn_big.write_text("192.168.50.250 adblock.example\n" * 10000)

            (etc / "dnsmasq.conf").write_text(
                "address=/findasus.local/192.168.50.1\n"
                "address=/.alias1.lan/alias2.lan./192.168.50.2\n"
                "address=/router.asus.com/192.168.50.254\n"  # must lose to /etc/hosts
                "host-record=media.lan,media.local,192.168.50.15,fd00::15,300\n"
                # Unsupported / invalid directives must be rejected
                "address=/#/192.168.50.1\n"
                "address=//192.168.50.1\n"
                "address=/nullsink.lan/\n"
                "address=/zerosink.lan/0.0.0.0\n"
                "address=/zerosink6.lan/::\n"
                "address=/wild*.lan/192.168.50.1\n"
                "cname=alias.lan,router.asus.com\n"
                "srv-host=_sip._tcp.lan,sip.lan,5060\n"
                "txt-record=lan,\"v=spf1\"\n"
                "server=/example.com/8.8.8.8\n"
                "local=/lan/\n"
                "dhcp-host=aa:bb:cc:dd:ee:ff,192.168.50.40,phone\n"
                "conf-script=/tmp/evil.sh\n"
                f"addn-hosts={addn_ok}\n"
                f"addn-hosts={addn_big}\n"
                "addn-hosts=/etc/../etc/shadow\n"
                "addn-hosts=relative/hosts\n"
            )

            out_file = root / "fss_hosts"
            script = funcs + f"""
generate_runtime_hosts_file "{out_file}" "{etc}"
ss_basic_dns_serverx=1
prepare_chng_hosts "{etc}"
"""
            res = run_bash(script)
            self.assertEqual(res.returncode, 0, res.stderr)

            def parse_hosts(path: Path) -> dict[tuple[str, str], str]:
                records: dict[tuple[str, str], str] = {}
                for line in path.read_text(encoding="utf-8").splitlines():
                    parts = line.split()
                    if len(parts) < 2:
                        continue
                    ip = parts[0]
                    fam = "6" if ":" in ip else "4"
                    for host in parts[1:]:
                        key = (fam, host.lower())
                        self.assertNotIn(key, records, f"Duplicate {key} emitted in {path}")
                        records[key] = ip
                return records

            for target in (out_file, etc / "chng_hosts"):
                rec = parse_hosts(target)
                # /etc/hosts wins over dnsmasq.conf and hosts.dnsmasq
                self.assertEqual(rec[("4", "router.asus.com")], "192.168.50.1")
                self.assertEqual(rec[("6", "router.asus.com")], "fd00::1")
                self.assertEqual(rec[("4", "asusrouter.com")], "192.168.50.1")
                self.assertEqual(rec[("4", "www.asusrouter.com")], "192.168.50.1")
                # dnsmasq.conf address= wins over hosts.dnsmasq
                self.assertEqual(rec[("4", "findasus.local")], "192.168.50.1")
                self.assertEqual(rec[("4", "alias1.lan")], "192.168.50.2")
                self.assertEqual(rec[("4", "alias2.lan")], "192.168.50.2")
                # host-record dual-stack with TTL parsed cleanly
                self.assertEqual(rec[("4", "media.lan")], "192.168.50.15")
                self.assertEqual(rec[("6", "media.lan")], "fd00::15")
                self.assertEqual(rec[("4", "media.local")], "192.168.50.15")
                # hosts.dnsmasq wins over addn-hosts
                self.assertEqual(rec[("4", "nas.lan")], "192.168.50.20")
                self.assertEqual(rec[("6", "nas.lan")], "fd00::20")
                self.assertEqual(rec[("4", "desktop")], "192.168.50.20")
                # safe addn-hosts included
                self.assertEqual(rec[("4", "printer.lan")], "192.168.50.30")
                # rejected entries absent
                all_hosts = {h for _, h in rec}
                for forbidden in (
                    "blocked.example",
                    "blocked6.example",
                    "invalid.ip",
                    "nullsink.lan",
                    "zerosink.lan",
                    "zerosink6.lan",
                    "wild*.lan",
                    "alias.lan",
                    "phone",
                    "adblock.example",
                ):
                    self.assertNotIn(forbidden, all_hosts)


class ResolverConfigMatrixAndAntiLoopTests(unittest.TestCase):
    def test_smartdns_matrix_hosts_nocache_and_antiloop_rule_order(self):
        funcs = extract_shell_functions(
            SSCONFIG,
            "generate_runtime_hosts_file",
            "smartdns_format_addr",
            "smartdns_server_flags",
            "fss_dns_sanitize_token",
            "smartdns_append_server_line",
            "smartdns_append_group_servers",
            "smartdns_airport_group_name",
            "smartdns_airport_dns_group_name",
            "smartdns_append_airport_node_servers_by_identity",
            "smartdns_append_ipv6_policy",
            "smartdns_generate_runtime_conf",
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            etc = root / "etc"
            etc.mkdir()
            (etc / "hosts").write_text("192.168.50.1 router.asus.com asusrouter.com\n")
            (root / "ss_node_domains.txt").write_text("node1.proxy.example\n")
            (root / "airport_domains.txt").write_text("sg1.airport.example\n")
            (root / "airport_dns.txt").write_text("doh.airport.example\n")
            (root / "shunt_proxy.txt").write_text("proxy.example\nairport.example\n")

            patched = funcs.replace("/tmp/ss_node_domains.txt", str(root / "ss_node_domains.txt"))
            patched = patched.replace("/tmp/smartdns_", str(root / "smartdns_"))

            for serverx, filter_on, expected_bind in (
                ("0", "0", "[::]:7913"),
                ("1", "0", "[::]:53"),
                ("0", "1", "127.0.0.1:10086"),
                ("1", "1", "127.0.0.1:10086"),
            ):
                with self.subTest(serverx=serverx, filter_on=filter_on):
                    conf_out = root / f"smartdns_{serverx}_{filter_on}.conf"
                    hosts_out = root / f"fss_hosts_{serverx}_{filter_on}"
                    script = r"""
sed() {
  if [ "$1" = "-i" ] && sed --version >/dev/null 2>&1; then
    command sed "$@"
  elif [ "$1" = "-i" ]; then
    shift
    command sed -i '' "$@"
  else
    command sed "$@"
  fi
}
""" + patched + f"""
ss_basic_dns_serverx={serverx}
FSS_SHUNT_DNS_FILTER_ACTIVE={filter_on}
FSS_SHUNT_DNS_UPSTREAM_PORT=10086
FSS_HOSTS_ETC_DIR="{etc}"
FSS_RUNTIME_HOSTS_FILE="{hosts_out}"
get_runtime_proxy_mode() {{ echo 7; }}
ipv6_proxy_allows_proxy_aaaa() {{ return 1; }}
proxy_core_supports_udp() {{ return 0; }}
fss_shunt_resolve_proxy_domain_file() {{ FSS_SHUNT_PROXY_DOMAIN_FILE_RESULT="{root / 'shunt_proxy.txt'}"; }}
fss_airport_special_iter_active_tsv() {{ printf 'demo\\037Demo\\037smartdns\\n'; }}
fss_airport_special_runtime_domain_file() {{ echo "{root / 'airport_domains.txt'}"; }}
fss_airport_special_runtime_dns_file() {{ echo "{root / 'airport_dns.txt'}"; }}
fss_airport_runtime_iter_dns_items_tsv_by_identity() {{ printf 'https\\037https://doh.airport.example/dns-query\\n'; }}
smartdns_group_items_tsv() {{
    if [ "$1" = "chn" ]; then
        printf '1\\037udp\\037ali\\037\\037\\037\\037223.5.5.5\\03753\\037\\037\\037\\037\\n'
    else
        printf '2\\037tcp\\037cf\\037\\037\\037\\0371.1.1.1\\03753\\037\\037\\037\\037\\n'
    fi
}}
smartdns_generate_runtime_conf "{conf_out}" 2
"""
                    res = run_bash(script)
                    self.assertEqual(res.returncode, 0, res.stderr)
                    text = conf_out.read_text(encoding="utf-8")
                    lines = text.splitlines()

                    # Dual protocol listen always emitted
                    self.assertIn(f"bind {expected_bind}", lines)
                    self.assertIn(f"bind-tcp {expected_bind}", lines)
                    # Replace mode includes unified hosts-file; forward mode omits it
                    if serverx == "1":
                        self.assertIn(f"hosts-file {hosts_out}", lines)
                        self.assertIn("router.asus.com", hosts_out.read_text(encoding="utf-8"))
                    else:
                        self.assertNotIn("hosts-file ", text)
                    # Cache persistence disabled (#33966) and asuscomm.com no-cache enabled
                    self.assertIn("cache-persist no", lines)
                    self.assertNotIn("cache-persist yes", lines)
                    self.assertIn("domain-rules /asuscomm.com/ -no-cache", lines)

                    # Anti-loop ordering: proxy lists BEFORE node_direct BEFORE airport_* BEFORE airport_dns_*
                    idx_shunt = text.index("domain-rules /domain-set:shunt_proxy/")
                    idx_gfw = text.index("domain-rules /domain-set:gfwlist/")
                    idx_black = text.index("domain-rules /domain-set:black_list/")
                    idx_rot = text.index("domain-rules /domain-set:rotlist/")
                    idx_node = text.index("domain-rules /domain-set:node_direct/")
                    idx_ap = text.index("domain-rules /domain-set:airport_demo/")
                    idx_ap_dns = text.index("domain-rules /domain-set:airport_dns_demo/")
                    self.assertLess(max(idx_shunt, idx_gfw, idx_black, idx_rot), idx_node)
                    self.assertLess(idx_node, idx_ap)
                    self.assertLess(idx_ap, idx_ap_dns)
                    # All three explicitly set ignlist/ignlist6 to block parent ipset inheritance
                    self.assertIn(
                        "domain-rules /domain-set:node_direct/ -p #4:ignlist,#6:ignlist6 -c ping,tcp:80,tcp:443 -r first-ping -d yes -n chn",
                        lines,
                    )
                    self.assertIn(
                        "domain-rules /domain-set:airport_demo/ -p #4:ignlist,#6:ignlist6 -c none -n airport_demo",
                        lines,
                    )
                    self.assertIn(
                        "domain-rules /domain-set:airport_dns_demo/ -p #4:ignlist,#6:ignlist6 -c ping,tcp:80,tcp:443 -r first-ping -d yes -n chn",
                        lines,
                    )

    def test_chinadns_matrix_dual_proto_no_udp_limit_and_ignlist_group(self):
        funcs = extract_shell_functions(
            SSCONFIG,
            "get_dns_selected_net",
            "get_dns_effective_net",
            "get_dns",
            "parse_dns_addr_port",
            "format_dns_endpoint",
            "get_proxy_type",
            "proxy_core_supports_udp",
            "chng_upstream",
            "generate_runtime_hosts_file",
            "prepare_chng_hosts",
        )
        # Extract config-generation part of start_chinadns_ng (through cache-ignore block)
        chng_fn = extract_shell_functions(SSCONFIG, "start_chinadns_ng")
        chng_gen = chng_fn.split('local pkg_arch=')[0] + "\n}\n"

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            etc = root / "etc"
            etc.mkdir()
            (etc / "hosts").write_text("192.168.50.1 router.asus.com asusrouter.com\n")
            (etc / "dnsmasq.conf").write_text("address=/findasus.local/192.168.50.1\n")
            (root / "ss_node_domains.txt").write_text("node1.proxy.example\n")

            patched = (funcs + "\n" + chng_gen).replace("/tmp/", str(root) + "/")

            for serverx, filter_on, expected_addr, expected_port in (
                ("0", "0", "::", "7913"),
                ("1", "0", "::", "53"),
                ("0", "1", "127.0.0.1", "10086"),
                ("1", "1", "127.0.0.1", "10086"),
            ):
                with self.subTest(serverx=serverx, filter_on=filter_on):
                    script = r"""
sed() {
  if [ "$1" = "-i" ] && sed --version >/dev/null 2>&1; then
    command sed "$@"
  elif [ "$1" = "-i" ]; then
    shift
    command sed -i '' "$@"
  else
    command sed "$@"
  fi
}
""" + patched + f"""
set_default(){{ if [ -z "${{!1}}" ]; then printf -v "$1" '%s' "$2"; fi; }}
echo_date(){{ :; }}
nvram(){{ :; }}
ipset(){{ :; }}
dbus(){{ :; }}
__valid_ip46(){{ return 0; }}
ss_basic_type=5
ss_basic_chng=1
ss_basic_dns_serverx={serverx}
FSS_SHUNT_DNS_FILTER_ACTIVE={filter_on}
FSS_SHUNT_DNS_UPSTREAM_PORT=10086
FSS_HOSTS_ETC_DIR="{etc}"
INTERNET6=0
ss_basic_chng_china_dns_1_chk=1
ss_basic_chng_china_dns_2_chk=0
ss_basic_chng_china_dns_3_chk=0
ss_basic_chng_trust_dns_1_chk=1
ss_basic_chng_trust_dns_2_chk=0
ss_basic_chng_trust_dns_3_chk=0
ss_basic_chng_china_net_1_typ=tcp
ss_basic_chng_china_tcp_1_opt=99
ss_basic_chng_china_tcp_1_usr="223.5.5.5:53"
start_chinadns_ng
"""
                    res = run_bash(script)
                    self.assertEqual(res.returncode, 0, res.stderr)
                    conf = (root / "chinadns_ng.conf").read_text(encoding="utf-8")
                    lines = [l.strip() for l in conf.splitlines()]
                    self.assertIn(f"bind-addr {expected_addr}", lines)
                    self.assertIn(f"bind-port {expected_port}", lines)
                    self.assertNotIn("@udp", conf)
                    self.assertIn("cache-ignore asuscomm.com", lines)
                    self.assertIn("group node", lines)
                    self.assertIn("group-ipset ignlist,ignlist6", lines)
                    self.assertLess(conf.index("group node"), conf.index("group black"))
                    chng_hosts = (etc / "chng_hosts").read_text(encoding="utf-8")
                    self.assertIn("router.asus.com", chng_hosts)
                    if serverx == "1":
                        self.assertIn("findasus.local", chng_hosts)

    def test_dnsmasq_postconf_disables_double_cache_in_forward_mode(self):
        body = DNSMASQ_POSTCONF.read_text(encoding="utf-8")
        # Run fancyss_mod against a temp dnsmasq.conf with stubs for dbus & pc_insert
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg_with_cache = root / "dnsmasq_with.conf"
            cfg_with_cache.write_text("no-poll\ncache-size=1500\ndhcp-option=lan,3,192.168.50.1\n")
            cfg_without_cache = root / "dnsmasq_without.conf"
            cfg_without_cache.write_text("no-poll\ndhcp-option=lan,3,192.168.50.1\n")
            cfg_replace = root / "dnsmasq_replace.conf"
            cfg_replace.write_text("no-poll\ncache-size=1500\ndhcp-option=lan,3,192.168.50.1\n")

            mod_fn = extract_shell_functions(DNSMASQ_POSTCONF, "fancyss_mod")
            sed_wrapper = r"""
sed() {
  if [ "$1" = "-i" ] && sed --version >/dev/null 2>&1; then
    command sed "$@"
  elif [ "$1" = "-i" ]; then
    shift
    local expr="$1"
    shift
    case "$expr" in
    1i\\*)
      local body="${expr#1i\\}"
      local f="$1"
      printf '%s\n' "$body" | cat - "$f" > "$f.tmp" && mv "$f.tmp" "$f"
      ;;
    *)
      command sed -i '' "$expr" "$@"
      ;;
    esac
  else
    command sed "$@"
  fi
}
pc_insert() {
  local pat="$1" line="$2" file="$3"
  awk -v pat="$pat" -v ins="$line" '{print; if (!done && index($0, pat) > 0) {print ins; done=1}}' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
}
"""
            script = sed_wrapper + mod_fn + f"""
dbus() {{ echo 0; }}
CONFIG="{cfg_with_cache}"; fancyss_mod
CONFIG="{cfg_without_cache}"; fancyss_mod
dbus() {{ echo 1; }}
CONFIG="{cfg_replace}"; fancyss_mod
"""
            res = run_bash(script)
            self.assertEqual(res.returncode, 0, res.stderr)
            for cfg in (cfg_with_cache, cfg_without_cache):
                txt = cfg.read_text(encoding="utf-8")
                self.assertIn("cache-size=0", txt)
                self.assertNotIn("cache-size=1500", txt)
                self.assertNotIn("cache-size=9999", txt)
                self.assertIn("server=127.0.0.1#7913", txt)
                self.assertIn("no-resolv", txt)
            rep_txt = cfg_replace.read_text(encoding="utf-8")
            self.assertTrue(rep_txt.startswith("port=0\n"))
            self.assertIn("dhcp-option=option:dns-server,0.0.0.0", rep_txt)


class ReloadRollbackOnDualProtoConflictTests(unittest.TestCase):
    def test_reload_dns_only_and_process_restore_previous_resolver_and_filter_on_failure(self):
        funcs = extract_shell_functions(
            SSCONFIG,
            "fss_dns_reload_snapshot",
            "fss_dns_reload_restore",
            "fss_dns_reload_cleanup",
            "reload_dns_only",
            "reload_dns_process",
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "etc").mkdir()
            (root / "chnlist.txt").write_text("baidu.com\n")
            (root / "gfwlist.txt").write_text("google.com\n")
            (root / "smartdns_fancyss.conf").write_text(
                "bind 127.0.0.1:10086\nbind-tcp 127.0.0.1:10086\n# previous good smartdns\n"
            )
            (root / "etc/fss_hosts").write_text("192.168.50.1 router.asus.com\n")
            (root / "custom.conf").write_text("# prev custom\n")
            (root / "proc/555").mkdir(parents=True)
            (root / "proc/555/cmdline").write_bytes(
                b"\x00".join([
                    b"fss-dns-filter",
                    b"-rules", b"/tmp/rules.tsv",
                    b"-listen", b"[::]:7913",
                    b"-upstream", b"127.0.0.1:10086",
                    b"-ingress-ready", b"/tmp/ready",
                    b"",
                ])
            )
            log = root / "events.log"

            patched = funcs.replace("/tmp/", str(root) + "/")
            script = patched + f"""
FSS_PROC_ROOT="{root / 'proc'}"
ss_basic_status=1
ss_basic_dns_serverx=0
echo_date() {{ :; }}
fss_mktemp_dir() {{ local d="{root}/snap.$$"; mkdir -p "$d"; echo "$d"; }}
fss_socks5_open_bin() {{ echo xray; }}
ipv6_rule_policy_requires_restart() {{ return 1; }}
fss_base_load_current_node_env() {{ :; }}
refresh_runtime_context() {{ :; }}
init_protocol_config_paths() {{ :; }}
fss_require_base_dns() {{ :; }}
init_current_node_server_state() {{ :; }}
check_internet6_pre() {{ :; }}
sync_dns_ipv6_policy() {{ :; }}
dns_udp_relay_targets_match_runtime() {{ return 0; }}
dns_domain_lists_match_runtime() {{ return 0; }}
pidof() {{
    case "$1" in
    smartdns) echo 444 ;;
    fss-dns-filter) echo 555 ;;
    *) return 1 ;;
    esac
}}
stop_dns_process() {{ echo "STOP" >> "{log}"; }}
create_dnsmasq_conf() {{ echo "# broken custom" > "{root}/custom.conf"; }}
restart_dnsmasq() {{ echo "RESTART_DNSMASQ" >> "{log}"; }}
start_dns_x() {{
    echo "bind [::]:7913" > "{root}/smartdns_fancyss.conf"
    echo "broken" > "{root}/etc/fss_hosts"
    echo "START_FAIL" >> "{log}"
    return 1
}}
run_bg() {{ echo "RUN_BG:$*" >> "{log}"; }}
detect_running_status3() {{ echo "CHECK:$*" >> "{log}"; return 0; }}
killall() {{ :; }}

if reload_dns_only; then
    exit 99
fi
"""
            res = run_bash(script)
            self.assertEqual(res.returncode, 0, res.stderr)
            events = log.read_text(encoding="utf-8").splitlines()
            self.assertIn("START_FAIL", events)
            self.assertIn(f"RUN_BG:smartdns -c {root}/smartdns_fancyss.conf", events)
            self.assertIn("CHECK:smartdns 10086 0 1 both 127.0.0.1 return", events)
            self.assertTrue(any(e.startswith("RUN_BG:fss-dns-filter -rules ") and "-listen [::]:7913 -upstream 127.0.0.1:10086" in e for e in events), events)
            self.assertIn("CHECK:fss-dns-filter 7913 0 1 both :: return", events)
            # Previous configs restored intact
            self.assertIn("# previous good smartdns", (root / "smartdns_fancyss.conf").read_text(encoding="utf-8"))
            self.assertIn("router.asus.com", (root / "etc/fss_hosts").read_text(encoding="utf-8"))
            self.assertEqual((root / "custom.conf").read_text(encoding="utf-8"), "# prev custom\n")

            # Also verify reload_dns_process restores previous chinadns-ng when start_dns_x fails
            log.unlink()
            (root / "chinadns_ng.conf").write_text("bind-addr ::\nbind-port 53\n# prev chng\n")
            script2 = patched + f"""
FSS_PROC_ROOT="{root / 'proc'}"
ss_basic_dns_serverx=1
echo_date() {{ :; }}
fss_mktemp_dir() {{ local d="{root}/snap2.$$"; mkdir -p "$d"; echo "$d"; }}
ipv6_rule_policy_requires_restart() {{ return 1; }}
fss_base_load_current_node_env() {{ :; }}
refresh_runtime_context() {{ :; }}
init_protocol_config_paths() {{ :; }}
fss_require_base_dns() {{ :; }}
init_current_node_server_state() {{ :; }}
check_internet6_pre() {{ :; }}
sync_dns_ipv6_policy() {{ :; }}
pidof() {{ [ "$1" = "chinadns-ng" ] && echo 777 || return 1; }}
stop_dns_process() {{ echo "STOP" >> "{log}"; }}
start_dns_x() {{ echo "broken" > "{root}/chinadns_ng.conf"; return 1; }}
env() {{ echo "ENV:$*" >> "{log}"; }}
detect_running_status3() {{ echo "CHECK:$*" >> "{log}"; return 0; }}
killall() {{ :; }}

if reload_dns_process; then
    exit 98
fi
"""
            res2 = run_bash(script2)
            self.assertEqual(res2.returncode, 0, res2.stderr)
            events2 = log.read_text(encoding="utf-8").splitlines()
            self.assertIn("CHECK:chinadns-ng 53 0 1 both :: return", events2)
            self.assertIn("# prev chng", (root / "chinadns_ng.conf").read_text(encoding="utf-8"))

    def test_real_port_conflict_executes_rollback_cleanup_and_returns_nonzero_without_exiting(self):
        """End-to-end test with real close_in_five, detect_running_status3,
        fss_port_listened_by_bins_proto, start_smartdns, start_dns_x, and
        reload_dns_process / reload_dns_only when TCP is bound by smartdns
        and UDP is occupied by another process."""
        base_funcs = extract_shell_functions(
            BASE_SH,
            "close_in_five",
            "fss_listening_socket_inodes",
            "fss_port_listened_by_bins",
            "fss_port_listened_by_bins_proto",
            "detect_running_status3",
        )
        ss_funcs = extract_shell_functions(
            SSCONFIG,
            "start_shunt_ipv6_dns_filter",
            "start_smartdns",
            "start_dns_x",
            "fss_dns_reload_snapshot",
            "fss_dns_reload_restore",
            "fss_dns_reload_cleanup",
            "reload_dns_only",
            "reload_dns_process",
        )

        for mode in ("reload_dns_process", "reload_dns_only"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / "etc").mkdir()
                (root / "proc/net").mkdir(parents=True)
                (root / "chnlist.txt").write_text("baidu.com\n")
                (root / "gfwlist.txt").write_text("google.com\n")
                # Previous healthy smartdns was listening on 127.0.0.1:10086
                (root / "smartdns_fancyss.conf").write_text(
                    "bind 127.0.0.1:10086\nbind-tcp 127.0.0.1:10086\n# previous good smartdns\n"
                )
                (root / "etc/fss_hosts").write_text("192.168.50.1 router.asus.com\n")
                (root / "custom.conf").write_text("# prev custom\n")

                bin_dir = root / "bin"
                bin_dir.mkdir()
                netstat_state = root / "netstat.out"
                # New reload targets [::]:7913 where TCP is smartdns but UDP is occupied by another process!
                # Restored old config targets 127.0.0.1:10086 which is healthy on both TCP and UDP.
                netstat_state.write_text(
                    "tcp6       0      0 :::7913                 :::*                    LISTEN      444/smartdns\n"
                    "udp6       0      0 :::7913                 :::*                                999/otherproc\n"
                    "tcp        0      0 127.0.0.1:10086         0.0.0.0:*               LISTEN      444/smartdns\n"
                    "udp        0      0 127.0.0.1:10086         0.0.0.0:*                           444/smartdns\n"
                )
                (bin_dir / "netstat").write_text(f"#!/bin/sh\ncat '{netstat_state}'\n")
                (bin_dir / "netstat").chmod(0o755)

                log = root / "events.log"
                snap_root = root / "snaps"
                snap_root.mkdir()
                patched_ss = ss_funcs.replace("/tmp/", str(root) + "/")

                script = base_funcs + "\n" + patched_ss + f"""
FSS_PROC_ROOT="{root / 'proc'}"
FSS_PARTIAL_RELOAD=1
FSS_FAIL_CLOSED_RESTART=1
ss_basic_status=1
ss_basic_dns_plan=2
ss_basic_smrt=1
ss_basic_dns_serverx=0
ss_basic_noruncheck=0
FSS_SHUNT_DNS_FILTER_ACTIVE=0
usleep() {{ :; }}
echo_date() {{ echo "LOG:$*" >> "{log}"; }}
unset_lock() {{ echo "UNSET_LOCK_CALLED" >> "{log}"; }}
fss_mktemp_dir() {{ local d="{snap_root}/snap.$$"; mkdir -p "$d"; echo "$d"; }}
fss_socks5_open_bin() {{ echo xray; }}
ipv6_rule_policy_requires_restart() {{ return 1; }}
fss_base_load_current_node_env() {{ :; }}
refresh_runtime_context() {{ :; }}
init_protocol_config_paths() {{ :; }}
fss_require_base_dns() {{ :; }}
init_current_node_server_state() {{ :; }}
check_internet6_pre() {{ :; }}
sync_dns_ipv6_policy() {{ :; }}
dns_udp_relay_targets_match_runtime() {{ return 0; }}
dns_domain_lists_match_runtime() {{ return 0; }}
prepare_shunt_ipv6_dns_filter() {{ return 0; }}
set_default() {{ eval "[ -n \\"\\${{$1}}\\" ] || $1=\\"$2\\""; }}
get_runtime_proxy_mode() {{ echo 2; }}
proxy_core_supports_udp() {{ return 0; }}
fss_airport_special_active_labels_by_plan() {{ :; }}
create_dnsmasq_conf() {{ echo "# new custom" > "{root}/custom.conf"; }}
restart_dnsmasq() {{ echo "RESTART_DNSMASQ" >> "{log}"; }}
pidof() {{
    case "$1" in
    smartdns) echo 444 ;;
    *) return 1 ;;
    esac
}}
stop_dns_process() {{ echo "STOP_DNS" >> "{log}"; }}
smartdns_generate_runtime_conf() {{
    local out="$1"
    printf 'bind [::]:7913\\nbind-tcp [::]:7913\\n# broken new smartdns\\n' > "$out"
    echo "broken hosts" > "{root}/etc/fss_hosts"
}}
run_bg() {{ echo "RUN_BG:$*" >> "{log}"; }}
killall() {{ echo "KILLALL:$*" >> "{log}"; }}

rc=0
{mode} || rc=$?
echo "FINAL_RC=$rc" >> "{log}"
"""
                res = run_bash(
                    script,
                    env={"PATH": f"{bin_dir}:{os.environ['PATH']}"},
                )
                self.assertEqual(res.returncode, 0, res.stderr)
                events = log.read_text(encoding="utf-8").splitlines()
                # Must return 1 to caller without close_in_five aborting the shell
                self.assertIn("FINAL_RC=1", events, events)
                self.assertNotIn("UNSET_LOCK_CALLED", events, events)
                # Failed smartdns process was cleaned up
                self.assertIn("KILLALL:smartdns", events, events)
                # Previous smartdns config & hosts were restored and restarted
                self.assertIn("# previous good smartdns", (root / "smartdns_fancyss.conf").read_text(encoding="utf-8"))
                self.assertIn("router.asus.com", (root / "etc/fss_hosts").read_text(encoding="utf-8"))
                if mode == "reload_dns_only":
                    self.assertEqual((root / "custom.conf").read_text(encoding="utf-8"), "# prev custom\n")
                # Snapshot directory was cleaned up completely
                self.assertEqual(list(snap_root.iterdir()), [], f"Leaked snapshots: {list(snap_root.iterdir())}")

    def test_snapshot_dir_or_copy_failure_aborts_before_stopping_running_dns(self):
        # P2-1 regression: if snapshot creation or SmartDNS config copy fails, reload must abort
        # cleanly BEFORE calling stop_dns_process and without leaking partial snapshot directories.
        ss_funcs = extract_shell_functions(
            SSCONFIG,
            "fss_dns_reload_snapshot",
            "fss_dns_reload_restore",
            "fss_dns_reload_cleanup",
            "reload_dns_only",
            "reload_dns_process",
            "refresh_node_direct_dns",
        )
        for mode in ("reload_dns_process", "reload_dns_only", "refresh_node_direct_dns"):
            for fault in ("mktemp_fail", "copy_fail"):
                with self.subTest(mode=mode, fault=fault), tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    (root / "etc").mkdir()
                    (root / "chnlist.txt").write_text("baidu.com\n")
                    (root / "gfwlist.txt").write_text("google.com\n")
                    (root / "smartdns_fancyss.conf").write_text("bind [::]:7913\nbind-tcp [::]:7913\n# good\n")
                    (root / "etc/fss_hosts").write_text("192.168.50.1 router.asus.com\n")
                    snap_root = root / "snaps"
                    snap_root.mkdir()
                    log = root / "events.log"

                    patched_ss = ss_funcs.replace("/tmp/", str(root) + "/")
                    fault_stub = (
                        "fss_mktemp_dir() { return 1; }"
                        if fault == "mktemp_fail"
                        else f"""
fss_mktemp_dir() {{ local d="{snap_root}/snap.$$"; mkdir -p "$d"; echo "$d"; }}
cp() {{
    case "$*" in
    *smartdns_fancyss.conf*) return 1 ;;
    *) command cp "$@" ;;
    esac
}}
"""
                    )
                    script = patched_ss + f"""
ss_basic_status=1
ss_basic_enable=1
ss_basic_dns_plan=2
echo_date() {{ echo "LOG:$*" >> "{log}"; }}
{fault_stub}
fss_socks5_open_bin() {{ echo xray; }}
ipv6_rule_policy_requires_restart() {{ return 1; }}
fss_base_load_current_node_env() {{ :; }}
refresh_runtime_context() {{ :; }}
init_protocol_config_paths() {{ :; }}
fss_require_base_dns() {{ :; }}
init_current_node_server_state() {{ :; }}
check_internet6_pre() {{ :; }}
sync_dns_ipv6_policy() {{ :; }}
dns_udp_relay_targets_match_runtime() {{ return 0; }}
dns_domain_lists_match_runtime() {{ return 0; }}
refresh_node_direct_domain_file() {{ return 0; }}
pidof() {{ [ "$1" = "smartdns" ] && echo 444 || return 1; }}
stop_dns_process() {{ echo "STOP_DNS_CALLED" >> "{log}"; }}
start_dns_x() {{ echo "START_DNS_CALLED" >> "{log}"; }}
create_dnsmasq_conf() {{ echo "CREATE_DNSMASQ_CALLED" >> "{log}"; }}
restart_dnsmasq() {{ echo "RESTART_DNSMASQ_CALLED" >> "{log}"; }}

rc=0
{mode} || rc=$?
echo "FINAL_RC=$rc" >> "{log}"
"""
                    res = run_bash(script)
                    self.assertEqual(res.returncode, 0, res.stderr)
                    events = log.read_text(encoding="utf-8").splitlines()
                    self.assertIn("FINAL_RC=1", events, events)
                    self.assertNotIn("STOP_DNS_CALLED", events, events)
                    self.assertNotIn("START_DNS_CALLED", events, events)
                    self.assertNotIn("RESTART_DNSMASQ_CALLED", events, events)
                    self.assertEqual(list(snap_root.iterdir()), [], f"Leaked partial snapshot: {list(snap_root.iterdir())}")


if __name__ == "__main__":
    unittest.main()
