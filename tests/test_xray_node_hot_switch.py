import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

from test_partial_reload import eval_js_router, extract_shell_function


ROOT = Path(__file__).resolve().parent.parent
SSCONFIG_PATH = ROOT / "fancyss/ss/ssconfig.sh"
SS_BASE_PATH = ROOT / "fancyss/scripts/ss_base.sh"
HOT_SWITCH_PATH = ROOT / "fancyss/scripts/ss_xray_hot_switch.sh"


def extract_fns(path: Path, *names: str) -> str:
    return "\n\n".join(extract_shell_function(path, name) for name in names)


def run_sh(script: str, env: dict | None = None, shell: str = "sh") -> subprocess.CompletedProcess:
    merged = os.environ.copy()
    if env:
        merged.update(env)
    return subprocess.run(
        [shell, "-e"],
        input=script,
        text=True,
        capture_output=True,
        env=merged,
        timeout=60,
    )


def write_fake_xray_stack(bin_dir: Path, state_file: Path, log_file: Path):
    """Create stateful fake `xray` and `xapi-tool` binaries that simulate Xray's
    HandlerService + RoutingService in-memory tables persisted in `state_file`."""
    fake_xray = bin_dir / "xray"
    fake_xray.write_text(
        f"""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

state_path = Path({str(state_file)!r})
log_path = Path({str(log_file)!r})

def log(msg):
    with log_path.open("a", encoding="utf-8") as f:
        f.write(msg + "\\n")

args = sys.argv[1:]
if len(args) >= 2 and args[0] == "api" and args[1] == "ado":
    cfg_path = Path(args[-1])
    payload = json.loads(cfg_path.read_text(encoding="utf-8"))
    obs = payload.get("outbounds", [])
    tags = [o.get("tag", "") for o in obs]
    log("XRAY_ADO:" + ",".join(tags))
    fail_tag = os.environ.get("FAKE_ADO_FAIL_TAG", "")
    state = json.loads(state_path.read_text(encoding="utf-8"))
    existing = {{o.get("tag"): o for o in state.get("outbounds", [])}}
    for ob in obs:
        tag = ob.get("tag", "")
        if fail_tag and tag == fail_tag:
            log("XRAY_ADO_FAIL:" + fail_tag)
            state_path.write_text(json.dumps(state), encoding="utf-8")
            sys.exit(1)
        if tag in existing:
            log("XRAY_ADO_CONFLICT:" + tag)
            state_path.write_text(json.dumps(state), encoding="utf-8")
            sys.exit(1)
        state["outbounds"].append(ob)
        existing[tag] = ob
    state_path.write_text(json.dumps(state), encoding="utf-8")
    sys.exit(0)

if len(args) >= 2 and args[0] == "api" and args[1] == "adrules":
    cfg_path = Path(args[-1])
    cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
    rules = [
        {{"rule_tag": r.get("ruleTag", ""), "tag": r.get("outboundTag", "")}}
        for r in cfg.get("routing", {{}}).get("rules", [])
    ]
    log("XRAY_ADRULES:" + ",".join(f"{{r['rule_tag']}}->{{r['tag']}}" for r in rules))
    fail_once = os.environ.get("FAKE_ADRULES_FAIL_ONCE_FILE", "")
    if fail_once and Path(fail_once).exists():
        Path(fail_once).unlink()
        log("XRAY_ADRULES_FAIL_ONCE")
        sys.exit(1)
    if os.environ.get("FAKE_ADRULES_FAIL") == "1":
        log("XRAY_ADRULES_FAIL")
        sys.exit(1)
    state = json.loads(state_path.read_text(encoding="utf-8"))
    live_tags = {{o.get("tag") for o in state.get("outbounds", [])}}
    for r in rules:
        if r["tag"] not in live_tags:
            log("XRAY_ADRULES_MISSING_OUTBOUND:" + r["tag"])
            sys.exit(1)
    state["rules"] = rules
    state_path.write_text(json.dumps(state), encoding="utf-8")
    sys.exit(0)

sys.exit(1)
""",
        encoding="utf-8",
    )
    fake_xray.chmod(0o755)

    fake_xapi = bin_dir / "xapi-tool"
    fake_xapi.write_text(
        f"""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

state_path = Path({str(state_file)!r})
log_path = Path({str(log_file)!r})

def log(msg):
    with log_path.open("a", encoding="utf-8") as f:
        f.write(msg + "\\n")

def get_arg(argv, flag):
    for i, a in enumerate(argv):
        if a == flag and i + 1 < len(argv):
            return argv[i + 1]
    return ""

args = sys.argv[1:]
if not args:
    sys.exit(1)

cmd = args[0]
if cmd == "routing-list-rule":
    state = json.loads(state_path.read_text(encoding="utf-8"))
    mismatch_once = os.environ.get("FAKE_READBACK_MISMATCH_ONCE_FILE", "")
    if mismatch_once and Path(mismatch_once).exists():
        if log_path.exists():
            txt = log_path.read_text(encoding="utf-8")
            if "XAPI_RM_RULE:" in txt or "XRAY_ADRULES:" in txt:
                Path(mismatch_once).unlink()
                print(json.dumps({{"rules": [{{"rule_tag": "drifted", "tag": "bad"}}]}}))
                sys.exit(0)
    print(json.dumps({{"rules": state.get("rules", [])}}))
    sys.exit(0)

if cmd == "routing-add-rule":
    rule_tag = get_arg(args, "--rule-tag")
    target_tag = get_arg(args, "--target-tag")
    network = get_arg(args, "--network")
    log(f"XAPI_ADD_RULE:{{rule_tag}}->{{target_tag}}:{{network}}")
    if not rule_tag or not target_tag or network != "tcp,udp":
        sys.exit(1)
    fail_once = os.environ.get("FAKE_XAPI_ADD_RULE_FAIL_ONCE_FILE", "")
    if fail_once and Path(fail_once).exists():
        Path(fail_once).unlink()
        log("XAPI_ADD_RULE_FAIL_ONCE")
        sys.exit(1)
    silent_once = os.environ.get("FAKE_XAPI_ADD_RULE_SILENT_NOOP_ONCE_FILE", "")
    if silent_once and Path(silent_once).exists():
        Path(silent_once).unlink()
        log("XAPI_ADD_RULE_SILENT_NOOP")
        print('{{"ok":1}}')
        sys.exit(0)
    if os.environ.get("FAKE_XAPI_ADD_RULE_FAIL_PREFIX") and rule_tag.startswith(os.environ["FAKE_XAPI_ADD_RULE_FAIL_PREFIX"]):
        log("XAPI_ADD_RULE_FAIL_PREFIX:" + rule_tag)
        sys.exit(1)
    state = json.loads(state_path.read_text(encoding="utf-8"))
    live_tags = {{o.get("tag") for o in state.get("outbounds", [])}}
    if target_tag not in live_tags:
        log("XAPI_ADD_RULE_MISSING_OUTBOUND:" + target_tag)
        sys.exit(1)
    state.setdefault("rules", []).append({{"rule_tag": rule_tag, "tag": target_tag}})
    state_path.write_text(json.dumps(state), encoding="utf-8")
    print('{{"ok":1}}')
    sys.exit(0)

if cmd == "routing-remove-rule":
    rule_tag = get_arg(args, "--rule-tag")
    log("XAPI_RM_RULE:" + rule_tag)
    if not rule_tag:
        sys.exit(1)
    fail_once = os.environ.get("FAKE_XAPI_RM_RULE_FAIL_ONCE_FILE", "")
    if fail_once and Path(fail_once).exists():
        Path(fail_once).unlink()
        log("XAPI_RM_RULE_FAIL_ONCE")
        sys.exit(1)
    silent_once = os.environ.get("FAKE_XAPI_RM_RULE_SILENT_NOOP_ONCE_FILE", "")
    if silent_once and Path(silent_once).exists():
        Path(silent_once).unlink()
        log("XAPI_RM_RULE_SILENT_NOOP")
        print('{{"ok":1}}')
        sys.exit(0)
    if os.environ.get("FAKE_XAPI_RM_RULE_FAIL_PREFIX") and rule_tag.startswith(os.environ["FAKE_XAPI_RM_RULE_FAIL_PREFIX"]):
        log("XAPI_RM_RULE_FAIL_PREFIX:" + rule_tag)
        sys.exit(1)
    state = json.loads(state_path.read_text(encoding="utf-8"))
    state["rules"] = [r for r in state.get("rules", []) if r.get("rule_tag") != rule_tag]
    state_path.write_text(json.dumps(state), encoding="utf-8")
    print('{{"ok":1}}')
    sys.exit(0)

if cmd == "handler-remove-outbound":
    tag = get_arg(args, "--tag")
    log("XAPI_RM:" + tag)
    if os.environ.get("FAKE_RM_FAIL_TAG") == tag:
        log("XAPI_RM_FAIL:" + tag)
        sys.exit(1)
    state = json.loads(state_path.read_text(encoding="utf-8"))
    before = len(state.get("outbounds", []))
    state["outbounds"] = [o for o in state.get("outbounds", []) if o.get("tag") != tag]
    state_path.write_text(json.dumps(state), encoding="utf-8")
    sys.exit(0 if len(state["outbounds"]) < before else 1)

sys.exit(1)
""",
        encoding="utf-8",
    )
    fake_xapi.chmod(0o755)
    return fake_xray, fake_xapi


def make_outbound(protocol: str, address: str, port: int, tag: str = "proxy", extra: dict | None = None) -> dict:
    if protocol == "vless":
        ob = {
            "tag": tag,
            "protocol": "vless",
            "settings": {"vnext": [{"address": address, "port": port, "users": [{"id": "11111111-1111-1111-1111-111111111111", "encryption": "none"}]}]},
            "streamSettings": {"network": "tcp", "sockopt": {"tcpFastOpen": False}},
        }
    elif protocol == "trojan":
        ob = {
            "tag": tag,
            "protocol": "trojan",
            "settings": {"servers": [{"address": address, "port": port, "password": "secret"}]},
            "streamSettings": {"network": "tcp", "security": "tls", "sockopt": {"tcpFastOpen": True}},
        }
    elif protocol == "hysteria":
        ob = {
            "tag": tag,
            "protocol": "hysteria",
            "settings": {"version": 2, "address": address, "port": port},
            "streamSettings": {"network": "hysteria", "hysteriaSettings": {"version": 2, "auth": "pw"}, "security": "tls"},
        }
    elif protocol == "shadowsocks":
        ob = {
            "tag": tag,
            "protocol": "shadowsocks",
            "settings": {"servers": [{"address": address, "port": port, "method": "aes-256-gcm", "password": "pw"}]},
            "streamSettings": {"network": "raw", "sockopt": {"tcpFastOpen": True}},
        }
    else:
        ob = {
            "tag": tag,
            "protocol": "vmess",
            "settings": {"vnext": [{"address": address, "port": port, "users": [{"id": "22222222-2222-2222-2222-222222222222"}]}]},
            "streamSettings": {"network": "ws", "sockopt": {"tcpFastOpen": False}},
        }
    if extra:
        ob.update(extra)
    return ob


