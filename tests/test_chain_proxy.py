import base64
import json
import os
import platform
import shutil
import subprocess
import tempfile
import textwrap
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
                "fss_shunt_prepare_target_chains",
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
                "hot_collect_missing_chain_nodes", "hot_ensure_targets_loaded",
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
    alpn:
      - h2
      - http/1.1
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
    proxies: [DIRECT, HK-Relay]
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


class ChainProxyRegressionTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.work = Path(work.name)

    def run_shell(self, nodes, scripts, body):
        kv = {"fss_data_schema": "2", "fss_node_order": ",".join(nodes)}
        for node_id, row in nodes.items():
            kv["fss_node_" + node_id] = b64_json(dict(row, _id=node_id, _schema=2))
        harness = make_fake_dbus_harness(self.work / "dbus", kv)
        sources = [extract_functions(path, names) for path, names in scripts]
        script = "\n".join([harness, f'. "{NODE_COMMON_PATH}"',
                            f'DIR="{self.work}"', "TMP2=$DIR", "SUB_STORAGE_SCHEMA=2",
                            "sub_list_node_ids() { fss_list_node_ids; }", *sources, body])
        result = subprocess.run(["sh", "-ec", script], text=True, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def test_single_source_fast_sync_binds_pending_node_before_cache_refresh(self):
        nodes = {"1": {"type": "4", "name": "Exit", "_profile_id": "A",
                       "_clash_dialer_proxy_raw": "Relay", "_dialer_proxy_name": "Relay"},
                 "2": {"type": "5", "name": "Relay", "_profile_id": "A"}}
        # The sync-source writer returns with its normalized rows already in DBus.
        (self.work / "local_1_aaaa.txt").write_text("{}\n")
        self.run_shell(nodes, [(SUBSCRIBE_PATH, ["sub_try_sync_single_source_fast_path",
                                                 "sub_after_nodes_written",
                                                 "sub_bind_clash_dialer_proxies_in_schema2"])], """
LOCAL_NODES_BAK="$DIR/backup"
sub_get_single_changed_source_tag() { echo aaaa; }
sub_find_local_source_file() { echo "$DIR/local_1_aaaa.txt"; }
get_sub_group_fallback_by_hash() { :; }
get_group_label_from_file() { echo A; }
sub_capture_active_nodes() { :; }
sub_sync_single_source_schema2() { test "$1" = aaaa; }
sub_schedule_background_sync() { :; }
sub_run_reference_postwrite_steps() { :; }
sub_run_cache_postwrite_steps() {
    test "$(fss_chain_resolve_node_hops 1 | paste -sd, -)" = 1,2 || return 1
    touch "$DIR/refreshed"
}
if fss_chain_resolve_node_hops 1; then exit 1; fi
sub_try_sync_single_source_fast_path
test -f "$DIR/refreshed"
""")

    def test_only_same_source_can_supply_relay(self):
        nodes = {
            "1": {"name": "Exit", "_profile_id": "A", "_source_scope": "local"},
            "2": {"name": "Relay", "_profile_id": "B", "_source_scope": "local"},
            "3": {"name": "Legacy exit", "_source_scope": "sub-A"},
            "4": {"name": "Legacy relay", "_source_scope": "sub-B"},
            "5": {"name": "Allowed", "_profile_id": "B", "_source_scope": "local"},
        }
        for node in nodes.values():
            node["type"] = "4"
        for i, name in [("1", "Relay"), ("3", "Legacy relay"), ("5", "Relay")]:
            nodes[i]["_clash_dialer_proxy_raw"] = name
        self.run_shell(nodes, [(SUBSCRIBE_PATH, ["sub_bind_clash_dialer_proxies_in_schema2"])], """
sub_bind_clash_dialer_proxies_in_schema2
for id in 1 3; do
    fss_node_get_dialer_proxy_meta "$id"
    test -z "$FSS_NODE_DIALER_PROXY" && test "$FSS_NODE_DIALER_PROXY_UNRESOLVED" = 1 || exit 1
done
test "$(fss_chain_resolve_node_hops 5 | paste -sd, -)" = 5,2
""")

    def test_direct_and_reject_are_group_members(self):
        groups = ["[Relay]", "[DIRECT, Relay]", "[Relay, REJECT]", "[REJECT]"]
        proxies = [f"  - {{name: Exit{i}, dialer-proxy: Group{i}}}" for i in range(len(groups))]
        choices = [f"  - {{name: Group{i}, proxies: {group}}}" for i, group in enumerate(groups)]
        (self.work / "sub.yaml").write_text("\n".join(["proxies:", *proxies, "proxy-groups:", *choices]))
        out = self.run_shell({}, [(SUBSCRIBE_PATH, ["sub_extract_clash_dialer_proxy_map"])], """
sub_extract_clash_dialer_proxy_map "$DIR/sub.yaml" "$DIR/map"
cat "$DIR/map"
""")
        self.assertEqual(out.splitlines(), ["Exit0\tRelay\tproxy", "Exit1\tGroup1\tgroup",
                                            "Exit2\tGroup2\tgroup", "Exit3\tGroup3\tgroup"])

    def test_conflicting_custom_freedom_tag_rejects_chain_without_publishing(self):
        cfg = self.work / "xray.json"
        original = json.dumps({"outbounds": [{"tag": "exit", "protocol": "vless"},
                                             {"tag": "proxy2", "protocol": "freedom"}]})
        cfg.write_text(original)
        (self.work / "2_outbounds.json").write_text('{"tag":"proxy2","protocol":"trojan"}')
        self.run_shell({"1": {"type": "4", "_dialer_proxy": "2"}, "2": {"type": "5"}},
                       [(SSCONFIG_PATH, ["apply_xray_chain_proxy_to_config"])], """
FSS_SHUNT_RUNTIME_DIR=$DIR
FSS_SHUNT_RUNTIME_OUTBOUND_DIR=$DIR
fss_require_shunt_lib() { :; }
fss_shunt_try_prepare_webtest_outbounds() { :; }
record_chain_bypass_addrs_from_config() { :; }
if apply_xray_chain_proxy_to_config "$DIR/xray.json" 1; then exit 1; fi
""")
        self.assertEqual(cfg.read_text(), original)

    def test_ipv6_exit_can_share_identical_dependencies_only(self):
        relay = {"tag": "proxy2", "protocol": "trojan"}
        base = {"outbounds": [relay]}
        (self.work / "config").write_text(json.dumps(base))
        (self.work / "deps").write_text(json.dumps([dict(relay, protocol="freedom")]))
        self.run_shell({}, [(SSCONFIG_PATH, ["append_xray_ipv6_tproxy_inbound"])], """
ss_basic_mode=2
ipv6_proxy_runtime_mode() { echo tproxy_v6; }
get_ipv6_proxy_outbound_mode() { echo node; }
ipv6_proxy_resolve_node_id() { echo 3; }
record_chain_bypass_addrs_from_config() { :; }
prepare_single_node_ipv6_outbound_json() {
    echo '{"protocol":"vless","streamSettings":{"sockopt":{"dialerProxy":"proxy2"}}}' > "$2"
    cp "$DIR/deps" "$3"
}
cp "$DIR/config" "$DIR/original"
append_xray_ipv6_tproxy_inbound "$DIR/config"
test "$FSS_IPV6_RUNTIME_MODE" = reject_fw
cmp "$DIR/original" "$DIR/config"
jq '.outbounds' "$DIR/original" > "$DIR/deps"
append_xray_ipv6_tproxy_inbound "$DIR/config"
""")
        outbounds = json.loads((self.work / "config").read_text())["outbounds"]
        self.assertEqual([ob["tag"] for ob in outbounds], ["proxy2", "fss_ipv6_out"])
        self.assertEqual(outbounds[0], relay)

    def test_metadata_read_failures_stop_preflight_and_config_generation(self):
        (self.work / "cfg").write_text('{"outbounds":[{"protocol":"vless"}]}')
        self.run_shell({"1": {"type": "4"}}, [(SSCONFIG_PATH, ["validate_chain_proxy_preflight",
                                                                 "apply_xray_chain_proxy_to_config"])], """
ssconf_basic_node=1
ss_basic_mode=2
record_chain_bypass_addrs_from_config() { :; }
validate_chain_proxy_preflight
apply_xray_chain_proxy_to_config "$DIR/cfg" 1
fss_v2_get_node_json_by_id() { return 1; }
if validate_chain_proxy_preflight; then exit 1; fi
if apply_xray_chain_proxy_to_config "$DIR/cfg" 1; then exit 1; fi
fss_detect_storage_schema() { return 1; }
if fss_node_get_dialer_proxy_meta 1; then exit 1; fi
""")

    def test_preflight_checks_only_active_rules_and_enabled_webrtc_without_touching_runtime(self):
        nodes = {"1": {"type": "4"}, "2": {"type": "4", "_dialer_proxy": "99"}}
        self.run_shell(nodes, [(SSCONFIG_PATH, ["validate_chain_proxy_preflight"]),
                               (SHUNT_PATH, ["fss_shunt_prepare_runtime", "fss_shunt_get_webrtc_proxy_target",
                                             "fss_shunt_target_is_special", "fss_shunt_target_is_direct",
                                             "fss_shunt_target_is_reject"])], """
ss_basic_mode=7
ssconf_basic_node=1
FSS_SHUNT_RUNTIME_DIR=$DIR/live
FSS_SHUNT_RUNTIME_RULE_DIR=$DIR/live/rules
FSS_SHUNT_RUNTIME_TARGET_FILE=$DIR/live/targets
FSS_SHUNT_MAX_TARGETS=8
FSS_SHUNT_MAX_RULES=16
FSS_SHUNT_DIRECT_TARGET=DIRECT
FSS_SHUNT_REJECT_TARGET=REJECT
mkdir -p "$FSS_SHUNT_RUNTIME_DIR"
echo original > "$FSS_SHUNT_RUNTIME_TARGET_FILE"
fss_require_shunt_lib() { :; }
fss_shunt_get_effective_default_target() { echo DIRECT; }
fss_shunt_rules_enabled() { :; }
fss_shunt_mode_selected() { :; }
fss_shunt_runtime_is_fresh() { return 1; }
fss_shunt_runtime_key() { echo key; }
fss_shunt_target_is_proxy_node() { fss_node_exists "$1"; }
fss_shunt_node_supported() { fss_node_exists "$1"; }
fss_shunt_rules_json() { printf '[{"id":"rule","enabled":"%s","target_node_id":"2"}]' "$enabled"; }
fss_shunt_materialize_rule_domains() { echo "$domain_count"; }
fss_shunt_cleanup_runtime() { touch "$DIR/stopped"; }
fss_shunt_write_rules_mirror() { touch "$DIR/mirrored"; }
enabled=1
domain_count=1
if validate_chain_proxy_preflight; then exit 1; fi
enabled=0
validate_chain_proxy_preflight
enabled=1
domain_count=0
validate_chain_proxy_preflight
ss_basic_block_webrtc=1
ss_basic_block_webrtc_action=proxy
ss_basic_block_webrtc_node=2
if validate_chain_proxy_preflight; then exit 1; fi
test "$(cat "$FSS_SHUNT_RUNTIME_TARGET_FILE")" = original
test ! -e "$DIR/stopped" && test ! -e "$DIR/mirrored"
""")

    def test_single_and_batch_anytls_never_prepare_a_client_for_an_invalid_chain(self):
        nodes = {"1": {"type": "9", "_dialer_proxy_unresolved": "1"}, "2": {"type": "9"}}
        self.run_shell(nodes, [(WEBTEST_PATH, ["wt_standalone_node_ready", "test_13_at",
                                               "test_nodes", "single_test_node"])], """
detect_perf() { :; }
wt_init_reserved_ports() { :; }
wt_prepare_node_cache() { :; }
wt_ensure_node_direct_dns_ready() { :; }
wt_set_batch_state_from_file() { :; }
wt_prepare_protocol_targets_workspace() { mkdir -p "$3"; }
wt_mark_failed_result() { echo "$1" >> "$DIR/rejected"; }
wt_node_get() { echo 9; }
wt_node_get_plain() {
    echo "$2" >> "$DIR/credentials-read"
    echo test
}
wt_get_reserved_port() { echo 10020; }
wt_anytls_hostport() { echo localhost:443; }
wt_shell_quote() { echo "$1"; }
wt_write_pid_hook_scripts() { :; }
wt_append_protocol_target_row() { echo "$3" >> "$1"; }
wt_try_webtest_tool_targets_batch() { cat "$1" >> "$DIR/dispatched"; }
wt_append_webtest_line() { :; }
update_single_backup() { :; }
single_test_node 1 1
test "$(cat "$DIR/rejected")" = 1
test ! -e "$DIR/credentials-read"
test ! -e "$DIR/dispatched"
WT_GROUP_ORDER_PREPARED=1
WT_PREVIEW_READY=1
dbus set ss_basic_row=1
fss_get_current_node_id() { echo 1; }
printf '1\n2\n' > "$TMP2/wt_1_09.txt"
echo "$TMP2/wt_1_09.txt" > "$TMP2/nodes_file_name.txt"
test_nodes
test "$(sort -u "$DIR/credentials-read")" = 2
test "$(cat "$DIR/dispatched")" = 2
test "$(wc -l < "$DIR/rejected" | tr -d ' ')" = 2
""")

    def test_webtest_purges_invalid_chain_from_cache_index_and_helpers_and_marks_failed(self):
        cache_nodes = self.work / "cache_nodes"
        cache_meta = self.work / "cache_meta"
        cache_nodes.mkdir()
        cache_meta.mkdir()
        (cache_nodes / "1_outbounds.json").write_text('{"tag":"proxy1","protocol":"shadowsocks"}')
        (cache_nodes / "1_start.sh").write_text("#!/bin/sh\necho bad-obfs\n")
        (cache_nodes / "1_stop.sh").write_text("#!/bin/sh\n")
        (cache_meta / "1.meta").write_text("has_start=1\nstart_port=10030\n")
        (cache_nodes / "2_outbounds.json").write_text('{"tag":"proxy2","protocol":"trojan"}')
        index_file = self.work / "cache.index"
        index_file.write_text("1|10030\n2|\n")
        ids_file = self.work / "ids.txt"
        ids_file.write_text("1\n2\n")

        nodes = {
            "1": {"type": "0", "ss_obfs": "tls", "name": "BadObfsChain", "_dialer_proxy": "2"},
            "2": {"type": "5", "name": "GoodTrojan", "server": "2.2.2.2", "port": "443"},
        }
        self.run_shell(nodes, [(WEBTEST_PATH, [
            "wt_emit_extra_outbounds_json_items",
            "wt_purge_invalid_chain_cache_node",
            "wt_postprocess_chain_cache_node",
            "wt_postprocess_chain_cache_all",
            "wt_webtest_cache_write_all_outbounds",
            "wt_materialize_cached_nodes",
        ])], f"""
FSS_WEBTEST_CACHE_NODE_DIR="{cache_nodes}"
FSS_WEBTEST_CACHE_META_DIR="{cache_meta}"
FSS_WEBTEST_CACHE_INDEX_FILE="{index_file}"
FSS_WEBTEST_CACHE_AGG_OUTBOUNDS_FILE="$DIR/all_outbounds.json"
wt_webtest_cache_prepare_dirs() {{ mkdir -p "$FSS_WEBTEST_CACHE_NODE_DIR" "$FSS_WEBTEST_CACHE_META_DIR"; }}
wt_mark_failed_result() {{ printf '%s\\n' "$1" >> "$DIR/marked_failed"; }}
wt_postprocess_chain_cache_all
test ! -e "{cache_nodes}/1_outbounds.json"
test ! -e "{cache_nodes}/1_start.sh"
test ! -e "{cache_nodes}/1_stop.sh"
test ! -e "{cache_meta}/1.meta"
test -s "{cache_nodes}/2_outbounds.json"
if grep -q '^1|' "{index_file}"; then exit 1; fi
wt_materialize_cached_nodes "{ids_file}" "$DIR/materialized.txt"
test "$(cat "$DIR/marked_failed")" = 1
test "$(awk -F '|' '{{print $1}}' "$DIR/materialized.txt")" = 2
""")

    def test_wan_action_rebuilds_when_chain_changed_and_only_reuses_plain_single_hop(self):
        cfg = self.work / "vless.json"
        single_hop_cfg = json.dumps({
            "outbounds": [
                {"tag": "proxy1", "protocol": "vless", "settings": {"vnext": [{"address": "203.0.113.10", "port": 443}]}},
            ]
        })
        chained_cfg = json.dumps({
            "outbounds": [
                {"tag": "proxy1", "protocol": "vless", "settings": {"vnext": [{"address": "203.0.113.10", "port": 443}]}, "streamSettings": {"sockopt": {"dialerProxy": "proxy2"}}},
                {"tag": "proxy2", "protocol": "trojan", "settings": {"servers": [{"address": "198.51.100.77", "port": 443}]}},
            ]
        })
        ipset_log = self.work / "ipset.log"
        out_dir = self.work / "outbounds"
        out_dir.mkdir()
        (out_dir / "2_outbounds.json").write_text(json.dumps({
            "tag": "proxy2",
            "protocol": "trojan",
            "settings": {"servers": [{"address": "198.51.100.77", "port": 443, "password": "pw"}]},
        }))

        # Case 1 (P1 repro): old config is single-hop, node #1 now chains 1 -> 2 -> must NOT reuse; must rebuild with dialerProxy & bypass both IPs
        cfg.write_text(single_hop_cfg)
        nodes_chained = {
            "1": {"type": "4", "name": "Exit", "server": "203.0.113.10", "port": "443", "_dialer_proxy": "2"},
            "2": {"type": "5", "name": "Relay", "server": "198.51.100.77", "port": "443"},
        }
        self.run_shell(nodes_chained, [(SSCONFIG_PATH, [
            "record_chain_bypass_host_or_ip",
            "record_chain_bypass_addrs_from_config",
            "can_reuse_wan_xray_config",
            "apply_xray_chain_proxy_to_config",
            "creat_vless_json",
        ])], f"""
WEB_ACTION=""
WAN_ACTION="1"
ssconf_basic_node=1
ss_basic_xray_use_json=0
ss_basic_server="203.0.113.10"
ss_basic_port="443"
ss_basic_xray_uuid="11111111-1111-1111-1111-111111111111"
ss_basic_xray_prot="vless"
ss_basic_xray_encryption="none"
ss_basic_xray_network="tcp"
ss_basic_xray_network_security="none"
ss_basic_tfo=0
VLESS_CONFIG_TEMP="{self.work}/vless.tmp.json"
VLESS_CONFIG_FILE="{cfg}"
FSS_SHUNT_RUNTIME_DIR="{self.work}"
FSS_SHUNT_RUNTIME_OUTBOUND_DIR="{out_dir}"
__get_type_abbr_name() {{ echo vless; }}
gen_xray_dns_inbound() {{ :; }}
get_value_empty() {{ printf '"%s"' "$1"; }}
get_value_null() {{ [ -n "$1" ] && printf '"%s"' "$1" || printf 'null'; }}
get_function_switch() {{ [ "$1" = "1" ] && printf 'true' || printf 'false'; }}
__valid_ip() {{ return 0; }}
fss_require_shunt_lib() {{ return 0; }}
fss_shunt_try_prepare_webtest_outbounds() {{ return 0; }}
append_xray_ipv6_tproxy_inbound() {{ return 0; }}
test_xray_conf() {{ return 0; }}
close_in_five() {{ exit 1; }}
ipset() {{ printf '%s\\n' "$*" >> "{ipset_log}"; }}
if can_reuse_wan_xray_config "{cfg}" 1; then exit 1; fi
creat_vless_json
case " ${{FSS_CHAIN_EXTRA_BYPASS_IPS}} " in
*" 203.0.113.10 "*) ;;
*) exit 1 ;;
esac
case " ${{FSS_CHAIN_EXTRA_BYPASS_IPS}} " in
*" 198.51.100.77 "*) ;;
*) exit 1 ;;
esac
""")
        rebuilt = json.loads(cfg.read_text())
        self.assertEqual(rebuilt["outbounds"][0]["streamSettings"]["sockopt"]["dialerProxy"], "proxy2")
        self.assertEqual(rebuilt["outbounds"][1]["tag"], "proxy2")
        self.assertIn("add ignlist 198.51.100.77", ipset_log.read_text())

        # Case 2: node #1 switched back to direct, old config still has dialerProxy -> must NOT reuse
        cfg.write_text(chained_cfg)
        nodes_plain = {"1": {"type": "4", "name": "Exit", "server": "203.0.113.10", "port": "443"}}
        self.run_shell(nodes_plain, [(SSCONFIG_PATH, ["can_reuse_wan_xray_config"])], f"""
WAN_ACTION="1"
ssconf_basic_node=1
if can_reuse_wan_xray_config "{cfg}" 1; then exit 1; fi
""")

        # Case 3: node #1 is plain single-hop AND old config is plain single-hop -> reuse allowed
        cfg.write_text(single_hop_cfg)
        self.run_shell(nodes_plain, [(SSCONFIG_PATH, ["can_reuse_wan_xray_config"])], f"""
WAN_ACTION="1"
ssconf_basic_node=1
can_reuse_wan_xray_config "{cfg}" 1
""")

    def test_clash_flow_mapping_with_trailing_comment_preserves_dialer_proxy(self):
        yaml_file = self.work / "sub_comment.yaml"
        yaml_file.write_text("""
proxies:
  - {name: "Relay #2", type: trojan, server: hk.example.com, port: 443, password: pw} # relay
  - {name: "Exit #1", type: vless, server: jp.example.com, port: 443, dialer-proxy: "Relay #2"} # primary
  - {name: "ExitGroup", type: vless, server: us.example.com, port: 443, dialer-proxy: "SingleGroup"} # via group
proxy-groups:
  - {name: "SingleGroup", type: select, proxies: ["Relay #2"]} # single member
""", encoding="utf-8")
        parsed_file = self.work / "parsed.jsonl"
        parsed_file.write_text("\n".join([
            json.dumps({"name": "Relay #2", "type": "5"}),
            json.dumps({"name": "Exit #1", "type": "4"}),
            json.dumps({"name": "ExitGroup", "type": "4"}),
        ]) + "\n", encoding="utf-8")
        out = self.run_shell({}, [(SUBSCRIBE_PATH, [
            "sub_extract_clash_dialer_proxy_map",
            "sub_annotate_parsed_nodes_with_clash_dialer",
        ])], f"""
sub_extract_clash_dialer_proxy_map "{yaml_file}" "$DIR/map"
cat "$DIR/map"
sub_annotate_parsed_nodes_with_clash_dialer "{yaml_file}" "{parsed_file}"
""")
        self.assertEqual(out.splitlines(), [
            "Exit #1\tRelay #2\tproxy",
            "ExitGroup\tRelay #2\tproxy",
        ])
        rows = [json.loads(line) for line in parsed_file.read_text().splitlines() if line.strip()]
        by_name = {r["name"]: r for r in rows}
        self.assertEqual(by_name["Exit #1"]["_clash_dialer_proxy_raw"], "Relay #2")
        self.assertEqual(by_name["Exit #1"]["_dialer_proxy_unresolved"], "1")
        self.assertEqual(by_name["ExitGroup"]["_clash_dialer_proxy_raw"], "Relay #2")

    def test_webtest_rebinds_cached_dialer_proxy_when_upstream_changes_or_clears(self):
        cache_nodes = self.work / "cache_nodes"
        cache_meta = self.work / "cache_meta"
        cache_nodes.mkdir()
        cache_meta.mkdir()
        # Cached proxy1 still points to old proxy2, while node #1 now chains 1 -> 3
        (cache_nodes / "1_outbounds.json").write_text(json.dumps({
            "tag": "proxy1",
            "protocol": "vless",
            "streamSettings": {"network": "tcp", "sockopt": {"tcpFastOpen": True, "dialerProxy": "proxy2"}},
        }))
        (cache_nodes / "3_outbounds.json").write_text(json.dumps({
            "tag": "proxy3",
            "protocol": "trojan",
        }))
        list_file = self.work / "list.txt"
        list_file.write_text(f"{cache_nodes}/1_outbounds.json\n")
        out_file = self.work / "01_outbounds.json"

        nodes = {
            "1": {"type": "4", "name": "Exit", "_dialer_proxy": "3"},
            "3": {"type": "5", "name": "NewRelay"},
        }
        self.run_shell(nodes, [(WEBTEST_PATH, [
            "wt_emit_extra_outbounds_json_items",
            "wt_purge_invalid_chain_cache_node",
            "wt_postprocess_chain_cache_node",
            "wt_postprocess_chain_cache_all",
            "wt_webtest_cache_write_all_outbounds",
            "wt_build_group_outbounds_json",
        ])], f"""
FSS_WEBTEST_CACHE_NODE_DIR="{cache_nodes}"
FSS_WEBTEST_CACHE_META_DIR="{cache_meta}"
FSS_WEBTEST_CACHE_INDEX_FILE="$DIR/cache.index"
FSS_WEBTEST_CACHE_AGG_OUTBOUNDS_FILE="$DIR/all_outbounds.json"
wt_webtest_cache_prepare_dirs() {{ mkdir -p "$FSS_WEBTEST_CACHE_NODE_DIR" "$FSS_WEBTEST_CACHE_META_DIR"; }}
wt_postprocess_chain_cache_all
wt_build_group_outbounds_json "{list_file}" "{out_file}"
""")
        built = json.loads(out_file.read_text())
        self.assertEqual([o["tag"] for o in built["outbounds"]], ["proxy1", "proxy3"])
        self.assertEqual(built["outbounds"][0]["streamSettings"]["sockopt"]["dialerProxy"], "proxy3")
        self.assertTrue(built["outbounds"][0]["streamSettings"]["sockopt"]["tcpFastOpen"])

        # Now clear node #1 back to direct (no dialerProxy) and rerun postprocess -> stale proxy3 must be removed
        nodes_direct = {
            "1": {"type": "4", "name": "Exit"},
            "3": {"type": "5", "name": "NewRelay"},
        }
        self.run_shell(nodes_direct, [(WEBTEST_PATH, [
            "wt_emit_extra_outbounds_json_items",
            "wt_purge_invalid_chain_cache_node",
            "wt_postprocess_chain_cache_node",
            "wt_postprocess_chain_cache_all",
            "wt_webtest_cache_write_all_outbounds",
        ])], f"""
FSS_WEBTEST_CACHE_NODE_DIR="{cache_nodes}"
FSS_WEBTEST_CACHE_META_DIR="{cache_meta}"
FSS_WEBTEST_CACHE_INDEX_FILE="$DIR/cache.index"
FSS_WEBTEST_CACHE_AGG_OUTBOUNDS_FILE="$DIR/all_outbounds.json"
wt_webtest_cache_prepare_dirs() {{ mkdir -p "$FSS_WEBTEST_CACHE_NODE_DIR" "$FSS_WEBTEST_CACHE_META_DIR"; }}
wt_postprocess_chain_cache_all
""")
        cleared = json.loads((cache_nodes / "1_outbounds.json").read_text())
        self.assertNotIn("dialerProxy", cleared.get("streamSettings", {}).get("sockopt", {}))
        self.assertTrue(cleared["streamSettings"]["sockopt"]["tcpFastOpen"])

    def test_clash_bare_dash_normalization_feeds_valid_dash_space_to_sub_tool(self):
        yaml_file = self.work / "bare.yaml"
        yaml_file.write_text("""
proxies:
  - # bare item comment
    name: "BareDashExit"
    type: vless
    server: jp.example.com
    port: 443
    dialer-proxy: "HK-Relay"
  - {name: "CycleGroupExit", dialer-proxy: "GroupA"}
proxy-groups:
  - name: "GroupA"
    type: select
    proxies: [GroupB]
  - name: "GroupB"
    type: select
    proxies: [GroupA]
""", encoding="utf-8")
        norm_file = self.work / "norm.yaml"
        out = self.run_shell({}, [(SUBSCRIBE_PATH, [
            "sub_normalize_clash_yaml_bare_dash_items",
            "sub_extract_clash_dialer_proxy_map",
        ])], f"""
sub_normalize_clash_yaml_bare_dash_items "{yaml_file}" "{norm_file}"
sub_extract_clash_dialer_proxy_map "{norm_file}" "$DIR/map"
cat "$DIR/map"
""")
        norm_text = norm_file.read_text()
        self.assertIn('  - name: "BareDashExit"\n', norm_text)
        self.assertEqual(out.splitlines(), [
            "BareDashExit\tHK-Relay\tproxy",
            "CycleGroupExit\tGroupB\tgroup",
        ])

    def test_real_clash_import_binds_quoted_keys_and_indented_sections(self):
        binary = os.environ.get("FSS_TEST_SUB_TOOL") or shutil.which("sub-tool")
        if not binary:
            if platform.system() != "Linux" or platform.machine() not in ("x86_64", "aarch64"):
                self.skipTest("Set FSS_TEST_SUB_TOOL to a native sub-tool binary")
            binary = ROOT / "binaries/sub-tool" / f"sub-tool-v0.1.18-linux-{platform.machine()}"
        (self.work / "sub-tool").symlink_to(Path(binary).resolve())
        relay = "  - {name: Relay, type: trojan, server: relay.example, port: 443, password: test}"
        flow = "  - {name: Exit, type: trojan, server: exit.example, port: 443, password: test, %s: Relay}"
        block = textwrap.dedent("""\
            proxies:
              -
                  name: Exit
                  type: trojan
                  server: exit.example
                  port: 443
                  password: test
                  'dialer-proxy': Relay
            """) + relay
        funcs = ["pick_sub_tool", "sub_keyword_patterns_can_use_tool", "sub_find_local_source_file",
                 "sub_get_effective_sub_ai", "sub_get_effective_hy2_context",
                 "sub_try_parse_uri_lines_with_tool", "sub_normalize_clash_yaml_bare_dash_items",
                 "sub_extract_clash_dialer_proxy_map", "sub_annotate_parsed_nodes_with_clash_dialer",
                 "sub_after_nodes_written", "sub_bind_clash_dialer_proxies_in_schema2"]
        for case, payload in {
            "quoted flow key": "\n".join(["proxies:", flow % '"dialer-proxy"', relay]),
            "indented document": textwrap.indent("\n".join(["proxies:", flow % "dialer-proxy", relay]), "  "),
            "indented bare dash and quoted block key": textwrap.indent(block, "  "),
        }.items():
            with self.subTest(case=case):
                (self.work / "source.yaml").write_text(payload + "\n")
                result = self.run_shell({}, [(SUBSCRIBE_PATH, funcs)], """
PATH="$DIR:$PATH"
SUB_MODE=1
SUB_KEEP_INFO_NODE=0
sub_try_parse_uri_lines_with_tool "$DIR/source.yaml" "$DIR/rows" review yaml_import full
# Store the actual parser output in the fixture DBus with assigned node IDs.
test "$(jq -sr 'map(.name) | join(",")' "$DIR/rows")" = Exit,Relay
dbus set "fss_node_order=1,2"
for id in 1 2; do
    row="$(sed -n "${id}p" "$DIR/rows" | jq -c --arg id "$id" '. + {_id:$id, _schema:2}')"
    dbus set "fss_node_$id=$(fss_b64_encode "$row")"
done
sub_run_reference_postwrite_steps() { :; }
sub_run_cache_postwrite_steps() { :; }
sub_after_nodes_written "$DIR/rows"
fss_chain_resolve_node_hops 1 | paste -sd, -
""")
                self.assertEqual(result.splitlines()[-1], "1,2")

    def test_failover_stage_rechecks_loaded_backup_after_binding_changes(self):
        nodes = {"2": {"type": "4", "name": "Backup"},
                 "3": {"type": "5", "name": "Relay"}, "4": {"type": "5", "name": "Front"}}
        config = {"outbounds": [{"tag": f"proxy{node_id}", "protocol": "trojan"} for node_id in nodes]}
        (self.work / "live.json").write_text(json.dumps(config))
        functions = ["hot_switch_default_node", "hot_collect_missing_chain_nodes",
                     "hot_ensure_single_target_loaded", "hot_ensure_targets_loaded", "hot_ensure_state_dir",
                     "hot_node_needs_helper", "hot_has_per_rule_ipv6"]
        self.run_shell(nodes, [(HOT_RELOAD_PATH, functions),
                               (SHUNT_PATH, ["fss_shunt_target_is_direct", "fss_shunt_target_is_reject"])], """
HOT_STATE_DIR="$DIR"
HOT_NEED_DNS_RELOAD_FILE="$DIR/dns-flag"
XRAY_RUNTIME_CONF="$DIR/live.json"
hot_require_ready() { :; }
hot_log() { :; }
hot_replace_default_routes() { echo "$1" >> "$DIR/route-calls"; }
fss_shunt_get_effective_default_spec() { echo "$1"; }
fss_shunt_target_outbound_tag() { echo "proxy$1"; }
bind_node() {
    row="$(fss_v2_get_node_json_by_id "$1" | jq -c --arg next "$2" '._dialer_proxy = $next')"
    dbus set "fss_node_$1=$(fss_b64_encode "$row")"
}
set_loaded_dialer() {
    jq --arg tag "proxy$1" --arg next "proxy$2" \
        '(.outbounds[] | select(.tag == $tag)).streamSettings.sockopt.dialerProxy = $next' \
        "$XRAY_RUNTIME_CONF" > "$DIR/rebuilt"
    mv "$DIR/rebuilt" "$XRAY_RUNTIME_CONF"
}
expect_switch() {
    : > "$DIR/route-calls"
    hot_switch_default_node 2 stage || exit 1
    test "$(cat "$DIR/route-calls")" = proxy2 || exit 1
}
expect_rebuild() {
    : > "$DIR/route-calls"
    cp "$XRAY_RUNTIME_CONF" "$DIR/before"
    if hot_switch_default_node 2 stage; then exit 1; fi
    test ! -s "$DIR/route-calls" && cmp -s "$DIR/before" "$XRAY_RUNTIME_CONF" || exit 1
}
expect_switch
bind_node 2 3
expect_rebuild
# A rule refresh targeting the same preloaded node must also decline reuse.
HOT_NEXT_FILE="$DIR/next"
echo 'rule1|2|||||' > "$HOT_NEXT_FILE"
if hot_ensure_targets_loaded; then exit 1; fi
set_loaded_dialer 2 3
expect_switch
# Matching the reference alone is insufficient when the actual relay is absent.
cp "$XRAY_RUNTIME_CONF" "$DIR/complete"
jq 'del(.outbounds[] | select(.tag == "proxy3"))' "$DIR/complete" > "$XRAY_RUNTIME_CONF"
expect_rebuild
mv "$DIR/complete" "$XRAY_RUNTIME_CONF"
bind_node 3 4
expect_rebuild
set_loaded_dialer 3 4
expect_switch
bind_node 2 4
expect_rebuild
bind_node 2 ""
expect_rebuild
bind_node 2 99
expect_rebuild
""")

    def test_upgrade_invalidates_legacy_schema2_parsed_subscription_cache(self):
        cache_dir = self.work / "parsed_cache"
        cache_dir.mkdir()
        sub_hash = "abcd1234"
        (cache_dir / f"sub_{sub_hash}.txt").write_text('{"name":"Exit","type":"4"}\n')
        (cache_dir / f"sub_{sub_hash}.meta").write_text(
            "schema_version=2\n"
            "exclude_keywords=\n"
            "include_keywords=\n"
            "sub_mode=2\n"
            "sub_ai=0\n"
            "keep_info_node=0\n"
            "hy2_up=\n"
            "hy2_dl=\n"
            "hy2_tfo_switch=0\n"
            "hy2_cg_opt=0\n"
            "airport_map_sig=sig1\n"
            "has_ai_sensitive=0\n"
            "has_hy2_sensitive=0\n"
        )
        schema_line = [
            line for line in SUBSCRIBE_PATH.read_text(encoding="utf-8").splitlines()
            if line.startswith("SUB_PARSED_CACHE_META_SCHEMA=")
        ][0]
        self.assertGreater(int(schema_line.split("=")[1].strip('"')), 3)
        self.run_shell({}, [(SUBSCRIBE_PATH, [
            "sub_get_parsed_cache_file",
            "sub_get_parsed_cache_meta_file",
            "sub_parsed_cache_meta_matches",
            "sub_restore_from_parsed_cache",
        ])], f"""
SUB_PARSED_CACHE_DIR="{cache_dir}"
{schema_line}
KEY_WORDS_1_RAW=""
KEY_WORDS_2_RAW=""
SUB_MODE="2"
SUB_AI="0"
SUB_KEEP_INFO_NODE="0"
HY2_UP_SPEED=""
HY2_DL_SPEED=""
HY2_TFO_SWITCH="0"
HY2_CG_OPT="0"
sub_get_effective_sub_ai() {{ echo "0"; }}
sub_get_effective_hy2_context() {{ printf '\\n\\n0\\n0\\n'; }}
sub_get_airport_mapping_signature() {{ echo "sig1"; }}
# Both the pre-chain cache and v3 records missing quoted or indented bindings must reparse.
for legacy in 2 3; do
    sed "s/^schema_version=.*/schema_version=$legacy/" "{cache_dir}/sub_{sub_hash}.meta" > "$DIR/meta"
    mv "$DIR/meta" "{cache_dir}/sub_{sub_hash}.meta"
    if sub_parsed_cache_meta_matches "{sub_hash}"; then exit 1; fi
    if sub_restore_from_parsed_cache "{sub_hash}" "abcd" "1" "clash-yaml" ""; then exit 1; fi
done
sed "s/^schema_version=.*/schema_version=$SUB_PARSED_CACHE_META_SCHEMA/" "{cache_dir}/sub_{sub_hash}.meta" > "$DIR/meta"
mv "$DIR/meta" "{cache_dir}/sub_{sub_hash}.meta"
sub_parsed_cache_meta_matches "{sub_hash}"
""")

    def test_clash_bare_dash_with_4_space_and_1_space_field_indent_preserves_dialer_proxy(self):
        yaml_file = self.work / "indent_bare.yaml"
        yaml_file.write_text(
            "proxies:\n"
            "  -\n"
            "      name: \"Indent4Exit\"\n"
            "      type: vless\n"
            "      server: jp.example.com\n"
            "      port: 443\n"
            "      dialer-proxy: \"Relay\"\n"
            "  -\n"
            "   name: \"Indent1Exit\"\n"
            "   type: vless\n"
            "   server: us.example.com\n"
            "   port: 443\n"
            "   dialer-proxy: \"Relay\"\n"
            "  - {name: \"Relay\", type: trojan, server: hk.example.com, port: 443, password: pw}\n",
            encoding="utf-8",
        )
        norm_file = self.work / "indent_norm.yaml"
        parsed_file = self.work / "indent_parsed.jsonl"
        parsed_file.write_text("\n".join([
            json.dumps({"name": "Indent4Exit", "type": "4"}),
            json.dumps({"name": "Indent1Exit", "type": "4"}),
            json.dumps({"name": "Relay", "type": "5"}),
        ]) + "\n", encoding="utf-8")
        out = self.run_shell({}, [(SUBSCRIBE_PATH, [
            "sub_normalize_clash_yaml_bare_dash_items",
            "sub_extract_clash_dialer_proxy_map",
            "sub_annotate_parsed_nodes_with_clash_dialer",
        ])], f"""
sub_normalize_clash_yaml_bare_dash_items "{yaml_file}" "{norm_file}"
sub_extract_clash_dialer_proxy_map "{norm_file}" "$DIR/map"
cat "$DIR/map"
sub_annotate_parsed_nodes_with_clash_dialer "{norm_file}" "{parsed_file}"
""")
        norm_text = norm_file.read_text(encoding="utf-8")
        self.assertIn('  -   name: "Indent4Exit"\n', norm_text)
        self.assertIn('  - name: "Indent1Exit"\n', norm_text)
        self.assertIn('    dialer-proxy: "Relay"\n', norm_text)
        self.assertEqual(out.splitlines(), [
            "Indent4Exit\tRelay\tproxy",
            "Indent1Exit\tRelay\tproxy",
        ])
        rows = {r["name"]: r for r in (json.loads(l) for l in parsed_file.read_text().splitlines() if l.strip())}
        self.assertEqual(rows["Indent4Exit"]["_clash_dialer_proxy_raw"], "Relay")
        self.assertEqual(rows["Indent4Exit"]["_dialer_proxy_unresolved"], "1")
        self.assertEqual(rows["Indent1Exit"]["_clash_dialer_proxy_raw"], "Relay")
        self.assertEqual(rows["Indent1Exit"]["_dialer_proxy_unresolved"], "1")

    def test_clash_yaml_with_utf8_bom_preserves_dialer_proxy_and_bare_dash(self):
        yaml_flow = self.work / "bom_flow.yaml"
        yaml_flow.write_bytes(
            b"\xef\xbb\xbf"
            + (
                "proxies:\n"
                "  - {name: \"中转香港\", type: trojan, server: hk.example.com, port: 443, password: pw}\n"
                "  - {name: \"落地日本\", type: vless, server: jp.example.com, port: 443, dialer-proxy: \"中转香港\"}\n"
            ).encode("utf-8")
        )
        yaml_bare = self.work / "bom_bare.yaml"
        yaml_bare.write_bytes(
            b"\xef\xbb\xbf"
            + (
                "proxies:\n"
                "  -\n"
                "      name: \"BOMBareExit\"\n"
                "      type: vless\n"
                "      server: jp.example.com\n"
                "      port: 443\n"
                "      dialer-proxy: \"Relay\"\n"
            ).encode("utf-8")
        )
        norm_bare = self.work / "bom_bare_norm.yaml"
        out = self.run_shell({}, [(SUBSCRIBE_PATH, [
            "sub_normalize_clash_yaml_bare_dash_items",
            "sub_extract_clash_dialer_proxy_map",
        ])], f"""
sub_extract_clash_dialer_proxy_map "{yaml_flow}" "$DIR/map_flow"
cat "$DIR/map_flow"
sub_normalize_clash_yaml_bare_dash_items "{yaml_bare}" "{norm_bare}"
sub_extract_clash_dialer_proxy_map "{norm_bare}" "$DIR/map_bare"
cat "$DIR/map_bare"
""")
        self.assertEqual(out.splitlines(), [
            "落地日本\t中转香港\tproxy",
            "BOMBareExit\tRelay\tproxy",
        ])

    def test_web_ui_keeps_dialer_row_visible_for_non_xray_node_with_unresolved_binding(self):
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
const code = ['getFieldValue', 'getFieldChecked', 'getNodeCtx'].map(extractFn).join('\n');
const fields = { ss_node_table_dialer_proxy: { value: '__unresolved__', checked: false } };
const ctx = vm.createContext({
    save_flag: 'anytls',
    E: id => fields[id] || { value: '', checked: false },
    should_show_xray_flow: () => false,
    get_node_table_xray_protocol: () => 'vless',
});
vm.runInContext(code, ctx);
assert.equal(ctx.getNodeCtx().chain_proxy_on, true);
fields.ss_node_table_dialer_proxy.value = '';
assert.equal(ctx.getNodeCtx().chain_proxy_on, false);
"""
        res = subprocess.run(["node", "-e", js_check, str(WEB_ASP_PATH)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)

    def test_shunt_per_rule_and_fallback_branch_dialer_overrides(self):
        nodes = {
            "1": {"type": "4", "name": "RelayA", "_dialer_proxy": "4"},
            "2": {"type": "4", "name": "Landing", "_dialer_proxy": "5"},
            "3": {"type": "4", "name": "RelayB"},
            "4": {"type": "4", "name": "RelayA_Upstream"},
            "5": {"type": "4", "name": "NodeDefaultRelay"},
        }
        shunt_fns = [
            "fss_shunt_resolve_dialer_override",
            "fss_shunt_spec_make",
            "fss_shunt_spec_node_id",
            "fss_shunt_spec_dialer",
            "fss_shunt_spec_file_key",
            "fss_shunt_target_is_direct",
            "fss_shunt_target_is_reject",
            "fss_shunt_target_is_special",
            "fss_shunt_target_is_proxy_node",
            "fss_shunt_target_outbound_tag",
            "fss_shunt_get_effective_default_spec",
            "fss_shunt_prepare_runtime",
            "fss_shunt_emit_extra_outbounds_file",
            "fss_shunt_emit_outbounds_json",
            "fss_shunt_json_array_from_file",
            "fss_shunt_emit_routing_rule_line",
            "fss_shunt_make_rule_tag",
            "fss_shunt_inherited_ipv6_tag",
            "fss_shunt_emit_routing_rules_json",
            "fss_shunt_postprocess_chain_outbounds",
            "fss_shunt_try_prepare_webtest_outbounds",
            "fss_shunt_prune_runtime_targets_by_cache",
            "fss_shunt_prepare_target_chains",
            "fss_shunt_prepare_outbound_cache",
        ]
        result = self.run_shell(nodes, [(SHUNT_PATH, shunt_fns)], r"""
ss_basic_mode=7
ss_basic_proxy_ipv6=0
ss_basic_shunt_default_node=2
ss_basic_shunt_default_dialer_node=3
FSS_FAILOVER_TARGET_NODE=2
FSS_SHUNT_DIRECT_TARGET=DIRECT
FSS_SHUNT_REJECT_TARGET=REJECT
FSS_SHUNT_DEFAULT_DIALER_NODE_DBUS_KEY=ss_basic_shunt_default_dialer_node
FSS_SHUNT_DEFAULT_DIALER_NODE_IDENTITY_DBUS_KEY=ss_basic_shunt_default_dialer_node_identity
FSS_SHUNT_MAX_RULES=16
FSS_SHUNT_MAX_TARGETS=8
FSS_SHUNT_RUNTIME_DIR=$DIR/runtime
FSS_SHUNT_RUNTIME_RULE_DIR=$DIR/runtime/rules
FSS_SHUNT_RUNTIME_ACTIVE_FILE=$DIR/runtime/active_rules.tsv
FSS_SHUNT_RUNTIME_TARGET_FILE=$DIR/runtime/target_nodes.txt
FSS_SHUNT_RUNTIME_CHAIN_DEP_FILE=$DIR/runtime/chain_deps.txt
FSS_SHUNT_RUNTIME_IPV6_FILE=$DIR/runtime/ipv6_rules.tsv
FSS_SHUNT_RUNTIME_PROXY_FILE=$DIR/runtime/proxy.txt
FSS_SHUNT_RUNTIME_OUTBOUND_DIR=$DIR/runtime/outbounds
FSS_WEBTEST_CACHE_NODE_DIR=$DIR/cache/nodes
mkdir -p "$FSS_WEBTEST_CACHE_NODE_DIR" "$FSS_SHUNT_RUNTIME_DIR"
for nid in 1 2 3 4 5; do
    printf '{"tag":"proxy%s","protocol":"vless","settings":{"vnext":[{"address":"203.0.113.%s","port":443}]}}\n' "$nid" "$nid" > "$FSS_WEBTEST_CACHE_NODE_DIR/${nid}_outbounds.json"
done
fss_shunt_mode_selected() { return 0; }
fss_shunt_rules_enabled() { return 0; }
fss_shunt_runtime_key() { echo k1; }
fss_shunt_runtime_is_fresh() { return 1; }
fss_shunt_cleanup_runtime() { rm -rf "$FSS_SHUNT_RUNTIME_RULE_DIR" "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR"; }
fss_shunt_write_rules_mirror() { :; }
fss_shunt_write_runtime_meta() { :; }
fss_shunt_log() { :; }
fss_shunt_node_supported() { fss_node_exists "$1"; }
fss_shunt_get_effective_default_target() { echo 2; }
fss_shunt_get_webrtc_proxy_target() { :; }
fss_shunt_get_ipv6_proxy_target() { :; }
fss_shunt_needs_ipv6_inbound() { return 1; }
fss_shunt_ipv6_override_proxy_rules() { return 1; }
fss_shunt_rule_backend() { echo list; }
fss_shunt_try_prepare_node_tool_runtime_artifacts() { return 1; }
fss_refresh_node_json_cache() { return 0; }
fss_shunt_need_webtest_cache_rebuild() { return 1; }
fss_shunt_link_webtest_cache_outbounds() {
    mkdir -p "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR"
    while IFS= read -r nid; do
        [ -n "$nid" ] || continue
        ln -sf "$FSS_WEBTEST_CACHE_NODE_DIR/${nid}_outbounds.json" "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR/${nid}_outbounds.json"
    done < "$1"
}
fss_shunt_rules_json() {
    cat <<'JSON'
[
  {"id":"r_ai","enabled":"1","source":"builtin","preset":"openai","target_node_id":"2","dialer_node_id":"1"},
  {"id":"r_nf","enabled":"1","source":"builtin","preset":"netflix","target_node_id":"2","dialer_node_id":"3"},
  {"id":"r_yt","enabled":"1","source":"builtin","preset":"youtube","target_node_id":"2","dialer_node_id":"NONE"},
  {"id":"r_gh","enabled":"1","source":"builtin","preset":"github","target_node_id":"2","dialer_node_id":""}
]
JSON
}
fss_shunt_materialize_rule_domains() {
    printf 'domain:%s.example\n' "$2" > "$4"
    echo 1
}

fss_shunt_prepare_runtime
fss_shunt_prepare_outbound_cache 1
printf '{\n"outbounds": [\n' > "$DIR/out.json"
fss_shunt_emit_outbounds_json 1 >> "$DIR/out.json"
printf '\n],\n"rules": [\n' >> "$DIR/out.json"
fss_shunt_emit_routing_rules_json >> "$DIR/out.json"
printf ',\n{"type":"field","ruleTag":"fss_default","outboundTag":"%s"}\n' "$(fss_shunt_target_outbound_tag "$(fss_shunt_get_effective_default_spec)")" >> "$DIR/out.json"
printf ']\n}\n' >> "$DIR/out.json"

# Cached base symlink target must remain untouched (no dialerProxy written into cache)
! grep -q dialerProxy "$FSS_WEBTEST_CACHE_NODE_DIR/2_outbounds.json"
cat "$DIR/out.json"
""")
        data = json.loads(result)
        obs_by_tag = {}
        for ob in data["outbounds"]:
            tag = ob["tag"]
            self.assertNotIn(tag, obs_by_tag, f"Duplicate outbound tag emitted: {tag}")
            obs_by_tag[tag] = ob

        # Verify every branch variant outbound has the exact expected dialerProxy
        self.assertEqual(obs_by_tag["proxy2_d1"]["streamSettings"]["sockopt"]["dialerProxy"], "proxy1")
        self.assertEqual(obs_by_tag["proxy1"]["streamSettings"]["sockopt"]["dialerProxy"], "proxy4")
        self.assertNotIn("dialerProxy", obs_by_tag["proxy4"].get("streamSettings", {}).get("sockopt", {}))
        self.assertEqual(obs_by_tag["proxy2_d3"]["streamSettings"]["sockopt"]["dialerProxy"], "proxy3")
        self.assertNotIn("dialerProxy", obs_by_tag["proxy3"].get("streamSettings", {}).get("sockopt", {}))
        self.assertNotIn("dialerProxy", obs_by_tag["proxy2_d0"].get("streamSettings", {}).get("sockopt", {}))
        self.assertEqual(obs_by_tag["proxy2"]["streamSettings"]["sockopt"]["dialerProxy"], "proxy5")
        self.assertIn("proxy5", obs_by_tag)

        # Verify each routing rule and fallback points to its exact branch outbound tag
        rules_by_tag = {r["ruleTag"]: r["outboundTag"] for r in data["rules"]}
        self.assertEqual(rules_by_tag["fss_r_ai_domain"], "proxy2_d1")
        self.assertEqual(rules_by_tag["fss_r_nf_domain"], "proxy2_d3")
        self.assertEqual(rules_by_tag["fss_r_yt_domain"], "proxy2_d0")
        self.assertEqual(rules_by_tag["fss_r_gh_domain"], "proxy2")
        self.assertEqual(rules_by_tag["fss_default"], "proxy2_d3")

    def test_shunt_branch_dialer_fail_closed_and_clone_only_base_cleanup(self):
        nodes = {
            "1": {"type": "4", "name": "Relay1"},
            "2": {"type": "4", "name": "LandingBrokenDefault", "_dialer_proxy_unresolved": "1", "_dialer_proxy_name": "Gone"},
            "3": {"type": "4", "name": "CycleRelay", "_dialer_proxy": "2"},
        }
        shunt_fns = [
            "fss_shunt_resolve_dialer_override",
            "fss_shunt_spec_make",
            "fss_shunt_spec_node_id",
            "fss_shunt_spec_dialer",
            "fss_shunt_spec_file_key",
            "fss_shunt_target_is_direct",
            "fss_shunt_target_is_reject",
            "fss_shunt_target_is_special",
            "fss_shunt_target_is_proxy_node",
            "fss_shunt_target_outbound_tag",
            "fss_shunt_get_effective_default_spec",
            "fss_shunt_get_webrtc_proxy_target",
            "fss_shunt_prepare_runtime",
            "fss_shunt_postprocess_chain_outbounds",
            "fss_shunt_try_prepare_webtest_outbounds",
            "fss_shunt_prepare_target_chains",
        ]
        self.run_shell(nodes, [(SSCONFIG_PATH, ["validate_chain_proxy_preflight"]), (SHUNT_PATH, shunt_fns)], r"""
ss_basic_mode=7
ssconf_basic_node=1
ss_basic_proxy_ipv6=0
FSS_SHUNT_DIRECT_TARGET=DIRECT
FSS_SHUNT_REJECT_TARGET=REJECT
FSS_SHUNT_DEFAULT_DIALER_NODE_DBUS_KEY=ss_basic_shunt_default_dialer_node
FSS_SHUNT_DEFAULT_DIALER_NODE_IDENTITY_DBUS_KEY=ss_basic_shunt_default_dialer_node_identity
FSS_SHUNT_MAX_RULES=16
FSS_SHUNT_MAX_TARGETS=8
FSS_SHUNT_RUNTIME_DIR=$DIR/runtime
FSS_SHUNT_RUNTIME_RULE_DIR=$DIR/runtime/rules
FSS_SHUNT_RUNTIME_ACTIVE_FILE=$DIR/runtime/active_rules.tsv
FSS_SHUNT_RUNTIME_TARGET_FILE=$DIR/runtime/target_nodes.txt
FSS_SHUNT_RUNTIME_CHAIN_DEP_FILE=$DIR/runtime/chain_deps.txt
FSS_SHUNT_RUNTIME_OUTBOUND_DIR=$DIR/runtime/outbounds
FSS_WEBTEST_CACHE_NODE_DIR=$DIR/cache/nodes
mkdir -p "$FSS_WEBTEST_CACHE_NODE_DIR" "$FSS_SHUNT_RUNTIME_DIR"
for nid in 1 2 3; do
    printf '{"tag":"proxy%s","protocol":"vless","settings":{}}\n' "$nid" > "$FSS_WEBTEST_CACHE_NODE_DIR/${nid}_outbounds.json"
done
fss_require_shunt_lib() { :; }
fss_shunt_mode_selected() { return 0; }
fss_shunt_rules_enabled() { return 0; }
fss_shunt_runtime_key() { echo k1; }
fss_shunt_runtime_is_fresh() { return 1; }
fss_shunt_cleanup_runtime() { :; }
fss_shunt_write_rules_mirror() { :; }
fss_shunt_write_runtime_meta() { :; }
fss_shunt_log() { :; }
fss_shunt_node_supported() { fss_node_exists "$1"; }
fss_shunt_get_effective_default_target() { echo DIRECT; }
fss_shunt_materialize_rule_domains() { echo 1; }
fss_shunt_try_prepare_node_tool_runtime_artifacts() { return 1; }
fss_refresh_node_json_cache() { return 0; }
fss_shunt_need_webtest_cache_rebuild() { return 1; }
fss_shunt_link_webtest_cache_outbounds() {
    mkdir -p "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR"
    while IFS= read -r nid; do
        [ -n "$nid" ] || continue
        ln -sf "$FSS_WEBTEST_CACHE_NODE_DIR/${nid}_outbounds.json" "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR/${nid}_outbounds.json"
    done < "$1"
}

# Case A: Missing branch dialer must fail preflight (Fail-Closed)
fss_shunt_rules_json() { printf '[{"id":"r1","enabled":"1","target_node_id":"2","dialer_node_id":"99"}]'; }
if validate_chain_proxy_preflight; then exit 1; fi

# Case B: Cross-branch cycle (branch sets 2->3, node 3 has _dialer_proxy=2) must fail preflight
fss_shunt_rules_json() { printf '[{"id":"r1","enabled":"1","target_node_id":"2","dialer_node_id":"3"}]'; }
if validate_chain_proxy_preflight; then exit 1; fi

# Case C: Node 2 has broken default dialer, but branch explicitly overrides to valid node 1 -> succeeds
# AND clone-only plain 2_outbounds.json is removed because plain proxy2 is never used!
fss_shunt_rules_json() { printf '[{"id":"r1","enabled":"1","target_node_id":"2","dialer_node_id":"1"}]'; }
validate_chain_proxy_preflight
printf '1\n2:1\n' > "$DIR/targets.txt"
fss_shunt_prepare_target_chains "$DIR/targets.txt"
test -s "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR/2_d1_outbounds.json"
test -s "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR/1_outbounds.json"
test ! -e "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR/2_outbounds.json"
jq -e '.tag == "proxy2_d1" and .streamSettings.sockopt.dialerProxy == "proxy1"' "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR/2_d1_outbounds.json" >/dev/null
""")

    def test_shunt_hot_reload_injects_branch_dialer_variant_in_topological_order(self):
        nodes = {
            "1": {"type": "4", "name": "Base"},
            "2": {"type": "4", "name": "Landing"},
            "3": {"type": "4", "name": "RelayMid", "_dialer_proxy": "4"},
            "4": {"type": "4", "name": "RelayEdge"},
        }
        shunt_fns = [
            "fss_shunt_spec_file_key",
            "fss_shunt_target_is_direct",
            "fss_shunt_target_is_reject",
            "fss_shunt_target_outbound_tag",
            "fss_shunt_postprocess_chain_outbounds",
            "fss_shunt_try_prepare_webtest_outbounds",
        ]
        hot_fns = [
            "hot_runtime_target_tag",
            "hot_node_needs_helper",
            "hot_bypass_new_outbound_server",
            "hot_add_outbound_from_file",
            "hot_append_outbound_to_runtime_conf",
            "hot_collect_missing_chain_nodes",
            "hot_ensure_targets_loaded",
        ]
        result = self.run_shell(nodes, [(SHUNT_PATH, shunt_fns), (HOT_RELOAD_PATH, hot_fns)], r"""
HOT_STATE_DIR=$DIR/hot
XRAY_RUNTIME_CONF=$DIR/xray.json
XRAY_BIN=$DIR/fake_xray
XRAY_API_SERVER=127.0.0.1:10085
FSS_SHUNT_RUNTIME_OUTBOUND_DIR=$DIR/outbounds
FSS_WEBTEST_CACHE_NODE_DIR=$DIR/cache/nodes
FSS_SHUNT_RUNTIME_ARTIFACT_DIR=$DIR/artifacts
FSS_WEBTEST_CACHE_DIR=$DIR/cache
HOT_NEXT_FILE=$HOT_STATE_DIR/next.tsv
mkdir -p "$HOT_STATE_DIR" "$FSS_WEBTEST_CACHE_NODE_DIR"
printf '{"outbounds":[{"tag":"proxy1","protocol":"vless","settings":{}}]}\n' > "$XRAY_RUNTIME_CONF"
for nid in 1 2 3 4; do
    printf '{"tag":"proxy%s","protocol":"vless","settings":{"vnext":[{"address":"127.0.0.1","port":443}]}}\n' "$nid" > "$FSS_WEBTEST_CACHE_NODE_DIR/${nid}_outbounds.json"
done
cat > "$XRAY_BIN" <<'EOF'
#!/bin/sh
if [ "$1" = "api" ] && [ "$2" = "ado" ]; then
    jq -r '.outbounds[0].tag + "|" + (.outbounds[0].streamSettings.sockopt.dialerProxy // "")' "$4" >> "$ADO_LOG"
    exit 0
fi
exit 1
EOF
chmod +x "$XRAY_BIN"
export ADO_LOG=$DIR/ado.log
: > "$ADO_LOG"
hot_log() { :; }
fss_shunt_log() { :; }
fss_shunt_try_prepare_node_tool_runtime_artifacts() { return 1; }
fss_refresh_node_json_cache() { return 0; }
fss_shunt_need_webtest_cache_rebuild() { return 1; }
fss_shunt_link_webtest_cache_outbounds() {
    mkdir -p "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR"
    while IFS= read -r nid; do
        [ -n "$nid" ] || continue
        ln -sf "$FSS_WEBTEST_CACHE_NODE_DIR/${nid}_outbounds.json" "$FSS_SHUNT_RUNTIME_OUTBOUND_DIR/${nid}_outbounds.json"
    done < "$1"
}
printf 'fss_r1_domain|2:3|/tmp/d.txt||||prepend\n' > "$HOT_NEXT_FILE"
hot_ensure_targets_loaded
cat "$ADO_LOG"
""")
        self.assertEqual(
            result.strip().splitlines(),
            ["proxy4|", "proxy3|proxy4", "proxy2_d3|proxy3"],
        )

    def test_last_shunt_rule_removed_keeps_default_branch_in_hot_state(self):
        output = self.run_shell({}, [(SHUNT_PATH, ["fss_shunt_write_hot_reload_state"])], r"""
FSS_SHUNT_RUNTIME_ACTIVE_FILE="$DIR/active.tsv"
fss_shunt_get_effective_default_spec() { echo '2:3'; }
fss_shunt_rule_backend() { echo list; }
fss_shunt_write_hot_reload_state "$DIR/next"
cat "$DIR/next"
""")
        self.assertEqual(output.strip(), "fss_default|2:3|||||append")

    def test_shunt_subscription_reconcile_updates_and_fails_closed_branch_dialers(self):
        sub_fns = [
            "sub_parse_shunt_rule_fields",
            "sub_apply_shunt_reference_rewrite",
        ]
        result = self.run_shell({}, [(SUBSCRIBE_PATH, sub_fns)], r"""
mkdir -p "$DIR/db"
: > "$DIR/notices.log"
fss_b64_encode() { printf '%s' "$1" | base64 | tr -d '\n'; }
fss_b64_decode() { printf '%s' "$1" | base64 -d 2>/dev/null; }
dbus() {
    cmd="$1"; shift
    case "$cmd" in
    get)
        if [ -f "$DIR/db/$1" ]; then cat "$DIR/db/$1"; fi
        ;;
    set)
        key="${1%%=*}"; val="${1#*=}"
        printf '%s' "$val" > "$DIR/db/$key"
        ;;
    esac
}
echo_date() { :; }
sub_reconcile_chain_dialer_references() { :; }
sub_reference_notice_add() { printf '%s|%s\n' "$1" "$4" >> "$DIR/notices.log"; }
fss_get_node_identity_by_id() {
    case "$1" in
    12) echo "id_landing" ;;
    13) echo "id_relay_ok" ;;
    14) echo "id_default_relay" ;;
    esac
}
sub_resolve_reference_new_id() {
    SUB_REFERENCE_RESOLVED_IDENTITY=""
    case "$2" in
    id_landing) SUB_REFERENCE_RESOLVED_IDENTITY="id_landing"; echo "12"; return 0 ;;
    id_relay_ok) SUB_REFERENCE_RESOLVED_IDENTITY="id_relay_ok"; echo "13"; return 0 ;;
    id_default_relay) SUB_REFERENCE_RESOLVED_IDENTITY="id_default_relay"; echo "14"; return 0 ;;
    *) return 1 ;;
    esac
}

