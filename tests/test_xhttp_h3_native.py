import base64
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import textwrap
import threading
import unittest
import uuid

try:
    from tests.test_xhttp_h3 import ROOT, shell_function, shell_functions
except ImportError:
    from test_xhttp_h3 import ROOT, shell_function, shell_functions

SUBSCRIBE = ROOT / "fancyss/scripts/ss_node_subscribe.sh"
WEBTEST = ROOT / "fancyss/scripts/ss_webtest.sh"
SHUNT = ROOT / "fancyss/scripts/ss_node_shunt.sh"
COMMON = ROOT / "fancyss/scripts/ss_node_common.sh"
NODE_TOOL = Path(os.environ.get("FSS_TEST_NODE_TOOL", ROOT / "binaries/node-tool/node-tool-v0.1.17-linux-x86_64"))
SUB_TOOL = Path(os.environ.get("FSS_TEST_SUB_TOOL", ROOT / "binaries/sub-tool/sub-tool-v0.1.22-linux-x86_64"))
MAGIC = b"magicv1 "


def native_path(path):
    path = Path(path)
    if os.name == "posix":
        return str(path)
    text = str(path).replace("\\", "/")
    return f"/mnt/{text[0].lower()}{text[2:]}"


def run_native_shell(script, timeout=30):
    with tempfile.TemporaryDirectory() as tmp:
        script_path = Path(tmp) / "case.sh"
        script_path.write_text(script, encoding="utf-8", newline="\n")
        if os.name == "posix":
            command = ["bash", str(script_path)]
        else:
            command = ["wsl", "-d", "Ubuntu", "--exec", "/bin/bash", native_path(script_path)]
        result = subprocess.run(command, capture_output=True, text=True, errors="replace", timeout=timeout)
    if result.returncode != 0:
        raise AssertionError(result.stdout + result.stderr)
    return result


def recv_exact(conn, size):
    data = b""
    while len(data) < size:
        chunk = conn.recv(size - len(data))
        if not chunk:
            raise EOFError
        data += chunk
    return data


def send_frame(conn, body):
    if isinstance(body, str):
        body = body.encode()
    conn.sendall(MAGIC + f"{len(body):07d} ".encode() + body)


class SkipdServer:
    def __init__(self, initial):
        self.data = dict(initial)
        self.path = f"/tmp/fss-h3-{uuid.uuid4().hex}.sock"
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(self.path)
        self.sock.listen()
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.handle, args=(conn,), daemon=True).start()

    def handle(self, conn):
        try:
            while True:
                header = recv_exact(conn, 16)
                size = int(header[8:15])
                parts = recv_exact(conn, size).decode().rstrip("\n").split(" ", 2)
                command = parts[0]
                key = parts[1] if len(parts) > 1 else ""
                value = parts[2] if len(parts) > 2 else ""
                if command == "get":
                    response = f"get {key} {self.data.get(key, 'none')}\n"
                elif command == "list":
                    for item_key in sorted(k for k in self.data if k.startswith(key)):
                        send_frame(conn, f"list {item_key} {self.data[item_key]}\n")
                    response = "__end__\n"
                elif command == "set":
                    self.data[key] = value
                    response = f"set {key} {value}\n"
                elif command == "remove":
                    self.data.pop(key, None)
                    response = f"remove {key}\n"
                else:
                    response = f"{command} {key} {value}\n"
                send_frame(conn, response)
        except (EOFError, ConnectionError, BrokenPipeError):
            pass
        finally:
            conn.close()

    def close(self):
        self.sock.close()
        Path(self.path).unlink(missing_ok=True)


def legacy_node():
    return {
        "ssconf_basic_node": "1",
        "ssconf_basic_name_1": "H3 legacy",
        "ssconf_basic_type_1": "4",
        "ssconf_basic_mode_1": "2",
        "ssconf_basic_server_1": "example.com",
        "ssconf_basic_port_1": "443",
        "ssconf_basic_xray_uuid_1": "11111111-1111-1111-1111-111111111111",
        "ssconf_basic_xray_prot_1": "vless",
        "ssconf_basic_xray_encryption_1": "none",
        "ssconf_basic_xray_network_1": "xhttp",
        "ssconf_basic_xray_xhttp_mode_1": "stream-one",
        "ssconf_basic_xray_network_security_1": "tls",
        "ssconf_basic_xray_network_security_alpn_h3_1": "1",
        "ssconf_basic_xray_network_security_alpn_h2_1": "1",
    }