def make_initial_runtime_conf(primary_tag: str, primary_ob: dict, with_ipv6_exit: bool = False, extra_outbounds: list | None = None) -> dict:
    inbounds = [
        {"tag": "dns_udp_1055", "listen": "127.0.0.1", "port": 1055, "protocol": "dokodemo-door", "settings": {"address": "8.8.8.8", "port": 53, "network": "udp"}},
        {"tag": "socks-in", "listen": "127.0.0.1", "port": 23456, "protocol": "socks", "settings": {"auth": "noauth", "udp": True}},
        {"tag": "tproxy-in", "listen": "0.0.0.0", "port": 3333, "protocol": "dokodemo-door", "settings": {"network": "tcp,udp", "followRedirect": True}},
    ]
    outbounds = [dict(primary_ob, tag=primary_tag)]
    if extra_outbounds:
        outbounds.extend(extra_outbounds)
    rules = [{"type": "field", "inboundTag": ["api-in"], "outboundTag": "api"}]
    if with_ipv6_exit:
        inbounds.append(
            {"tag": "tproxy-in-v6", "listen": "0.0.0.0", "port": 3334, "protocol": "dokodemo-door", "settings": {"network": "tcp,udp", "followRedirect": True}}
        )
        rules.append(
            {"type": "field", "ruleTag": "fss_in_ipv6_exit", "inboundTag": ["tproxy-in-v6"], "network": "tcp,udp", "outboundTag": "fss_ipv6_out"}
        )
    inbounds.append(
        {"tag": "api-in", "listen": "127.0.0.1", "port": 10085, "protocol": "dokodemo-door", "settings": {"address": "127.0.0.1"}}
    )
    outbounds.append({"tag": "api", "protocol": "freedom", "settings": {}})
    rules.append({"type": "field", "ruleTag": "fss_default", "network": "tcp,udp", "outboundTag": primary_tag})
    return {
        "api": {"tag": "api", "services": ["HandlerService", "RoutingService"]},
        "inbounds": inbounds,
        "outbounds": outbounds,
        "routing": {"domainStrategy": "AsIs", "rules": rules},
    }


def init_fake_xray_state(state_file: Path, conf: dict):
    state_file.write_text(
        json.dumps(
            {
                "outbounds": conf["outbounds"],
                "rules": [
                    {"rule_tag": r.get("ruleTag", ""), "tag": r.get("outboundTag", "")}
                    for r in conf["routing"]["rules"]
                ],
            }
        ),
        encoding="utf-8",
    )