dbus set ss_basic_shunt_default_node="2"
dbus set ss_basic_shunt_default_node_identity="id_landing"
dbus set ss_basic_shunt_default_dialer_node="4"
dbus set ss_basic_shunt_default_dialer_node_identity="id_default_relay"
rules_json='[
  {"id":"r1","target_node_id":"2","target_node_identity":"id_landing","dialer_node_id":"3","dialer_node_identity":"id_relay_ok","ipv6_mode":"node","ipv6_node_id":"2","ipv6_node_identity":"id_landing","ipv6_dialer_node_id":"3","ipv6_dialer_node_identity":"id_relay_ok","remark":"OK"},
  {"id":"r2","target_node_id":"2","target_node_identity":"id_landing","dialer_node_id":"9","dialer_node_identity":"id_relay_gone","remark":"Gone"},
  {"id":"direct","target_node_id":"DIRECT","remark":"tab\tand\nnewline"}
]'
dbus set ss_basic_shunt_rules="$(fss_b64_encode "$rules_json")"

jq() { echo 1 >> "$DIR/jq-calls"; command jq "$@"; }
sub_apply_shunt_reference_rewrite

printf 'JQ_CALLS=%s\n' "$(wc -l < "$DIR/jq-calls")"
printf 'DEFAULT=%s|%s\n' "$(dbus get ss_basic_shunt_default_node)" "$(dbus get ss_basic_shunt_default_dialer_node)"
printf 'RULES=%s\n' "$(fss_b64_decode "$(dbus get ss_basic_shunt_rules)")"
printf 'NOTICES=%s\n' "$(tr '\n' ';' < "$DIR/notices.log")"
""")
        lines = dict(line.split("=", 1) for line in result.strip().splitlines())
        self.assertEqual(lines["DEFAULT"], "12|14")
        # One batch read, at most one update per changed rule, and one final serialization.
        self.assertLessEqual(int(lines["JQ_CALLS"]), 4)
        rules = json.loads(lines["RULES"])
        self.assertEqual(rules[0]["target_node_id"], "12")
        self.assertEqual(rules[0]["dialer_node_id"], "13")
        self.assertEqual(rules[0]["dialer_node_identity"], "id_relay_ok")
        self.assertEqual(rules[0]["ipv6_node_id"], "12")
        self.assertEqual(rules[0]["ipv6_dialer_node_id"], "13")
        self.assertEqual(rules[2], {"id": "direct", "target_node_id": "DIRECT", "remark": "tab\tand\nnewline"})
        # Deleted branch dialer clears numeric ID while preserving identity (Fail-Closed on runtime)
        self.assertEqual(rules[1]["dialer_node_id"], "")
        self.assertEqual(rules[1]["dialer_node_identity"], "id_relay_gone")
        self.assertIn("shunt_rule_dialer|9", lines["NOTICES"])

    def test_web_ui_shunt_branch_dialer_validation_render_and_stats_tag(self):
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
const fns = [
    'is_shunt_direct_target',
    'is_shunt_reject_target',
    'is_shunt_dialer_none',
    'is_shunt_dialer_unresolved',
    'normalize_shunt_dialer_fields',
    'is_node_type_chain_supported',
    'is_node_id_chain_supported',
    'get_node_dialer_raw_meta',
    'validate_chain_dialer_selection',
    'validate_shunt_branch_dialer',
    'get_shunt_dialer_inherit_hint',
    'render_shunt_dialer_select_options',
    'render_shunt_dialer_select',
    'get_shunt_branch_dialer_display',
    'get_shunt_stats_tag',
    'should_touch_shunt_rule_ts',
    'resolve_config_submit_action',
];
const code = fns.map(extractFn).join('\n');
const confs = {
    '1': { type: '4', name: 'Relay1' },
    '2': { type: '4', name: 'Landing', _dialer_proxy: '4' },
    '3': { type: '4', name: 'CycleNode', _dialer_proxy: '2' },
    '4': { type: '4', name: 'DefaultRelay' },
};
const ctx = vm.createContext({
    SHUNT_DIRECT_TARGET: 'DIRECT',
    SHUNT_REJECT_TARGET: 'REJECT',
    SHUNT_DIALER_NONE: 'NONE',
    SHUNT_DIALER_UNRESOLVED: 'UNRESOLVED',
    PARTIAL_RELOAD_KEY_SCOPES: {},
    $: { trim: s => String(s || '').trim() },
    confs,
    db_ss: {
        ss_basic_status: '1',
        ss_basic_mode: '7',
        ss_basic_shunt_rule_ts: '100',
        ss_basic_shunt_default_dialer_node: '',
    },
    E: id => {
        if (id === 'ss_basic_enable') return { checked: true };
        if (id === 'ss_basic_mode') return { value: '7' };
        if (id === 'ss_basic_shunt_hot_reload') return { checked: true };
        return null;
    },
    htmlEscape: s => String(s || ''),
    resolve_node_id: id => confs[String(id)] ? String(id) : '',
    resolve_node_id_by_identity: () => '',
    get_node_identity: id => confs[String(id)] ? ('ident_' + id) : '',
    get_shunt_supported_target_nodes: () => Object.keys(confs).map(id => ({ id, label: confs[id].name })),
});
vm.runInContext(code, ctx);

// A reused numeric slot must not authorize an unrelated identity.
const missing = ctx.normalize_shunt_dialer_fields('1', 'deleted-identity');
assert.equal(missing.unresolved, true);
assert.equal(ctx.validate_shunt_branch_dialer('2', missing.id, missing.identity).ok, false);

// Stats tags for each branch dialer mode
assert.equal(ctx.get_shunt_stats_tag('2', ''), 'proxy2');
assert.equal(ctx.get_shunt_stats_tag('2', '1'), 'proxy2_d1');
assert.equal(ctx.get_shunt_stats_tag('2', 'NONE'), 'proxy2_d0');
assert.equal(ctx.get_shunt_stats_tag('DIRECT', ''), 'direct');

// Validation: valid override, NONE override, self-loop, cross-branch cycle, unresolved
assert.equal(ctx.validate_shunt_branch_dialer('2', '1', '').ok, true);
assert.equal(ctx.validate_shunt_branch_dialer('2', 'NONE', '').ok, true);
assert.equal(ctx.validate_shunt_branch_dialer('2', '2', '').ok, false);
assert.equal(ctx.validate_shunt_branch_dialer('2', '3', '').ok, false);
assert.equal(ctx.validate_shunt_branch_dialer('2', 'UNRESOLVED', '').ok, false);
assert.equal(ctx.validate_shunt_branch_dialer('2', '', 'stale_ident').ok, false);

// Select rendering excludes target node itself and shows inherit hint
const selHtml = ctx.render_shunt_dialer_select('2', '1', 'ident_1', 'shunt_rule_dialer');
assert.match(selHtml, /节点当前：DefaultRelay/);
assert.match(selHtml, /value="NONE"/);
assert.match(selHtml, /value="1" selected/);
assert.doesNotMatch(selHtml, /value="2"/);

// Fallback dialer changes touch rule_ts and trigger start_shunt_hot reload
assert.equal(ctx.should_touch_shunt_rule_ts({ ss_basic_shunt_default_dialer_node: '1' }), true);
assert.equal(ctx.resolve_config_submit_action({ ss_basic_shunt_default_dialer_node: '1', ss_basic_shunt_default_dialer_node_identity: 'ident_1' }), 'start_shunt_hot');
"""
        res = subprocess.run(["node", "-e", js_check, str(WEB_ASP_PATH)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)


if __name__ == "__main__":
    unittest.main()
