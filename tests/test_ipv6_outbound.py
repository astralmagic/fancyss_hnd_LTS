import base64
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
fss_require_shunt_lib() {{ :; }}
fss_shunt_target_is_proxy_node() {{ [ "$1" = "1" ] || [ "$1" = "9" ]; }}
{extract_shell_function(SHUNT_SH, "fss_shunt_resolve_ipv6_node_id")}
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

        # 4. Both shunt priorities use Xray to evaluate explicit DIRECT / REJECT.
        out_ovr = self._run_ssconfig_ipv6_helpers(
            {"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "reject", "ss_basic_proxy_ipv6_priority": "override", "ss_basic_mode": "7"},
            'echo "$(ipv6_proxy_runtime_mode)|$(get_tproxy_port6)"',
        )
        self.assertEqual(out_ovr, "tproxy_v6|3334")

        out_fb = self._run_ssconfig_ipv6_helpers(
            {"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "reject", "ss_basic_proxy_ipv6_priority": "fallback", "ss_basic_mode": "7"},
            'echo "$(ipv6_proxy_runtime_mode)|$(get_tproxy_port6)|$(ipv6_proxy_allows_proxy_aaaa && echo yes || echo no)"',
        )
        self.assertEqual(out_fb, "tproxy_v6|3334|yes")

        # 5. Direct bypasses interception in single-node mode.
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
fss_require_shunt_lib() {{ :; }}
fss_shunt_target_is_proxy_node() {{ [ "$1" = "9" ]; }}
{extract_shell_function(SHUNT_SH, "fss_shunt_resolve_ipv6_node_id")}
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
                "fss_shunt_resolve_ipv6_node_id",
                "fss_shunt_get_ipv6_proxy_target",
                "fss_shunt_needs_ipv6_inbound",
                "fss_shunt_ipv6_override_proxy_rules",
                "fss_shunt_global_ipv6_outbound_tag",
                "fss_shunt_emit_ipv6_exit_route_rule",
                "fss_shunt_rule_ipv6_tag",
                "fss_shunt_write_ipv6_dns_policy",
                "fss_shunt_emit_status_probe_route_rule",
                "fss_shunt_host_from_url",
                "fss_shunt_json_array_from_file",
                "fss_shunt_emit_extra_outbounds_file",
                "fss_shunt_emit_outbounds_json",
                "fss_shunt_emit_routing_rule_line",
                "fss_shunt_make_rule_tag",
                "fss_shunt_inherited_ipv6_tag",
                "fss_shunt_emit_routing_rules_json",
                "fss_shunt_build_xray_config",
            ]
        )

        def build_shunt_cfg(env_overrides: dict, ipv6_rules: str = "", extras: bool = False,
                            overlap: bool = False, ai_target: str = "2") -> dict:
            with tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                out_dir = tmp_path / "outbounds"
                out_dir.mkdir()
                (out_dir / "1_outbounds.json").write_text('{"tag":"proxy1","protocol":"vless","settings":{}}', encoding="utf-8")
                (out_dir / "2_outbounds.json").write_text('{"tag":"proxy2","protocol":"vless","settings":{}}', encoding="utf-8")
                (out_dir / "9_outbounds.json").write_text('{"tag":"proxy9","protocol":"vless","settings":{}}', encoding="utf-8")

                ai_dom = tmp_path / "ai.domains"
                ai_dom.write_text("domain:ads.example\n" if overlap else "domain:openai.com\n", encoding="utf-8")
                cn_dom = tmp_path / "cn.domains"
                cn_dom.write_text("domain:baidu.com\n", encoding="utf-8")
                ad_dom = tmp_path / "ad.domains"
                ad_dom.write_text("domain:ads.example\n", encoding="utf-8")

                active_file = tmp_path / "active.tsv"
                rules = [f"r_ad|REJECT|{ad_dom}|custom|custom|ads\n",
                         f"r_ai|{ai_target}|{ai_dom}|custom|custom|ai\n",
                         f"r_cn|DIRECT|{cn_dom}|custom|custom|cn\n"]
                if overlap:
                    rules[0], rules[1] = rules[1], rules[0]
                active_file.write_text("".join(rules), encoding="utf-8")
                target_file = tmp_path / "targets.txt"
                target_file.write_text("2\n9\n" if ipv6_rules else "2\n", encoding="utf-8")
                ipv6_file = tmp_path / "ipv6.tsv"
                ipv6_file.write_text(ipv6_rules, encoding="utf-8")
                dns_file = tmp_path / "dns.tsv"
                (tmp_path / "ai.ips").write_text("2001:db8::/32\n", encoding="utf-8")
                cfg_file = tmp_path / "xray.json"

                script = f"""
{fns}
FSS_SHUNT_RUNTIME_OUTBOUND_DIR="{out_dir}"
FSS_SHUNT_RUNTIME_ACTIVE_FILE="{active_file}"
FSS_SHUNT_RUNTIME_TARGET_FILE="{target_file}"
FSS_SHUNT_RUNTIME_IPV6_FILE="{ipv6_file}"
fss_shunt_rule_ipv6_requested() {{ [ -s "$FSS_SHUNT_RUNTIME_IPV6_FILE" ]; }}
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
fss_shunt_write_ipv6_dns_policy "{dns_file}"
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
                config = json.loads(cfg_file.read_text(encoding="utf-8"))
                if extras:
                    config["dns_policy"] = dns_file.read_text(encoding="utf-8").splitlines()
                return config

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

        for policy in ("direct", "reject"):
            with self.subTest(policy=policy):
                cfg = build_shunt_cfg({
                    "ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": policy,
                    "ss_basic_proxy_ipv6_priority": "override",
                })
                rules = {r.get("ruleTag"): r for r in cfg["routing"]["rules"]}
                self.assertEqual(rules["fss_r_ai_domain"]["inboundTag"], ["tproxy-in"])
                self.assertNotIn("inboundTag", rules["fss_r_cn_domain"])
                self.assertNotIn("inboundTag", rules["fss_r_ad_domain"])
                self.assertEqual(rules["fss_in_ipv6_exit"]["outboundTag"], policy)

        # Case E: follow -> no tproxy-in-v6, no fss_in_ipv6_exit
        cfg_follow = build_shunt_cfg(
            {
                "ss_basic_proxy_ipv6": "1",
                "ss_basic_proxy_ipv6_outbound": "follow",
            }
        )
        self.assertNotIn("tproxy-in-v6", [ib["tag"] for ib in cfg_follow["inbounds"]])
        self.assertNotIn("fss_in_ipv6_exit", [r.get("ruleTag") for r in cfg_follow["routing"]["rules"]])

        custom = build_shunt_cfg(
            {"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "follow"},
            "r_ai|9\nr_cn|REJECT\n", extras=True,
        )
        self.assertIn({"tag": "proxy9", "protocol": "vless", "settings": {}}, custom["outbounds"])
        self.assertEqual(next(i["port"] for i in custom["inbounds"] if i["tag"] == "tproxy-in-v6"), 3334)
        rules = {rule.get("ruleTag"): rule for rule in custom["routing"]["rules"]}
        self.assertEqual(rules["fss_r_ai_domain"]["outboundTag"], "proxy2")
        self.assertEqual(rules["fss_r_ai_domain"]["inboundTag"], ["tproxy-in"])
        self.assertEqual(rules["fss_r_ai_domain_v6"]["outboundTag"], "proxy9")
        self.assertEqual(rules["fss_r_ai_ip_v6"]["inboundTag"], ["tproxy-in-v6"])
        self.assertEqual(rules["fss_r_ai_ip_v6"]["outboundTag"], "proxy9")
        self.assertEqual(rules["fss_r_cn_domain"]["outboundTag"], "direct")
        self.assertEqual(rules["fss_r_cn_domain_v6"]["outboundTag"], "reject")
        self.assertEqual(rules["fss_r_ad_domain_v6"]["outboundTag"], "reject")
        self.assertEqual(custom["dns_policy"], [
            "pass\tdomain:ads.example", "force\tdomain:openai.com", "reject\tdomain:baidu.com",
        ])

        for ai_target in ("", "999"):
            for target, tag, action in (("9", "proxy9", "force"), ("REJECT", "reject", "reject")):
                with self.subTest(ai_target=ai_target, ipv6_target=target):
                    cfg = build_shunt_cfg({"ss_basic_proxy_ipv6": "1"}, f"r_ai|{target}\n",
                                          ai_target=ai_target, extras=True)
                    rules = {r["ruleTag"]: r for r in cfg["routing"]["rules"] if "ruleTag" in r}
                    self.assertNotIn("fss_r_ai_domain", rules)
                    self.assertNotIn("fss_r_ai_ip", rules)
                    self.assertEqual(rules["fss_r_ai_domain_v6"]["outboundTag"], tag)
                    self.assertEqual(rules["fss_default"]["outboundTag"], "proxy1")
                    self.assertIn(f"{action}\tdomain:openai.com", cfg["dns_policy"])

        overlap = build_shunt_cfg(
            {"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "direct",
             "ss_basic_proxy_ipv6_priority": "override"},
            "r_cn|9\n", overlap=True, extras=True,
        )
        rules = {r["ruleTag"]: r for r in overlap["routing"]["rules"] if "ruleTag" in r}
        self.assertNotIn("fss_r_ai_domain_v6", rules)
        self.assertEqual(rules["fss_r_ad_domain_v6"]["outboundTag"], "reject")
        self.assertLess(list(rules).index("fss_r_ad_domain_v6"), list(rules).index("fss_in_ipv6_exit"))
        self.assertEqual(overlap["dns_policy"], ["pass\tdomain:ads.example", "force\tdomain:baidu.com"])

        custom = build_shunt_cfg(
            {"ss_basic_proxy_ipv6": "1", "ss_basic_proxy_ipv6_outbound": "node",
             "ss_basic_proxy_ipv6_node": "9", "ss_basic_proxy_ipv6_priority": "override"},
            "r_ai|999\n", extras=True,
        )
        rules = {rule.get("ruleTag"): rule for rule in custom["routing"]["rules"]}
        self.assertEqual(rules["fss_r_ai_domain_v6"]["outboundTag"], "reject")
        self.assertEqual(rules["fss_r_cn_domain_v6"]["outboundTag"], "direct")
        self.assertEqual(rules["fss_in_ipv6_exit"]["outboundTag"], "proxy9")
        self.assertLess(list(rules).index("fss_r_ai_domain_v6"), list(rules).index("fss_in_status_probe_v6"))
        self.assertEqual(custom["dns_policy"][1], "reject\tdomain:openai.com")

        custom = build_shunt_cfg(
            {"ss_basic_proxy_ipv6": "0", "ss_basic_proxy_ipv6_outbound": "follow"},
            "r_ai|REJECT\n", extras=True,
        )
        self.assertNotIn("tproxy-in-v6", [i["tag"] for i in custom["inbounds"]])
        self.assertEqual(custom["dns_policy"], [])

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
IPV6_ACL_DEFAULT_PORTS="80,443"
IPV6_ACL_DEFAULT_LABEL="全部主机"
IPV6_ACL_DEFAULT_MODE="2"
IPV6_ACL_RULES=""
resolve_ipv6_default_acl() {{ :; }}
get_mode_name() {{ echo "大陆白名单模式"; }}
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

            gfw = [rule for rule in rules if "-A SHADOWSOCKS6_BLOCK_GFW " in rule]
            self.assertIn("--match-set chnroute6 dst -j RETURN", gfw[-2])
            self.assertEqual(gfw[-1], "-t filter -A SHADOWSOCKS6_BLOCK_GFW -j SHADOWSOCKS6_BLOCK_ACT")
            self.assertIn("-t filter -A SHADOWSOCKS6_BLOCK -p tcp -j SHADOWSOCKS6_BLOCK_CHN", rules)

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
                    "ss_basic_mode": "1",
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

    def test_reject_precheck_and_guard_require_a_working_ipv6_filter(self):
        funcs = ["check_ipv6_proxy_prerequisites", "ipv6_proxy_enabled",
                 "get_ipv6_proxy_priority_mode", "get_ipv6_proxy_outbound_mode",
                 "ipv6_proxy_runtime_mode", "verify_proxy_ingress_rules",
                 "ipv6_proxy_uses_tproxy", "ipv6_proxy_uses_reject_fw"]
        code = "\n".join(extract_shell_function(SSCONFIG, name) for name in funcs)
        script = """