def dbus_harness(store):
    return f'''
DBUS_STORE={json.dumps(str(store))}
dbus() {{
    local action="$1"
    shift
    case "${{action}}" in
    get)
        awk -F '=' -v k="$1" '$1 == k {{ val = substr($0, length(k) + 2) }} END {{ printf "%s", val }}' "${{DBUS_STORE}}"
        ;;
    set)
        local kv="$1" key="${{1%%=*}}"
        awk -F '=' -v k="${{key}}" '$1 != k' "${{DBUS_STORE}}" > "${{DBUS_STORE}}.tmp"
        printf '%s\n' "${{kv}}" >> "${{DBUS_STORE}}.tmp"
        mv -f "${{DBUS_STORE}}.tmp" "${{DBUS_STORE}}"
        ;;
    list)
        awk -v p="$1" 'index($0, p) == 1' "${{DBUS_STORE}}"
        ;;
    remove)
        awk -F '=' -v k="$1" '$1 != k' "${{DBUS_STORE}}" > "${{DBUS_STORE}}.tmp"
        mv -f "${{DBUS_STORE}}.tmp" "${{DBUS_STORE}}"
        ;;
    export)
        awk -v p="$1" 'index($0, p) == 1 {{ print "export " $0 }}' "${{DBUS_STORE}}"
        ;;
    esac
}}
'''


