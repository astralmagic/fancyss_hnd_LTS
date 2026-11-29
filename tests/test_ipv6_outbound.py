import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SSCONFIG = ROOT / "fancyss/ss/ssconfig.sh"
SHUNT_SH = ROOT / "fancyss/scripts/ss_node_shunt.sh"
BASE_SH = ROOT / "fancyss/scripts/ss_base.sh"
BASE_DNS_SH = ROOT / "fancyss/scripts/ss_base_dns.sh"
HOT_RELOAD_SH = ROOT / "fancyss/scripts/ss_shunt_hot_reload.sh"
ASP_PATH = ROOT / "fancyss/webs/Module_shadowsocks.asp"
MENU_JS_PATH = ROOT / "fancyss/res/ss-menu.js"


def extract_shell_function(path: Path, name: str) -> str:
    lines = path.read_text(encoding="utf-8").splitlines()
    start = None
    for idx, line in enumerate(lines):
        if line.startswith(f"{name}() {{") or line.startswith(f"{name}(){{"):
            start = idx
            break
    if start is None:
        raise AssertionError(f"Function {name} not found in {path}")
    out = []
    for line in lines[start:]:
        out.append(line)
        if line == "}":
            return "\n".join(out)
    raise AssertionError(f"Function {name} did not terminate in {path}")