ss_basic_proxy_ipv6=1
ss_basic_proxy_ipv6_outbound=reject
ss_basic_mode=2
nvram() { echo native; }
echo_date() { :; }
iptables() { return 0; }
fail_closed_guard_has_mode() { return 1; }
ip6tables() { return 1; }
check_ipv6_proxy_prerequisites && exit 10
[ "$ss_basic_proxy_ipv6" = 1 ] || exit 11
verify_proxy_ingress_rules && exit 12
ip6tables() { [ "$*" != "-t filter -C FORWARD -i br+ -j SHADOWSOCKS6_BLOCK" ]; }
check_ipv6_proxy_prerequisites || exit 13
verify_proxy_ingress_rules && exit 14
ip6tables() { return 0; }
verify_proxy_ingress_rules
"""
        subprocess.run(["sh", "-ec", code + script], check=True)

    def test_node_exit_reload_uses_effective_firewall_mode(self):
        code = "\n".join(extract_shell_function(SSCONFIG, name) for name in
                         ["firewall_profile", "firewall_profile_matches", "restore_firewall_ipv6_mode",
                          "ipv6_proxy_has_rule_policy", "ipv6_rule_policy_requires_restart"])
        with tempfile.TemporaryDirectory() as tmp:
            script = """
ss_basic_proxy_ipv6=1
ss_basic_proxy_ipv6_outbound=node
ss_basic_mode=2
ss_basic_type=4
mangle=0
iptables() { [ "$2" = nat ]; }
pidof() { return 1; }
ipv6_proxy_runtime_mode() { echo "$FSS_IPV6_RUNTIME_MODE"; }
for mode in tproxy tproxy_v6 reject_fw; do
    FSS_IPV6_RUNTIME_MODE=$mode
    firewall_profile > "$FIREWALL_PROFILE"
    unset FSS_IPV6_RUNTIME_MODE
    restore_firewall_ipv6_mode
    [ "$FSS_IPV6_RUNTIME_MODE" = "$mode" ] || exit 10
    firewall_profile_matches && exit 11