class XhttpH3NativeBoundaryTests(unittest.TestCase):
    def test_old_cache_schema_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = SUBSCRIBE.read_text(encoding="utf-8")
            schema = re.search(r'SUB_PARSED_CACHE_META_SCHEMA="(\d+)"', source).group(1)
            functions = shell_functions(
                SUBSCRIBE,
                "sub_get_parsed_cache_meta_file",
                "sub_get_effective_sub_ai",
                "sub_get_effective_hy2_context",
                "sub_get_airport_mapping_signature",
                "sub_parsed_cache_meta_matches",
            )
            meta_dir = root / "cache"
            meta_dir.mkdir()
            (meta_dir / "sub_abcd.meta").write_text(textwrap.dedent(f"""\
                schema_version=6
                filter_signature=x
                exclude_keywords=
                include_keywords=
                sub_mode=2
                sub_ai=0
                keep_info_node=0
                hy2_up=
                hy2_dl=
                hy2_tfo_switch=2
                hy2_cg_opt=
                airport_map_sig=none
                has_ai_sensitive=0
                has_hy2_sensitive=0
            """))
            script = functions + textwrap.dedent(f"""
                SUB_PARSED_CACHE_DIR={json.dumps(native_path(meta_dir))}
                SUB_PARSED_CACHE_META_SCHEMA={schema}
                SUB_MODE=2
                KEY_WORDS_1_RAW=
                KEY_WORDS_2_RAW=
                SUB_KEEP_INFO_NODE=0
                SUB_AI=0
                HY2_UP_SPEED=
                HY2_DL_SPEED=
                HY2_TFO_SWITCH=
                HY2_CG_OPT=
                NODE_TOOL_CONF_FILE={json.dumps(native_path(root / 'missing'))}
                if sub_parsed_cache_meta_matches abcd; then
                    echo OLD_CACHE_ACCEPTED
                    exit 93
                fi
            """)
            run_native_shell(script)

    @unittest.skipUnless(os.name == "posix", "native cache detection requires Linux")
    def test_webtest_and_shunt_bypass_node_tool_for_h3(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_tool = root / "node-tool"
            log = root / "native.log"
            fake_tool.write_text(textwrap.dedent(f"""\
                #!/bin/sh
                printf '%s\n' "$*" >> {native_path(log)}
                exit 0
            """))
            fake_tool.chmod(0o755)
            ids = root / "ids.txt"
            ids.write_text("1\n")
            functions = shell_functions(
                COMMON,
                "fss_pick_jq_bin",
                "fss_mktemp_dir",
                "fss_xhttp_h3_ids",
                "fss_ids_have_xhttp_h3",
                "fss_node_tool_supports_command",
            )
            functions += "\n" + shell_function(WEBTEST, "wt_try_node_tool_webtest_cache")
            functions += "\n" + shell_function(SHUNT, "fss_shunt_try_prepare_node_tool_runtime_artifacts")
            artifact = root / "artifacts/nodes/1_outbounds.json"
            artifact.parent.mkdir(parents=True)
            artifact.write_text("{}")
            blob = base64.b64encode(json.dumps({
                "type": "4",
                "xray_network": "xhttp",
                "xray_network_security": "tls",
                "xray_network_security_alpn_h3": "1",
            }).encode()).decode()
            script = functions + textwrap.dedent(f"""
                FSS_XHTTP_H3_CACHE_FILE={json.dumps(native_path(root / 'h3.ids'))}
                fss_detect_storage_schema() {{ printf 2; }}
                fss_get_node_config_ts() {{ printf 100; }}
                dbus() {{ echo 'fss_node_1={blob}'; }}
                wt_pick_node_tool() {{ printf '%s' {json.dumps(native_path(fake_tool))}; }}
                wt_cache_log() {{ :; }}
                wt_log_node_tool_webtest_summary() {{ :; }}
                fss_pick_node_tool() {{ printf '%s' {json.dumps(native_path(fake_tool))}; }}
                fss_refresh_node_json_cache() {{ return 0; }}
                fss_shunt_runtime_artifact_lock_acquire() {{ return 0; }}
                fss_shunt_runtime_artifact_lock_release() {{ return 0; }}
                fss_shunt_runtime_artifacts_ready_for_ids() {{ return 1; }}
                fss_shunt_state_begin() {{ :; }}
                fss_shunt_state_phase() {{ :; }}
                fss_shunt_state_ready() {{ :; }}
                fss_shunt_state_failed() {{ :; }}
                fss_shunt_start_runtime_artifact_helpers() {{ return 0; }}
                fss_shunt_log() {{ :; }}
                fss_shunt_log_node_tool_runtime_summary() {{ :; }}
                FSS_SHUNT_RUNTIME_ARTIFACT_DIR={json.dumps(native_path(root / 'artifacts'))}
                FSS_SHUNT_RUNTIME_OUTBOUND_DIR={json.dumps(native_path(root / 'outbound'))}
                if wt_try_node_tool_webtest_cache {json.dumps(native_path(ids))}; then
                    echo WEBTEST_NATIVE_USED
                    exit 91
                fi
                if fss_shunt_try_prepare_node_tool_runtime_artifacts {json.dumps(native_path(ids))}; then
                    echo SHUNT_NATIVE_USED
                    exit 92
                fi
                test ! -e {json.dumps(native_path(log))} || {{ echo NATIVE_WAS_CALLED; exit 93; }}
            """)
            run_native_shell(script)

    def test_legacy_h3_detection_uses_single_dbus_list(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ids = root / "ids.txt"
            ids.write_text("1\n2\n")
            functions = shell_function(COMMON, "fss_ids_have_xhttp_h3")
            script = functions + textwrap.dedent(f"""
                fss_detect_storage_schema() {{ printf 1; }}
                dbus() {{
                    printf '%s\n' \
                        'ssconf_basic_xray_network_1=xhttp' \
                        'ssconf_basic_xray_network_security_1=tls' \
                        'ssconf_basic_xray_network_security_alpn_h3_1=1' \
                        'ssconf_basic_xray_network_2=xhttp' \
                        'ssconf_basic_xray_network_security_2=tls' \
                        'ssconf_basic_xray_network_security_alpn_h3_2=0'
                }}
                fss_ids_have_xhttp_h3 {json.dumps(native_path(ids))} || exit 91
                printf '%s\n' 2 > {json.dumps(native_path(root / 'h2.ids'))}
                ! fss_ids_have_xhttp_h3 {json.dumps(native_path(root / 'h2.ids'))} || exit 92
            """)
            run_native_shell(script)

    @unittest.skipUnless(os.name == "posix", "native cache detection requires Linux")
    def test_h3_index_uses_one_bulk_read_per_config_and_ignores_partial_native_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ids = root / "ids.txt"
            ids.write_text("".join(f"{i}\n" for i in range(1, 3201)))
            listing = root / "dbus.txt"
            with listing.open("w") as stream:
                for i in range(1, 3201):
                    node = {
                        "xray_network": "ws" if i == 1 else "xhttp",
                        "xray_network_security": "tls",
                        "xray_network_security_alpn_h3": "1" if i in (1, 3200) else "0",
                    }
                    blob = base64.b64encode(json.dumps(node).encode()).decode()
                    stream.write(f"fss_node_{i}={blob}\n")
            functions = shell_functions(
                COMMON, "fss_pick_jq_bin", "fss_get_node_config_ts", "fss_mktemp_dir",
                "fss_xhttp_h3_ids", "fss_ids_have_xhttp_h3",
            )
            script = functions + textwrap.dedent(f"""
                cd {json.dumps(tmp)} || exit 90
                FSS_XHTTP_H3_CACHE_FILE=$PWD/h3.ids
                FSS_NODE_JSON_CACHE_DIR=$PWD/partial
                FSS_NODE_JSON_CACHE_META_FILE=$PWD/meta
                db_version=100
                fss_detect_storage_schema() {{ printf 2; }}
                dbus() {{
                    case "$*" in
                        "get fss_node_config_ts") echo "$db_version" ;;
                        "list fss_node_") echo list >> calls; cat dbus.txt ;;
                        *) echo unexpected >> calls; return 1 ;;
                    esac
                }}
                fss_ids_have_xhttp_h3 ids.txt || exit 91
                mkdir partial
                echo '{{}}' > partial/1.json
                echo config_ts=123456 > meta
                echo 1 > subset
                ! fss_ids_have_xhttp_h3 subset || exit 92
                echo 3200 > subset
                fss_ids_have_xhttp_h3 subset || exit 93
                test "$(cat calls)" = list || exit 94
                db_version=101
                head -n 3199 dbus.txt > changed && mv changed dbus.txt
                ! fss_ids_have_xhttp_h3 ids.txt || exit 95
                ! fss_ids_have_xhttp_h3 ids.txt || exit 96
                test "$(wc -l < calls)" = 2 || exit 97
                db_version=102
                dbus() {{ [ "$1" = get ] && echo "$db_version"; }}
                fss_ids_have_xhttp_h3 ids.txt || exit 98
                test "$(head -1 h3.ids)" = 101 || exit 99
            """)
            run_native_shell(script)

    def test_subscription_has_no_shell_h3_fallback(self):
        source = SUBSCRIBE.read_text(encoding="utf-8")
        self.assertNotIn("sub_file_has_xhttp_h3", source)
        self.assertNotIn("使用兼容解析器以保留ALPN", source)

    @unittest.skipUnless(os.name == "posix", "native sub-tool requires Linux")
    def test_native_parser_preserves_h3_and_complex_uris(self):
        if not SUB_TOOL.exists():
            self.skipTest("native sub-tool fixture is unavailable")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            simple = (
                "vless://11111111-1111-1111-1111-111111111111@example.com:443"
                "?encryption=none&security=tls&type=xhttp&mode=stream-one&alpn=h3#simple"
            )
            encoded = (
                "vless://11111111-1111-1111-1111-111111111111@example.net:443"
                "?encryption=none&type=xhttp&path=%2Fx%3Fed%3D2560&security=tls&alpn=h3%2Ch2#encoded"
            )
            ipv6 = (
                "vless://11111111-1111-1111-1111-111111111111@[2001:db8::1]:443"
                "?encryption=none&security=tls&type=xhttp&alpn=h3#ipv6"
            )
            filler = [
                f"vless://11111111-1111-1111-1111-111111111111@192.0.2.1:443"
                f"?encryption=none&security=tls&type=xhttp&alpn=h2#H2-{index}"
                for index in range(1601)
            ]
            other = [encoded.replace("type=xhttp", f"type={net}") for net in ("ws", "grpc", "tcp")]
            lines = [simple, encoded, ipv6, *other, *filler]
            input_file = root / "nodes.txt"
            input_file.write_text("\n".join(lines) + "\n")
            output_file = root / "nodes.jsonl"
            result = subprocess.run([
                str(SUB_TOOL), "parse-uri-lines", "--input", str(input_file),
                "--output", str(output_file), "--format", "fancyss",
            ], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            nodes = [json.loads(line) for line in output_file.read_text().splitlines()]
            self.assertEqual(len(nodes), len(lines))
            self.assertEqual(nodes[0]["xray_network_security_alpn_h3"], "1")
            self.assertEqual(nodes[1]["xray_network_security_alpn_h3"], "1")
            self.assertEqual(nodes[1]["xray_network_path"], "/x?ed=2560")
            self.assertNotIn("xray_network_security_alpn_h2", nodes[1])
            self.assertIn(nodes[2]["server"], ("2001:db8::1", "[2001:db8::1]"))
            self.assertEqual(nodes[2]["xray_network_security_alpn_h3"], "1")
            for node in nodes[3:6]:
                self.assertNotIn("xray_network_security_alpn_h3", node)
                self.assertEqual(node["xray_network_security_alpn_h2"], "1")

            base64_file = root / "nodes-base64.txt"
            base64_file.write_text(base64.b64encode((simple + "\n" + encoded + "\n").encode()).decode())
            base64_output = root / "nodes-base64.jsonl"
            result = subprocess.run([
                str(SUB_TOOL), "parse-uri-lines", "--input", str(base64_file),
                "--output", str(base64_output), "--format", "fancyss",
            ], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            imported = [json.loads(line) for line in base64_output.read_text().splitlines()]
            self.assertEqual(len(imported), 2)
            self.assertTrue(all(node["xray_network_security_alpn_h3"] == "1" for node in imported))
            self.assertEqual(imported[0]["xray_xhttp_mode"], "stream-one")

    def test_clash_xhttp_and_vless_import_agree(self):
        if not SUB_TOOL.exists():
            self.skipTest("native sub-tool fixture is unavailable")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            uri = (
                "vless://11111111-1111-4111-8111-111111111111@192.0.2.1:443"
                "?type=xhttp&security=tls&path=%2Ftest&mode=stream-one&alpn=h3&sni=tls.example#demo"
            )
            yaml = textwrap.dedent("""\
                proxies:
                  - name: demo
                    type: vless
                    server: 192.0.2.1
                    port: 443
                    uuid: 11111111-1111-4111-8111-111111111111
                    tls: true
                    servername: tls.example
                    network: xhttp
                    alpn: [h3]
                    xhttp-opts:
                      mode: stream-one
                      path: /test
            """)
            for source in (uri, yaml):
                (root / "input").write_text(source + "\n")
                subprocess.run([str(SUB_TOOL), "parse-uri-lines", "--input", str(root / "input"),
                                "--output", str(root / "nodes"), "--format", "fancyss",
                                "--mode", "2", "--include-raw"], check=True, timeout=10)
                node = json.loads((root / "nodes").read_text())
                self.assertEqual(node["xray_xhttp_mode"], "stream-one")
                self.assertEqual(node["xray_network_security_alpn_h3"], "1")
                self.assertEqual(node["xray_network_security_sni"], "tls.example")
                self.assertEqual(node["xray_network_path"], "/test")
                self.assertEqual(node["mode"], "2")
                (root / "nodes").unlink()

    @unittest.skipUnless(os.name == "posix", "native migration requires a Linux UNIX socket")
    def test_native_migration_falls_back_and_preserves_h3(self):
        if not NODE_TOOL.exists():
            self.skipTest("native node-tool fixture is unavailable")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            legacy = legacy_node()
            store = root / "dbus.store"
            store.write_text("".join(f"{key}={value}\n" for key, value in legacy.items()))
            server = SkipdServer(legacy)
            self.addCleanup(server.close)
            native_log = root / "native.log"
            wrapper = root / "node-tool-wrapper"
            wrapper.write_text(textwrap.dedent(f"""\
                #!/bin/sh
                if [ "$1" = version ]; then
                    exec {native_path(NODE_TOOL)} version
                fi
                printf '%s\n' "$*" >> {native_path(native_log)}
                if [ "$1" = migrate-legacy ]; then
                    exec {native_path(NODE_TOOL)} "$@" --socket {server.path}
                fi
                exec {native_path(NODE_TOOL)} "$@"
            """))
            wrapper.chmod(0o755)
            harness = dbus_harness(store)
            script = harness + f'\nsource "{COMMON}"\n'
            script += textwrap.dedent(f"""
                FSS_NODE_TOOL_PICKED={json.dumps(native_path(wrapper))}
                FSS_NODE_TOOL_TRUST_PICKED=1
                FSS_NODE_MIGRATION_LOCK={json.dumps(native_path(root / 'migration.lock'))}
                FSS_NODE_MIGRATION_DIR={json.dumps(native_path(root))}
                fss_create_migration_snapshot() {{ return 0; }}
                fss_collect_legacy_subscribe_source_meta() {{ : > "$1"; }}
                fss_report_progress() {{ :; }}
                fss_migrate_legacy_nodes 0
                test ! -e {json.dumps(native_path(native_log))} || {{ echo NATIVE_MIGRATION_USED; exit 91; }}
            """)
            run_native_shell(script, timeout=45)
            values = dict(line.split("=", 1) for line in store.read_text().splitlines())
            node = json.loads(base64.b64decode(values["fss_node_1"]))
            self.assertEqual(node["xray_network_security_alpn_h3"], "1")


if __name__ == "__main__":
    unittest.main()