class XrayNodeHotSwitchSkeletonTests(unittest.TestCase):
    def test_all_five_protocols_receive_standard_api_skeleton_and_preserve_dns_ipv6_chain(self):
        fns = extract_fns(
            SSCONFIG_PATH,
            "json_escape_str",
            "get_xray_ss_http_obfs_tcp_settings",
            "ss_shell_quote_sq",
            "fss_node_is_custom_json_ineligible",
            "fss_xray_attach_hot_switch_skeleton",
            "fss_xray_apply_longrun_tuning",
            "creat_xray_ss_json",
            "creat_vmess_json",
            "creat_vless_json",
            "creat_trojan_json",
            "creat_hy2_json",
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            script = f"""
{fns}
__get_type_abbr_name() {{ echo test; }}
echo_date() {{ :; }}
run() {{ "$@"; }}
close_in_five() {{ echo "CLOSE_IN_FIVE" >&2; exit 99; }}
can_reuse_wan_xray_config() {{ return 1; }}
warn_xray_allow_insecure_removed() {{ :; }}
validate_hy2_speed_settings() {{ :; }}
fss_hy2_normalize_port_spec() {{ printf '%s\\n' "$1"; }}
get_hy2_port() {{ printf '%s\\n' "$1"; }}
append_hy2_finalmask() {{ :; }}
test_xray_conf() {{ _test_ret="ok"; return 0; }}
get_function_switch() {{ [ "${{1:-}}" = "1" ] && echo true || echo false; }}
get_value_empty() {{ printf '"%s"' "${{1:-}}"; }}
get_value_null() {{ [ -n "${{1:-}}" ] && printf '"%s"' "$1" || printf 'null'; }}
__valid_ip() {{ return 0; }}
__valid_ip_silent() {{ return 0; }}
get_rand_port() {{ echo 18388; }}
write_ss_obfs_start_script() {{ :; }}
start_ss_obfs_helper() {{ :; }}
gen_xray_dns_inbound() {{
    cat >> "$1" <<'EOF'
        {{
            "tag": "dns_udp_1055",
            "listen": "127.0.0.1",
            "port": 1055,
            "protocol": "dokodemo-door",
            "settings": {{"address": "8.8.8.8", "port": 53, "network": "udp", "timeout": 0, "followRedirect": false}}
        }},
EOF
}}
apply_xray_chain_proxy_to_config() {{
    if [ "${{TEST_CHAIN:-0}}" = "1" ]; then
        jq '.outbounds[0].streamSettings.sockopt.dialerProxy = "proxy99" | .outbounds += [{{"tag":"proxy99","protocol":"trojan","settings":{{"servers":[{{"address":"198.51.100.99","port":443,"password":"p"}}]}},"streamSettings":{{"network":"tcp"}}}}]' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
    fi
    return 0
}}
append_xray_ipv6_tproxy_inbound() {{
    if [ "${{TEST_IPV6_EXIT:-0}}" = "1" ]; then
        jq '.inbounds += [{{"tag":"tproxy-in-v6","listen":"0.0.0.0","port":3334,"protocol":"dokodemo-door","settings":{{"network":"tcp,udp","followRedirect":true}}}}] | .outbounds += [{{"tag":"fss_ipv6_out","protocol":"vless","settings":{{"vnext":[{{"address":"2001:db8::9","port":443}}]}}}}] | .routing = (.routing // {{}}) | .routing.domainStrategy = "AsIs" | .routing.rules = [{{"type":"field","ruleTag":"fss_in_ipv6_exit","inboundTag":["tproxy-in-v6"],"network":"tcp,udp","outboundTag":"fss_ipv6_out"}}] + (.routing.rules // [])' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
    fi
    return 0
}}

WEB_ACTION=1
LINUX_VER=41
ss_basic_mode=2
ss_basic_xray_node_hot_switch=1
ss_basic_tfo=0
ss_basic_server="203.0.113.10"
ss_basic_port="443"

# 1. SS (plain, node 11) with chain + IPv6 exit + dns_udp_1055
ss_basic_type=0
ssconf_basic_node=11
ss_basic_password="sspw"
ss_basic_method="aes-256-gcm"
ss_basic_ss_obfs=""
ss_basic_ss_obfs_host=""
TEST_CHAIN=1
TEST_IPV6_EXIT=1
SS_CONFIG_TEMP="{root}/ss.tmp.json"
SS_CONFIG_FILE="{root}/ss.json"
creat_xray_ss_json

# 2. VMess (node 12)
TEST_CHAIN=0
TEST_IPV6_EXIT=0
ss_basic_type=3
ssconf_basic_node=12
VCORE_NAME="Xray"
ss_basic_v2ray_use_json=0
ss_basic_v2ray_uuid="11111111-1111-1111-1111-111111111111"
ss_basic_v2ray_alterid=0
ss_basic_v2ray_security="auto"
ss_basic_v2ray_network="tcp"
ss_basic_v2ray_headtype_tcp="none"
ss_basic_v2ray_headtype_kcp="none"
ss_basic_v2ray_network_path=""
ss_basic_v2ray_network_host=""
ss_basic_v2ray_network_security="none"
ss_basic_v2ray_network_tlshost=""
ss_basic_v2ray_pcs=""
ss_basic_v2ray_vcn=""
ss_basic_v2ray_mux_enable=0
ss_basic_v2ray_mux_concurrency=8
VMESS_CONFIG_TEMP="{root}/vmess.tmp.json"
VMESS_CONFIG_FILE="{root}/vmess.json"
creat_vmess_json

# 3. VLESS (node 13)
ss_basic_type=4
ssconf_basic_node=13
ss_basic_xray_use_json=0
ss_basic_xray_uuid="11111111-1111-1111-1111-111111111111"
ss_basic_xray_prot="vless"
ss_basic_xray_encryption="none"
ss_basic_xray_flow=""
ss_basic_xray_network="tcp"
ss_basic_xray_headtype_tcp="none"
ss_basic_xray_headtype_kcp="none"
ss_basic_xray_kcp_seed=""
ss_basic_xray_network_host=""
ss_basic_xray_network_path=""
ss_basic_xray_network_security="none"
ss_basic_xray_network_tlshost=""
ss_basic_xray_pcs=""
ss_basic_xray_vcn=""
ss_basic_xray_fingerprint=""
ss_basic_xray_grpc_mode=""
ss_basic_xray_xhttp_mode=""
ss_basic_xray_xhttp_extra=""
ss_basic_xray_reality_pbk=""
ss_basic_xray_reality_sid=""
ss_basic_xray_reality_spx=""
VLESS_CONFIG_TEMP="{root}/vless.tmp.json"
VLESS_CONFIG_FILE="{root}/vless.json"
creat_vless_json

# 4. Trojan (node 14)
ss_basic_type=5
ssconf_basic_node=14
ss_basic_trojan_uuid="trojanpw"
ss_basic_trojan_sni="trojan.example.com"
ss_basic_trojan_pcs=""
ss_basic_trojan_vcn=""
ss_basic_trojan_tfo=1
ss_basic_trojan_ws_enable=0
ss_basic_trojan_ws_path=""
ss_basic_trojan_ws_host=""
TROJAN_CONFIG_TEMP="{root}/trojan.tmp.json"
TROJAN_CONFIG_FILE="{root}/trojan.json"
creat_trojan_json

# 5. Hysteria2 (node 15)
ss_basic_type=8
ssconf_basic_node=15
ss_basic_hy2_server="hy2.example.com"
ss_basic_hy2_port="443"
ss_basic_hy2_pass="hy2pw"
ss_basic_hy2_sni="hy2.example.com"
ss_basic_hy2_pcs=""
ss_basic_hy2_vcn=""
ss_basic_hy2_tfo=0
ss_basic_hy2_ai=0
HY2_CONFIG_TEMP="{root}/hy2.tmp.json"
HY2_CONFIG_FILE="{root}/hy2.json"
creat_hy2_json

# 6. Opt-out (ss_basic_xray_node_hot_switch=0) must NOT inject api-in or routing
ss_basic_xray_node_hot_switch=0
ss_basic_type=5
ssconf_basic_node=16
TROJAN_CONFIG_TEMP="{root}/trojan_off.tmp.json"
TROJAN_CONFIG_FILE="{root}/trojan_off.json"
creat_trojan_json

# 7. SS TLS obfs (helper) must NOT inject api-in even when switch=1
ss_basic_xray_node_hot_switch=1
ss_basic_type=0
ssconf_basic_node=17
ss_basic_ss_obfs="tls"
ss_basic_ss_obfs_host="tls.example.com"
SS_CONFIG_TEMP="{root}/ss_tls.tmp.json"
SS_CONFIG_FILE="{root}/ss_tls.json"
creat_xray_ss_json
"""
            res = run_sh(script, shell="bash")
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

            for name, node_id in [("ss", 11), ("vmess", 12), ("vless", 13), ("trojan", 14), ("hy2", 15)]:
                cfg = json.loads((root / f"{name}.json").read_text(encoding="utf-8"))
                self.assertEqual(cfg["api"], {"tag": "api", "services": ["HandlerService", "RoutingService"]}, name)
                self.assertNotIn("StatsService", cfg["api"]["services"], name)
                in_tags = {ib.get("tag"): ib for ib in cfg["inbounds"]}
                self.assertIn("socks-in", in_tags, name)
                self.assertIn("tproxy-in", in_tags, name)
                self.assertIn("dns_udp_1055", in_tags, name)
                self.assertIn("api-in", in_tags, name)
                self.assertEqual(in_tags["api-in"]["listen"], "127.0.0.1", name)
                self.assertEqual(in_tags["api-in"]["port"], 10085, name)
                out_tags = [ob.get("tag") for ob in cfg["outbounds"]]
                self.assertEqual(out_tags[0], f"proxy{node_id}", name)
                self.assertEqual(out_tags[-1], "api", name)
                rules = cfg["routing"]["rules"]
                self.assertEqual(rules[0], {"type": "field", "inboundTag": ["api-in"], "outboundTag": "api"}, name)
                self.assertEqual(rules[-1]["ruleTag"], "fss_default", name)
                self.assertEqual(rules[-1]["outboundTag"], f"proxy{node_id}", name)

            # SS config had chain hop + dedicated IPv6 exit -> verify order & preservation
            ss_cfg = json.loads((root / "ss.json").read_text(encoding="utf-8"))
            ss_out_tags = [ob["tag"] for ob in ss_cfg["outbounds"]]
            self.assertIn("proxy99", ss_out_tags)
            self.assertIn("fss_ipv6_out", ss_out_tags)
            self.assertEqual(ss_cfg["outbounds"][0]["streamSettings"]["sockopt"]["dialerProxy"], "proxy99")
            self.assertEqual([r.get("ruleTag", "api") for r in ss_cfg["routing"]["rules"]], ["api", "fss_in_ipv6_exit", "fss_default"])

            # Opt-out must leave trojan_off without api/api-in/routing
            off_cfg = json.loads((root / "trojan_off.json").read_text(encoding="utf-8"))
            self.assertNotIn("api", off_cfg)
            self.assertNotIn("routing", off_cfg)

            # SS TLS obfs must stay without api-in and keep fss_ss_native_udp
            tls_cfg = json.loads((root / "ss_tls.json").read_text(encoding="utf-8"))
            self.assertNotIn("api", tls_cfg)
            self.assertEqual([r["ruleTag"] for r in tls_cfg["routing"]["rules"]], ["fss_ss_native_udp"])

    def test_custom_json_ineligible_wan_reuse_ports_and_kill_used_port(self):
        fns = extract_fns(
            SSCONFIG_PATH,
            "fss_node_is_custom_json_ineligible",
            "fss_xray_attach_hot_switch_skeleton",
            "can_reuse_wan_xray_config",
            "fss_fp_xray_ports_ok",
        ) + "\n\n" + extract_fns(SS_BASE_PATH, "kill_used_port")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            plain_cfg = root / "plain.json"
            plain_cfg.write_text(
                json.dumps({
                    "inbounds": [
                        {"port": 23456, "listen": "127.0.0.1", "protocol": "socks"},
                        {"port": 3333, "listen": "0.0.0.0", "protocol": "dokodemo-door"},
                    ],
                    "outbounds": [make_outbound("vless", "203.0.113.1", 443)],
                }),
                encoding="utf-8",
            )
            api_cfg = root / "api.json"
            api_cfg.write_text(
                json.dumps(make_initial_runtime_conf("proxy5", make_outbound("vless", "203.0.113.1", 443, "proxy5"))),
                encoding="utf-8",
            )
            multi_cfg = root / "multi.json"
            multi_cfg.write_text(
                json.dumps({
                    "inbounds": [
                        {"port": 23456, "listen": "127.0.0.1", "protocol": "socks"},
                        {"port": 3333, "listen": "0.0.0.0", "protocol": "dokodemo-door"},
                    ],
                    "outbounds": [
                        make_outbound("vless", "203.0.113.1", 443, "user_a"),
                        make_outbound("trojan", "203.0.113.2", 443, "user_b"),
                    ],
                }),
                encoding="utf-8",
            )
            killed_log = root / "killed.log"
            script = f"""
{fns}
run() {{ "$@"; }}
echo_date() {{ :; }}
SMARTDNS_RELAY_PORT_BASE=1055
SMARTDNS_RELAY_PORT_MAX=1055

# 1. Custom JSON allowlist: routing/policy/corrupt JSON is ineligible; clean single-outbound JSON is eligible
fss_get_node_field_plain() {{
    case "$1:$2" in
    50:type) echo 4 ;;
    50:xray_use_json) echo 1 ;;
    50:xray_json) printf '{{"routing":{{"rules":[]}},"outbounds":[{{"protocol":"vless"}}]}}' ;;
    51:type) echo 4 ;;
    51:xray_use_json) echo 0 ;;
    52:type) echo 4 ;;
    52:xray_use_json) echo 1 ;;
    52:xray_json) printf '{{not valid json' ;;
    53:type) echo 4 ;;
    53:xray_use_json) echo 1 ;;
    53:xray_json) printf '{{"policy":{{}},"outbounds":[{{"protocol":"vless"}}]}}' ;;
    54:type) echo 4 ;;
    54:xray_use_json) echo 1 ;;
    54:xray_json) printf '{{"outbounds":[{{"protocol":"vless"}}]}}' ;;
    esac
}}
ss_basic_mode=2
ss_basic_type=4
ss_basic_xray_node_hot_switch=1
fss_node_is_custom_json_ineligible 50
! fss_node_is_custom_json_ineligible 51
fss_node_is_custom_json_ineligible 52
fss_node_is_custom_json_ineligible 53
! fss_node_is_custom_json_ineligible 54

cp "{plain_cfg}" "{root}/c50.json"
fss_xray_attach_hot_switch_skeleton "{root}/c50.json" 50
! grep -q '"api-in"' "{root}/c50.json"

cp "{plain_cfg}" "{root}/c52.json"
fss_xray_attach_hot_switch_skeleton "{root}/c52.json" 52
! grep -q '"api-in"' "{root}/c52.json"

# Multi-outbound structural guard also skips even without DBus custom flag
cp "{multi_cfg}" "{root}/multi_out.json"
fss_xray_attach_hot_switch_skeleton "{root}/multi_out.json" 51
! grep -q '"api-in"' "{root}/multi_out.json"

# 2. can_reuse_wan_xray_config enforces skeleton parity with ss_basic_xray_node_hot_switch
WAN_ACTION=1
ss_basic_xray_node_hot_switch=1
! can_reuse_wan_xray_config "{plain_cfg}" 5
can_reuse_wan_xray_config "{api_cfg}" 5
ss_basic_xray_node_hot_switch=0
can_reuse_wan_xray_config "{plain_cfg}" 5
! can_reuse_wan_xray_config "{api_cfg}" 5

# 3. fss_fp_xray_ports_ok checks port 10085 ONLY when api-in inbound is configured (not remote server port 10085)
pidof() {{ [ "$1" = "xray" ] && echo 4321; }}
PORT_10085=0
detect_running_status3() {{
    case "$2" in
    23456|3333) return 0 ;;
    10085) [ "${{PORT_10085}}" = "1" ] ;;
    *) return 1 ;;
    esac
}}
cat > "{root}/remote_10085.json" <<'EOF'
{{"inbounds":[{{"port":23456,"protocol":"socks"}},{{"port":3333,"protocol":"dokodemo-door"}}],"outbounds":[{{"protocol":"vless","settings":{{"vnext":[{{"address":"203.0.113.1","port":10085}}]}}}}]}}
EOF
XRAY_RUNTIME_CONF="{root}/remote_10085.json"
fss_fp_xray_ports_ok

XRAY_RUNTIME_CONF="{api_cfg}"
! fss_fp_xray_ports_ok
PORT_10085=1
fss_fp_xray_ports_ok

# 4. kill_used_port includes 10085: kills rogue process, preserves xray when FSS_SKIP_XRAY_PORT_CLEANUP=1
FSS_PROC_ROOT="{root}/proc"
mkdir -p "${{FSS_PROC_ROOT}}/777" "${{FSS_PROC_ROOT}}/888"
printf 'rogue\\n' > "${{FSS_PROC_ROOT}}/777/comm"
printf 'xray\\n' > "${{FSS_PROC_ROOT}}/888/comm"
netstat() {{ printf 'tcp 0 0 127.0.0.1:10085 0.0.0.0:* LISTEN 777/rogue\\n'; }}
fss_port_owner_pids() {{ [ "$1" = "10085" ] && printf '777\\n888\\n'; }}
kill() {{ printf '%s\\n' "$*" >> "{killed_log}"; }}
FSS_SKIP_XRAY_PORT_CLEANUP=1
kill_used_port
"""
            res = run_sh(script)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            killed = killed_log.read_text(encoding="utf-8").splitlines()
            self.assertIn("-9 777", killed)
            self.assertNotIn("-9 888", killed)


class XrayNodeHotSwitchTransactionTests(unittest.TestCase):
    def _run_hot_switch_harness(self, root: Path, initial_conf: dict, nodes: dict, hops_map: dict, calls_sh: str, extra_env: dict | None = None):
        bin_dir = root / "bin"
        bin_dir.mkdir(exist_ok=True)
        out_dir = root / "outbounds"
        out_dir.mkdir(exist_ok=True)
        state_dir = root / "hot_state"
        state_dir.mkdir(exist_ok=True)
        xray_state = root / "xray_state.json"
        xray_log = root / "xray_api.log"
        ipset_log = root / "ipset.log"
        xray_conf = root / "xray.json"
        node_domains = root / "ss_node_domains.txt"
        white_list = root / "white_list.txt"
        node_domains.write_text("known.example.com\n", encoding="utf-8")
        # Deliberately omit known.example.com from white_list.txt to assert zero white_list dependency/pollution
        white_list.write_text("user-white.example.com\n", encoding="utf-8")
        xray_conf.write_text(json.dumps(initial_conf), encoding="utf-8")
        init_fake_xray_state(xray_state, initial_conf)
        fake_xray, fake_xapi = write_fake_xray_stack(bin_dir, xray_state, xray_log)
        fake_dnsclient = bin_dir / "dnsclient"
        fake_dnsclient.write_text(
            """#!/bin/sh
flag="$1"
case "$flag" in
-4) printf '198.51.100.70\\n' ;;
-46) printf '198.51.100.70\\n2001:db8::70\\n' ;;
esac
""",
            encoding="utf-8",
        )
        fake_dnsclient.chmod(0o755)

        nodes_json_file = root / "nodes.json"
        nodes_json_file.write_text(json.dumps(nodes), encoding="utf-8")
        hops_json_file = root / "hops.json"
        hops_json_file.write_text(json.dumps(hops_map), encoding="utf-8")

        harness = f"""
export FSS_XRAY_HOT_SWITCH_SKIP_SOURCE=1
export FSS_XRAY_HOT_SWITCH_LIB_ONLY=1
export XRAY_API_SERVER="127.0.0.1:10085"
export XAPI_TOOL_BIN="{fake_xapi}"
export XRAY_BIN="{fake_xray}"
export XRAY_RUNTIME_CONF="{xray_conf}"
export HOT_SWITCH_STATE_DIR="{state_dir}"
export HOT_NEED_DNS_RELOAD_FILE="{state_dir}/need_dns_reload"
export HOT_NODE_DOMAINS_FILE="{node_domains}"
export FSS_DNSCLIENT_BIN="{fake_dnsclient}"
export FSS_SHUNT_RUNTIME_OUTBOUND_DIR="{out_dir}"
export FSS_SHUNT_RUNTIME_ARTIFACT_DIR="{root}/artifacts"
export FSS_WEBTEST_CACHE_DIR="{root}/webtest_cache"
export FSS_WEBTEST_CACHE_NODE_DIR="{root}/webtest_cache/nodes"
ss_basic_mode=2
ss_basic_node_ipv4_only="${{ss_basic_node_ipv4_only:-0}}"
LINUX_VER="${{LINUX_VER:-41}}"

run() {{ "$@"; }}
echo_date() {{ printf '%s\\n' "$*"; }}
pidof() {{ [ "$1" = "xray" ] && echo 5555; }}
fss_port_listened_by_bins() {{ [ "$2" = "xray" ]; }}
ipset() {{
    if [ "$1" = "list" ] && [ "$2" = "-n" ] && [ "$3" = "ignlist6" ]; then
        [ "${{HAS_IGNLIST6:-1}}" = "1" ] && return 0 || return 1
    fi
    printf '%s\\n' "$*" >> "{ipset_log}"
    return "${{IPSET_FAIL_RC:-0}}"
}}
nslookup() {{ :; }}
dbus() {{ :; }}

fss_get_node_field_plain() {{
    jq -r --arg id "$1" --arg k "$2" '.[$id][$k] // empty' "{nodes_json_file}"
}}
fss_node_has_custom_multi_outbounds() {{
    jq -e --arg id "$1" '.[$id].multi_outbounds == true' "{nodes_json_file}" >/dev/null 2>&1
}}
fss_chain_resolve_node_hops() {{
    jq -r --arg id "$1" '(.[$id] // [$id])[]' "{hops_json_file}"
}}
fss_shunt_try_prepare_webtest_outbounds() {{
    local specs="$1" id=""
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        jq -e --arg id "$id" '.[$id].outbound' "{nodes_json_file}" > "{out_dir}/${{id}}_outbounds.json" || return 1
        if jq -e --arg id "$id" '.[$id].has_helper == true' "{nodes_json_file}" >/dev/null 2>&1; then
            mkdir -p "{root}/artifacts/meta"
            printf 'has_start=1\\n' > "{root}/artifacts/meta/${{id}}.meta"
        fi
    done < "$specs"
    return 0
}}

. "{HOT_SWITCH_PATH}"
{calls_sh}
"""
        res = run_sh(harness, env=extra_env)
        return {
            "res": res,
            "xray_conf": xray_conf,
            "xray_state": xray_state,
            "xray_log": xray_log,
            "ipset_log": ipset_log,
            "node_domains": node_domains,
            "white_list": white_list,
            "dns_flag": state_dir / "need_dns_reload",
        }

    def test_cross_protocol_same_node_edit_chained_and_unlisted_domain(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ob1 = make_outbound("vless", "203.0.113.1", 443, "proxy1")
            v6_ob = make_outbound("vless", "2001:db8::9", 443, "fss_ipv6_out")
            v6_ob["streamSettings"]["sockopt"]["dialerProxy"] = "proxy90"
            v6_hop = make_outbound("trojan", "198.51.100.90", 443, "proxy90")
            initial = make_initial_runtime_conf("proxy1", ob1, with_ipv6_exit=True, extra_outbounds=[v6_ob, v6_hop])

            ob2_trojan = make_outbound("trojan", "known.example.com", 443, "proxy2")
            ob3_hy2 = make_outbound("hysteria", "new-hy2.example.com", 8443, "proxy3")
            ob4_ss_neg_ka = make_outbound("shadowsocks", "203.0.113.4", 8388, "proxy4")
            ob4_ss_neg_ka["streamSettings"]["sockopt"]["tcpKeepAliveIdle"] = -1
            ob20_hop = make_outbound("trojan", "198.51.100.20", 443, "proxy20")
            ob10_exit = make_outbound("vless", "203.0.113.10", 443, "proxy10")

            nodes = {
                "2": {"type": "5", "outbound": ob2_trojan},
                "3": {"type": "8", "outbound": ob3_hy2},
                "4": {"type": "0", "ss_obfs": "", "outbound": ob4_ss_neg_ka},
                "10": {"type": "4", "outbound": ob10_exit},
                "20": {"type": "5", "outbound": ob20_hop},
            }
            hops = {"10": ["10", "20"]}

            calls = f"""
# 1. VLESS (#1) -> Trojan (#2, listed in ss_node_domains.txt but NOT white_list.txt) succeeds directly with rc=0
hot_switch_single_node 2
[ ! -f "${{HOT_NEED_DNS_RELOAD_FILE}}" ]

# 2. Trojan (#2) -> Hysteria2 (#3, unlisted domain) returns rc=2 BEFORE any ado/adrules/domain-file mutation
rc=0
hot_switch_single_node 3 || rc=$?
[ "$rc" = "2" ]
grep -Fxq "new-hy2.example.com" "${{HOT_NEED_DNS_RELOAD_FILE}}"
! grep -Fxq "new-hy2.example.com" "${{HOT_NODE_DOMAINS_FILE}}"

# Simulate caller (reload_node_only) updating ss_node_domains.txt & refreshing DNS, then re-invoking stage
cat "${{HOT_NEED_DNS_RELOAD_FILE}}" >> "${{HOT_NODE_DOMAINS_FILE}}"
hot_switch_single_node 3
[ ! -f "${{HOT_NEED_DNS_RELOAD_FILE}}" ]

# 3. Hysteria2 (#3) -> SS (#4, with explicit negative tcpKeepAliveIdle=-1)
hot_switch_single_node 4

# 4. Seed stale runtime_artifacts cache & stale has_start=1 meta for #4, edit #4 in-place (8388 -> 9388)
mkdir -p "{root}/artifacts/nodes" "{root}/artifacts/meta"
printf 'config_ts=old\\n' > "{root}/artifacts/cache.meta"
printf '{{"stale":true}}\\n' > "{root}/artifacts/nodes/4_outbounds.json"
printf 'has_start=1\\n' > "{root}/artifacts/meta/4.meta"
jq '.["4"].outbound.settings.servers[0].port = 9388' "{root}/nodes.json" > "{root}/nodes.tmp" && mv "{root}/nodes.tmp" "{root}/nodes.json"
hot_switch_single_node 4
[ ! -f "{root}/artifacts/cache.meta" ]
[ ! -f "{root}/artifacts/nodes/4_outbounds.json" ]

# 5. Switch to chained node #10 -> #20
hot_switch_single_node 10
"""
            ctx = self._run_hot_switch_harness(root, initial, nodes, hops, calls)
            self.assertEqual(ctx["res"].returncode, 0, ctx["res"].stdout + ctx["res"].stderr)

            final_conf = json.loads(ctx["xray_conf"].read_text(encoding="utf-8"))
            final_state = json.loads(ctx["xray_state"].read_text(encoding="utf-8"))
            log_lines = ctx["xray_log"].read_text(encoding="utf-8").splitlines()
            ipset_lines = ctx["ipset_log"].read_text(encoding="utf-8").splitlines()

            # white_list.txt and white_static* must NEVER be touched in non-Mode-7
            self.assertEqual(ctx["white_list"].read_text(encoding="utf-8"), "user-white.example.com\n")
            self.assertFalse(any("white_static" in l for l in ipset_lines), ipset_lines)

            # Dual-stack bypass for known.example.com (#2) + IP bypass for SS (#4), chain hop (#20), and exit (#10)
            self.assertIn("-! add ignlist 198.51.100.70", ipset_lines)
            self.assertIn("-! add ignlist6 2001:db8::70", ipset_lines)
            self.assertIn("-! add ignlist 203.0.113.4", ipset_lines)
            self.assertIn("-! add ignlist 198.51.100.20", ipset_lines)
            self.assertIn("-! add ignlist 203.0.113.10", ipset_lines)

            # Generation tag was used for same-node #4 edit and old proxy4 was GC'd
            gen_ados = [l for l in log_lines if l.startswith("XRAY_ADO:proxy4_g")]
            self.assertEqual(len(gen_ados), 1, log_lines)
            self.assertIn("XAPI_RM:proxy4", log_lines)

            # P2-A: Chained node #10 -> #20 injected in a SINGLE batched dialer-first ado call
            self.assertIn("XRAY_ADO:proxy20,proxy10", log_lines)
            self.assertNotIn("XRAY_ADO:proxy20", log_lines)
            self.assertNotIn("XRAY_ADO:proxy10", log_lines)
            # P2-A: Normal hot switches NEVER invoke xray api adrules
            self.assertFalse(any(l.startswith("XRAY_ADRULES:") for l in log_lines), log_lines)
            self.assertTrue(any(l.startswith("XAPI_ADD_RULE:fss_default__g") for l in log_lines), log_lines)
            self.assertTrue(any(l.startswith("XAPI_RM_RULE:fss_default") for l in log_lines), log_lines)

            # Final state & disk have ZERO orphaned proxy* outbounds and protect fss_ipv6_out + proxy90
            disk_tags = sorted(o["tag"] for o in final_conf["outbounds"])
            live_tags = sorted(o["tag"] for o in final_state["outbounds"])
            self.assertEqual(disk_tags, ["api", "fss_ipv6_out", "proxy10", "proxy20", "proxy90"])
            self.assertEqual(live_tags, ["api", "fss_ipv6_out", "proxy10", "proxy20", "proxy90"])

            # Verify longrun tuning applied to newly added TCP outbounds
            p10 = next(o for o in final_conf["outbounds"] if o["tag"] == "proxy10")
            self.assertEqual(p10["streamSettings"]["sockopt"]["dialerProxy"], "proxy20")
            self.assertEqual(p10["streamSettings"]["sockopt"]["tcpKeepAliveIdle"], 60)
            self.assertEqual(p10["streamSettings"]["sockopt"]["tcpKeepAliveInterval"], 15)

            # Verify routing rules order preserved (api-in, fss_in_ipv6_exit, generation-tagged fss_default__g*)
            rule_tags = [r.get("ruleTag", "api") for r in final_conf["routing"]["rules"]]
            self.assertEqual(rule_tags[:2], ["api", "fss_in_ipv6_exit"])
            self.assertRegex(rule_tags[2], r"^fss_default__g\d+(_\d+)?$")
            self.assertEqual(len(rule_tags), 3)
            self.assertEqual(final_conf["routing"]["rules"][-1]["outboundTag"], "proxy10")

    def test_kernel26_tfo_negative_keepalive_ss2022_ignlist6_guard_ipset_fail_closed_gc_and_lock(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ob1 = make_outbound("vless", "203.0.113.1", 443, "proxy1")
            initial = make_initial_runtime_conf("proxy1", ob1)
            ob2 = make_outbound("shadowsocks", "203.0.113.2", 8388, "proxy2")
            ob2["settings"]["servers"][0]["method"] = "2022-blake3-aes-128-gcm"
            # Base64-wrapped "srvkey:usrkey" (c3J2a2V5OnVzcmtleQ==)
            ob2["settings"]["servers"][0]["password"] = "c3J2a2V5OnVzcmtleQ=="
            ob2["streamSettings"]["sockopt"]["tcpKeepAliveIdle"] = -1
            ob3 = make_outbound("trojan", "198.51.100.3", 443, "proxy3")
            ob5_v6 = make_outbound("vless", "2001:db8::55", 443, "proxy5")
            nodes = {
                "2": {"type": "0", "ss_obfs": "", "outbound": ob2},
                "3": {"type": "5", "outbound": ob3},
                "5": {"type": "4", "outbound": ob5_v6},
            }

            # 1. LINUX_VER=26 strips tcpFastOpen, preserves negative tcpKeepAliveIdle, AND decodes wrapped SS-2022 password
            c1 = root / "k26"
            c1.mkdir()
            ctx1 = self._run_hot_switch_harness(
                c1, initial, nodes, {}, "hot_switch_single_node 2", extra_env={"LINUX_VER": "26"}
            )
            self.assertEqual(ctx1["res"].returncode, 0, ctx1["res"].stdout + ctx1["res"].stderr)
            conf1 = json.loads(ctx1["xray_conf"].read_text(encoding="utf-8"))
            p2 = next(o for o in conf1["outbounds"] if o["tag"] == "proxy2")
            self.assertNotIn("tcpFastOpen", p2["streamSettings"]["sockopt"])
            self.assertEqual(p2["streamSettings"]["sockopt"]["tcpKeepAliveIdle"], -1)
            self.assertNotIn("tcpKeepAliveInterval", p2["streamSettings"]["sockopt"])
            self.assertEqual(p2["settings"]["servers"][0]["password"], "srvkey:usrkey")

            # 2. Pure IPv6 server succeeds cleanly when ignlist6 does NOT exist (IPv6 proxy disabled)
            c_v6 = root / "no_ignlist6"
            c_v6.mkdir()
            ctx_v6 = self._run_hot_switch_harness(
                c_v6, initial, nodes, {}, "hot_switch_single_node 5", extra_env={"HAS_IGNLIST6": "0"}
            )
            self.assertEqual(ctx_v6["res"].returncode, 0, ctx_v6["res"].stdout + ctx_v6["res"].stderr)
            self.assertFalse(ctx_v6["ipset_log"].exists())

            # 3. ipset failure aborts Fail-Closed BEFORE any xray api ado call
            c2 = root / "ipset_fail"
            c2.mkdir()
            ctx2 = self._run_hot_switch_harness(
                c2, initial, nodes, {}, "hot_switch_single_node 3", extra_env={"IPSET_FAIL_RC": "1"}
            )
            self.assertNotEqual(ctx2["res"].returncode, 0)
            self.assertFalse(ctx2["xray_log"].exists())

            # 4. Partial GC handler-remove-outbound failure keeps unremoved tag in xray.json (disk == live consistency)
            c3 = root / "gc_fail"
            c3.mkdir()
            ctx3 = self._run_hot_switch_harness(
                c3, initial, nodes, {}, "hot_switch_single_node 3", extra_env={"FAKE_RM_FAIL_TAG": "proxy1"}
            )
            self.assertEqual(ctx3["res"].returncode, 0, ctx3["res"].stdout + ctx3["res"].stderr)
            conf3 = json.loads(ctx3["xray_conf"].read_text(encoding="utf-8"))
            state3 = json.loads(ctx3["xray_state"].read_text(encoding="utf-8"))
            self.assertEqual(
                sorted(o["tag"] for o in conf3["outbounds"]),
                sorted(o["tag"] for o in state3["outbounds"]),
            )
            self.assertIn("proxy1", [o["tag"] for o in conf3["outbounds"]])
            self.assertEqual(conf3["routing"]["rules"][-1]["outboundTag"], "proxy3")

            # 5. CLI flock contention fails fast & unsupported subcommand ("switch") is rejected
            lock_file = root / "hot_switch.lock"
            cli_res = run_sh(
                f"""
exec 8>"{lock_file}"
flock -x 8
FSS_XRAY_HOT_SWITCH_SKIP_SOURCE=1 HOT_SWITCH_LOCK_FILE="{lock_file}" sh "{HOT_SWITCH_PATH}" stage 3
""",
            )
            self.assertNotEqual(cli_res.returncode, 0)
            self.assertIn("已有单节点热切任务在执行", cli_res.stdout + cli_res.stderr)

            bad_cmd = run_sh(
                f'FSS_XRAY_HOT_SWITCH_SKIP_SOURCE=1 HOT_SWITCH_LOCK_FILE="{root}/bad.lock" sh "{HOT_SWITCH_PATH}" switch 3'
            )
            self.assertNotEqual(bad_cmd.returncode, 0)
            self.assertIn("Usage:", bad_cmd.stdout + bad_cmd.stderr)

    def test_fault_injection_rollbacks_and_ineligible_nodes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ob1 = make_outbound("vless", "203.0.113.1", 443, "proxy1")
            initial = make_initial_runtime_conf("proxy1", ob1)
            ob10 = make_outbound("vless", "203.0.113.10", 443, "proxy10")
            ob20 = make_outbound("trojan", "198.51.100.20", 443, "proxy20")

            nodes = {
                "10": {"type": "4", "outbound": ob10},
                "20": {"type": "5", "outbound": ob20},
                "30": {"type": "4", "multi_outbounds": True, "outbound": ob10},
                "31": {"type": "0", "ss_obfs": "tls", "outbound": ob10},
                "32": {"type": "1", "outbound": ob10},  # SSR non-Xray
                "33": {"type": "4", "xray_use_json": "1", "xray_json": '{"dns":{},"outbounds":[{"protocol":"vless"}]}', "outbound": ob10},
            }
            hops = {"10": ["10", "20"]}

            # Case 1: Batched AddOutbound fails mid-batch on 2nd hop (proxy10) -> proxy20 was live & must be cleaned up
            ctx1 = self._run_hot_switch_harness(
                root / "c1" if not (root / "c1").mkdir() else root / "c1",
                initial,
                nodes,
                hops,
                "hot_switch_single_node 10",
                extra_env={"FAKE_ADO_FAIL_TAG": "proxy10"},
            )
            self.assertNotEqual(ctx1["res"].returncode, 0)
            log1 = ctx1["xray_log"].read_text(encoding="utf-8").splitlines()
            self.assertIn("XRAY_ADO:proxy20,proxy10", log1)
            self.assertIn("XAPI_RM:proxy20", log1)
            self.assertFalse(any(l.startswith("XRAY_ADRULES:") for l in log1), log1)
            s1 = json.loads(ctx1["xray_state"].read_text(encoding="utf-8"))
            self.assertEqual(sorted(o["tag"] for o in s1["outbounds"]), ["api", "proxy1"])
            c1_disk = json.loads(ctx1["xray_conf"].read_text(encoding="utf-8"))
            self.assertEqual(c1_disk["routing"]["rules"][-1]["outboundTag"], "proxy1")

            # Case 2: xapi-tool routing-remove-rule fails once -> fast zero-gap rollback removes staged rule, 0 adrules calls
            c2_dir = root / "c2"
            c2_dir.mkdir()
            fail_once = c2_dir / "rm_rule_fail_once"
            fail_once.write_text("1", encoding="utf-8")
            ctx2 = self._run_hot_switch_harness(
                c2_dir,
                initial,
                nodes,
                hops,
                "hot_switch_single_node 10",
                extra_env={"FAKE_XAPI_RM_RULE_FAIL_ONCE_FILE": str(fail_once)},
            )
            self.assertNotEqual(ctx2["res"].returncode, 0)
            log2 = ctx2["xray_log"].read_text(encoding="utf-8").splitlines()
            self.assertIn("XAPI_RM_RULE_FAIL_ONCE", log2)
            self.assertFalse(any(l.startswith("XRAY_ADRULES:") for l in log2), log2)
            self.assertIn("XAPI_RM:proxy10", log2)
            self.assertIn("XAPI_RM:proxy20", log2)
            s2 = json.loads(ctx2["xray_state"].read_text(encoding="utf-8"))
            self.assertEqual(sorted(o["tag"] for o in s2["outbounds"]), ["api", "proxy1"])
            self.assertEqual(s2["rules"], [{"rule_tag": "", "tag": "api"}, {"rule_tag": "fss_default", "tag": "proxy1"}])
            c2_disk = json.loads(ctx2["xray_conf"].read_text(encoding="utf-8"))
            self.assertEqual(c2_disk["routing"]["rules"][-1]["outboundTag"], "proxy1")

            # Case 3: Post-switch readback mismatch -> fast zero-gap rollback re-adds old rule BEFORE removing new rule (0 adrules)
            c3_dir = root / "c3"
            c3_dir.mkdir()
            rb_mismatch = c3_dir / "rb_mismatch"
            rb_mismatch.write_text("1", encoding="utf-8")
            ctx3 = self._run_hot_switch_harness(
                c3_dir,
                initial,
                nodes,
                hops,
                "hot_switch_single_node 10",
                extra_env={"FAKE_READBACK_MISMATCH_ONCE_FILE": str(rb_mismatch)},
            )
            self.assertNotEqual(ctx3["res"].returncode, 0)
            log3 = ctx3["xray_log"].read_text(encoding="utf-8").splitlines()
            self.assertFalse(any(l.startswith("XRAY_ADRULES:") for l in log3), log3)
            readd_idx = next(i for i, l in enumerate(log3) if l == "XAPI_ADD_RULE:fss_default->proxy1:tcp,udp")
            rm_new_idx = next(i for i, l in enumerate(log3) if l.startswith("XAPI_RM_RULE:fss_default__g"))
            self.assertLess(readd_idx, rm_new_idx, log3)
            s3 = json.loads(ctx3["xray_state"].read_text(encoding="utf-8"))
            self.assertEqual(sorted(o["tag"] for o in s3["outbounds"]), ["api", "proxy1"])
            self.assertEqual(s3["rules"], [{"rule_tag": "", "tag": "api"}, {"rule_tag": "fss_default", "tag": "proxy1"}])

            # Case 4: Live routing drift detected at preflight -> aborts before any ADO or disk write
            c4_dir = root / "c4"
            c4_dir.mkdir()
            ctx4 = self._run_hot_switch_harness(
                c4_dir,
                initial,
                nodes,
                hops,
                f"""
jq '.rules = [{{"rule_tag":"drifted","tag":"proxy999"}}]' "{c4_dir}/xray_state.json" > "{c4_dir}/s.tmp" && mv "{c4_dir}/s.tmp" "{c4_dir}/xray_state.json"
hot_switch_single_node 10
""",
            )
            self.assertNotEqual(ctx4["res"].returncode, 0)
            self.assertFalse(ctx4["xray_log"].exists())

            # Case 5: Ineligible targets (custom multi-outbound, SS TLS obfs, SSR, custom JSON with dns) degrade cleanly
            c5_dir = root / "c5"
            c5_dir.mkdir()
            ctx5 = self._run_hot_switch_harness(
                c5_dir,
                initial,
                nodes,
                hops,
                """
! hot_switch_single_node 30
! hot_switch_single_node 31
! hot_switch_single_node 32
! hot_switch_single_node 33
""",
            )
            self.assertEqual(ctx5["res"].returncode, 0, ctx5["res"].stdout + ctx5["res"].stderr)
            self.assertFalse(ctx5["xray_log"].exists())

    def test_twenty_consecutive_switches_gc_prevents_bloat_and_protects_ipv6_chain(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ob1 = make_outbound("vless", "203.0.113.1", 443, "proxy1")
            v6_ob = make_outbound("vless", "2001:db8::9", 443, "fss_ipv6_out")
            v6_ob["streamSettings"]["sockopt"]["dialerProxy"] = "proxy90"
            v6_hop1 = make_outbound("trojan", "198.51.100.90", 443, "proxy90")
            v6_hop1["streamSettings"]["sockopt"]["dialerProxy"] = "proxy91"
            v6_hop2 = make_outbound("shadowsocks", "198.51.100.91", 8388, "proxy91")
            initial = make_initial_runtime_conf(
                "proxy1", ob1, with_ipv6_exit=True, extra_outbounds=[v6_ob, v6_hop1, v6_hop2]
            )

            protocols = ["vless", "trojan", "hysteria", "shadowsocks", "vmess"]
            type_map = {"vless": "4", "trojan": "5", "hysteria": "8", "shadowsocks": "0", "vmess": "3"}
            nodes = {}
            hops = {}
            for i in range(2, 23):
                proto = protocols[i % len(protocols)]
                nodes[str(i)] = {
                    "type": type_map[proto],
                    "ss_obfs": "",
                    "outbound": make_outbound(proto, f"203.0.113.{i}", 440 + i, f"proxy{i}"),
                }
            # Make node 22 chained through node 21
            hops["22"] = ["22", "21"]

            switch_cmds = "\n".join(f"hot_switch_single_node {i}" for i in range(2, 23))
            ctx = self._run_hot_switch_harness(root, initial, nodes, hops, switch_cmds)
            self.assertEqual(ctx["res"].returncode, 0, ctx["res"].stdout + ctx["res"].stderr)

            log_lines = ctx["xray_log"].read_text(encoding="utf-8").splitlines()
            self.assertFalse(any(l.startswith("XRAY_ADRULES:") for l in log_lines), log_lines)

            final_conf = json.loads(ctx["xray_conf"].read_text(encoding="utf-8"))
            final_state = json.loads(ctx["xray_state"].read_text(encoding="utf-8"))
            expected_tags = ["api", "fss_ipv6_out", "proxy21", "proxy22", "proxy90", "proxy91"]
            self.assertEqual(sorted(o["tag"] for o in final_conf["outbounds"]), expected_tags)
            self.assertEqual(sorted(o["tag"] for o in final_state["outbounds"]), expected_tags)
            rule_tags = [r.get("ruleTag", "api") for r in final_conf["routing"]["rules"]]
            self.assertEqual(rule_tags[:2], ["api", "fss_in_ipv6_exit"])
            self.assertRegex(rule_tags[2], r"^fss_default__g\d+(_\d+)?$")
            self.assertEqual(len(rule_tags), 3)
            self.assertEqual(final_conf["routing"]["rules"][-1]["outboundTag"], "proxy22")

            # Verify can_reuse_wan_xray_config() accepts generation-tagged fss_default__g* on a non-chained config
            non_chain_conf = root / "non_chain_gen_rule.json"
            single_conf = json.loads(ctx["xray_conf"].read_text(encoding="utf-8"))
            single_conf["outbounds"] = [
                make_outbound("vless", "203.0.113.22", 462, "proxy22"),
                {"tag": "api", "protocol": "freedom", "settings": {}},
            ]
            single_conf["routing"]["rules"] = [
                {"type": "field", "inboundTag": ["api-in"], "outboundTag": "api"},
                {"type": "field", "ruleTag": rule_tags[2], "network": "tcp,udp", "outboundTag": "proxy22"},
            ]
            non_chain_conf.write_text(json.dumps(single_conf), encoding="utf-8")
            reuse_fn = extract_fns(SSCONFIG_PATH, "can_reuse_wan_xray_config")
            reuse_res = run_sh(
                f"""
run() {{ "$@"; }}
{reuse_fn}
WAN_ACTION=1
ssconf_basic_node=22
ss_basic_mode=2
ss_basic_type=4
ss_basic_xray_node_hot_switch=1
can_reuse_wan_xray_config "{non_chain_conf}" 22
"""
            )
            self.assertEqual(reuse_res.returncode, 0, reuse_res.stdout + reuse_res.stderr)

    def test_p2a_xapi_routing_silent_noop_adrules_fallback_and_noop_shortcut(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ob1 = make_outbound("vless", "203.0.113.1", 443, "proxy1")
            ob1["streamSettings"]["sockopt"]["tcpKeepAliveIdle"] = 60
            ob1["streamSettings"]["sockopt"]["tcpKeepAliveInterval"] = 15
            initial = make_initial_runtime_conf("proxy1", ob1)
            ob10 = make_outbound("vless", "203.0.113.10", 443, "proxy10")
            ob20 = make_outbound("trojan", "198.51.100.20", 443, "proxy20")
            nodes = {
                "1": {"type": "4", "outbound": ob1},
                "10": {"type": "4", "outbound": ob10},
                "20": {"type": "5", "outbound": ob20},
            }
            hops = {"10": ["10", "20"]}

            # 1. No-op shortcut: re-applying identical active node skips ado and all routing writes
            c_noop = root / "noop"
            c_noop.mkdir()
            ctx_noop = self._run_hot_switch_harness(c_noop, initial, nodes, {}, "hot_switch_single_node 1")
            self.assertEqual(ctx_noop["res"].returncode, 0, ctx_noop["res"].stdout + ctx_noop["res"].stderr)
            self.assertFalse(ctx_noop["xray_log"].exists())

            # 2. routing-add-rule silent no-op (rc=0 without mutating Xray) -> caught by readback, fast rollback, 0 adrules
            c_add_noop = root / "add_noop"
            c_add_noop.mkdir()
            add_noop_flag = c_add_noop / "add_noop"
            add_noop_flag.write_text("1", encoding="utf-8")
            ctx_add = self._run_hot_switch_harness(
                c_add_noop,
                initial,
                nodes,
                hops,
                "hot_switch_single_node 10",
                extra_env={"FAKE_XAPI_ADD_RULE_SILENT_NOOP_ONCE_FILE": str(add_noop_flag)},
            )
            self.assertNotEqual(ctx_add["res"].returncode, 0)
            log_add = ctx_add["xray_log"].read_text(encoding="utf-8").splitlines()
            self.assertIn("XAPI_ADD_RULE_SILENT_NOOP", log_add)
            self.assertFalse(any(l.startswith("XRAY_ADRULES:") for l in log_add), log_add)
            self.assertIn("XAPI_RM:proxy10", log_add)
            self.assertIn("XAPI_RM:proxy20", log_add)
            s_add = json.loads(ctx_add["xray_state"].read_text(encoding="utf-8"))
            self.assertEqual(sorted(o["tag"] for o in s_add["outbounds"]), ["api", "proxy1"])
            self.assertEqual(s_add["rules"], [{"rule_tag": "", "tag": "api"}, {"rule_tag": "fss_default", "tag": "proxy1"}])

            # 3. routing-remove-rule silent no-op (rc=0 leaving both old & new rules) -> readback catches & xapi removes new rule
            c_rm_noop = root / "rm_noop"
            c_rm_noop.mkdir()
            rm_noop_flag = c_rm_noop / "rm_noop"
            rm_noop_flag.write_text("1", encoding="utf-8")
            ctx_rm = self._run_hot_switch_harness(
                c_rm_noop,
                initial,
                nodes,
                hops,
                "hot_switch_single_node 10",
                extra_env={"FAKE_XAPI_RM_RULE_SILENT_NOOP_ONCE_FILE": str(rm_noop_flag)},
            )
            self.assertNotEqual(ctx_rm["res"].returncode, 0)
            log_rm = ctx_rm["xray_log"].read_text(encoding="utf-8").splitlines()
            self.assertIn("XAPI_RM_RULE_SILENT_NOOP", log_rm)
            self.assertFalse(any(l.startswith("XRAY_ADRULES:") for l in log_rm), log_rm)
            self.assertTrue(any(l.startswith("XAPI_RM_RULE:fss_default__g") for l in log_rm), log_rm)
            s_rm = json.loads(ctx_rm["xray_state"].read_text(encoding="utf-8"))
            self.assertEqual(sorted(o["tag"] for o in s_rm["outbounds"]), ["api", "proxy1"])
            self.assertEqual(s_rm["rules"], [{"rule_tag": "", "tag": "api"}, {"rule_tag": "fss_default", "tag": "proxy1"}])

            # 4. xapi-tool rollback itself fails -> escalates to xray api adrules ultimate fallback and cleans outbounds
            c_fb = root / "adrules_fallback"
            c_fb.mkdir()
            fb_rm_fail = c_fb / "rm_fail"
            fb_rm_fail.write_text("1", encoding="utf-8")
            ctx_fb = self._run_hot_switch_harness(
                c_fb,
                initial,
                nodes,
                hops,
                "hot_switch_single_node 10",
                extra_env={
                    "FAKE_XAPI_RM_RULE_FAIL_ONCE_FILE": str(fb_rm_fail),
                    "FAKE_XAPI_RM_RULE_FAIL_PREFIX": "fss_default__g",
                },
            )
            self.assertNotEqual(ctx_fb["res"].returncode, 0)
            log_fb = ctx_fb["xray_log"].read_text(encoding="utf-8").splitlines()
            self.assertTrue(any(l.startswith("XRAY_ADRULES:") for l in log_fb), log_fb)
            self.assertIn("XAPI_RM:proxy10", log_fb)
            self.assertIn("XAPI_RM:proxy20", log_fb)
            s_fb = json.loads(ctx_fb["xray_state"].read_text(encoding="utf-8"))
            self.assertEqual(sorted(o["tag"] for o in s_fb["outbounds"]), ["api", "proxy1"])
            self.assertEqual(s_fb["rules"], [{"rule_tag": "", "tag": "api"}, {"rule_tag": "fss_default", "tag": "proxy1"}])

            # 5. Double rollback failure (both xapi-tool rollback and adrules fail) -> Fail-Closed keeps live outbounds intact
            c_dbl = root / "double_rollback_fail"
            c_dbl.mkdir()
            dbl_rb = c_dbl / "rb_mismatch"
            dbl_rb.write_text("1", encoding="utf-8")
            ctx_dbl = self._run_hot_switch_harness(
                c_dbl,
                initial,
                nodes,
                hops,
                "hot_switch_single_node 10",
                extra_env={
                    "FAKE_READBACK_MISMATCH_ONCE_FILE": str(dbl_rb),
                    "FAKE_XAPI_RM_RULE_FAIL_PREFIX": "fss_default__g",
                    "FAKE_ADRULES_FAIL": "1",
                },
            )
            self.assertNotEqual(ctx_dbl["res"].returncode, 0)
            log_dbl = ctx_dbl["xray_log"].read_text(encoding="utf-8").splitlines()
            self.assertIn("XRAY_ADRULES_FAIL", log_dbl)
            self.assertNotIn("XAPI_RM:proxy10", log_dbl)
            self.assertNotIn("XAPI_RM:proxy20", log_dbl)


class ReloadNodeOnlyP1IntegrationTests(unittest.TestCase):
    def test_reload_node_only_non_mode7_hot_switch_tfo_fp_dns_and_fallback(self):
        fn = extract_fns(SSCONFIG_PATH, "reload_node_only")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            events = root / "events.log"
            tfo_file = root / "tcp_fastopen"
            tfo_file.write_text("1\n", encoding="utf-8")
            dns_flag = root / "need_dns_reload"
            node_domains = root / "ss_node_domains.txt"
            node_domains.write_text("existing.example.com\n", encoding="utf-8")
            xray_conf = root / "xray.json"
            xray_conf.write_text('{"hot":"v2"}\n', encoding="utf-8")
            hot_script = root / "ss_xray_hot_switch.sh"
            hot_script.write_text(
                f"""#!/bin/sh
echo "HOT_SINGLE:$*" >> '{events}'
if [ "${{REQUIRE_DOMAIN_PRE_DNS:-0}}" = "1" ]; then
    if ! grep -Fxq "new.example.com" "${{HOT_NODE_DOMAINS_FILE}}" 2>/dev/null; then
        printf 'new.example.com\\nhop.example.com\\n' > "${{HOT_NEED_DNS_RELOAD_FILE}}"
        exit 2
    fi
fi
exit "${{HOT_SINGLE_RC:-0}}"
""",
                encoding="utf-8",
            )
            hot_script.chmod(0o755)

            base = f"""
FSS_XRAY_HOT_SWITCH_SCRIPT='{hot_script}'
HOT_SINGLE_NEED_DNS_RELOAD_FILE='{dns_flag}'
FSS_NODE_DIRECT_RUNTIME_FILE='{node_domains}'
FSS_TCP_FASTOPEN_FILE='{tfo_file}'
FSS_IPV6_RUNTIME_STATE_FILE='{root}/ipv6.state'
XRAY_RUNTIME_CONF='{xray_conf}'
LINUX_VER=41
ss_basic_status=1
ss_basic_mode=2
ss_basic_type=5
ss_basic_trojan_tfo=1
ss_basic_fp_reuse_xray=1
ss_basic_server="new.example.com"
ssconf_basic_node=18
echo_date() {{ :; }}
iptables() {{ [ "$2" = nat ]; }}
fss_base_load_current_node_env() {{ return 0; }}
refresh_runtime_context() {{ :; }}
init_protocol_config_paths() {{ :; }}
validate_chain_proxy_preflight() {{ return 0; }}
preflight_ipv6_runtime_state() {{ return 0; }}
firewall_profile_matches() {{ return 0; }}
runtime_node_profile_matches() {{ return 0; }}
reload_dns_process() {{ echo "DNS_RELOAD" >> '{events}'; return "${{DNS_RC:-0}}"; }}
reload_proxy_only() {{ echo "LIGHT_PROXY" >> '{events}'; return 0; }}
pidof() {{ [ "$1" = "xray" ] && echo 4321; }}
fss_fp_xray_input_sig() {{ echo "sig_hot_18"; }}
fss_fp_file_sig() {{ echo "jsig_hot_18"; }}
fss_fp_proc_identity() {{ echo "proc_$1"; }}
fss_fp_publish() {{ echo "FP_PUB:$1=$2" >> '{events}'; }}
fss_fp_clear_xray() {{ echo "FP_CLEAR" >> '{events}'; }}
get_proxy_server_ip() {{ echo "GET_PROXY_IP" >> '{events}'; }}
write_numbers() {{ echo "WRITE_NUMBERS" >> '{events}'; }}
fss_record_node_name_snapshot() {{ echo "NAME_SNAP" >> '{events}'; }}
dbus() {{ echo "DBUS:$*" >> '{events}'; }}
{fn}
"""
            # Case 1: Exit-2 unlisted domains -> updates ss_node_domains.txt & runs DNS_RELOAD BEFORE 2nd stage switch
            events.write_text("", encoding="utf-8")
            node_domains.write_text("existing.example.com\n", encoding="utf-8")
            res1 = run_sh(base + "\nss_basic_xray_node_hot_switch=1\nREQUIRE_DOMAIN_PRE_DNS=1 reload_node_only\n")
            self.assertEqual(res1.returncode, 0, res1.stderr)
            ev1 = events.read_text(encoding="utf-8").splitlines()
            self.assertEqual(ev1[:3], ["HOT_SINGLE:stage 18", "DNS_RELOAD", "HOT_SINGLE:stage 18"])
            self.assertIn("FP_PUB:xray=sig_hot_18", ev1)
            self.assertIn("FP_PUB:xray_json=jsig_hot_18", ev1)
            self.assertIn("FP_PUB:xray_proc_id=proc_4321", ev1)
            self.assertIn("DBUS:set ss_heart_beat=1", ev1)
            self.assertNotIn("LIGHT_PROXY", ev1)
            self.assertEqual(tfo_file.read_text(encoding="utf-8").strip(), "3")
            self.assertFalse(dns_flag.exists())
            dom_lines = node_domains.read_text(encoding="utf-8").splitlines()
            self.assertIn("new.example.com", dom_lines)
            self.assertIn("hop.example.com", dom_lines)

            # Case 2: Pre-switch DNS_RELOAD failure restores ss_node_domains.txt (zero pollution) and falls back to light
            events.write_text("", encoding="utf-8")
            node_domains.write_text("existing.example.com\n", encoding="utf-8")
            res_dns_fail = run_sh(
                base + "\nss_basic_xray_node_hot_switch=1\nREQUIRE_DOMAIN_PRE_DNS=1 DNS_RC=1 reload_node_only\n"
            )
            self.assertEqual(res_dns_fail.returncode, 0, res_dns_fail.stderr)
            ev_df = events.read_text(encoding="utf-8").splitlines()
            self.assertEqual(ev_df[:3], ["HOT_SINGLE:stage 18", "DNS_RELOAD", "LIGHT_PROXY"])
            self.assertEqual(node_domains.read_text(encoding="utf-8"), "existing.example.com\n")
            self.assertFalse(dns_flag.exists())

            # Case 3: Switch disabled (default 0) -> skips hot_single, goes straight to Tier 2 light
            events.write_text("", encoding="utf-8")
            res2 = run_sh(base + "\nss_basic_xray_node_hot_switch=0\nreload_node_only\n")
            self.assertEqual(res2.returncode, 0, res2.stderr)
            ev2 = events.read_text(encoding="utf-8").splitlines()
            self.assertNotIn("HOT_SINGLE:stage 18", ev2)
            self.assertIn("LIGHT_PROXY", ev2)

            # Case 4: Switch enabled but hot_single returns rc=1 -> smoothly degrades to Tier 2 light
            events.write_text("", encoding="utf-8")
            res3 = run_sh(base + "\nss_basic_xray_node_hot_switch=1\nHOT_SINGLE_RC=1 reload_node_only\n")
            self.assertEqual(res3.returncode, 0, res3.stderr)
            ev3 = events.read_text(encoding="utf-8").splitlines()
            self.assertIn("HOT_SINGLE:stage 18", ev3)
            self.assertIn("LIGHT_PROXY", ev3)

            # Case 5 (Gap 2): Residual IPv6 FSS_FC_GUARD6 blocks reload_node_only before touching anything
            events.write_text("", encoding="utf-8")
            res_g6 = run_sh(
                base + "\nss_basic_xray_node_hot_switch=1\nip6tables() { [ \"$4\" = FSS_FC_GUARD6 ]; }\nreload_node_only\n"
            )
            self.assertNotEqual(res_g6.returncode, 0)
            self.assertEqual(events.read_text(encoding="utf-8").strip(), "")

            # Case 6 (Gap 1): Dedicated IPv6 node exit allows hot_single ONLY (never falls through to Tier 2 light)
            events.write_text("", encoding="utf-8")
            res_v6_ok = run_sh(
                base
                + "\nss_basic_xray_node_hot_switch=1\nss_basic_proxy_ipv6=1\nss_basic_proxy_ipv6_outbound=node\n"
                + 'firewall_profile_matches() { echo "FW_CHECK:$1" >> \'' + str(events) + "'; [ \"$1\" = 1 ]; }\n"
                + "reload_node_only\n"
            )
            self.assertEqual(res_v6_ok.returncode, 0, res_v6_ok.stderr)
            ev_v6_ok = events.read_text(encoding="utf-8").splitlines()
            self.assertIn("FW_CHECK:1", ev_v6_ok)
            self.assertIn("HOT_SINGLE:stage 18", ev_v6_ok)
            self.assertNotIn("LIGHT_PROXY", ev_v6_ok)

            events.write_text("", encoding="utf-8")
            res_v6_miss = run_sh(
                base
                + "\nss_basic_xray_node_hot_switch=1\nss_basic_proxy_ipv6=1\nss_basic_proxy_ipv6_outbound=node\n"
                + 'firewall_profile_matches() { echo "FW_CHECK:$1" >> \'' + str(events) + "'; [ \"$1\" = 1 ]; }\n"
                + "HOT_SINGLE_RC=1 reload_node_only\n"
            )
            self.assertNotEqual(res_v6_miss.returncode, 0)
            ev_v6_miss = events.read_text(encoding="utf-8").splitlines()
            self.assertIn("HOT_SINGLE:stage 18", ev_v6_miss)
            self.assertNotIn("LIGHT_PROXY", ev_v6_miss)

    def test_firewall_profile_matches_dedicated_ipv6_node_exit_and_guard6(self):
        fns = extract_fns(
            SSCONFIG_PATH,
            "ipv6_proxy_enabled",
            "get_ipv6_proxy_outbound_mode",
            "ipv6_proxy_core_is_xray",
            "ipv6_proxy_runtime_mode",
            "firewall_profile",
            "firewall_profile_matches",
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fp_file = root / "fw_profile"
            fp_file.write_text("2:xray:0:tproxy_v6\n", encoding="utf-8")
            script = f"""
{fns}
FIREWALL_PROFILE="{fp_file}"
mangle=0
ss_basic_mode=2
ss_basic_type=4
ss_basic_proxy_ipv6=1
ss_basic_proxy_ipv6_outbound=node
ssconf_basic_node=18
ipv6_proxy_has_rule_policy() {{ return 1; }}
ipv6_rule_policy_requires_restart() {{ return 1; }}
ipv6_proxy_resolve_node_id() {{ echo "${{V6_EXIT_NODE:-9}}"; }}
iptables() {{ [ "$2" = nat ]; }}
ip6tables() {{ [ "${{HAS_GUARD6:-0}}" = "1" ] && [ "$4" = FSS_FC_GUARD6 ]; }}

# Default call (allow_ipv6_node_hot=0) MUST reject outbound=node (protects Tier 2 light)
ss_basic_xray_node_hot_switch=1
! firewall_profile_matches

# Hot switch disabled -> still rejects even with arg 1
ss_basic_xray_node_hot_switch=0
! firewall_profile_matches 1

# Non-Mode-7 + hot switch enabled + active/target both tproxy_v6 (primary 18 != ipv6 exit 9) -> ALLOW
ss_basic_xray_node_hot_switch=1
firewall_profile_matches 1

# Switching primary to match IPv6 exit node (18 == 18 -> target becomes tproxy != active tproxy_v6) -> REJECT
V6_EXIT_NODE=18
! firewall_profile_matches 1

# Residual FSS_FC_GUARD6 -> REJECT even when profiles match
V6_EXIT_NODE=9
HAS_GUARD6=1
! firewall_profile_matches 1

# Mode 7 -> REJECT even with arg 1
HAS_GUARD6=0
ss_basic_mode=7
! firewall_profile_matches 1
"""
            res = run_sh(script)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_frontend_in_place_current_node_edit_routes_to_reload_node_non_mode7_only(self):
        # Schema 2 in-place edit of current node #5 in Mode 2 -> reload_node
        res_s2 = eval_js_router(
            {
                "fss_node_5": "eyJwb3J0IjoiOTQ0MyJ9",
                "fss_node_config_ts": "1700000001",
                "fss_node_catalog_ts": "1700000001",
            },
            dom={"ss_basic_mode": {"value": "2"}, "ssconf_basic_node": {"value": "5"}},
            db_ss={"ss_basic_mode": "2", "ssconf_basic_node": "5"},
        )
        self.assertEqual(res_s2["action"], "reload_node")

        # Schema 1 in-place edit of current node #5 in Mode 2 -> reload_node
        res_s1 = eval_js_router(
            {"ssconf_basic_port_5": "9443", "ssconf_basic_trojan_sni_5": "new.example.com"},
            dom={"ss_basic_mode": {"value": "2"}, "ssconf_basic_node": {"value": "5"}},
            db_ss={"ss_basic_mode": "2", "ssconf_basic_node": "5"},
        )
        self.assertEqual(res_s1["action"], "reload_node")

        # Switch node 5 -> 6 AND edit node 6 in Mode 2 -> reload_node
        res_sw_edit = eval_js_router(
            {
                "fss_node_current": "6",
                "fss_node_current_identity": "v1:n6",
                "fss_node_6": "eyJwb3J0IjoiOTQ0MyJ9",
                "fss_node_config_ts": "1700000002",
            },
            dom={"ss_basic_mode": {"value": "2"}, "ssconf_basic_node": {"value": "6"}},
            db_ss={"ss_basic_mode": "2", "ssconf_basic_node": "5"},
        )
        self.assertEqual(res_sw_edit["action"], "reload_node")

        # Editing a NON-current node (#9 while active is #5) -> start
        res_other_s2 = eval_js_router(
            {"fss_node_9": "eyJwb3J0IjoiOTQ0MyJ9", "fss_node_config_ts": "1700000003"},
            dom={"ss_basic_mode": {"value": "2"}, "ssconf_basic_node": {"value": "5"}},
            db_ss={"ss_basic_mode": "2", "ssconf_basic_node": "5"},
        )
        self.assertEqual(res_other_s2["action"], "start")

        res_other_s1 = eval_js_router(
            {"ssconf_basic_port_9": "9443"},
            dom={"ss_basic_mode": {"value": "2"}, "ssconf_basic_node": {"value": "5"}},
            db_ss={"ss_basic_mode": "2", "ssconf_basic_node": "5"},
        )
        self.assertEqual(res_other_s1["action"], "start")

        # Mode 7 in-place edit MUST remain full restart ("start")
        res_m7 = eval_js_router(
            {"fss_node_5": "eyJwb3J0IjoiOTQ0MyJ9", "fss_node_config_ts": "1700000004"},
            dom={"ss_basic_mode": {"value": "7"}, "ssconf_basic_node": {"value": "5"}},
            db_ss={"ss_basic_mode": "7", "ssconf_basic_node": "5"},
        )
        self.assertEqual(res_m7["action"], "start")

        # Bare metadata timestamp without matching fss_node_<cur> -> start
        res_ts_only = eval_js_router(
            {"fss_node_config_ts": "1700000005"},
            dom={"ss_basic_mode": {"value": "2"}, "ssconf_basic_node": {"value": "5"}},
            db_ss={"ss_basic_mode": "2", "ssconf_basic_node": "5"},
        )
        self.assertEqual(res_ts_only["action"], "start")

        # In-place edit combined with global ss_basic_tfo or mode change -> start
        res_tfo = eval_js_router(
            {"fss_node_5": "eyJwb3J0IjoiOTQ0MyJ9", "fss_node_config_ts": "1700000006", "ss_basic_tfo": "1"},
            dom={"ss_basic_mode": {"value": "2"}, "ssconf_basic_node": {"value": "5"}},
            db_ss={"ss_basic_mode": "2", "ssconf_basic_node": "5"},
        )
        self.assertEqual(res_tfo["action"], "start")

    def test_p2a_frontend_fast_action_log_delay(self):
        asp_path = ROOT / "fancyss/webs/Module_shadowsocks.asp"
        text = asp_path.read_text(encoding="utf-8-sig")
        start = text.index("function get_backend_action_profile(")
        end = text.index("function schedule_realtime_log_start(", start)
        snippet = text[start:end]
        node_script = (
            snippet
            + """
const out = {
    reload_node: get_backend_action_profile("ss_config.sh", undefined, "reload_node"),
    shunt_hot: get_backend_action_profile("ss_config.sh", undefined, "start_shunt_hot"),
    save_only: get_backend_action_profile("ss_config.sh", undefined, "save_only"),
    full_start: get_backend_action_profile("ss_config.sh", undefined, "start"),
    legacy_two_arg: get_backend_action_profile("ss_config.sh"),
    conf_backup: get_backend_action_profile("ss_conf.sh"),
    flag_silent: get_backend_action_profile("ss_config.sh", "1", "reload_node"),
    should_rt: should_use_realtime_log("ss_config.sh", undefined, "reload_node"),
};
process.stdout.write(JSON.stringify(out));
"""
        )
        res = subprocess.run(["node", "-e", node_script], text=True, capture_output=True, check=True, timeout=15)
        out = json.loads(res.stdout)
        self.assertEqual(out["reload_node"], {"logMode": "realtime", "logDelay": 300})
        self.assertEqual(out["shunt_hot"], {"logMode": "realtime", "logDelay": 300})
        self.assertEqual(out["save_only"], {"logMode": "realtime", "logDelay": 300})
        self.assertEqual(out["full_start"], {"logMode": "realtime", "logDelay": 1500})
        self.assertEqual(out["legacy_two_arg"], {"logMode": "realtime", "logDelay": 1500})
        self.assertEqual(out["conf_backup"], {"logMode": "realtime", "logDelay": 1800})
        self.assertEqual(out["flag_silent"], {"logMode": "none", "logDelay": 1500})
        self.assertTrue(out["should_rt"])


if __name__ == "__main__":
    unittest.main()