done
echo 2:4:0 > "$FIREWALL_PROFILE"
! restore_firewall_ipv6_mode
"""
            subprocess.run(["sh", "-ec", code + script], check=True,
                           env=dict(os.environ, FIREWALL_PROFILE=str(Path(tmp) / "profile")))

    def test_optional_exit_cache_failure_preserves_main_and_special_rules(self):
        code = "\n".join(extract_shell_function(SHUNT_SH, name) for name in
                         ["fss_shunt_prepare_target_chains",
                          "fss_shunt_prepare_outbound_cache", "fss_shunt_prune_runtime_targets_by_cache"])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "targets").write_text("")
            active = root / "active"
            active.write_text("a|DIRECT|direct.domains\nb|REJECT|reject.domains\n")
            script = """
fss_shunt_get_effective_default_target() { echo 1; }
fss_shunt_target_is_special() { return 1; }
fss_shunt_get_webrtc_proxy_target() { :; }
fss_shunt_get_ipv6_proxy_target() { echo 9; }
fss_shunt_log() { :; }
fss_chain_resolve_node_hops() { echo "$1"; }
fss_shunt_try_prepare_webtest_outbounds() {
    grep -Fxq 9 "$1" && return 1
    grep -Fxq 1 "$1" || return 1
    echo '{}' > "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR/1_outbounds.json"
}
fss_shunt_prepare_outbound_cache 1
[ "$FSS_IPV6_RUNTIME_MODE" = reject_fw ]
"""
            subprocess.run(["sh", "-ec", code + script], check=True, env=dict(
                os.environ, FSS_SHUNT_RUNTIME_DIR=tmp, FSS_SHUNT_RUNTIME_OUTBOUND_DIR=tmp,
                FSS_SHUNT_RUNTIME_TARGET_FILE=str(root / "targets"), FSS_SHUNT_RUNTIME_ACTIVE_FILE=str(active)))
            self.assertEqual((root / "cache_ids.txt").read_text().splitlines(), ["1"])
            self.assertEqual(active.read_text().splitlines(), ["a|DIRECT|direct.domains", "b|REJECT|reject.domains"])

    def test_per_rule_ipv6_runtime_prepares_optional_targets(self):
        code = "\n".join(extract_shell_function(SHUNT_SH, name) for name in [
            "fss_shunt_rule_ipv6_requested", "fss_shunt_resolve_rule_ipv6_target",
            "fss_shunt_prepare_runtime", "fss_shunt_prepare_target_chains",
            "fss_shunt_prepare_outbound_cache",
            "fss_shunt_prune_runtime_targets_by_cache", "fss_shunt_rule_ipv6_tag",
        ])
        rules = json.dumps([
            {"id": "legacy", "preset": "legacy", "target_node_id": "1"},
            {"id": "node", "preset": "node", "target_node_id": "999", "ipv6_mode": "node",
             "ipv6_node_id": "2", "ipv6_node_identity": "moved"},
            {"id": "broken", "preset": "broken", "target_node_id": "1",
             "ipv6_mode": "node", "ipv6_node_id": "3"},
            {"id": "reject", "preset": "reject", "target_node_id": "3", "ipv6_mode": "reject"},
            {"id": "disabled", "preset": "disabled", "target_node_id": "1",
             "ipv6_mode": "reject", "enabled": "0"},
        ])
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            (base / "rules.json").write_text(rules, encoding="utf-8")
            script = r"""
ss_basic_mode=7
ss_basic_proxy_ipv6=1
FSS_SHUNT_RUNTIME_DIR="$ROOT"
FSS_SHUNT_RUNTIME_RULE_DIR="$ROOT/rules"
FSS_SHUNT_RUNTIME_TARGET_FILE="$ROOT/targets"
FSS_SHUNT_RUNTIME_ACTIVE_FILE="$ROOT/active"
FSS_SHUNT_RUNTIME_OUTBOUND_DIR="$ROOT/outbounds"
FSS_SHUNT_RUNTIME_IPV6_FILE="$ROOT/ipv6"
FSS_SHUNT_RUNTIME_PROXY_FILE="$ROOT/proxy"
FSS_SHUNT_MAX_RULES=16
FSS_SHUNT_MAX_TARGETS=8
fss_pick_jq_bin() { echo jq; }
fss_shunt_rules_json() { cat "$ROOT/rules.json"; }
fss_shunt_mode_selected() { return 0; }
fss_shunt_rules_enabled() { return 0; }
fss_shunt_runtime_key() { echo key; }
fss_shunt_runtime_is_fresh() { return 1; }
fss_shunt_cleanup_runtime() { :; }
fss_shunt_write_rules_mirror() { :; }
fss_mktemp_dir() { mktemp -d "$ROOT/staging.XXXXXX"; }
fss_shunt_target_is_proxy_node() { case "$1" in 1|2|3|27) return 0 ;; esac; return 1; }
fss_shunt_target_is_special() { [ "$1" = DIRECT ] || [ "$1" = REJECT ]; }
fss_get_node_identity_by_id() { [ "$1" = 27 ] && echo moved; }
fss_find_node_id_by_identity() { [ "$1" = moved ] && echo 27; }
fss_shunt_materialize_rule_domains() { printf 'domain:%s.example\n' "$2" > "$4"; echo 1; }
fss_shunt_write_runtime_meta() { :; }
fss_shunt_get_effective_default_target() { echo 1; }
fss_shunt_get_webrtc_proxy_target() { :; }
fss_chain_resolve_node_hops() { echo "$1"; }
fss_shunt_try_prepare_webtest_outbounds() {
    rm -rf "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR"
    mkdir -p "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR"
    grep -Fxq 3 "$1" && return 1
    while read -r id; do echo '{}' > "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR/${id}_outbounds.json"; done < "$1"
}
fss_shunt_log() { :; }
fss_shunt_rule_ipv6_requested
fss_shunt_prepare_runtime
fss_shunt_prepare_outbound_cache 1
[ "$(fss_shunt_rule_ipv6_tag node)" = proxy27 ]
[ "$(fss_shunt_rule_ipv6_tag broken)" = reject ]
[ "$(fss_shunt_rule_ipv6_tag reject)" = reject ]
! fss_shunt_rule_ipv6_tag legacy
! fss_shunt_rule_ipv6_tag disabled
"""
            subprocess.run(["sh", "-ec", code + "\n" + script], check=True, env=dict(os.environ, ROOT=tmp))
            self.assertEqual((base / "targets").read_text().splitlines(), ["1", "27"])
            self.assertEqual([row.split("|")[0] for row in (base / "active").read_text().splitlines()],
                             ["legacy", "node", "broken", "reject"])
            self.assertEqual([row.split("|")[1] for row in (base / "active").read_text().splitlines()],
                             ["1", "", "1", "3"])

    def test_running_per_rule_ipv6_requires_restart_even_after_removal(self):
        code = "\n".join(extract_shell_function(HOT_RELOAD_SH, name) for name in [
            "hot_has_per_rule_ipv6", "hot_has_dedicated_ipv6", "hot_reload_seed",
        ])
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "xray.json"
            config.write_text('{"inbounds":[{"tag":"tproxy-in-v6"}],'
                              '"routing":{"rules":[{"ruleTag":"fss_netflix_domain_v6"}]}}')
            script = """