class IPv6OutboundPolicyTests(unittest.TestCase):
    def _run_ssconfig_ipv6_helpers(self, env_overrides: dict, cmd: str) -> str:
        fns = "\n\n".join(
            extract_shell_function(SSCONFIG, fn)
            for fn in [
                "ipv6_proxy_enabled",
                "get_ipv6_proxy_outbound_mode",
                "get_ipv6_proxy_priority_mode",
                "ipv6_proxy_core_is_xray",
                "ipv6_proxy_resolve_node_id",
                "ipv6_proxy_runtime_mode",
                "ipv6_proxy_uses_tproxy",
                "ipv6_proxy_uses_dedicated_port",
                "ipv6_proxy_uses_reject_fw",
                "ipv6_proxy_uses_direct_bypass",
                "ipv6_proxy_allows_proxy_aaaa",
                "get_tproxy_port6",
            ]
        )
        script = f"""
{fns}
dbus() {{ return 1; }}
{cmd}
"""
        env = os.environ.copy()
        for k in [
            "ss_basic_proxy_ipv6",
            "ss_basic_proxy_ipv6_outbound",
            "ss_basic_proxy_ipv6_node",
            "ss_basic_proxy_ipv6_node_identity",
            "ss_basic_proxy_ipv6_priority",
            "ss_basic_mode",
            "ss_basic_type",
            "ssconf_basic_node",
            "FSS_IPV6_RUNTIME_MODE",
        ]:
            env.pop(k, None)
        env.update(env_overrides)
        res = subprocess.run(["sh", "-c", script], env=env, capture_output=True, text=True, check=True)
        return res.stdout.strip()

    def test_runtime_mode_matrix_and_ports(self):
        # 1. Disabled
        out = self._run_ssconfig_ipv6_helpers(
            {"ss_basic_proxy_ipv6": "0", "ss_basic_mode": "2", "ss_basic_type": "4"},
            'echo "$(ipv6_proxy_runtime_mode)|$(get_tproxy_port6)"',
        )
        self.assertEqual(out, "off|3333")

        # 2. Follow
        out = self._run_ssconfig_ipv6_helpers(
            {"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "follow", "ss_basic_mode": "2", "ss_basic_type": "4"},
            'echo "$(ipv6_proxy_runtime_mode)|$(get_tproxy_port6)"',
        )
        self.assertEqual(out, "tproxy|3333")

        # 3. Reject in single-node mode -> reject_fw (all protocols)
        for proto in ["0", "1", "3", "4", "5", "6", "7", "8", "9"]:
            out = self._run_ssconfig_ipv6_helpers(
                {"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "reject", "ss_basic_mode": "2", "ss_basic_type": proto},
                'echo "$(ipv6_proxy_runtime_mode)|$(ipv6_proxy_allows_proxy_aaaa && echo yes || echo no)"',
            )
            self.assertEqual(out, "reject_fw|no", f"proto={proto}")

        # 4. Reject in mode 7 override -> reject_fw; mode 7 fallback -> tproxy_v6:3334
        out_ovr = self._run_ssconfig_ipv6_helpers(
            {"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "reject", "ss_basic_proxy_ipv6_priority": "override", "ss_basic_mode": "7"},
            'echo "$(ipv6_proxy_runtime_mode)|$(get_tproxy_port6)"',
        )
        self.assertEqual(out_ovr, "reject_fw|3333")

        out_fb = self._run_ssconfig_ipv6_helpers(
            {"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "reject", "ss_basic_proxy_ipv6_priority": "fallback", "ss_basic_mode": "7"},
            'echo "$(ipv6_proxy_runtime_mode)|$(get_tproxy_port6)|$(ipv6_proxy_allows_proxy_aaaa && echo yes || echo no)"',
        )
        self.assertEqual(out_fb, "tproxy_v6|3334|yes")

        # 5. Direct in single-node & mode 7 override -> direct_bypass; mode 7 fallback -> tproxy_v6:3334
        out_dir = self._run_ssconfig_ipv6_helpers(
            {"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "direct", "ss_basic_mode": "2", "ss_basic_type": "1"},
            'echo "$(ipv6_proxy_runtime_mode)|$(ipv6_proxy_allows_proxy_aaaa && echo yes || echo no)"',
        )
        self.assertEqual(out_dir, "direct_bypass|yes")

        out_dir_fb = self._run_ssconfig_ipv6_helpers(
            {"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "direct", "ss_basic_proxy_ipv6_priority": "fallback", "ss_basic_mode": "7"},
            'echo "$(ipv6_proxy_runtime_mode)|$(get_tproxy_port6)"',
        )
        self.assertEqual(out_dir_fb, "tproxy_v6|3334")

        # 6. Dedicated node on single-node Xray types (0/3/4/5/8) -> tproxy_v6:3334
        for proto in ["0", "3", "4", "5", "8"]:
            out = self._run_ssconfig_ipv6_helpers(
                {
                    "ss_basic_proxy_ipv6": "1",
                    "ss_basic_proxy_ipv6_outbound": "node",
                    "ss_basic_proxy_ipv6_node": "9",
                    "ss_basic_mode": "2",
                    "ss_basic_type": proto,
                    "ssconf_basic_node": "1",
                },
                'echo "$(ipv6_proxy_runtime_mode)|$(get_tproxy_port6)"',
            )
            self.assertEqual(out, "tproxy_v6|3334", f"proto={proto}")

        # 7. Dedicated node equal to current node on single-node Xray -> reuses tproxy:3333
        out_same = self._run_ssconfig_ipv6_helpers(
            {
                "ss_basic_proxy_ipv6": "1",
                "ss_basic_proxy_ipv6_outbound": "node",
                "ss_basic_proxy_ipv6_node": "1",
                "ss_basic_mode": "2",
                "ss_basic_type": "4",
                "ssconf_basic_node": "1",
            },
            'echo "$(ipv6_proxy_runtime_mode)|$(get_tproxy_port6)"',
        )
        self.assertEqual(out_same, "tproxy|3333")

        # 8. Dedicated node on non-Xray single-node cores (1/6/7/9) -> safe fallback to reject_fw!
        for proto in ["1", "6", "7", "9"]:
            out = self._run_ssconfig_ipv6_helpers(
                {
                    "ss_basic_proxy_ipv6": "1",
                    "ss_basic_proxy_ipv6_outbound": "node",
                    "ss_basic_proxy_ipv6_node": "9",
                    "ss_basic_mode": "2",
                    "ss_basic_type": proto,
                    "ssconf_basic_node": "1",
                },
                'echo "$(ipv6_proxy_runtime_mode)"',
            )
            self.assertEqual(out, "reject_fw", f"proto={proto}")

        # 9. Dedicated node missing -> safe fallback to reject_fw!
        out_missing = self._run_ssconfig_ipv6_helpers(
            {
                "ss_basic_proxy_ipv6": "1",
                "ss_basic_proxy_ipv6_outbound": "node",
                "ss_basic_proxy_ipv6_node": "",
                "ss_basic_mode": "7",
            },
            'echo "$(ipv6_proxy_runtime_mode)"',
        )
        self.assertEqual(out_missing, "reject_fw")

    def test_single_node_xray_injects_tproxy_in_v6_and_outbound(self):
        fns = "\n\n".join(
            extract_shell_function(SSCONFIG, fn)
            for fn in [
                "ipv6_proxy_enabled",
                "get_ipv6_proxy_outbound_mode",
                "get_ipv6_proxy_priority_mode",
                "ipv6_proxy_core_is_xray",
                "ipv6_proxy_resolve_node_id",
                "ipv6_proxy_runtime_mode",
                "append_xray_ipv6_tproxy_inbound",
            ]
        )
        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / "xray.json"
            cfg.write_text(
                json.dumps(
                    {
                        "inbounds": [
                            {"port": 23456, "listen": "127.0.0.1", "protocol": "socks"},
                            {"port": 3333, "listen": "0.0.0.0", "protocol": "dokodemo-door"},
                        ],
                        "outbounds": [{"tag": "proxy", "protocol": "vless", "settings": {}}],
                    }
                ),
                encoding="utf-8",
            )
            v6_out = Path(tmp) / "v6_out.json"
            v6_out.write_text(
                json.dumps(
                    {
                        "tag": "proxy9",
                        "protocol": "vless",
                        "settings": {"vnext": [{"address": "2001:db8::9", "port": 443}]},
                    }
                ),
                encoding="utf-8",
            )
            addr_file = Path(tmp) / "addr.txt"
            script = f"""
{fns}
dbus() {{ return 1; }}
echo_date() {{ :; }}
run() {{ "$@"; }}
prepare_single_node_ipv6_outbound_json() {{
    cp -f "{v6_out}" "$2"
    FSS_IPV6_EXIT_SERVER_ADDR="2001:db8::9"
    return 0
}}
append_xray_ipv6_tproxy_inbound "{cfg}"
printf '%s' "${{FSS_IPV6_EXIT_SERVER_ADDR}}" > "{addr_file}"
"""
            env = os.environ.copy()
            env.update(
                {
                    "ss_basic_proxy_ipv6": "1",
                    "ss_basic_proxy_ipv6_outbound": "node",
                    "ss_basic_proxy_ipv6_node": "9",
                    "ss_basic_mode": "2",
                    "ss_basic_type": "4",
                    "ssconf_basic_node": "1",
                }
            )
            subprocess.run(["sh", "-c", script], env=env, capture_output=True, text=True, check=True)
            data = json.loads(cfg.read_text(encoding="utf-8"))
            in_tags = {ib.get("tag"): ib.get("port") for ib in data["inbounds"]}
            self.assertEqual(in_tags.get("tproxy-in-v6"), 3334)
            out_tags = [ob.get("tag") for ob in data["outbounds"]]
            self.assertEqual(out_tags, ["proxy", "fss_ipv6_out"])
            rules = data["routing"]["rules"]
            self.assertEqual(rules[0]["ruleTag"], "fss_in_ipv6_exit")
            self.assertEqual(rules[0]["inboundTag"], ["tproxy-in-v6"])
            self.assertEqual(rules[0]["outboundTag"], "fss_ipv6_out")
            self.assertEqual(addr_file.read_text(encoding="utf-8"), "2001:db8::9")

    def test_shunt_xray_config_override_vs_fallback_and_direct_reject(self):
        fns = "\n\n".join(
            extract_shell_function(SHUNT_SH, fn)
            for fn in [
                "fss_shunt_get_ipv6_outbound_mode",
                "fss_shunt_get_ipv6_priority_mode",
                "fss_shunt_get_ipv6_proxy_target",
                "fss_shunt_needs_ipv6_inbound",
                "fss_shunt_ipv6_override_proxy_rules",
                "fss_shunt_emit_ipv6_exit_route_rule",
                "fss_shunt_emit_status_probe_route_rule",
                "fss_shunt_host_from_url",
                "fss_shunt_json_array_from_file",
                "fss_shunt_emit_outbounds_json",
                "fss_shunt_emit_routing_rule_line",
                "fss_shunt_make_rule_tag",
                "fss_shunt_emit_routing_rules_json",
                "fss_shunt_build_xray_config",
            ]
        )

        def build_shunt_cfg(env_overrides: dict) -> dict:
            with tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                out_dir = tmp_path / "outbounds"
                out_dir.mkdir()
                (out_dir / "1_outbounds.json").write_text('{"tag":"proxy1","protocol":"vless","settings":{}}', encoding="utf-8")
                (out_dir / "2_outbounds.json").write_text('{"tag":"proxy2","protocol":"vless","settings":{}}', encoding="utf-8")
                (out_dir / "9_outbounds.json").write_text('{"tag":"proxy9","protocol":"vless","settings":{}}', encoding="utf-8")

                ai_dom = tmp_path / "ai.domains"
                ai_dom.write_text("domain:openai.com\n", encoding="utf-8")
                cn_dom = tmp_path / "cn.domains"
                cn_dom.write_text("domain:baidu.com\n", encoding="utf-8")
                ad_dom = tmp_path / "ad.domains"
                ad_dom.write_text("domain:ads.example\n", encoding="utf-8")

                active_file = tmp_path / "active.tsv"
                active_file.write_text(
                    f"r_ad|REJECT|{ad_dom}|custom|custom|ads\n"
                    f"r_ai|2|{ai_dom}|custom|custom|ai\n"
                    f"r_cn|DIRECT|{cn_dom}|custom|custom|cn\n",
                    encoding="utf-8",
                )
                target_file = tmp_path / "targets.txt"
                target_file.write_text("2\n", encoding="utf-8")
                cfg_file = tmp_path / "xray.json"

                script = f"""
{fns}
FSS_SHUNT_RUNTIME_OUTBOUND_DIR="{out_dir}"
FSS_SHUNT_RUNTIME_ACTIVE_FILE="{active_file}"
FSS_SHUNT_RUNTIME_TARGET_FILE="{target_file}"
dbus() {{ return 1; }}
fss_shunt_mode_selected() {{ return 0; }}
fss_shunt_validate_current_node() {{ return 0; }}
fss_shunt_prepare_runtime() {{ return 0; }}
fss_shunt_prepare_outbound_cache() {{ return 0; }}
fss_shunt_write_hot_reload_state() {{ return 0; }}
fss_shunt_get_effective_default_target() {{ echo "1"; }}
fss_shunt_target_is_direct() {{ [ "$1" = "DIRECT" ]; }}
fss_shunt_target_is_reject() {{ [ "$1" = "REJECT" ]; }}
fss_shunt_target_is_special() {{ [ "$1" = "DIRECT" ] || [ "$1" = "REJECT" ]; }}
fss_shunt_target_is_proxy_node() {{ case "$1" in 1|2|9) return 0 ;; *) return 1 ;; esac; }}
fss_shunt_target_outbound_tag() {{
    case "$1" in
        DIRECT) echo "direct" ;;
        REJECT) echo "reject" ;;
        *) echo "proxy$1" ;;
    esac
}}
fss_shunt_rule_backend() {{ echo "list"; }}
fss_shunt_get_webrtc_proxy_target() {{ :; }}
fss_shunt_emit_webrtc_route_rule() {{ :; }}
fss_shunt_emit_dns_relay_route_rule() {{ :; }}
gen_xray_dns_inbound() {{ :; }}
fss_shunt_log() {{ :; }}
fss_shunt_build_xray_config "{cfg_file}" "1"
"""
                env = os.environ.copy()
                env.update(
                    {
                        "ss_basic_furl": "http://www.google.com/generate_204",
                        "ss_basic_curl": "",
                    }
                )
                env.update(env_overrides)
                subprocess.run(["sh", "-c", script], env=env, capture_output=True, text=True, check=True)
                return json.loads(cfg_file.read_text(encoding="utf-8"))

        # Case A: node + override
        cfg_ovr = build_shunt_cfg(
            {
                "ss_basic_proxy_ipv6": "1",
                "ss_basic_proxy_ipv6_outbound": "node",
                "ss_basic_proxy_ipv6_node": "9",
                "ss_basic_proxy_ipv6_priority": "override",
            }
        )
        in_tags = {ib["tag"]: ib["port"] for ib in cfg_ovr["inbounds"]}
        self.assertEqual(in_tags.get("tproxy-in-v6"), 3334)
        out_tags = [ob["tag"] for ob in cfg_ovr["outbounds"]]
        self.assertIn("proxy9", out_tags)
        rules_by_tag = {r.get("ruleTag"): r for r in cfg_ovr["routing"]["rules"] if r.get("ruleTag")}
        # Proxy shunt rule r_ai is scoped to IPv4 (tproxy-in) so IPv6 skips it!
        self.assertEqual(rules_by_tag["fss_r_ai_domain"].get("inboundTag"), ["tproxy-in"])
        # DIRECT and REJECT shunt rules remain unscoped so IPv6 still honors CN DIRECT and Ad REJECT!
        self.assertNotIn("inboundTag", rules_by_tag["fss_r_cn_domain"])
        self.assertNotIn("inboundTag", rules_by_tag["fss_r_ad_domain"])
        # Status probes split cleanly between IPv4 (proxy1) and IPv6 (proxy9)
        self.assertEqual(rules_by_tag["fss_status_probe"]["inboundTag"], ["tproxy-in"])
        self.assertEqual(rules_by_tag["fss_status_probe"]["outboundTag"], "proxy1")
        self.assertEqual(rules_by_tag["fss_in_status_probe_v6"]["inboundTag"], ["tproxy-in-v6"])
        self.assertEqual(rules_by_tag["fss_in_status_probe_v6"]["outboundTag"], "proxy9")
        # fss_in_ipv6_exit sits right before fss_default
        rule_tags_order = [r.get("ruleTag") for r in cfg_ovr["routing"]["rules"]]
        self.assertEqual(rule_tags_order[-2:], ["fss_in_ipv6_exit", "fss_default"])
        self.assertEqual(rules_by_tag["fss_in_ipv6_exit"]["outboundTag"], "proxy9")

        # Case B: node + fallback
        cfg_fb = build_shunt_cfg(
            {
                "ss_basic_proxy_ipv6": "1",
                "ss_basic_proxy_ipv6_outbound": "node",
                "ss_basic_proxy_ipv6_node": "9",
                "ss_basic_proxy_ipv6_priority": "fallback",
            }
        )
        rules_fb = {r.get("ruleTag"): r for r in cfg_fb["routing"]["rules"] if r.get("ruleTag")}
        # In fallback mode, r_ai is NOT restricted to tproxy-in -> IPv6 matches shunt rules first!
        self.assertNotIn("inboundTag", rules_fb["fss_r_ai_domain"])
        self.assertEqual(rules_fb["fss_in_ipv6_exit"]["outboundTag"], "proxy9")

        # Case C: direct + fallback
        cfg_dir_fb = build_shunt_cfg(
            {
                "ss_basic_proxy_ipv6": "1",
                "ss_basic_proxy_ipv6_outbound": "direct",
                "ss_basic_proxy_ipv6_priority": "fallback",
            }
        )
        rules_dir_fb = {r.get("ruleTag"): r for r in cfg_dir_fb["routing"]["rules"] if r.get("ruleTag")}
        self.assertEqual(rules_dir_fb["fss_in_ipv6_exit"]["outboundTag"], "direct")

        # Case D: reject + fallback
        cfg_rej_fb = build_shunt_cfg(
            {
                "ss_basic_proxy_ipv6": "1",
                "ss_basic_proxy_ipv6_outbound": "reject",
                "ss_basic_proxy_ipv6_priority": "fallback",
            }
        )
        rules_rej_fb = {r.get("ruleTag"): r for r in cfg_rej_fb["routing"]["rules"] if r.get("ruleTag")}
        self.assertEqual(rules_rej_fb["fss_in_ipv6_exit"]["outboundTag"], "reject")

        # Case E: follow -> no tproxy-in-v6, no fss_in_ipv6_exit
        cfg_follow = build_shunt_cfg(
            {
                "ss_basic_proxy_ipv6": "1",
                "ss_basic_proxy_ipv6_outbound": "follow",
            }
        )
        self.assertNotIn("tproxy-in-v6", [ib["tag"] for ib in cfg_follow["inbounds"]])
        self.assertNotIn("fss_in_ipv6_exit", [r.get("ruleTag") for r in cfg_follow["routing"]["rules"]])

    def test_ipv6_reject_iptables_rules(self):
        fns = "\n\n".join(
            extract_shell_function(SSCONFIG, fn)
            for fn in [
                "ensure_chain_with_cmd",
                "ensure_chain6",
                "append_if_not_exists_with_cmd",
                "append_if_not_exists6",
                "get_action_chain6_block",
                "_start_ipv6_reject_iptables",
            ]
        )
        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / "ip6.log"
            script = f"""
{fns}
ss_basic_mode="2"
IPV6_ACL_DEFAULT_PORTS="all"
IPV6_ACL_DEFAULT_LABEL="全部主机"
IPV6_ACL_DEFAULT_MODE="2"
IPV6_ACL_RULES=""
resolve_ipv6_default_acl() {{ :; }}
get_mode_name() {{ echo "大陆白名单模式"; }}
factor() {{ [ -n "$1" ] && echo "$2 $1"; }}
get_jump_mode() {{ [ "$1" = "0" ] && echo "j" || echo "j"; }}
echo_date() {{ :; }}
ip6tables() {{
    case "$*" in
        *" -C "*|*" -L "*) return 1 ;;
    esac
    printf '%s\\n' "$*" >> "{log_file}"
    return 0
}}
_start_ipv6_reject_iptables
"""
            subprocess.run(["sh", "-c", script], capture_output=True, text=True, check=True)
            rules = log_file.read_text(encoding="utf-8").splitlines()
            self.assertIn("-t filter -A SHADOWSOCKS6_BLOCK_ACT -p tcp -j REJECT --reject-with tcp-reset", rules)
            self.assertIn("-t filter -A SHADOWSOCKS6_BLOCK_ACT -p udp -j REJECT --reject-with icmp6-port-unreachable", rules)
            self.assertIn("-t filter -A SHADOWSOCKS6_BLOCK -m set --match-set ignlist6 dst -j RETURN", rules)
            self.assertIn("-t filter -A SHADOWSOCKS6_BLOCK -p icmpv6 -j RETURN", rules)
            self.assertIn("-t filter -A SHADOWSOCKS6_BLOCK_CHN -m set --match-set chnroute6 dst -j RETURN", rules)
            self.assertIn("-t filter -A SHADOWSOCKS6_BLOCK_CHN -j SHADOWSOCKS6_BLOCK_ACT", rules)
            self.assertIn("-t filter -I FORWARD 1 -i br+ -j SHADOWSOCKS6_BLOCK", rules)

    def test_smartdns_ipv6_policy_and_shunt_proxy_drop(self):
        fns = "\n\n".join(
            extract_shell_function(SSCONFIG, fn)
            for fn in [
                "ipv6_proxy_enabled",
                "get_ipv6_proxy_outbound_mode",
                "get_ipv6_proxy_priority_mode",
                "ipv6_proxy_core_is_xray",
                "ipv6_proxy_resolve_node_id",
                "ipv6_proxy_runtime_mode",
                "ipv6_proxy_allows_proxy_aaaa",
                "smartdns_append_ipv6_policy",
            ]
        )
        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "smartdns.conf"
            out_file.write_text("domain-set -name shunt_proxy -file /tmp/shunt.txt\n", encoding="utf-8")
            script = f"""
{fns}
dbus() {{ return 1; }}
fss_airport_special_iter_active_tsv() {{ :; }}
smartdns_append_ipv6_policy "{out_file}" 1
"""
            env = os.environ.copy()
            env.update(
                {
                    "ss_basic_proxy_ipv6": "1",
                    "ss_basic_proxy_ipv6_outbound": "reject",
                    "ss_basic_proxy_ipv6_priority": "override",
                    "ss_basic_mode": "7",
                }
            )
            subprocess.run(["sh", "-c", script], env=env, capture_output=True, text=True, check=True)
            content = out_file.read_text(encoding="utf-8")
            self.assertIn("address /domain-set:gfwlist/#6", content)
            self.assertIn("address /domain-set:shunt_proxy/#6", content)

    def test_status_proxy_ipv6_flag(self):
        fn = extract_shell_function(BASE_SH, "fss_status_proxy_ipv6_flag")

        def run_flag(vals: dict) -> str:
            cases = "\n".join(f'"{k}") echo "{v}" ;;' for k, v in vals.items())
            script = f"""
dbus() {{
    case "$2" in
        {cases}
    esac
}}
{fn}
fss_status_proxy_ipv6_flag
"""
            res = subprocess.run(["sh", "-c", script], capture_output=True, text=True, check=True)
            return res.stdout.strip()

        self.assertEqual(run_flag({"ss_basic_proxy_ipv6": "0"}), "0")
        self.assertEqual(run_flag({"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "follow"}), "1")
        self.assertEqual(run_flag({"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "node", "ss_basic_mode": "2"}), "1")
        self.assertEqual(run_flag({"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "reject", "ss_basic_mode": "2"}), "0")
        self.assertEqual(run_flag({"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "reject", "ss_basic_mode": "7", "ss_basic_proxy_ipv6_priority": "override"}), "0")
        self.assertEqual(run_flag({"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "reject", "ss_basic_mode": "7", "ss_basic_proxy_ipv6_priority": "fallback"}), "1")
        self.assertEqual(run_flag({"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "direct", "ss_basic_mode": "2"}), "1")

    def test_ui_and_hint_wired(self):
        asp = ASP_PATH.read_text(encoding="utf-8")
        menu = MENU_JS_PATH.read_text(encoding="utf-8")
        for token in [
            '"ss_basic_proxy_ipv6_outbound"',
            '"ss_basic_proxy_ipv6_node"',
            '"ss_basic_proxy_ipv6_priority"',
            "ss_basic_proxy_ipv6_outbound_row",
            "ss_basic_proxy_ipv6_node_row",
            "ss_basic_proxy_ipv6_priority_row",
            "option_ipv6_outbound",
            "option_ipv6_node",
            "option_ipv6_priority",
            "refresh_ipv6_node_options",
            "ipv6_proxy_is_reject_fw_ui",
            "sync_ipv6_proxy_ui",
        ]:
            self.assertIn(token, asp)
        self.assertIn("指定 IPv6 出口节点", menu)
        self.assertIn("拦截并回退 IPv4", menu)
        self.assertIn("直连放行（direct）", menu)
        self.assertIn("分流模式 IPv6 优先级", menu)


if __name__ == "__main__":
    unittest.main()
