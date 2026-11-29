import base64
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from test_partial_reload import ROOT, SSCONFIG_PATH, extract_shell_function

NODE_COMMON_PATH = ROOT / "fancyss" / "scripts" / "ss_node_common.sh"
SHUNT_PATH = ROOT / "fancyss" / "scripts" / "ss_node_shunt.sh"
HOT_RELOAD_PATH = ROOT / "fancyss" / "scripts" / "ss_shunt_hot_reload.sh"
WEBTEST_GEN_PATH = ROOT / "fancyss" / "scripts" / "ss_webtest_gen.sh"
WEBTEST_PATH = ROOT / "fancyss" / "scripts" / "ss_webtest.sh"
SUBSCRIBE_PATH = ROOT / "fancyss" / "scripts" / "ss_node_subscribe.sh"
WEB_ASP_PATH = ROOT / "fancyss" / "webs" / "Module_shadowsocks.asp"


def b64_json(obj):
    return base64.b64encode(json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")).decode("ascii")


def make_fake_dbus_harness(store_file, initial_kv):
    lines = []
    for k, v in initial_kv.items():
        lines.append(f"{k}={v}")
    Path(store_file).write_text("\n".join(lines) + ("\n" if lines else ""), encoding="utf-8")
    return f"""
DBUS_STORE="{store_file}"
dbus() {{
	local action="$1"
	shift
	case "${{action}}" in
	get)
		awk -F '=' -v k="$1" '$1 == k {{ val = substr($0, length(k) + 2) }} END {{ printf "%s", val }}' "${{DBUS_STORE}}"
		;;
	set)
		local kv="$1"
		local k="${{kv%%=*}}"
		local v="${{kv#*=}}"
		awk -F '=' -v k="${{k}}" '$1 != k' "${{DBUS_STORE}}" > "${{DBUS_STORE}}.tmp"
		printf '%s=%s\\n' "${{k}}" "${{v}}" >> "${{DBUS_STORE}}.tmp"
		mv -f "${{DBUS_STORE}}.tmp" "${{DBUS_STORE}}"
		;;
	remove)
		awk -F '=' -v k="$1" '$1 != k' "${{DBUS_STORE}}" > "${{DBUS_STORE}}.tmp"
		mv -f "${{DBUS_STORE}}.tmp" "${{DBUS_STORE}}"
		;;
	list)
		local prefix="$1"
		awk -v p="${{prefix}}" 'index($0, p) == 1' "${{DBUS_STORE}}"
		;;
	esac
}}
run() {{ "$@"; }}
echo_date() {{ printf '%s\\n' "$*"; }}
"""


def extract_functions(path, names):
    return "\n\n".join(extract_shell_function(path, name) for name in names)


class ChainedProxyTests(unittest.TestCase):
    def test_chain_resolve_multi_hop_and_fail_closed_checks(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "dbus.store"
            nodes = {
                # 1 -> 2 -> 3 (valid 3-hop Xray chain: VLESS -> Trojan -> SS)
                "1": {"_schema": 2, "_id": "1", "type": "4", "name": "JP-Landing", "server": "jp.example.com", "port": "443", "_dialer_proxy": "2", "_dialer_proxy_identity": "id2", "_dialer_proxy_name": "SG-Mid"},
                "2": {"_schema": 2, "_id": "2", "type": "5", "name": "SG-Mid", "server": "sg.example.com", "port": "443", "_dialer_proxy": "3", "_dialer_proxy_identity": "id3", "_dialer_proxy_name": "HK-Front"},
                "3": {"_schema": 2, "_id": "3", "type": "0", "name": "HK-Front", "server": "1.2.3.4", "port": "8388", "ss_obfs": "0"},
                # 4 -> 5 -> 4 (cycle)
                "4": {"_schema": 2, "_id": "4", "type": "4", "name": "CycleA", "server": "a.example.com", "port": "443", "_dialer_proxy": "5"},
                "5": {"_schema": 2, "_id": "5", "type": "4", "name": "CycleB", "server": "b.example.com", "port": "443", "_dialer_proxy": "4"},
                # 6 -> 99 (missing dialer)
                "6": {"_schema": 2, "_id": "6", "type": "4", "name": "MissingDialer", "server": "m.example.com", "port": "443", "_dialer_proxy": "99", "_dialer_proxy_name": "DeletedHK"},
                # 7 unresolved marker
                "7": {"_schema": 2, "_id": "7", "type": "4", "name": "UnresolvedNode", "server": "u.example.com", "port": "443", "_dialer_proxy": "", "_dialer_proxy_name": "LostHK", "_dialer_proxy_unresolved": "1"},
                # 8 -> 9 (unsupported AnyTLS dialer)
                "8": {"_schema": 2, "_id": "8", "type": "4", "name": "BadDialerProto", "server": "x.example.com", "port": "443", "_dialer_proxy": "9"},
                "9": {"_schema": 2, "_id": "9", "type": "9", "name": "AnyTLS-Front", "anytls_server": "at.example.com", "anytls_port": "443"},
                # 10 -> 3 (unsupported SS tls obfs landing)
                "10": {"_schema": 2, "_id": "10", "type": "0", "name": "SS-TLS-Obfs", "server": "ss.example.com", "port": "443", "ss_obfs": "tls", "_dialer_proxy": "3"},
            }
            kv = {
                "fss_data_schema": "2",
                "fss_node_order": ",".join(nodes.keys()),
            }
            for nid, obj in nodes.items():
                kv[f"fss_node_{nid}"] = b64_json(obj)

            harness = make_fake_dbus_harness(store, kv)
            script = f"""
{harness}
. "{NODE_COMMON_PATH}"
hops="$(fss_chain_resolve_node_hops 1)"
printf 'HOPS=%s\\n' "$(printf '%s' "$hops" | tr '\\n' ',')"
label="$(fss_chain_format_path_label 1)"
printf 'LABEL=%s\\n' "$label"
hosts="$(fss_chain_collect_all_server_hosts 1 | tr '\\n' ',')"
printf 'HOSTS=%s\\n' "$hosts"

if fss_chain_resolve_node_hops 4 >/dev/null 2>&1; then echo "CYCLE_UNEXPECTED_OK"; exit 1; fi
printf 'CYCLE_CODE=%s\\n' "${{FSS_CHAIN_ERROR_CODE}}"

if fss_chain_resolve_node_hops 6 >/dev/null 2>&1; then echo "MISSING_UNEXPECTED_OK"; exit 1; fi
printf 'MISSING_CODE=%s\\n' "${{FSS_CHAIN_ERROR_CODE}}"

if fss_chain_resolve_node_hops 7 >/dev/null 2>&1; then echo "UNRESOLVED_UNEXPECTED_OK"; exit 1; fi
printf 'UNRESOLVED_CODE=%s\\n' "${{FSS_CHAIN_ERROR_CODE}}"

if fss_chain_resolve_node_hops 8 >/dev/null 2>&1; then echo "UNSUPPORTED_DIALER_UNEXPECTED_OK"; exit 1; fi
printf 'UNSUPPORTED_DIALER_CODE=%s\\n' "${{FSS_CHAIN_ERROR_CODE}}"

if fss_chain_resolve_node_hops 10 >/dev/null 2>&1; then echo "UNSUPPORTED_LANDING_UNEXPECTED_OK"; exit 1; fi
printf 'UNSUPPORTED_LANDING_CODE=%s\\n' "${{FSS_CHAIN_ERROR_CODE}}"
"""
            res = subprocess.run(["sh", "-ec", script], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            out = dict(line.split("=", 1) for line in res.stdout.strip().splitlines() if "=" in line)
            self.assertEqual(out["HOPS"], "1,2,3")
            self.assertIn("#1（JP-Landing） -> #2（SG-Mid） -> #3（HK-Front）", out["LABEL"])
            self.assertEqual(out["HOSTS"], "jp.example.com,sg.example.com,1.2.3.4,")
            self.assertEqual(out["CYCLE_CODE"], "cycle")
            self.assertEqual(out["MISSING_CODE"], "missing_dialer")
            self.assertEqual(out["UNRESOLVED_CODE"], "unresolved")
            self.assertEqual(out["UNSUPPORTED_DIALER_CODE"], "unsupported_protocol")
            self.assertEqual(out["UNSUPPORTED_LANDING_CODE"], "unsupported_protocol")

    def test_custom_multi_outbound_namespacing_external_dialer_and_host_extraction(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            custom_json = {
                "outbounds": [
                    {
                        "tag": "landing",
                        "protocol": "vless",
                        "settings": {"vnext": [{"address": "landing.example.com", "port": 443, "users": [{"id": "u1"}]}]},
                        "streamSettings": {"network": "tcp", "sockopt": {"dialerProxy": "front-relay"}},
                    },
                    {
                        "tag": "front-relay",
                        "protocol": "trojan",
                        "settings": {"servers": [{"address": "front.example.com", "port": 443, "password": "p1"}]},
                        "streamSettings": {"network": "tcp", "security": "tls"},
                    },
                    {
                        "tag": "direct",
                        "protocol": "freedom",
                        "settings": {},
                    },
                ]
            }
            src_file = tmp_path / "custom.json"
            src_file.write_text(json.dumps(custom_json), encoding="utf-8")
            main_out = tmp_path / "main.json"
            extra_out = tmp_path / "extra.json"

            store = tmp_path / "dbus.store"
            kv = {
                "fss_data_schema": "2",
                "fss_node_order": "5",
                "fss_node_5": b64_json({
                    "_schema": 2,
                    "_id": "5",
                    "type": "4",
                    "name": "CustomChain",
                    "xray_use_json": "1",
                    "xray_json": json.dumps(custom_json),
                }),
            }
            harness = make_fake_dbus_harness(store, kv)
            script = f"""
{harness}
. "{NODE_COMMON_PATH}"
fss_xray_json_extract_namespaced_outbounds "{src_file}" "proxy5" "{main_out}" "{extra_out}" "proxy2" ""
fss_list_node_server_hosts_v2_fast
"""
            res = subprocess.run(["sh", "-ec", script], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            hosts = set(res.stdout.strip().splitlines())
            self.assertEqual(hosts, {"landing.example.com", "front.example.com"})

            main_obj = json.loads(main_out.read_text(encoding="utf-8"))
            extra_arr = json.loads(extra_out.read_text(encoding="utf-8"))
            self.assertEqual(main_obj["tag"], "proxy5")
            self.assertEqual(main_obj["streamSettings"]["sockopt"]["dialerProxy"], "proxy5__c1_front-relay")
            self.assertEqual(len(extra_arr), 2)
            # front-relay gets namespaced AND receives external dialerProxy proxy2
            self.assertEqual(extra_arr[0]["tag"], "proxy5__c1_front-relay")
            self.assertEqual(extra_arr[0]["streamSettings"]["sockopt"]["dialerProxy"], "proxy2")
            # freedom outbound must NOT get dialerProxy injected
            self.assertEqual(extra_arr[1]["protocol"], "freedom")
            self.assertNotIn("streamSettings", extra_arr[1])

    def test_single_node_chain_injection_preserves_tfo_and_bypasses_all_hop_ips(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            store = tmp_path / "dbus.store"
            shunt_dir = tmp_path / "shunt"
            out_dir = shunt_dir / "outbounds"
            out_dir.mkdir(parents=True)

            nodes = {
                "1": {"_schema": 2, "_id": "1", "type": "4", "name": "Landing", "server": "203.0.113.10", "port": "443", "_dialer_proxy": "2"},
                "2": {"_schema": 2, "_id": "2", "type": "5", "name": "Mid", "server": "198.51.100.20", "port": "443", "_dialer_proxy": "3"},
                "3": {"_schema": 2, "_id": "3", "type": "0", "name": "Front", "server": "192.0.2.30", "port": "8388", "ss_obfs": "0"},
            }
            kv = {"fss_data_schema": "2", "fss_node_order": "1,2,3", "fss_node_current": "1"}
            for nid, obj in nodes.items():
                kv[f"fss_node_{nid}"] = b64_json(obj)

            # Base single-node xray config for node 1
            cfg_file = tmp_path / "xray.json"
            cfg_file.write_text(json.dumps({
                "inbounds": [{"port": 3333, "protocol": "dokodemo-door"}],
                "outbounds": [{
                    "protocol": "vless",
                    "settings": {"vnext": [{"address": "203.0.113.10", "port": 443, "users": [{"id": "u1"}]}]},
                    "streamSettings": {"network": "tcp", "sockopt": {"tcpFastOpen": True}},
                }],
            }), encoding="utf-8")

            # Prepare stub outbounds for hops 2 and 3
            (out_dir / "2_outbounds.json").write_text(json.dumps({
                "tag": "proxy2",
                "protocol": "trojan",
                "settings": {"servers": [{"address": "198.51.100.20", "port": 443, "password": "pw"}]},
                "streamSettings": {"network": "tcp", "sockopt": {"dialerProxy": "proxy3"}},
            }), encoding="utf-8")
            (out_dir / "3_outbounds.json").write_text(json.dumps({
                "tag": "proxy3",
                "protocol": "shadowsocks",
                "settings": {"servers": [{"address": "192.0.2.30", "port": 8388, "method": "aes-128-gcm", "password": "pw"}]},
            }), encoding="utf-8")

            ipset_log = tmp_path / "ipset.log"
            harness = make_fake_dbus_harness(store, kv)
            fns = extract_functions(SSCONFIG_PATH, [
                "record_chain_bypass_host_or_ip",
                "record_chain_bypass_addrs_from_config",
                "validate_chain_proxy_preflight",
                "apply_xray_chain_proxy_to_config",
            ])
            script = f"""
{harness}
. "{NODE_COMMON_PATH}"
{fns}
ipset() {{ printf '%s\\n' "$*" >> "{ipset_log}"; }}
fss_require_shunt_lib() {{ return 0; }}
FSS_SHUNT_RUNTIME_DIR="{shunt_dir}"
FSS_SHUNT_RUNTIME_OUTBOUND_DIR="{out_dir}"
fss_shunt_try_prepare_webtest_outbounds() {{ return 0; }}
ss_basic_mode=2
ssconf_basic_node=1
validate_chain_proxy_preflight
apply_xray_chain_proxy_to_config "{cfg_file}" 1
printf 'BYPASS=%s\\n' "${{FSS_CHAIN_EXTRA_BYPASS_IPS}}"
"""
            res = subprocess.run(["sh", "-ec", script], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            cfg = json.loads(cfg_file.read_text(encoding="utf-8"))
            self.assertEqual(len(cfg["outbounds"]), 3)
            # Landing remains outbounds[0] with tcpFastOpen preserved and dialerProxy injected
            self.assertEqual(cfg["outbounds"][0]["protocol"], "vless")
            self.assertTrue(cfg["outbounds"][0]["streamSettings"]["sockopt"]["tcpFastOpen"])
            self.assertEqual(cfg["outbounds"][0]["streamSettings"]["sockopt"]["dialerProxy"], "proxy2")
            self.assertEqual(cfg["outbounds"][1]["tag"], "proxy2")
            self.assertEqual(cfg["outbounds"][1]["streamSettings"]["sockopt"]["dialerProxy"], "proxy3")
            self.assertEqual(cfg["outbounds"][2]["tag"], "proxy3")
            logged = ipset_log.read_text(encoding="utf-8")
            for ip in ("203.0.113.10", "198.51.100.20", "192.0.2.30"):
                self.assertIn(f"add ignlist {ip}", logged)

    def test_shunt_postprocess_does_not_mutate_cached_symlink_and_emits_chain_deps(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            store = tmp_path / "dbus.store"
            cache_dir = tmp_path / "cache"
            runtime_dir = tmp_path / "shunt"
            out_dir = runtime_dir / "outbounds"
            cache_dir.mkdir(parents=True)
            out_dir.mkdir(parents=True)

            nodes = {
                "1": {"_schema": 2, "_id": "1", "type": "4", "name": "Landing", "server": "1.1.1.1", "port": "443", "_dialer_proxy": "2"},
                "2": {"_schema": 2, "_id": "2", "type": "5", "name": "Front", "server": "2.2.2.2", "port": "443"},
            }
            kv = {"fss_data_schema": "2", "fss_node_order": "1,2", "fss_node_current": "1"}
            for nid, obj in nodes.items():
                kv[f"fss_node_{nid}"] = b64_json(obj)

            orig_ob1 = {"tag": "proxy1", "protocol": "vless", "settings": {"vnext": [{"address": "1.1.1.1", "port": 443}]}}
            orig_ob2 = {"tag": "proxy2", "protocol": "trojan", "settings": {"servers": [{"address": "2.2.2.2", "port": 443}]}}
            (cache_dir / "1_outbounds.json").write_text(json.dumps(orig_ob1), encoding="utf-8")
            (cache_dir / "2_outbounds.json").write_text(json.dumps(orig_ob2), encoding="utf-8")

            harness = make_fake_dbus_harness(store, kv)
            fns = extract_functions(SHUNT_PATH, [
                "fss_shunt_emit_extra_outbounds_file",
                "fss_shunt_emit_outbounds_json",
                "fss_shunt_postprocess_chain_outbounds",
                "fss_shunt_prepare_outbound_cache",
                "fss_shunt_prune_runtime_targets_by_cache",
            ])
            emitted_file = tmp_path / "emitted.json"
            script = f"""
{harness}
. "{NODE_COMMON_PATH}"
{fns}
FSS_SHUNT_RUNTIME_DIR="{runtime_dir}"
FSS_SHUNT_RUNTIME_OUTBOUND_DIR="{out_dir}"
FSS_SHUNT_RUNTIME_TARGET_FILE="{runtime_dir}/targets.txt"
FSS_SHUNT_RUNTIME_ACTIVE_FILE="{runtime_dir}/active.tsv"
FSS_SHUNT_RUNTIME_CHAIN_DEP_FILE="{runtime_dir}/chain_deps.txt"
FSS_WEBTEST_CACHE_NODE_DIR="{cache_dir}"
fss_shunt_log() {{ :; }}
fss_shunt_get_effective_default_target() {{ echo 1; }}
fss_shunt_target_is_special() {{ return 1; }}
fss_shunt_get_webrtc_proxy_target() {{ :; }}
fss_shunt_get_ipv6_proxy_target() {{ :; }}
fss_shunt_try_prepare_webtest_outbounds() {{
	local ids="$1"
	local id=""
	while IFS= read -r id; do
		[ -n "$id" ] || continue
		ln -sf "{cache_dir}/${{id}}_outbounds.json" "{out_dir}/${{id}}_outbounds.json"
	done < "$ids"
	fss_shunt_postprocess_chain_outbounds "$ids"
}}
fss_shunt_prepare_outbound_cache 1
{{
	echo '['
	fss_shunt_emit_outbounds_json 1
	echo ']'
}} > "{emitted_file}"
"""
            res = subprocess.run(["sh", "-ec", script], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            emitted = json.loads(emitted_file.read_text(encoding="utf-8"))
            tags = [ob["tag"] for ob in emitted]
            self.assertEqual(tags[:2], ["proxy1", "proxy2"])
            self.assertEqual(emitted[0]["streamSettings"]["sockopt"]["dialerProxy"], "proxy2")
            # Original cached file must NOT be mutated!
            cached1 = json.loads((cache_dir / "1_outbounds.json").read_text(encoding="utf-8"))
            self.assertNotIn("streamSettings", cached1)

    def test_hot_reload_injects_chain_hops_in_topological_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            store = tmp_path / "dbus.store"
            hot_dir = tmp_path / "hot"
            out_dir = tmp_path / "outbounds"
            hot_dir.mkdir(parents=True)
            out_dir.mkdir(parents=True)

            nodes = {
                "1": {"_schema": 2, "_id": "1", "type": "4", "name": "Landing", "server": "1.1.1.1", "port": "443", "_dialer_proxy": "2"},
                "2": {"_schema": 2, "_id": "2", "type": "5", "name": "Mid", "server": "2.2.2.2", "port": "443", "_dialer_proxy": "3"},
                "3": {"_schema": 2, "_id": "3", "type": "0", "name": "Front", "server": "3.3.3.3", "port": "8388"},
            }
            kv = {"fss_data_schema": "2", "fss_node_order": "1,2,3"}
            for nid, obj in nodes.items():
                kv[f"fss_node_{nid}"] = b64_json(obj)

            runtime_conf = tmp_path / "xray.json"
            runtime_conf.write_text(json.dumps({"outbounds": [{"tag": "direct", "protocol": "freedom"}]}), encoding="utf-8")
            next_tsv = hot_dir / "next.tsv"
            next_tsv.write_text("rule1|1|||||\n", encoding="utf-8")
            order_log = tmp_path / "ado_order.log"

            for nid, dp in [("3", None), ("2", "proxy3"), ("1", "proxy2")]:
                ob = {"tag": f"proxy{nid}", "protocol": "vless", "settings": {"vnext": [{"address": f"{nid}.{nid}.{nid}.{nid}", "port": 443}]}}
                if dp:
                    ob["streamSettings"] = {"sockopt": {"dialerProxy": dp}}
                (out_dir / f"{nid}_outbounds.json").write_text(json.dumps(ob), encoding="utf-8")

            harness = make_fake_dbus_harness(store, kv)
            fns = extract_functions(HOT_RELOAD_PATH, [
                "hot_runtime_target_tag",
                "hot_target_loaded",
                "hot_append_outbound_to_runtime_conf",
                "hot_ensure_targets_loaded",
            ])
            script = f"""
{harness}
. "{NODE_COMMON_PATH}"
{fns}
HOT_STATE_DIR="{hot_dir}"
HOT_NEXT_FILE="{next_tsv}"
XRAY_RUNTIME_CONF="{runtime_conf}"
FSS_SHUNT_RUNTIME_OUTBOUND_DIR="{out_dir}"
hot_log() {{ :; }}
fss_shunt_target_is_direct() {{ [ "$1" = "DIRECT" ]; }}
fss_shunt_target_is_reject() {{ [ "$1" = "REJECT" ]; }}
fss_shunt_try_prepare_webtest_outbounds() {{ return 0; }}
hot_node_needs_helper() {{ return 1; }}
hot_bypass_new_outbound_server() {{ return 0; }}
hot_add_outbound_from_file() {{
	printf '%s\\n' "proxy$1" >> "{order_log}"
	return 0
}}
hot_ensure_targets_loaded
"""
            res = subprocess.run(["sh", "-ec", script], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            injected = order_log.read_text(encoding="utf-8").strip().splitlines()
            # Outermost hop (proxy3) MUST be injected before proxy2, and proxy2 before proxy1
            self.assertEqual(injected, ["proxy3", "proxy2", "proxy1"])
            conf = json.loads(runtime_conf.read_text(encoding="utf-8"))
            self.assertEqual([o["tag"] for o in conf["outbounds"]], ["direct", "proxy3", "proxy2", "proxy1"])

    def test_webtest_group_outbounds_includes_chain_hops_and_extras(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            store = tmp_path / "dbus.store"
            cache_dir = tmp_path / "cache"
            cache_dir.mkdir(parents=True)

            nodes = {
                "1": {"_schema": 2, "_id": "1", "type": "4", "name": "Landing", "server": "1.1.1.1", "port": "443", "_dialer_proxy": "2"},
                "2": {"_schema": 2, "_id": "2", "type": "5", "name": "Front", "server": "2.2.2.2", "port": "443"},
            }
            kv = {"fss_data_schema": "2", "fss_node_order": "1,2"}
            for nid, obj in nodes.items():
                kv[f"fss_node_{nid}"] = b64_json(obj)

            (cache_dir / "1_outbounds.json").write_text(json.dumps({
                "tag": "proxy1",
                "protocol": "vless",
                "streamSettings": {"sockopt": {"dialerProxy": "proxy2"}},
            }), encoding="utf-8")
            (cache_dir / "1_extra_outbounds.json").write_text(json.dumps([
                {"tag": "proxy1__c1_aux", "protocol": "socks"}
            ]), encoding="utf-8")
            (cache_dir / "2_outbounds.json").write_text(json.dumps({
                "tag": "proxy2",
                "protocol": "trojan",
            }), encoding="utf-8")

            list_file = tmp_path / "list.txt"
            list_file.write_text(f"{cache_dir}/1_outbounds.json\n", encoding="utf-8")
            out_file = tmp_path / "01_outbounds.json"

            harness = make_fake_dbus_harness(store, kv)
            fns = extract_functions(WEBTEST_PATH, [
                "wt_emit_extra_outbounds_json_items",
                "wt_build_group_outbounds_json",
            ])
            script = f"""
{harness}
. "{NODE_COMMON_PATH}"
{fns}
FSS_WEBTEST_CACHE_NODE_DIR="{cache_dir}"
wt_build_group_outbounds_json "{list_file}" "{out_file}"
"""
            res = subprocess.run(["sh", "-ec", script], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            built = json.loads(out_file.read_text(encoding="utf-8"))
            self.assertEqual([o["tag"] for o in built["outbounds"]], ["proxy1", "proxy1__c1_aux", "proxy2"])

    def test_clash_yaml_dialer_proxy_extract_bind_and_reconcile(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            yaml_file = tmp_path / "sub.yaml"
            yaml_file.write_text("""
proxies:
  - name: "HK-Relay"
    type: trojan
    server: hk.example.com
    port: 443
    password: pw
  - name: "JP-Landing"
    type: vless
    server: jp.example.com
    port: 443
    uuid: 11111111-1111-1111-1111-111111111111
    dialer-proxy: "HK-Relay"
  - {name: "US-Flow", type: vmess, server: us.example.com, port: 443, dialer-proxy: "SingleGroup"}
  - {name: "UK-GroupFail", type: vless, server: uk.example.com, port: 443, dialer-proxy: "MultiGroup"}
proxy-groups:
  - name: "SingleGroup"
    type: select
    proxies:
      - HK-Relay
  - name: "MultiGroup"
    type: url-test
    proxies: [HK-Relay, JP-Landing]
""", encoding="utf-8")

            parsed_file = tmp_path / "parsed.jsonl"
            parsed_rows = [
                {"name": "HK-Relay", "type": "5", "server": "hk.example.com", "port": "443", "_profile_id": "p1", "_identity": "ident_hk", "_identity_ver": "1"},
                {"name": "JP-Landing", "type": "4", "server": "jp.example.com", "port": "443", "_profile_id": "p1", "_identity": "ident_jp", "_identity_ver": "1"},
                {"name": "US-Flow", "type": "3", "server": "us.example.com", "port": "443", "_profile_id": "p1", "_identity": "ident_us", "_identity_ver": "1"},
                {"name": "UK-GroupFail", "type": "4", "server": "uk.example.com", "port": "443", "_profile_id": "p1", "_identity": "ident_uk", "_identity_ver": "1"},
            ]
            parsed_file.write_text("\n".join(json.dumps(r) for r in parsed_rows) + "\n", encoding="utf-8")

            store = tmp_path / "dbus.store"
            kv = {"fss_data_schema": "2", "fss_node_order": "1,2,3,4"}
            harness = make_fake_dbus_harness(store, kv)
            fns = extract_functions(SUBSCRIBE_PATH, [
                "sub_extract_clash_dialer_proxy_map",
                "sub_annotate_parsed_nodes_with_clash_dialer",
                "sub_bind_clash_dialer_proxies_in_schema2",
                "sub_reconcile_chain_dialer_references",
            ])
            notices_log = tmp_path / "notices.log"
            script = f"""
{harness}
. "{NODE_COMMON_PATH}"
{fns}
SUB_STORAGE_SCHEMA=2
DIR="{tmp_path}"
sub_list_node_ids() {{ fss_list_node_ids; }}
sub_reference_notice_add() {{ printf '%s|%s|%s\\n' "$1" "$2" "$4" >> "{notices_log}"; }}

# Step 1: annotate parsed nodes from Clash YAML
sub_annotate_parsed_nodes_with_clash_dialer "{yaml_file}" "{parsed_file}"

# Write annotated nodes into fake dbus schema2 store
idx=1
while IFS= read -r row; do
	[ -n "$row" ] || continue
	dbus set "fss_node_${{idx}}=$(fss_b64_encode "$row")"
	idx=$((idx + 1))
done < "{parsed_file}"

# Step 2: bind Clash dialer-proxy names to node IDs + identities
sub_bind_clash_dialer_proxies_in_schema2
hk_ident="$(fss_get_node_identity_by_id 1)"
printf 'HK_IDENT=%s\\n' "$hk_ident"

# Output bound states
for i in 2 3 4; do
	fss_node_get_dialer_proxy_meta "$i"
	printf 'BOUND_%s=%s|%s|%s|%s\\n' "$i" "$FSS_NODE_DIALER_PROXY" "$FSS_NODE_DIALER_PROXY_IDENTITY" "$FSS_NODE_DIALER_PROXY_NAME" "$FSS_NODE_DIALER_PROXY_UNRESOLVED"
done

# Step 3: simulate subscription update moving HK-Relay from #1 to #10 and deleting #1
hk_b64="$(dbus get fss_node_1)"
dbus set "fss_node_10=${{hk_b64}}"
dbus remove fss_node_1
dbus set "fss_node_order=2,3,4,10"
sub_resolve_reference_new_id() {{
	if [ "$2" = "$hk_ident" ]; then
		echo "10"
		return 0
	fi
	return 1
}}
sub_reconcile_chain_dialer_references
fss_node_get_dialer_proxy_meta 2
printf 'REMAP_2=%s|%s|%s\\n' "$FSS_NODE_DIALER_PROXY" "$FSS_NODE_DIALER_PROXY_IDENTITY" "$FSS_NODE_DIALER_PROXY_UNRESOLVED"

# Step 4: simulate HK-Relay deleted completely -> must mark unresolved (Fail-Closed)
sub_resolve_reference_new_id() {{ return 1; }}
sub_reconcile_chain_dialer_references
fss_node_get_dialer_proxy_meta 2
printf 'LOST_2=%s|%s|%s\\n' "$FSS_NODE_DIALER_PROXY" "$FSS_NODE_DIALER_PROXY_NAME" "$FSS_NODE_DIALER_PROXY_UNRESOLVED"
"""
            res = subprocess.run(["sh", "-ec", script], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            out = dict(line.split("=", 1) for line in res.stdout.strip().splitlines() if "=" in line)
            hk_ident = out["HK_IDENT"]
            self.assertTrue(len(hk_ident) > 0)
            self.assertEqual(out["BOUND_2"], f"1|{hk_ident}|HK-Relay|")
            self.assertEqual(out["BOUND_3"], f"1|{hk_ident}|HK-Relay|")
            self.assertEqual(out["BOUND_4"], "||MultiGroup|1")
            self.assertEqual(out["REMAP_2"], f"10|{hk_ident}|")
            self.assertEqual(out["LOST_2"], "|HK-Relay|1")
            self.assertIn("chain_dialer|链式前置代理节点已失效|10", notices_log.read_text(encoding="utf-8"))

    def test_web_ui_chain_validation_and_badges(self):
        js_check = r"""
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const html = fs.readFileSync(process.argv[1], 'utf8');
function extractFn(name) {
    const start = html.indexOf('function ' + name + '(');
    assert.notEqual(start, -1, 'Missing function ' + name);
    let depth = 0, inStr = '', esc = false, started = false;
    for (let i = start; i < html.length; i++) {
        const ch = html[i];
        if (inStr) {
            if (esc) { esc = false; continue; }
            if (ch === '\\') { esc = true; continue; }
            if (ch === inStr) inStr = '';
            continue;
        }
        if (ch === '"' || ch === "'") { inStr = ch; continue; }
        if (ch === '{') { depth++; started = true; }
        else if (ch === '}') {
            depth--;
            if (started && depth === 0) return html.slice(start, i + 1);
        }
    }
    throw new Error('Unclosed function ' + name);
}

const code = [
    'is_node_type_chain_supported',
    'is_node_id_chain_supported',
    'get_node_dialer_raw_meta',
    'node_has_custom_multi_outbounds',
    'validate_chain_dialer_selection',
    'apply_dialer_proxy_to_node_bag',
    'get_node_chain_badge_info',
].map(extractFn).join('\n');

const rawNodes = {
    '1': { type: '4', name: 'JP-Landing', _dialer_proxy: '2', _dialer_proxy_name: 'HK-Front' },
    '2': { type: '5', name: 'HK-Front' },
    '3': { type: '9', name: 'AnyTLS-Node' },
    '4': { type: '4', name: 'Lost-Landing', _dialer_proxy: '', _dialer_proxy_name: 'OldHK', _dialer_proxy_unresolved: '1' },
    '5': { type: '4', name: 'CustomMulti', xray_use_json: '1', xray_json: JSON.stringify({ outbounds: [{ tag: 'a' }, { tag: 'b' }] }) },
};
const ctx = vm.createContext({
    confs: rawNodes,
    get_fss_raw_node: id => rawNodes[String(id)] || null,
    get_node_identity: id => 'ident_' + id,
});
vm.runInContext(code, ctx);

// Valid selection
assert.equal(ctx.validate_chain_dialer_selection('1', '2', '4', '').ok, true);
// Self loop blocked
assert.equal(ctx.validate_chain_dialer_selection('2', '2', '5', '').ok, false);
// 2-hop cycle (making #2 depend on #1 when #1 -> #2) blocked
assert.equal(ctx.validate_chain_dialer_selection('2', '1', '5', '').ok, false);
// Unsupported protocol blocked
assert.equal(ctx.validate_chain_dialer_selection('1', '3', '4', '').ok, false);
assert.equal(ctx.validate_chain_dialer_selection('1', '2', '0', 'tls').ok, false);
// Unresolved placeholder blocked
assert.equal(ctx.validate_chain_dialer_selection('4', '__unresolved__', '4', '').ok, false);

// Badges
const b1 = ctx.get_node_chain_badge_info('1');
assert.equal(b1.hasChain, true);
assert.equal(b1.broken, false);
assert.equal(b1.text, '🔗HK-Front');
assert.ok(b1.title.includes('JP-Landing → HK-Front'));

const b4 = ctx.get_node_chain_badge_info('4');
assert.equal(b4.hasChain, true);
assert.equal(b4.broken, true);
assert.equal(b4.text, '⚠️前置失效');

const b5 = ctx.get_node_chain_badge_info('5');
assert.equal(b5.hasChain, true);
assert.equal(b5.broken, false);
assert.equal(b5.text, '🔗多出站JSON');

// Bag serialization
const bag = {};
ctx.apply_dialer_proxy_to_node_bag(bag, '1', '2');
assert.equal(bag['ssconf_basic__dialer_proxy_1'], '2');
assert.equal(bag['ssconf_basic__dialer_proxy_identity_1'], 'ident_2');
assert.equal(bag['ssconf_basic__dialer_proxy_name_1'], 'HK-Front');
assert.equal(bag['ssconf_basic__dialer_proxy_unresolved_1'], '');
"""
        res = subprocess.run(["node", "-e", js_check, str(WEB_ASP_PATH)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)


if __name__ == "__main__":
    unittest.main()