fss_shunt_needs_ipv6_inbound() { return 1; }
fss_shunt_rule_ipv6_requested() { return 1; }
hot_require_ready() { :; }
hot_build_next_state() { echo "must preserve running outbounds"; return 1; }
hot_has_dedicated_ipv6
hot_has_per_rule_ipv6
hot_reload_seed
"""
            result = subprocess.run(["sh", "-ec", code + "\n" + script], check=True, text=True,
                                    capture_output=True, env=dict(os.environ, XRAY_RUNTIME_CONF=str(config)))
            self.assertEqual(result.stdout, "")

    def test_light_reload_refuses_adding_or_removing_per_rule_ipv6(self):
        code = "\n".join(extract_shell_function(SSCONFIG, name) for name in [
            "ipv6_proxy_has_rule_policy", "ipv6_rule_policy_requires_restart", "firewall_profile",
            "firewall_profile_matches", "restore_firewall_ipv6_mode", "reload_proxy_only",
            "reload_dns_only", "reload_dns_process", "reload_scopes",
        ])
        with tempfile.TemporaryDirectory() as tmp:
            script = r"""
ss_basic_status=1 ss_basic_mode=7 ss_basic_proxy_ipv6=1 ss_basic_proxy_ipv6_outbound=follow mangle=1
XRAY_RUNTIME_CONF="$ROOT/xray.json"
FIREWALL_PROFILE="$ROOT/profile"
echo '7:xray:1' > "$FIREWALL_PROFILE"
fss_require_shunt_lib() { :; }
fss_shunt_rule_ipv6_requested() { [ "$desired" = 1 ]; }
ipv6_proxy_runtime_mode() { echo tproxy_v6; }
fss_base_load_current_node_env() { :; }
pidof() { return 1; }
iptables() { [ "$2" = nat ]; }
echo_date() { :; }
refresh_runtime_context() { touch "$ROOT/mutated"; exit 91; }
stop_dns_process() { touch "$ROOT/mutated"; exit 92; }
reload_ipset_wb_only() { touch "$ROOT/mutated"; exit 93; }

for transition in add remove; do
    if [ "$transition" = add ]; then
        desired=1
        printf '{}\n' > "$XRAY_RUNTIME_CONF"
        [ "$(firewall_profile)" = '7:xray:1:tproxy_v6' ]
    else
        desired=0
        printf '%s\n' '{"routing":{"rules":[{"ruleTag":"fss_r1_ip_v6"}]}}' > "$XRAY_RUNTIME_CONF"
    fi
    for function in firewall_profile_matches restore_firewall_ipv6_mode reload_proxy_only reload_dns_only reload_dns_process; do
        if "$function"; then exit 90; fi
    done
    if reload_scopes ipset-dns; then exit 90; fi
done
[ ! -f "$ROOT/mutated" ]
printf '{}\n' > "$XRAY_RUNTIME_CONF"
firewall_profile_matches
restore_firewall_ipv6_mode
"""
            subprocess.run(["sh", "-ec", code + "\n" + script], check=True, env=dict(os.environ, ROOT=tmp))

    def test_ipv6_ingress_precedes_shunt_bypasses_and_keeps_ipv4_out(self):
        code = "\n".join([
            extract_shell_function(SHUNT_SH, "fss_shunt_emit_ipv6_ingress_cidrs"),
            extract_shell_function(SSCONFIG, "prepare_shunt_ipv6_ingress"),
            extract_shell_function(SSCONFIG, "commit_shunt_ipv6_ingress"),
            extract_shell_function(SSCONFIG, "init_shunt_chain_v6"),
        ])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "active").write_text(f"direct|DIRECT|{root}/direct.domains\nlegacy|2|{root}/legacy.domains\n")
            (root / "ipv6").write_text("direct|9\n")
            (root / "direct.ips").write_text("192.0.2.0/24\n2001:db8:1::/48\n")
            (root / "direct.geoips").write_text("testgeo\n")
            (root / "legacy.ips").write_text("2001:db8:2::/48\n")
            script = r"""
FSS_SHUNT_RUNTIME_DIR="$ROOT"
FSS_SHUNT_RUNTIME_ACTIVE_FILE="$ROOT/active"
FSS_SHUNT_RUNTIME_IPV6_FILE="$ROOT/ipv6"
ss_basic_proxy_ipv6=1 mangle=1
ipset() {
    case "$*" in
        'save fss_shunt_dns6')
            printf '%s\n' 'create fss_shunt_dns6 hash:ip family inet6 timeout 300' \
                'add fss_shunt_dns6 2001:db8:4::1 timeout 42' 'add fss_shunt_dns6 2001:db8:4::2 timeout 0'
            ;;
        '-R -!') cat > "$ROOT/restore" ;;
        '-R') cat > "$ROOT/commit" ;;
        '-X fss_shunt_dns6') [ -f "$ROOT/commit" ] && touch "$ROOT/old_removed" ;;
        *) return 1 ;;
    esac
}
fss_shunt_export_ip_assets() { [ "$1" = testgeo ] && printf '2001:db8:3::/48\n' > "$2"; }
get_shunt_ingress_mode() { printf '%s\n' "$ingress"; }
get_tproxy_port6() { echo 3334; }
ensure_chain6() { :; }
append_if_not_exists6() { printf '%s\n' "$*"; }
prepare_shunt_ipv6_ingress
[ ! -f "$ROOT/old_removed" ]
commit_shunt_ipv6_ingress
[ -f "$ROOT/old_removed" ]
for ingress in 3 5; do
    init_shunt_chain_v6 > "$ROOT/chain.$ingress"
done
ss_basic_proxy_ipv6=0
prepare_shunt_ipv6_ingress
init_shunt_chain_v6 > "$ROOT/chain.off"
"""
            subprocess.run(["sh", "-ec", code + "\n" + script], check=True, env=dict(os.environ, ROOT=tmp))
            restore = (root / "restore").read_text()
            self.assertIn("add fss_shunt_rule6_tmp 2001:db8:1::/48", restore)
            self.assertIn("add fss_shunt_rule6_tmp 2001:db8:3::/48", restore)
            self.assertIn("create fss_shunt_dns_net6 hash:net family inet6 timeout 300", restore)
            self.assertIn("add fss_shunt_dns_net6 2001:db8:4::1 timeout 42", restore)
            self.assertIn("add fss_shunt_dns_net6 2001:db8:4::2 timeout 1", restore)
            self.assertNotIn("hash:ip", restore)
            self.assertNotIn("192.0.2", restore)
            self.assertNotIn("2001:db8:2", restore)
            for mode in (3, 5):
                rules = (root / f"chain.{mode}").read_text().splitlines()
                for table, action in (("nat", "REDIRECT"), ("mangle", "TPROXY"), ("filter", "REJECT")):
                    table_rules = [line for line in rules if line.startswith(f"{table} ")]
                    self.assertIn(f"fss_shunt_rule6 dst -j {action}", table_rules[0])
                    self.assertIn(f"fss_shunt_dns_net6 dst -j {action}", table_rules[1])
                    self.assertTrue(any(" -j RETURN" in line for line in table_rules[2:]))
            self.assertNotIn("fss_shunt_", (root / "chain.off").read_text())

    def test_dns_filter_selects_free_upstream_without_killing_port_7914(self):
        code = "\n".join([
            extract_shell_function(BASE_SH, "kill_used_port"),
            extract_shell_function(BASE_SH, "get_avail_ports"),
            extract_shell_function(SSCONFIG, "prepare_shunt_ipv6_dns_filter"),
            extract_shell_function(SSCONFIG, "start_shunt_ipv6_dns_filter"),
        ])
        with tempfile.TemporaryDirectory() as tmp:
            script = r"""
ss_basic_mode=7 ss_basic_proxy_ipv6=1 ss_basic_dns_serverx=0
FSS_SHUNT_DNS_IPV6_FILE="$ROOT/dns.tsv"
FSS_SHUNT_DNS_READY_FILE="$ROOT/dns.ready"
touch "$FSS_SHUNT_DNS_READY_FILE"
printf 'reject\tdomain:example.test\n' > "$FSS_SHUNT_DNS_IPV6_FILE"
fss_require_shunt_lib() { :; }
run() { :; }
run_bg() { printf '%s\n' "$*"; }
detect_running_status3() { :; }
netstat() { printf 'tcp 0 0 127.0.0.1:7914 0.0.0.0:* LISTEN 123/unrelated\n'; }
echo_date() { :; }
kill() { touch "$ROOT/killed"; }
kill_used_port
[ ! -f "$ROOT/killed" ]
prepare_shunt_ipv6_dns_filter
[ -f "$FSS_SHUNT_DNS_READY_FILE" ]
[ "$FSS_SHUNT_DNS_UPSTREAM_PORT" != 7914 ]
[ "$FSS_SHUNT_DNS_UPSTREAM_PORT" != 7913 ]
start_shunt_ipv6_dns_filter
get_avail_ports() {
    [ "$1" -ge 10 ] || return 1
    printf '%s\n' 10085 2051 2052 2055 2056 3333 3334 7913 23456 10086
}
prepare_shunt_ipv6_dns_filter
[ "$FSS_SHUNT_DNS_UPSTREAM_PORT" = 10086 ]
ss_basic_proxy_ipv6=0
prepare_shunt_ipv6_dns_filter
[ -z "$FSS_SHUNT_DNS_UPSTREAM_PORT" ]
[ -z "$(start_shunt_ipv6_dns_filter)" ]
"""
            result = subprocess.run(["sh", "-ec", code + "\n" + script], check=True, capture_output=True,
                                    text=True, env=dict(os.environ, ROOT=tmp))
            self.assertRegex(result.stdout, r"-listen \[::\]:7913 -upstream 127\.0\.0\.1:[0-9]+")

    def test_node_direct_dns_refresh_preserves_firewall_readiness(self):
        code = "\n".join(extract_shell_function(SSCONFIG, name) for name in [
            "refresh_node_direct_dns", "start_dns_x", "prepare_shunt_ipv6_dns_filter", "start_shunt_ipv6_dns_filter",
        ])
        with tempfile.TemporaryDirectory() as tmp:
            script = r"""
ss_basic_enable=1 ss_basic_mode=7 ss_basic_proxy_ipv6=1 ss_basic_dns_serverx=0
FSS_SHUNT_DNS_IPV6_FILE="$ROOT/dns.tsv"
FSS_SHUNT_DNS_READY_FILE="$ROOT/dns.ready"
printf 'force\tdomain:example.test\n' > "$FSS_SHUNT_DNS_IPV6_FILE"
refresh_node_direct_domain_file() { :; }
stop_dns_process() { :; }
restart_dnsmasq() { :; }
fss_require_shunt_lib() { :; }
fss_require_base_dns() { :; }
set_default() { :; }
get_runtime_proxy_mode() { echo 7; }
get_avail_ports() { echo 10086; }
fss_airport_special_active_labels_by_plan() { :; }
proxy_core_supports_udp() { :; }
start_chinadns_ng() { [ "$FSS_SHUNT_DNS_UPSTREAM_PORT" = 10086 ]; }
start_smartdns() { [ "$FSS_SHUNT_DNS_UPSTREAM_PORT" = 10086 ]; }
echo_date() { :; }
run() { :; }
run_bg() { printf '%s\n' "$*" >> "$ROOT/started"; }
detect_running_status3() { :; }
for ss_basic_dns_plan in 1 2; do
    printf 'active firewall\n' > "$FSS_SHUNT_DNS_READY_FILE"
    refresh_node_direct_dns
    [ "$(cat "$FSS_SHUNT_DNS_READY_FILE")" = 'active firewall' ]
done
rm "$FSS_SHUNT_DNS_READY_FILE"
refresh_node_direct_dns
[ ! -e "$FSS_SHUNT_DNS_READY_FILE" ]
"""
            subprocess.run(["sh", "-ec", code + "\n" + script], check=True, env=dict(os.environ, ROOT=tmp))
            starts = (Path(tmp) / "started").read_text().splitlines()
            self.assertEqual(len(starts), 3)
            self.assertTrue(all(line.endswith(f"-ingress-ready {tmp}/dns.ready") for line in starts))

    def test_subscription_moves_exit_without_changing_primary(self):
        subscribe = ROOT / "fancyss/scripts/ss_node_subscribe.sh"
        code = "\n".join(extract_shell_function(subscribe, name) for name in
                         ["sub_should_run_reference_postwrite", "sub_resolve_reference_new_id",
                          "sub_resolve_reference_from_plan"])
        code += "\n" + extract_shell_function(SHUNT_SH, "fss_shunt_resolve_ipv6_node_id")
        with tempfile.TemporaryDirectory() as tmp:
            plan = Path(tmp) / "plan"
            plan.write_text("map\tidentity\t9\told\t12\tnew\told name\tnew name\n")
            script = """
dbus() { case "$2" in ss_basic_mode) echo 2;; ss_basic_proxy_ipv6_node) echo 9;; esac; }
sub_node_tool_plan_current_changed() { return 1; }
sub_node_tool_plan_failover_changed() { return 1; }
fss_node_id_exists() { return 0; }
fss_find_node_id_by_identity() { [ "$1" = new ] && echo 12; }
fss_get_node_identity_by_id() { case "$1" in 9) echo other;; 12) echo new;; esac; }
fss_shunt_target_is_proxy_node() { return 0; }
sub_should_run_reference_postwrite
[ "$(sub_resolve_reference_new_id 9 old strict)" = 12 ]
sub_resolve_reference_new_id 9 disappeared strict && exit 10
ss_basic_proxy_ipv6_node=9
ss_basic_proxy_ipv6_node_identity=new
[ "$(fss_shunt_resolve_ipv6_node_id)" = 12 ]
ss_basic_proxy_ipv6_node_identity=disappeared
! fss_shunt_resolve_ipv6_node_id
"""
            subprocess.run(["sh", "-ec", code + script], check=True,
                           env=dict(os.environ, SUB_NODE_TOOL_PLAN_FILE_CURRENT=str(plan)))

    def test_global_proxy_form_save(self):
        subprocess.run(["node", str(ROOT / "tests/proxy_form_save.js")], check=True, cwd=ROOT)

    def test_shunt_full_ingress_reject_chain_and_smartdns_reject_fw_fallback(self):
        ip6_fns = "\n\n".join(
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
        dns_fn = extract_shell_function(BASE_DNS_SH, "generate_smartdns_runtime_policy_file")
        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / "ip6_shu5.log"
            policy_file = Path(tmp) / "smartdns_policy.conf"
            script = f"""
{ip6_fns}
{dns_fn}
ss_basic_mode="7"
ss_basic_shunt_ingress_mode="5"
IPV6_ACL_DEFAULT_PORTS="all"
IPV6_ACL_DEFAULT_LABEL="全部主机"
IPV6_ACL_DEFAULT_MODE="7"
IPV6_ACL_RULES=""
resolve_ipv6_default_acl() {{ :; }}
get_mode_name() {{ echo "xray分流模式"; }}
get_jump_mode() {{ echo "j"; }}
echo_date() {{ :; }}
ip6tables() {{
    case "$*" in
        *" -C "*|*" -L "*) return 1 ;;
    esac
    printf '%s\\n' "$*" >> "{log_file}"
    return 0
}}
_start_ipv6_reject_iptables
ss_basic_mode="2"
ss_basic_proxy_ipv6="1"
ss_basic_proxy_ipv6_outbound="node"
FSS_IPV6_RUNTIME_MODE="reject_fw"
generate_smartdns_runtime_policy_file "{policy_file}"
"""
            subprocess.run(["sh", "-ec", script], capture_output=True, text=True, check=True)
            shu_rules = [
                line for line in log_file.read_text(encoding="utf-8").splitlines()
                if "-A SHADOWSOCKS6_BLOCK_SHU " in line
            ]
            self.assertEqual(
                shu_rules,
                [
                    "-t filter -A SHADOWSOCKS6_BLOCK_SHU -m set --match-set white_static6 dst -j RETURN",
                    "-t filter -A SHADOWSOCKS6_BLOCK_SHU -m set --match-set white_list6 dst -j RETURN",
                    "-t filter -A SHADOWSOCKS6_BLOCK_SHU -j SHADOWSOCKS6_BLOCK_ACT",
                ],
            )
            policy = policy_file.read_text(encoding="utf-8")
            self.assertIn("force-AAAA-SOA yes", policy)
            self.assertIn("address /domain-set:chnlist/-6", policy)

    def test_ipv6_exit_server_added_to_ignlist_on_cold_start_and_reload(self):
        fns = "\n\n".join(
            extract_shell_function(SSCONFIG, fn)
            for fn in [
                "extract_xray_outbound_server_addr",
                "resolve_ipv6_exit_server_addr",
                "add_wan_bypass_ips_to_ignlist",
            ]
        )
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "outbounds"
            out_dir.mkdir()
            (out_dir / "9_outbounds.json").write_text(
                json.dumps({"tag": "proxy9", "protocol": "vless", "settings": {"vnext": [{"address": "2001:db8::9", "port": 443}]}}),
                encoding="utf-8",
            )
            ipset_log = Path(tmp) / "ipset.log"
            script = f"""
{fns}
run() {{ "$@"; }}
ipv6_proxy_runtime_mode() {{ echo "tproxy_v6"; }}
ipv6_proxy_resolve_node_id() {{ echo "9"; }}
ipset() {{ printf '%s\\n' "$*" >> "{ipset_log}"; return 0; }}
ISP_DNS1=""
ISP_DNS2=""
WAN_IPADDR=""
FSS_IPV6_EXIT_SERVER_ADDR=""
FSS_SHUNT_RUNTIME_OUTBOUND_DIR="{out_dir}"
ss_basic_proxy_ipv6="1"
ss_basic_proxy_ipv6_outbound="node"
add_wan_bypass_ips_to_ignlist
"""
            subprocess.run(["sh", "-ec", script], capture_output=True, text=True, check=True)
            entries = ipset_log.read_text(encoding="utf-8").splitlines()
            self.assertIn("-! add ignlist6 2001:db8::9", entries)

            apply_ss = extract_shell_function(SSCONFIG, "apply_ss")
            self.assertIn('[ -n "${FSS_IPV6_EXIT_SERVER_ADDR:-}" ] || [ -s "${FSS_SHUNT_RUNTIME_IPV6_FILE:-}" ]', apply_ss)
            self.assertLess(apply_ss.index("creat_shunt_json"), apply_ss.index("add_wan_bypass_ips_to_ignlist"))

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

    def test_reconcile_fail_closed_ipsets_dedupes_shared_ipv6_rule_server_ips(self):
        fns = "\n\n".join(
            extract_shell_function(SSCONFIG, fn)
            for fn in [
                "extract_xray_outbound_server_addr",
                "fss_shunt_ipv6_rule_server_addrs",
                "fss_white_domain_sig",
                "fss_record_white_domain_baseline",
                "reconcile_fail_closed_ipsets",
            ]
        )
        fns += "\n" + extract_shell_function(ROOT / "fancyss/scripts/ss_base.sh", "__valid_ip_silent")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "outbounds"
            out_dir.mkdir()
            (out_dir / "9_outbounds.json").write_text(
                json.dumps({"tag": "proxy9", "protocol": "vless", "settings": {"vnext": [{"address": "203.0.113.9", "port": 443}]}}),
                encoding="utf-8",
            )
            (out_dir / "10_outbounds.json").write_text(
                json.dumps({"tag": "proxy10", "protocol": "vless", "settings": {"vnext": [{"address": "203.0.113.9", "port": 8443}]}}),
                encoding="utf-8",
            )
            (out_dir / "11_outbounds.json").write_text(
                json.dumps({"tag": "proxy11", "protocol": "vless", "settings": {"vnext": [{"address": "2001:db8::9", "port": 443}]}}),
                encoding="utf-8",
            )
            (out_dir / "12_outbounds.json").write_text(
                json.dumps({"tag": "proxy12", "protocol": "vless", "settings": {"vnext": [{"address": "2001:db8::9", "port": 8443}]}}),
                encoding="utf-8",
            )
            ipv6_file = root / "ipv6_rules.tsv"
            ipv6_file.write_text("r1|9\nr2|10\nr3|11\nr4|12\n", encoding="utf-8")
            captured = root / "restore.txt"
            args_file = root / "ipset_args.txt"
            white_dom = root / "white.txt"
            white_dom.write_text("", encoding="utf-8")
            script = f"""
{fns}
run() {{ "$@"; }}
ss_basic_mode=7
ss_basic_proxy_ipv6=1
FSS_SHUNT_RUNTIME_IPV6_FILE="{ipv6_file}"
FSS_SHUNT_RUNTIME_OUTBOUND_DIR="{out_dir}"
FSS_WHITE_DOMAIN_FILE="{white_dom}"
FSS_WHITE_DOMAIN_SIG_FILE="{root}/white.sig"
FSS_STATIC_WHITE_SNAP_V4="{root}/legacy4"
FSS_STATIC_WHITE_SNAP_V6="{root}/legacy6"
fss_collect_current_static_ip_lists() {{ for f in "$@"; do : > "$f"; done; }}
fss_mktemp_dir() {{ mktemp -d "{root}/fc.XXXXXX"; }}
md5sum() {{ python3 -c 'import hashlib,sys; print(hashlib.md5(sys.stdin.buffer.read()).hexdigest(), "-")'; }}
fss_static_ignlist_v4() {{ printf '203.0.113.9\\n192.0.2.1\\n'; }}
fss_static_ignlist_v6() {{ printf '2001:db8::9\\nfe80::/10\\n'; }}
add_wan_bypass_ips_to_ignlist() {{ return 0; }}
add_current_server_ip_to_ignlist() {{ return 0; }}
ipset() {{
    printf '%s\\n' "$*" > "{args_file}"
    cat > "{captured}"
    return 0
}}
reconcile_fail_closed_ipsets
"""
            subprocess.run(["sh", "-ec", script], check=True, capture_output=True, text=True)
            lines = captured.read_text(encoding="utf-8").splitlines()
            self.assertEqual(lines.count("add ignlist_fc_tmp 203.0.113.9"), 1)
            self.assertEqual(lines.count("add ignlist6_fc_tmp 2001:db8::9"), 1)
            self.assertEqual(args_file.read_text(encoding="utf-8").strip(), "-R -!")

    def test_webrtc_proxy_does_not_hijack_per_rule_or_non_follow_ipv6(self):
        fns = "\n\n".join(
            extract_shell_function(SHUNT_SH, fn)
            for fn in [
                "fss_shunt_target_is_direct",
                "fss_shunt_target_is_reject",
                "fss_shunt_target_is_special",
                "fss_shunt_target_outbound_tag",
                "fss_shunt_get_ipv6_outbound_mode",
                "fss_shunt_get_ipv6_priority_mode",
                "fss_shunt_get_ipv6_proxy_target",
                "fss_shunt_needs_ipv6_inbound",
                "fss_shunt_ipv6_override_proxy_rules",
                "fss_shunt_global_ipv6_outbound_tag",
                "fss_shunt_emit_ipv6_exit_route_rule",
                "fss_shunt_rule_ipv6_tag",
                "fss_shunt_emit_status_probe_route_rule",
                "fss_shunt_get_webrtc_proxy_target",
                "fss_shunt_emit_webrtc_route_rule",
                "fss_shunt_host_from_url",
                "fss_shunt_json_array_from_file",
                "fss_shunt_make_rule_tag",
                "fss_shunt_inherited_ipv6_tag",
                "fss_shunt_emit_routing_rule_line",
                "fss_shunt_emit_routing_rules_json",
                "fss_shunt_emit_extra_outbounds_file",
                "fss_shunt_emit_outbounds_json",
                "fss_shunt_build_xray_config",
            ]
        )

        def build(env_overrides: dict) -> list:
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                out_dir = root / "outbounds"
                out_dir.mkdir()
                for nid in ("1", "2", "9"):
                    (out_dir / f"{nid}_outbounds.json").write_text(
                        json.dumps({"tag": f"proxy{nid}", "protocol": "vless", "settings": {}}),
                        encoding="utf-8",
                    )
                (root / "ai.domains").write_text("domain:openai.com\n", encoding="utf-8")
                active = root / "active.tsv"
                active.write_text(f"r_ai|2|{root}/ai.domains|builtin|ai|AI\n", encoding="utf-8")
                targets = root / "targets.txt"
                targets.write_text("2\n9\n", encoding="utf-8")
                ipv6_file = root / "ipv6.tsv"
                ipv6_file.write_text("r_ai|REJECT\n", encoding="utf-8")
                cfg = root / "xray.json"
                script = f"""
{fns}
FSS_SHUNT_RUNTIME_OUTBOUND_DIR="{out_dir}"
FSS_SHUNT_RUNTIME_ACTIVE_FILE="{active}"
FSS_SHUNT_RUNTIME_TARGET_FILE="{targets}"
FSS_SHUNT_RUNTIME_IPV6_FILE="{ipv6_file}"
fss_shunt_rule_ipv6_requested() {{ [ -s "$FSS_SHUNT_RUNTIME_IPV6_FILE" ]; }}
fss_shunt_node_supported() {{ return 0; }}
fss_shunt_mode_selected() {{ return 0; }}
fss_shunt_validate_current_node() {{ return 0; }}
fss_shunt_prepare_runtime() {{ return 0; }}
fss_shunt_prepare_outbound_cache() {{ return 0; }}
fss_shunt_write_hot_reload_state() {{ return 0; }}
fss_shunt_get_effective_default_target() {{ echo "1"; }}
fss_shunt_emit_dns_relay_route_rule() {{ :; }}
fss_shunt_rule_backend() {{ echo "text"; }}
fss_shunt_resolve_ipv6_node_id() {{ printf '%s\\n' "${{ss_basic_proxy_ipv6_node:-}}"; }}
gen_xray_dns_inbound() {{ :; }}
fss_shunt_log() {{ :; }}
fss_shunt_build_xray_config "{cfg}" "1"
"""
                env = os.environ.copy()
                env.update({
                    "ss_basic_mode": "7",
                    "ss_basic_proxy_ipv6": "1",
                    "ss_basic_block_webrtc": "1",
                    "ss_basic_block_webrtc_action": "proxy",
                    "ss_basic_block_webrtc_ports": "all",
                    "ss_basic_block_webrtc_node": "1",
                    "ss_basic_block_webrtc_ipv6": "1",
                    "ss_basic_furl": "",
                    "ss_basic_curl": "",
                })
                env.update(env_overrides)
                subprocess.run(["sh", "-ec", script], env=env, check=True, capture_output=True, text=True)
                return json.loads(cfg.read_text(encoding="utf-8"))["routing"]["rules"]

        # Global follow + webrtc IPv6 on: fss_webrtc is IPv4-only, fss_webrtc_v6 comes AFTER per-rule reject.
        rules_follow = build({"ss_basic_proxy_ipv6_outbound": "follow"})
        by_tag = {r.get("ruleTag"): r for r in rules_follow}
        tags = [r.get("ruleTag") for r in rules_follow]
        self.assertEqual(by_tag["fss_webrtc"]["inboundTag"], ["tproxy-in"])
        self.assertEqual(by_tag["fss_webrtc_v6"]["inboundTag"], ["tproxy-in-v6"])
        self.assertLess(tags.index("fss_r_ai_domain_v6"), tags.index("fss_webrtc_v6"))

        # Global reject or webrtc IPv6 disabled: never emit fss_webrtc_v6.
        for overrides in (
            {"ss_basic_proxy_ipv6_outbound": "reject"},
            {"ss_basic_proxy_ipv6_outbound": "node", "ss_basic_proxy_ipv6_node": "9"},
            {"ss_basic_proxy_ipv6_outbound": "follow", "ss_basic_block_webrtc_ipv6": "0"},
        ):
            rules_no_v6 = build(overrides)
            no_v6_by_tag = {r.get("ruleTag"): r for r in rules_no_v6}
            self.assertEqual(no_v6_by_tag["fss_webrtc"]["inboundTag"], ["tproxy-in"])
            self.assertNotIn("fss_webrtc_v6", no_v6_by_tag)

    def test_ipv6_rule_target_recovers_after_transient_outbound_failure(self):
        code = "\n".join(extract_shell_function(SHUNT_SH, name) for name in [
            "fss_shunt_prepare_target_chains",
            "fss_shunt_prepare_outbound_cache",
            "fss_shunt_prune_runtime_targets_by_cache",
            "fss_shunt_rule_ipv6_tag",
            "fss_shunt_emit_extra_outbounds_file",
            "fss_shunt_emit_outbounds_json",
        ])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "active").write_text("r_ai|1|ai.domains|builtin|ai|AI\n", encoding="utf-8")
            (root / "targets").write_text("1\n9\n", encoding="utf-8")
            (root / "ipv6").write_text("r_ai|9\n", encoding="utf-8")
            script = f"""
{code}
FSS_SHUNT_RUNTIME_DIR="{root}"
FSS_SHUNT_RUNTIME_TARGET_FILE="{root}/targets"
FSS_SHUNT_RUNTIME_ACTIVE_FILE="{root}/active"
FSS_SHUNT_RUNTIME_OUTBOUND_DIR="{root}/outbounds"
FSS_SHUNT_RUNTIME_IPV6_FILE="{root}/ipv6"
fss_shunt_get_effective_default_target() {{ echo 1; }}
fss_shunt_target_is_special() {{ return 1; }}
fss_shunt_get_webrtc_proxy_target() {{ :; }}
fss_shunt_get_ipv6_proxy_target() {{ :; }}
fss_shunt_log() {{ :; }}
fss_chain_resolve_node_hops() {{
    echo "$1"
    if [ "$1" = 9 ]; then echo 11; fi
}}
fss_shunt_try_prepare_webtest_outbounds() {{
    rm -rf "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR"
    mkdir -p "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR"
    if [ "$FAIL_DIALER_11" = "1" ] && grep -Fxq 11 "$1"; then
        return 1
    fi
    while read -r id; do
        printf '{{"tag":"proxy%s"}}\n' "$id" > "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR/${{id}}_outbounds.json"
    done < "$1"
}}
FAIL_DIALER_11=1
fss_shunt_prepare_outbound_cache 1
[ "$(fss_shunt_rule_ipv6_tag r_ai)" = reject ]
! fss_shunt_emit_outbounds_json 1 | grep -q '"proxy9"'
test ! -s "$FSS_SHUNT_RUNTIME_DIR/chain_deps.txt"
# Simulate cached runtime on next restart (targets.txt still missing 9, ipv6 file retains r_ai|9)
FAIL_DIALER_11=0
fss_shunt_prepare_outbound_cache 1
[ "$(fss_shunt_rule_ipv6_tag r_ai)" = proxy9 ]
fss_shunt_emit_outbounds_json 1 > "$FSS_SHUNT_RUNTIME_DIR/emitted"
grep -q '"proxy9"' "$FSS_SHUNT_RUNTIME_DIR/emitted"
grep -q '"proxy11"' "$FSS_SHUNT_RUNTIME_DIR/emitted"
test "$(cat "$FSS_SHUNT_RUNTIME_DIR/chain_deps.txt")" = 11
"""
            subprocess.run(["sh", "-ec", script], check=True)

    def test_apply_ss_aborts_before_kill_when_follow_has_per_rule_ipv6_and_no_filter_table(self):
        apply_ss = extract_shell_function(SSCONFIG, "apply_ss")
        script = f"""
{apply_ss}
ss_basic_mode=7
ss_basic_status=1
ss_basic_proxy_ipv6=1
ss_basic_proxy_ipv6_outbound=follow
echo_date() {{ :; }}
fss_base_load_current_node_env() {{ return 0; }}
refresh_runtime_context() {{ return 0; }}
ipv6_proxy_has_rule_policy() {{ return 0; }}
ip6tables() {{ return 1; }}
kill_process() {{ echo "MUST_NOT_KILL"; exit 99; }}
if apply_ss; then exit 1; fi
"""
        res = subprocess.run(["sh", "-ec", script], capture_output=True, text=True, check=True)
        self.assertNotIn("MUST_NOT_KILL", res.stdout)

    def test_subscribe_rewrite_emits_notice_on_missing_ipv6_rule_node_and_lifecycle_wired(self):
        subscribe = ROOT / "fancyss/scripts/ss_node_subscribe.sh"
        code = "\n".join(extract_shell_function(subscribe, name) for name in [
            "sub_parse_shunt_rule_fields",
            "sub_reconcile_chain_dialer_references",
            "sub_apply_shunt_reference_rewrite",
        ])
        rules = json.dumps([
            {"id": "r1", "preset": "netflix", "target_node_id": "1", "target_node_identity": "id1",
             "ipv6_mode": "node", "ipv6_node_id": "9", "ipv6_node_identity": "gone-v6"}
        ])
        rules_b64 = base64.b64encode(rules.encode()).decode()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            notice_log = root / "notices.log"
            saved_rules = root / "saved_rules.b64"
            script = f"""
{code}
DIR="{root}"
echo_date() {{ :; }}
fss_b64_encode() {{ printf '%s' "$1" | base64 | tr -d '\\n'; }}
fss_b64_decode() {{ printf '%s' "$1" | base64 -d; }}
fss_get_node_identity_by_id() {{ [ "$1" = "1" ] && echo "id1"; }}
sub_resolve_reference_new_id() {{
    if [ "$2" = "id1" ]; then echo "1"; return 0; fi
    return 1
}}
sub_reference_notice_add() {{ printf '%s|%s\\n' "$1" "$6" >> "{notice_log}"; }}
dbus() {{
    case "$1:$2" in
    get:ss_basic_shunt_default_node) echo "1" ;;
    get:ss_basic_shunt_default_node_identity) echo "id1" ;;
    get:ss_basic_proxy_ipv6_outbound) echo "follow" ;;
    get:ss_basic_shunt_rules) printf '%s\\n' "{rules_b64}" ;;
    set:ss_basic_shunt_rules=*) printf '%s' "${{2#*=}}" > "{saved_rules}" ;;
    esac
}}
sub_apply_shunt_reference_rewrite
"""
            subprocess.run(["sh", "-ec", script], check=True)
            self.assertIn("shunt_rule_ipv6|missing", notice_log.read_text(encoding="utf-8").splitlines())
            rewritten = json.loads(base64.b64decode(saved_rules.read_text(encoding="utf-8")).decode())
            self.assertEqual(rewritten[0]["ipv6_node_id"], "")
            self.assertEqual(rewritten[0]["ipv6_node_identity"], "gone-v6")

        self.assertIn("/koolshare/bin/fss-dns-filter", (ROOT / "fancyss/install.sh").read_text(encoding="utf-8"))
        self.assertIn("/koolshare/bin/fss-dns-filter", (ROOT / "fancyss/uninstall.sh").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
