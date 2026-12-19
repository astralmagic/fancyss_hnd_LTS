#!/usr/bin/env python3
from __future__ import annotations

import base64
import json
import os
import re
import socket
import stat
import subprocess
import tempfile
import threading
import unittest
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SUBSCRIBE_SH = ROOT / "fancyss/scripts/ss_node_subscribe.sh"


def extract_shell_fn(rel_path: str, *names: str) -> str:
    text = (ROOT / rel_path).read_text(encoding="utf-8")
    out = []
    for name in names:
        m = re.search(rf"^{re.escape(name)}\s*\(\)\s*\{{", text, re.M)
        if not m:
            raise AssertionError(f"Function {name} not found in {rel_path}")
        end = text.index("\n}", m.end()) + 2
        out.append(text[m.start():end])
    return "\n\n".join(out) + "\n"


def b64_encode_json(obj: dict) -> str:
    raw = json.dumps(obj, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    return base64.b64encode(raw).decode("ascii")


def b64_decode_json(blob: str) -> dict:
    return json.loads(base64.b64decode(blob.encode("ascii")).decode("utf-8"))


class MockDbusEnv:
    """Reusable mock skipd/dbus CLI recorder with write-count tracking and fault injection."""

    def __init__(self, tmp_dir: str, initial: dict | None = None):
        self.tmp = Path(tmp_dir)
        self.db_path = self.tmp / "mock_dbus.json"
        self.ops_path = self.tmp / "mock_dbus_ops.jsonl"
        self.bin_dir = self.tmp / "bin"
        self.bin_dir.mkdir(exist_ok=True)
        self.db_path.write_text(json.dumps(initial or {}, ensure_ascii=False), encoding="utf-8")
        self.ops_path.write_text("", encoding="utf-8")
        self._install_dbus_shim()

    def _install_dbus_shim(self):
        shim = self.bin_dir / "dbus"
        shim.write_text(
            """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

db_path = Path(os.environ["MOCK_DBUS_DB"])
ops_path = Path(os.environ["MOCK_DBUS_OPS"])
fail_key = os.environ.get("MOCK_DBUS_FAIL_KEY", "")
fail_op = os.environ.get("MOCK_DBUS_FAIL_OP", "set")
fail_once_file = os.environ.get("MOCK_DBUS_FAIL_ONCE_FILE", "")

data = json.loads(db_path.read_text(encoding="utf-8"))
args = sys.argv[1:]
if not args:
    sys.exit(1)

cmd = args[0]

def log_op(op, key, val=None, failed=False):
    rec = {"op": op, "key": key, "failed": failed}
    if val is not None:
        rec["len"] = len(val)
    with ops_path.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(rec, ensure_ascii=False) + "\\n")

def should_fail(op, key):
    if not fail_key or op != fail_op or key != fail_key:
        return False
    if fail_once_file:
        p = Path(fail_once_file)
        if p.exists():
            return False
        p.write_text("triggered\\n", encoding="utf-8")
    return True

if cmd == "get":
    key = args[1] if len(args) > 1 else ""
    if should_fail("get", key):
        log_op("get", key, failed=True)
        sys.exit(1)
    val = data.get(key, "")
    sys.stdout.write(str(val))
    sys.exit(0)
elif cmd == "set":
    spec = args[1] if len(args) > 1 else ""
    if "=" not in spec:
        sys.exit(1)
    key, val = spec.split("=", 1)
    if should_fail("silent_set", key):
        log_op("set", key, val, failed=True)
        sys.exit(0)
    if should_fail("set", key):
        log_op("set", key, val, failed=True)
        sys.exit(1)
    data[key] = val
    db_path.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    log_op("set", key, val)
    sys.exit(0)
elif cmd == "remove":
    key = args[1] if len(args) > 1 else ""
    if should_fail("silent_remove", key):
        log_op("remove", key, failed=True)
        sys.exit(0)
    if should_fail("remove", key):
        log_op("remove", key, failed=True)
        sys.exit(1)
    data.pop(key, None)
    db_path.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    log_op("remove", key)
    sys.exit(0)
elif cmd == "list":
    prefix = args[1] if len(args) > 1 else ""
    if should_fail("list", prefix):
        sys.exit(1)
    for k in sorted(data.keys()):
        if k.startswith(prefix):
            sys.stdout.write(f"{k}={data[k]}\\n")
    sys.exit(0)
else:
    sys.exit(1)
""",
            encoding="utf-8",
        )
        shim.chmod(shim.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    def read_db(self) -> dict:
        return json.loads(self.db_path.read_text(encoding="utf-8"))

    def read_ops(self) -> list[dict]:
        lines = [ln for ln in self.ops_path.read_text(encoding="utf-8").splitlines() if ln.strip()]
        return [json.loads(ln) for ln in lines]

    def reset_ops(self):
        self.ops_path.write_text("", encoding="utf-8")

    def node_write_keys(self) -> list[str]:
        return [
            op["key"]
            for op in self.read_ops()
            if op["op"] == "set" and not op["failed"] and re.fullmatch(r"fss_node_[0-9]+", op["key"])
        ]

    def node_remove_keys(self) -> list[str]:
        return [
            op["key"]
            for op in self.read_ops()
            if op["op"] == "remove" and not op["failed"] and re.fullmatch(r"fss_node_[0-9]+", op["key"])
        ]

    def env(self, extra: dict | None = None) -> dict:
        env = os.environ.copy()
        env["PATH"] = f"{self.bin_dir}:{env.get('PATH', '')}"
        env["MOCK_DBUS_DB"] = str(self.db_path)
        env["MOCK_DBUS_OPS"] = str(self.ops_path)
        if extra:
            env.update(extra)
        return env


def trojan_fixture(port2: str = "443", shuffle_keys: bool = False, include_created: bool = False) -> list[dict]:
    nodes = [
        {
            "_id": "1",
            "name": "Trojan-HK-01",
            "type": "5",
            "mode": "2",
            "server": "hk1.example.com",
            "port": "443",
            "password": "secret-pass-1",
            "sni": "hk1.example.com",
            "group": "AirportA",
            "_source": "subscribe",
            "_source_scope": "profile_1",
            "_profile_id": "1",
        },
        {
            "_id": "2",
            "name": "Trojan-JP-02",
            "type": "5",
            "mode": "2",
            "server": "jp2.example.com",
            "port": port2,
            "password": "secret-pass-2",
            "sni": "jp2.example.com",
            "group": "AirportA",
            "_source": "subscribe",
            "_source_scope": "profile_1",
            "_profile_id": "1",
        },
        {
            "_id": "3",
            "name": "Trojan-SG-03",
            "type": "5",
            "mode": "2",
            "server": "sg3.example.com",
            "port": "443",
            "password": "secret-pass-3",
            "sni": "sg3.example.com",
            "group": "AirportA",
            "_source": "subscribe",
            "_source_scope": "profile_1",
            "_profile_id": "1",
        },
    ]
    if include_created:
        for idx, n in enumerate(nodes, 1):
            n["_created_at"] = 1700000000000 + idx * 1000
    if shuffle_keys:
        nodes = [{k: n[k] for k in reversed(list(n.keys()))} for n in nodes]
    return nodes


def write_jsonl(path: Path, records: list[dict]):
    path.write_text(
        "\n".join(json.dumps(r, separators=(",", ":"), ensure_ascii=False) for r in records) + "\n",
        encoding="utf-8",
    )


def build_harness(node_tool_stub: str = 'pick_node_tool() { return 1; }') -> str:
    fns = extract_shell_fn(
        "fancyss/scripts/ss_node_subscribe.sh",
        "sub_validate_jsonl_file",
        "sub_schema2_snapshot",
        "sub_prepare_schema2_raw_jsonl",
        "sub_prepare_schema2_export_jsonl",
        "sub_file_has_identity_fields",
        "sub_prepare_identity_view_file",
        "sub_apply_existing_ids_by_identity",
        "json2skipd",
        "sub_file_has_complete_numeric_ids",
        "sub_schema2_stage",
        "sub_schema2_install",
        "sub_schema2_commit",
        "sub_schema2_stage_ref",
        "sub_schema2_prepare",
        "sub_schema2_fallback",
        "sub_find_node_id_in_file",
        "sub_find_node_id_by_identity_in_file",
        "sub_rollback_schema2_writes",
        "sub_write_nodes_schema2",
        "sub_append_nodes_schema2",
        "sub_sync_single_source_schema2",
        "sub_try_sync_single_source_fast_path",
    )
    return (
        """
echo_date() { :; }
fss_now_ts_ms() { echo "${MOCK_NOW_TS:-1760000000000}"; }
fss_b64_decode() { printf '%s' "$1" | base64 -d 2>/dev/null || printf '%s' "$1" | base64 -D 2>/dev/null; }
fss_clear_webtest_cache_node() { printf 'clear_node:%s\\n' "$1" >> "${MOCK_SIDE_EFFECTS}"; }
fss_clear_webtest_runtime_results() { printf 'clear_runtime\\n' >> "${MOCK_SIDE_EFFECTS}"; }
fss_set_storage_schema_cache() { :; }
fss_mark_native_schema2_storage() { :; }
fss_touch_node_catalog_ts() { printf 'touch_catalog\\n' >> "${MOCK_SIDE_EFFECTS}"; }
fss_touch_node_config_ts() { printf 'touch_config\\n' >> "${MOCK_SIDE_EFFECTS}"; }
run() { "$@"; }
sub_schedule_background_sync() { echo scheduled; }
sub_refresh_node_state() { :; }
"""
        + node_tool_stub
        + "\n"
        + fns
    )


class SubWriteSchema2ShellFallbackTests(unittest.TestCase):
    def test_subscribe_script_shell_syntax(self):
        res = subprocess.run(["sh", "-n", str(SUBSCRIBE_SH)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)

    def _run_write(
        self,
        db: MockDbusEnv,
        input_file: Path,
        before_export: Path,
        side_effects: Path,
        node_tool_stub: str = "pick_node_tool() { return 1; }",
        extra_env: dict | None = None,
    ) -> subprocess.CompletedProcess:
        export_tmp = db.tmp / "export_current.jsonl"
        script = build_harness(node_tool_stub) + f"""
SUB_STORAGE_SCHEMA=2
SCHEMA2_BEFORE_EXPORT_JSONL="{before_export}"
SCHEMA2_EXPORT_JSONL="{export_tmp}"
MOCK_SIDE_EFFECTS="{side_effects}"
sub_write_nodes_schema2 "{input_file}"
"""
        return subprocess.run(["sh", "-c", script], env=db.env(extra_env), capture_output=True, text=True)

    def _export_current_db_to_file(self, db: MockDbusEnv, out_path: Path):
        data = db.read_db()
        order = [i for i in data.get("fss_node_order", "").split(",") if i]
        recs = [b64_decode_json(data[f"fss_node_{i}"]) for i in order if f"fss_node_{i}" in data]
        write_jsonl(out_path, recs)

    def test_three_trojan_nodes_replay_zero_writes_and_single_edit_writes_only_node2(self):
        with tempfile.TemporaryDirectory() as tmp:
            db = MockDbusEnv(tmp)
            side = Path(tmp) / "side.log"
            side.write_text("", encoding="utf-8")
            inp = Path(tmp) / "nodes.jsonl"
            before = Path(tmp) / "before.jsonl"
            before.write_text("", encoding="utf-8")

            # Round 1: initial 3-node import
            write_jsonl(inp, trojan_fixture(port2="443", include_created=True))
            r1 = self._run_write(db, inp, before, side, extra_env={"MOCK_NOW_TS": "1760000001000"})
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertEqual(db.node_write_keys(), ["fss_node_1", "fss_node_2", "fss_node_3"])
            exported1 = [json.loads(ln) for ln in inp.read_text(encoding="utf-8").splitlines() if ln.strip()]
            self.assertEqual(len(exported1), 3)
            snap1 = db.read_db()
            n1_initial = b64_decode_json(snap1["fss_node_1"])
            n2_initial = b64_decode_json(snap1["fss_node_2"])
            n3_initial = b64_decode_json(snap1["fss_node_3"])
            self.assertEqual(n1_initial["_schema"], 2)
            self.assertEqual(n1_initial["_rev"], 1)
            self.assertEqual(n1_initial["_source"], "subscribe")

            # Round 2: identical replay (omitting _created_at & reversing key order) -> 0 node writes!
            self._export_current_db_to_file(db, before)
            db.reset_ops()
            side.write_text("", encoding="utf-8")
            write_jsonl(inp, trojan_fixture(port2="443", shuffle_keys=True, include_created=False))
            r2 = self._run_write(db, inp, before, side, extra_env={"MOCK_NOW_TS": "1760000002000"})
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertEqual(db.node_write_keys(), [], f"Expected 0 node writes, got ops={db.read_ops()}")
            self.assertEqual(db.read_ops(), [])
            self.assertEqual(side.read_text(encoding="utf-8").strip(), "")
            exported2 = [json.loads(ln) for ln in inp.read_text(encoding="utf-8").splitlines() if ln.strip()]
            self.assertEqual(len(exported2), 3)
            self.assertEqual([n["_id"] for n in exported2], ["1", "2", "3"])
            snap2 = db.read_db()
            self.assertEqual(snap2["fss_node_1"], snap1["fss_node_1"])
            self.assertEqual(snap2["fss_node_2"], snap1["fss_node_2"])
            self.assertEqual(snap2["fss_node_3"], snap1["fss_node_3"])

            # Round 3: modify ONLY node 2 port -> ONLY fss_node_2 written, all 3 exported, 1 & 3 untouched!
            self._export_current_db_to_file(db, before)
            db.reset_ops()
            side.write_text("", encoding="utf-8")
            write_jsonl(inp, trojan_fixture(port2="8443", shuffle_keys=True, include_created=False))
            r3 = self._run_write(db, inp, before, side, extra_env={"MOCK_NOW_TS": "1760000003000"})
            self.assertEqual(r3.returncode, 0, r3.stderr)
            self.assertEqual(db.node_write_keys(), ["fss_node_2"])
            self.assertEqual(db.node_remove_keys(), [])
            exported3 = [json.loads(ln) for ln in inp.read_text(encoding="utf-8").splitlines() if ln.strip()]
            self.assertEqual(len(exported3), 3)
            self.assertEqual([n["port"] for n in exported3], ["443", "8443", "443"])
            snap3 = db.read_db()
            self.assertEqual(snap3["fss_node_1"], snap1["fss_node_1"])
            self.assertEqual(snap3["fss_node_3"], snap1["fss_node_3"])
            n1_after = b64_decode_json(snap3["fss_node_1"])
            n2_after = b64_decode_json(snap3["fss_node_2"])
            n3_after = b64_decode_json(snap3["fss_node_3"])
            self.assertEqual((n1_after["_schema"], n1_after["_rev"], n1_after["_source"]), (2, 1, "subscribe"))
            self.assertEqual((n3_after["_schema"], n3_after["_rev"], n3_after["_source"]), (2, 1, "subscribe"))
            self.assertEqual(n2_after["port"], "8443")
            self.assertEqual(n2_after["_schema"], 2)
            self.assertEqual(n2_after["_rev"], 2)
            self.assertEqual(n2_after["_source"], "subscribe")
            self.assertEqual(n2_after["_created_at"], n2_initial["_created_at"])

    def _live_store(self):
        rows = [
            dict(row, _b64_mode="raw", _identity="id"+row["_id"],
                 _identity_primary="p"+row["_id"], _identity_secondary="s"+row["_id"])
            for row in trojan_fixture()
        ]
        initial = {
            "fss_node_" + row["_id"]: b64_encode_json(dict(
                row, _schema=2, _rev=8, _created_at=1700000000000, _updated_at=1750000000000,
            )) for row in rows
        }
        initial.update(fss_node_order="1,2,3", fss_node_next_id="4", fss_data_schema="2",
                       fss_node_current="2", fss_node_current_identity="id2", ssconf_basic_node="2",
                       fss_node_failover_backup="3", fss_node_failover_identity="id3", ss_failover_s4_3="3")
        return rows, initial

    def test_real_export_drops_storage_metadata_but_edit_preserves_creation_and_increments_rev(self):
        rows, initial = self._live_store()
        with tempfile.TemporaryDirectory() as tmp:
            db = MockDbusEnv(tmp, initial)
            script = build_harness() + r"""
SUB_STORAGE_SCHEMA=2
SCHEMA2_BEFORE_EXPORT_JSONL="$DIR/before"
SCHEMA2_EXPORT_JSONL="$DIR/export"
SCHEMA2_RAW_JSONL="$DIR/raw"
MOCK_SIDE_EFFECTS="$DIR/side"
sub_prepare_schema2_export_jsonl || exit 1
cp "$DIR/export" "$DIR/before" || exit 1
sub_write_nodes_schema2 "$DIR/nodes"
"""
            inp = db.tmp / "nodes"
            for port in ("443", "8443"):
                rows[1]["port"] = port
                write_jsonl(inp, rows)
                res = subprocess.run(["sh", "-c", script], env=db.env({"DIR": tmp}), capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, res.stderr)
                before = (db.tmp / "before").read_text()
                self.assertNotIn('"_rev"', before)
                self.assertNotIn('"_created_at"', before)
                self.assertEqual(len(before.splitlines()), 3)
                self.assertEqual(len(inp.read_text().splitlines()), 3)
                if port == "443":
                    self.assertEqual(db.read_ops(), [])
            self.assertEqual(db.node_write_keys(), ["fss_node_2"])
            node = b64_decode_json(db.read_db()["fss_node_2"])
            self.assertEqual((node["_rev"], node["_created_at"], node["port"]), (9, 1700000000000, "8443"))

    def test_incomplete_list_and_invalid_stored_json_cannot_delete_nodes(self):
        rows, initial = self._live_store()
        for mode in ("list", "missing", "bad_blob", "mismatch"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                snapshot = dict(initial)
                if mode == "missing":
                    del snapshot["fss_node_2"]
                elif mode == "bad_blob":
                    snapshot["fss_node_2"] = "invalid"
                elif mode == "mismatch":
                    snapshot["fss_node_2"] = initial["fss_node_1"]
                db = MockDbusEnv(tmp, snapshot)
                inp = db.tmp / "input"
                write_jsonl(inp, rows[:1])
                res = self._run_write(db, inp, db.tmp / "before", db.tmp / "side",
                                      extra_env={"MOCK_DBUS_FAIL_KEY": "fss_node_", "MOCK_DBUS_FAIL_OP": mode})
                self.assertNotEqual(res.returncode, 0)
                self.assertEqual(db.read_ops(), [])
                self.assertEqual(db.read_db(), snapshot)

    def test_idless_identity_match_and_new_node_use_distinct_stable_ids(self):
        rows, initial = self._live_store()
        with tempfile.TemporaryDirectory() as tmp:
            db = MockDbusEnv(tmp, initial)
            inp = db.tmp / "input"
            for row in rows:
                del row["_id"]
            rows.append(dict(rows[0], name="new", _identity="new", _identity_primary="p4", _identity_secondary="s4"))
            write_jsonl(inp, rows)
            res = self._run_write(db, inp, db.tmp / "before", db.tmp / "side")
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(db.node_write_keys(), ["fss_node_4"])
            self.assertEqual(db.read_db()["fss_node_order"], "1,2,3,4")
            self.assertEqual(db.read_db()["fss_node_next_id"], "5")

    def test_failed_snapshot_or_orphan_id_aborts_before_any_write(self):
        rows, initial = self._live_store()
        for key, mode in [("fss_node_2", "replace"), ("fss_node_order", "replace"),
                          ("fss_data_schema", "replace"), ("fss_node_next_id", "append"),
                          ("fss_node_4", "append"), ("", "append")]:
            with self.subTest(key=key, mode=mode), tempfile.TemporaryDirectory() as tmp:
                db = MockDbusEnv(tmp, initial if key else dict(initial, fss_node_4="orphan"))
                snapshot = db.read_db()
                inp = db.tmp / "input"
                rows[1]["port"] = "8443"
                write_jsonl(inp, rows[:2] if mode == "replace" else [dict(rows[0], _id="4")])
                call = "sub_write_nodes_schema2" if mode == "replace" else "sub_append_nodes_schema2"
                res = subprocess.run(["sh", "-c", build_harness() + f'SUB_STORAGE_SCHEMA=2\n{call} "{inp}"'],
                                     env=db.env({"MOCK_DBUS_FAIL_OP": "get", "MOCK_DBUS_FAIL_KEY": key}),
                                     capture_output=True, text=True)
                self.assertNotEqual(res.returncode, 0)
                self.assertEqual(db.read_db(), snapshot)
                self.assertEqual([op for op in db.read_ops() if op["op"] != "get"], [])

    def test_failed_delete_or_reference_change_rolls_back_all_keys_and_does_not_publish(self):
        rows, initial = self._live_store()
        for op, key in [("set", "fss_node_current"), ("set", "fss_node_current_identity"),
                        ("set", "ssconf_basic_node"), ("remove", "fss_node_failover_backup"),
                        ("remove", "fss_node_failover_identity"), ("remove", "ss_failover_s4_3"),
                        ("remove", "fss_node_3"), ("silent_set", "fss_node_current"),
                        ("silent_remove", "fss_node_3"), ("", "")]:
            with self.subTest(key=key), tempfile.TemporaryDirectory() as tmp:
                db = MockDbusEnv(tmp, initial)
                inp = db.tmp / "nodes.txt"
                write_jsonl(inp, [dict(rows[0], port="8443")])
                original = inp.read_bytes()
                script = build_harness() + r"""
MOCK_SIDE_EFFECTS="$DIR/side"
SUB_STORAGE_SCHEMA=2
SUB_REWRITE_ALL=1
CURR_NODE=2
CURR_NODE_IDENTITY=id2
FAILOVER_NODE=3
FAILOVER_NODE_IDENTITY=id3
json2skipd nodes
"""
                res = subprocess.run(["sh", "-c", script], capture_output=True, text=True,
                                     env=db.env({"DIR": tmp, "MOCK_DBUS_FAIL_KEY": key, "MOCK_DBUS_FAIL_OP": op,
                                                 "MOCK_DBUS_FAIL_ONCE_FILE": tmp + "/fail"}))
                if key:
                    self.assertNotEqual(res.returncode, 0)
                    self.assertTrue((db.tmp / "fail").exists(), res.stderr)
                    self.assertEqual(db.read_db(), initial)
                    self.assertEqual(inp.read_bytes(), original)
                    self.assertFalse((db.tmp / "side").exists())
                    self.assertNotIn("scheduled", res.stdout)
                else:
                    self.assertEqual(res.returncode, 0, res.stderr)
                    actual = db.read_db()
                    self.assertEqual(actual["fss_node_order"], "1")
                    self.assertEqual(actual["fss_node_current"], "1")
                    self.assertEqual(actual["fss_node_current_identity"], "id1")
                    self.assertEqual(actual["ssconf_basic_node"], "1")
                    for removed in ("fss_node_failover_backup", "fss_node_failover_identity",
                                    "ss_failover_s4_3", "fss_node_2", "fss_node_3"):
                        self.assertNotIn(removed, actual)

    def test_single_source_missing_tool_defers_cache_and_success_until_full_write(self):
        rows, initial = self._live_store()
        script = build_harness() + extract_shell_fn(
            "fancyss/scripts/ss_node_subscribe.sh", "start_node_subscribe", "exit_sub",
            "sub_get_raw_cache_file", "sub_get_parsed_cache_file", "sub_get_parsed_cache_meta_file",
            "sub_update_raw_cache", "sub_update_parsed_cache", "sub_stage_source_cache",
            "sub_publish_subscription_results", "clear_nodes",
        ) + r"""
SUB_STORAGE_SCHEMA=2
DIR="$ROOT/work"
MOCK_SIDE_EFFECTS="$ROOT/side"
SUB_RAW_CACHE_DIR="$ROOT/raw"
SUB_PARSED_CACHE_DIR="$ROOT/parsed"
ACTIVE_SOURCE_TAGS="$DIR/tags"
LOCAL_NODES_BAK="$DIR/before"
SUB_SELECTED_PROFILE_ID=one
subprof_enabled_profile_count_fast() { echo 1; }
sub_prepare_enabled_profiles_file() { printf 'one\tname\thttps://example.invalid\n' > "$1"; }
sub_reset_active_profile_context() { :; }
sub_reset_schema2_cache() { :; }
sub_collect_active_link_hashes_from_profiles_file() { :; }
skipdb2json() { :; }
nodes2files() { :; }
nodes_stats() { :; }
sub_apply_active_profile_context() { :; }
sub_update_parsed_cache_meta() { echo meta > "$(sub_get_parsed_cache_meta_file "$1")"; }
get_online_rule_now() {
    SUB_LAST_URL_HASH=abc
    SUB_LAST_ONLINE_GROUP="sample group"
    SUB_LOCAL_CHANGED=1
    cp "$ROOT/rows" "$DIR/local_1_abc.txt"
    sub_stage_source_cache abc "$ROOT/decoded" "$DIR/local_1_abc.txt"
}
subprof_mark_state_success() { printf '%s %s %s %s\n' "$#" "$1" "$2" "$3" > "$ROOT/success"; }
sub_get_single_changed_source_tag() { echo abc; }
sub_find_local_source_file() { echo "$DIR/local_1_abc.txt"; }
get_sub_group_fallback_by_hash() { :; }
get_group_label_from_file() { :; }
sub_capture_active_nodes() { CURR_NODE=2; FAILOVER_NODE=3; }
pick_node_tool_command() { echo tried > "$ROOT/fast"; return 1; }
sub_nodes_file_md5() { echo "$1"; }
sub_can_fast_append_schema2() { return 1; }
sub_after_nodes_written() { :; }
start_node_subscribe
"""
        with tempfile.TemporaryDirectory() as tmp:
            db = MockDbusEnv(tmp, initial)
            write_jsonl(db.tmp / "rows", rows[:1])
            (db.tmp / "decoded").write_text("new")
            caches = [db.tmp / "raw/sub_abc.txt", db.tmp / "parsed/sub_abc.txt", db.tmp / "parsed/sub_abc.meta"]
            for f in caches:
                f.parent.mkdir(exist_ok=True)
                f.write_text("old")
            for fail in ("fss_node_3", ""):
                res = subprocess.run(["bash", "-c", script], capture_output=True, text=True, env=db.env(
                    {"ROOT": tmp, "MOCK_DBUS_FAIL_OP": "remove", "MOCK_DBUS_FAIL_KEY": fail}))
                self.assertTrue((db.tmp / "fast").exists(), res.stderr)
                if fail:
                    self.assertNotEqual(res.returncode, 0)
                    self.assertEqual(db.read_db(), initial)
                    self.assertFalse((db.tmp / "success").exists())
                    self.assertEqual([f.read_text() for f in caches], ["old"] * 3)
                else:
                    self.assertEqual(res.returncode, 0, res.stderr)
                    self.assertEqual((db.tmp / "success").read_text(), "7 one abc sample group\n")
                    self.assertEqual([f.read_text() for f in caches], ["new", (db.tmp / "rows").read_text(), "meta\n"])

    def test_node_tool_failure_falls_back_cleanly_to_incremental_shell_writer(self):
        with tempfile.TemporaryDirectory() as tmp:
            db = MockDbusEnv(tmp)
            side = Path(tmp) / "side.log"
            side.write_text("", encoding="utf-8")
            inp = Path(tmp) / "nodes.jsonl"
            before = Path(tmp) / "before.jsonl"
            before.write_text("", encoding="utf-8")

            fake_tool = Path(tmp) / "failing-node-tool"
            fake_tool.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
            fake_tool.chmod(0o755)
            stub = f'pick_node_tool() {{ echo "{fake_tool}"; }}'

            write_jsonl(inp, trojan_fixture(port2="443"))
            self.assertEqual(self._run_write(db, inp, before, side, node_tool_stub=stub).returncode, 0)
            self._export_current_db_to_file(db, before)
            db.reset_ops()

            write_jsonl(inp, trojan_fixture(port2="9443"))
            res = self._run_write(db, inp, before, side, node_tool_stub=stub)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(db.node_write_keys(), ["fss_node_2"])
            exported = [json.loads(ln) for ln in inp.read_text(encoding="utf-8").splitlines() if ln.strip()]
            self.assertEqual(len(exported), 3)

    def test_validation_rejects_empty_invalid_json_and_duplicate_ids_without_touching_db(self):
        with tempfile.TemporaryDirectory() as tmp:
            initial_node = trojan_fixture()[0] | {"_schema": 2, "_rev": 1, "_b64_mode": "raw"}
            db = MockDbusEnv(
                tmp,
                initial={
                    "fss_data_schema": "2",
                    "fss_node_order": "1",
                    "fss_node_next_id": "2",
                    "fss_node_1": b64_encode_json(initial_node),
                },
            )
            before_db = db.read_db()
            side = Path(tmp) / "side.log"
            side.write_text("", encoding="utf-8")
            before = Path(tmp) / "before.jsonl"
            write_jsonl(before, [initial_node])

            for name, content in [
                ("empty", "\n  \n"),
                ("bad_json", '{"_id":"1","name":"ok"}\nnot-json\n'),
                ("non_object", '["array-not-object"]\n'),
                (
                    "duplicate_ids",
                    json.dumps(trojan_fixture()[0]) + "\n" + json.dumps(trojan_fixture()[0]) + "\n",
                ),
            ]:
                with self.subTest(case=name):
                    db.reset_ops()
                    inp = Path(tmp) / f"{name}.jsonl"
                    inp.write_text(content, encoding="utf-8")
                    res = self._run_write(db, inp, before, side)
                    self.assertNotEqual(res.returncode, 0)
                    self.assertEqual(db.read_ops(), [])
                    self.assertEqual(db.read_db(), before_db)

    def test_write_interruption_rolls_back_nodes_and_preserves_removed_and_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            db = MockDbusEnv(tmp)
            side = Path(tmp) / "side.log"
            side.write_text("", encoding="utf-8")
            inp = Path(tmp) / "nodes.jsonl"
            before = Path(tmp) / "before.jsonl"
            before.write_text("", encoding="utf-8")

            # Seed 3 nodes
            write_jsonl(inp, trojan_fixture(port2="443", include_created=True))
            self.assertEqual(self._run_write(db, inp, before, side).returncode, 0)
            seeded_db = db.read_db()
            self._export_current_db_to_file(db, before)

            # Case 1: update node 1 and node 2, drop node 3, inject failure on fss_node_2
            mod = trojan_fixture(port2="8443")[:2]
            mod[0]["port"] = "8441"
            write_jsonl(inp, mod)
            orig_inp_text = inp.read_text(encoding="utf-8")
            fail_once = Path(tmp) / "fail_once_1"
            res = self._run_write(
                db,
                inp,
                before,
                side,
                extra_env={
                    "MOCK_DBUS_FAIL_KEY": "fss_node_2",
                    "MOCK_DBUS_FAIL_OP": "set",
                    "MOCK_DBUS_FAIL_ONCE_FILE": str(fail_once),
                },
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertEqual(db.read_db(), seeded_db)
            self.assertEqual(inp.read_text(encoding="utf-8"), orig_inp_text)

            # Case 2: update node 1, drop node 3, inject failure on fss_node_order -> node 3 MUST NOT be deleted!
            fail_once2 = Path(tmp) / "fail_once_2"
            res2 = self._run_write(
                db,
                inp,
                before,
                side,
                extra_env={
                    "MOCK_DBUS_FAIL_KEY": "fss_node_order",
                    "MOCK_DBUS_FAIL_OP": "set",
                    "MOCK_DBUS_FAIL_ONCE_FILE": str(fail_once2),
                },
            )
            self.assertNotEqual(res2.returncode, 0)
            self.assertEqual(db.read_db(), seeded_db)
            self.assertIn("fss_node_3", db.read_db())

    def test_single_source_sync_fallback_and_append_path_with_rollback(self):
        with tempfile.TemporaryDirectory() as tmp:
            db = MockDbusEnv(tmp)
            side = Path(tmp) / "side.log"
            side.write_text("", encoding="utf-8")
            inp = Path(tmp) / "nodes.jsonl"
            before = Path(tmp) / "before.jsonl"
            before.write_text("", encoding="utf-8")

            # Seed 2 nodes (1 subscribe + 1 user)
            seed = trojan_fixture()[:2]
            seed[0]["_source"] = "user"
            write_jsonl(inp, seed)
            self.assertEqual(self._run_write(db, inp, before, side).returncode, 0)
            self.assertEqual(b64_decode_json(db.read_db()["fss_node_1"])["_source"], "user")

            # Verify sub_sync_single_source_schema2 returns non-zero cleanly when tool missing
            sync_script = build_harness("pick_node_tool_command() { return 1; }") + f"""
SUB_STORAGE_SCHEMA=2
sub_sync_single_source_schema2 "src1" "{inp}"
"""
            res_sync = subprocess.run(["sh", "-c", sync_script], env=db.env(), capture_output=True, text=True)
            self.assertNotEqual(res_sync.returncode, 0)

            # Append path: add a 3rd node without _id
            append_file = Path(tmp) / "append.jsonl"
            new_node = dict(trojan_fixture()[2])
            new_node.pop("_id")
            write_jsonl(append_file, [new_node])
            db.reset_ops()
            append_script = build_harness() + f"""
SUB_STORAGE_SCHEMA=2
MOCK_SIDE_EFFECTS="{side}"
sub_append_nodes_schema2 "{append_file}" 1
"""
            res_app = subprocess.run(["sh", "-c", append_script], env=db.env(), capture_output=True, text=True)
            self.assertEqual(res_app.returncode, 0, res_app.stderr)
            self.assertEqual(db.node_write_keys(), ["fss_node_3"])
            self.assertEqual(db.read_db()["fss_node_order"], "1,2,3")

            # Append rollback on injected failure on new node 4
            before_fail_db = db.read_db()
            new_node4 = dict(trojan_fixture()[2], name="Trojan-US-04")
            new_node4.pop("_id")
            write_jsonl(append_file, [new_node4])
            fail_once = Path(tmp) / "fail_append"
            res_app_fail = subprocess.run(
                ["sh", "-c", append_script],
                env=db.env(
                    {
                        "MOCK_DBUS_FAIL_KEY": "fss_node_4",
                        "MOCK_DBUS_FAIL_OP": "set",
                        "MOCK_DBUS_FAIL_ONCE_FILE": str(fail_once),
                    }
                ),
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_app_fail.returncode, 0)
            self.assertEqual(db.read_db(), before_fail_db)

    def test_shell_fallback_pure_reorder_preserves_webtest_and_config_ts(self):
        # P2-3 regression: Shell fallback pure reorder (1,2,3 -> 3,1,2) must update order & catalog_ts
        # without clearing webtest runtime results or bumping config_ts.
        with tempfile.TemporaryDirectory() as tmp:
            db = MockDbusEnv(tmp)
            side = Path(tmp) / "side.log"
            side.write_text("", encoding="utf-8")
            inp = Path(tmp) / "nodes.jsonl"
            before = Path(tmp) / "before.jsonl"
            before.write_text("", encoding="utf-8")

            seed = trojan_fixture()
            write_jsonl(inp, seed)
            res1 = subprocess.run(
                ["sh", "-c", build_harness() + f'SUB_STORAGE_SCHEMA=2\nMOCK_SIDE_EFFECTS="{side}"\nsub_write_nodes_schema2 "{inp}"\n'],
                env=db.env(),
                capture_output=True,
                text=True,
            )
            self.assertEqual(res1.returncode, 0, res1.stderr)
            self.assertEqual(db.read_db()["fss_node_order"], "1,2,3")

            # Reorder to 3,1,2 with identical node payloads
            reordered = [seed[2], seed[0], seed[1]]
            write_jsonl(inp, reordered)
            db.reset_ops()
            side.write_text("", encoding="utf-8")
            res2 = subprocess.run(
                ["sh", "-c", build_harness() + f'SUB_STORAGE_SCHEMA=2\nMOCK_SIDE_EFFECTS="{side}"\nsub_write_nodes_schema2 "{inp}"\n'],
                env=db.env(),
                capture_output=True,
                text=True,
            )
            self.assertEqual(res2.returncode, 0, res2.stderr)
            self.assertEqual(db.node_write_keys(), [])
            self.assertEqual(db.read_db()["fss_node_order"], "3,1,2")
            side_events = side.read_text(encoding="utf-8").splitlines()
            self.assertIn("touch_catalog", side_events)
            self.assertNotIn("clear_runtime", side_events)
            self.assertNotIn("touch_config", side_events)


SKIPD_MAGIC = b"magicv1 "


def _recv_exact(conn: socket.socket, size: int) -> bytes:
    buf = b""
    while len(buf) < size:
        chunk = conn.recv(size - len(buf))
        if not chunk:
            raise EOFError
        buf += chunk
    return buf


def _send_frame(conn: socket.socket, body: str) -> None:
    payload = body.encode("utf-8")
    conn.sendall(SKIPD_MAGIC + f"{len(payload):07d} ".encode("ascii") + payload)


class RecordingSkipdServer:
    """Mock Unix-socket skipd daemon recording every set/remove by key."""

    def __init__(self, initial: dict[str, str] | None = None):
        self.data: dict[str, str] = dict(initial or {})
        self.ops: list[tuple[str, str]] = []
        self.lock = threading.Lock()
        self.path = f"/tmp/fss-nt-{uuid.uuid4().hex}.sock"
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(self.path)
        self.sock.listen()
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn: socket.socket):
        try:
            while True:
                header = _recv_exact(conn, 16)
                size = int(header[8:15])
                parts = _recv_exact(conn, size).decode("utf-8").rstrip("\n").split(" ", 2)
                cmd = parts[0]
                key = parts[1] if len(parts) > 1 else ""
                val = parts[2] if len(parts) > 2 else ""
                with self.lock:
                    if cmd == "get":
                        resp = f"get {key} {self.data.get(key, 'none')}\n"
                    elif cmd == "list":
                        for k in sorted(k for k in self.data if k.startswith(key)):
                            _send_frame(conn, f"list {k} {self.data[k]}\n")
                        resp = "__end__\n"
                    elif cmd == "set":
                        self.data[key] = val
                        self.ops.append(("set", key))
                        resp = f"set {key} {val}\n"
                    elif cmd == "remove":
                        self.data.pop(key, None)
                        self.ops.append(("remove", key))
                        resp = f"remove {key}\n"
                    else:
                        resp = f"{cmd} {key} {val}\n"
                _send_frame(conn, resp)
        except (EOFError, ConnectionError, BrokenPipeError):
            pass
        finally:
            conn.close()

    def reset_ops(self):
        with self.lock:
            self.ops.clear()

    def node_sets(self) -> list[str]:
        with self.lock:
            return [k for op, k in self.ops if op == "set" and re.fullmatch(r"fss_node_[0-9]+", k)]

    def node_removes(self) -> list[str]:
        with self.lock:
            return [k for op, k in self.ops if op == "remove" and re.fullmatch(r"fss_node_[0-9]+", k)]

    def meta_ops(self) -> list[tuple[str, str]]:
        with self.lock:
            return [(op, k) for op, k in self.ops if not re.fullmatch(r"fss_node_[0-9]+", k)]

    def close(self):
        self.sock.close()
        Path(self.path).unlink(missing_ok=True)


def pick_native_node_tool() -> Path | None:
    env_bin = os.environ.get("FSS_TEST_NODE_TOOL")
    if env_bin:
        p = Path(env_bin)
        if p.is_file() and os.access(p, os.X_OK):
            return p
    default_linux = ROOT / "binaries/node-tool/node-tool-v0.1.17-linux-x86_64"
    if default_linux.is_file() and os.access(default_linux, os.X_OK):
        try:
            r = subprocess.run([str(default_linux), "version"], capture_output=True, text=True, timeout=5)
            if r.returncode == 0:
                return default_linux
        except OSError:
            pass
    return None


class NativeNodeToolIncrementalWriteTests(unittest.TestCase):
    def setUp(self):
        self.node_tool = pick_native_node_tool()
        if not self.node_tool:
            self.skipTest("native runnable node-tool v0.1.17 binary not available on this host")

    def _run_nt(self, srv: RecordingSkipdServer, args: list[str]) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [str(self.node_tool), *args, "--socket", srv.path],
            capture_output=True,
            text=True,
            timeout=15,
        )

    def _trojan_docs(self, port2: str = "443", shuffle: bool = False, extra_runtime: bool = False) -> list[dict]:
        base = [
            {
                "name": "Trojan-HK-01",
                "type": "5",
                "mode": "2",
                "server": "hk1.example.com",
                "port": "443",
                "password": "secret-pass-1",
                "sni": "hk1.example.com",
                "group": "AirportA_aaaa",
                "_b64_mode": "raw",
                "_source": "subscribe",
                "_profile_id": "1",
            },
            {
                "name": "Trojan-JP-02",
                "type": "5",
                "mode": "2",
                "server": "jp2.example.com",
                "port": port2,
                "password": "secret-pass-2",
                "sni": "jp2.example.com",
                "group": "AirportA_aaaa",
                "_b64_mode": "raw",
                "_source": "subscribe",
                "_profile_id": "1",
            },
            {
                "name": "Trojan-SG-03",
                "type": "5",
                "mode": "2",
                "server": "sg3.example.com",
                "port": "443",
                "password": "secret-pass-3",
                "sni": "sg3.example.com",
                "group": "AirportA_aaaa",
                "_b64_mode": "raw",
                "_source": "subscribe",
                "_profile_id": "1",
            },
        ]
        if extra_runtime:
            for item in base:
                item["latency"] = "33ms"
                item["ping"] = "18"
                item["server_ip"] = "203.0.113.9"
        if shuffle:
            base = [{k: item[k] for k in reversed(list(item.keys()))} for item in base]
        return base

    def _assert_incremental_cycle(self, cmd_kind: str):
        srv = RecordingSkipdServer({"fss_data_schema": "2"})
        self.addCleanup(srv.close)
        with tempfile.TemporaryDirectory() as tmp:
            inp = Path(tmp) / "nodes.jsonl"
            plan = Path(tmp) / "plan.tsv"

            def invoke(docs: list[dict]):
                write_jsonl(inp, docs)
                if cmd_kind == "sync-source":
                    args = ["sync-source", "--source-tag", "aaaa", "--input", str(inp), "--reuse-ids", "--plan-output", str(plan), "--plan-format", "shell"]
                else:
                    args = ["json2node", "--input", str(inp), "--mode", "replace", "--reuse-ids", "--plan-output", str(plan), "--plan-format", "shell"]
                res = self._run_nt(srv, args)
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                return res

            # Round 1: initial import of 3 Trojan nodes
            invoke(self._trojan_docs())
            self.assertEqual(srv.node_sets(), ["fss_node_1", "fss_node_2", "fss_node_3"])
            self.assertEqual(srv.data["fss_node_order"], "1,2,3")
            n1_r1 = b64_decode_json(srv.data["fss_node_1"])
            n2_r1 = b64_decode_json(srv.data["fss_node_2"])
            n3_r1 = b64_decode_json(srv.data["fss_node_3"])
            ts_cfg_r1 = srv.data["fss_node_config_ts"]
            ts_cat_r1 = srv.data["fss_node_catalog_ts"]
            self.assertEqual((n1_r1["_rev"], n2_r1["_rev"], n3_r1["_rev"]), (1, 1, 1))

            # Round 2: identical replay with shuffled keys & runtime fields -> ZERO writes anywhere!
            srv.reset_ops()
            invoke(self._trojan_docs(shuffle=True, extra_runtime=True))
            self.assertEqual(srv.node_sets(), [], f"{cmd_kind} rewrote unchanged nodes: {srv.ops}")
            self.assertEqual(srv.node_removes(), [])
            self.assertEqual(srv.meta_ops(), [], f"{cmd_kind} wrote unchanged metadata: {srv.meta_ops()}")
            self.assertEqual(srv.data["fss_node_config_ts"], ts_cfg_r1)
            self.assertEqual(srv.data["fss_node_catalog_ts"], ts_cat_r1)
            self.assertEqual(b64_decode_json(srv.data["fss_node_1"])["_rev"], 1)
            self.assertEqual(b64_decode_json(srv.data["fss_node_2"])["_rev"], 1)
            self.assertEqual(b64_decode_json(srv.data["fss_node_3"])["_rev"], 1)

            # Round 3: pure reorder (3,1,2) -> ZERO node writes, updates order + catalog_ts, keeps config_ts!
            srv.reset_ops()
            docs_reordered = self._trojan_docs()
            invoke([docs_reordered[2], docs_reordered[0], docs_reordered[1]])
            self.assertEqual(srv.node_sets(), [])
            self.assertEqual(srv.node_removes(), [])
            self.assertEqual(srv.data["fss_node_order"], "3,1,2")
            self.assertEqual(srv.data["fss_node_config_ts"], ts_cfg_r1)
            self.assertEqual([k for _, k in srv.meta_ops()], ["fss_node_order", "fss_node_catalog_ts"])

            # Round 4: restore order + edit ONLY node 2 port -> ONLY 1 node write (fss_node_2), _rev 1->2, _created_at preserved!
            srv.reset_ops()
            invoke(self._trojan_docs(port2="8443"))
            self.assertEqual(srv.node_sets(), ["fss_node_2"])
            self.assertEqual(srv.node_removes(), [])
            n1_r4 = b64_decode_json(srv.data["fss_node_1"])
            n2_r4 = b64_decode_json(srv.data["fss_node_2"])
            n3_r4 = b64_decode_json(srv.data["fss_node_3"])
            self.assertEqual(n1_r4["_rev"], 1)
            self.assertEqual(n2_r4["_rev"], 2)
            self.assertEqual(n2_r4["_created_at"], n2_r1["_created_at"])
            self.assertEqual(n2_r4["port"], "8443")
            self.assertEqual(n3_r4["_rev"], 1)
            self.assertIn(("set", "fss_node_config_ts"), srv.meta_ops())

            # Round 5: delete node 3 & add node 4 -> ONLY fss_node_3 removed and fss_node_4 written!
            srv.reset_ops()
            docs_add_del = self._trojan_docs(port2="8443")[:2]
            node4 = dict(docs_add_del[0], name="Trojan-US-04", server="us4.example.com")
            docs_add_del.append(node4)
            invoke(docs_add_del)
            self.assertEqual(srv.node_removes(), ["fss_node_3"])
            self.assertEqual(srv.node_sets(), ["fss_node_4"])

    def test_sync_source_incremental_zero_and_single_writes(self):
        self._assert_incremental_cycle("sync-source")

    def test_json2node_replace_incremental_zero_and_single_writes(self):
        self._assert_incremental_cycle("json2node")

    def test_multi_subscription_same_name_isolation_and_shell_wrapper_preserves_webtest_on_noop(self):
        srv = RecordingSkipdServer({"fss_data_schema": "2"})
        self.addCleanup(srv.close)
        with tempfile.TemporaryDirectory() as tmp:
            inp = Path(tmp) / "multi.jsonl"
            plan = Path(tmp) / "plan.tsv"
            sub_a = {
                "name": "HK-01",
                "type": "5",
                "mode": "2",
                "server": "a.example.com",
                "port": "443",
                "password": "pass-a",
                "group": "SubA_1111",
                "_b64_mode": "raw",
                "_source": "subscribe",
                "_profile_id": "1",
            }
            sub_b = {
                "name": "HK-01",
                "type": "5",
                "mode": "2",
                "server": "b.example.com",
                "port": "443",
                "password": "pass-b",
                "group": "SubB_2222",
                "_b64_mode": "raw",
                "_source": "subscribe",
                "_profile_id": "2",
            }
            write_jsonl(inp, [sub_a, sub_b])
            res = self._run_nt(srv, ["json2node", "--input", str(inp), "--mode", "replace", "--reuse-ids", "--plan-output", str(plan), "--plan-format", "shell"])
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(srv.data["fss_node_order"], "1,2")

            # Sync ONLY SubB with password change -> SubA (id 1) untouched, only SubB (id 2) written!
            srv.reset_ops()
            write_jsonl(inp, [dict(sub_b, password="pass-b-new")])
            res2 = self._run_nt(srv, ["sync-source", "--source-tag", "2222", "--input", str(inp), "--reuse-ids", "--plan-output", str(plan), "--plan-format", "shell"])
            self.assertEqual(res2.returncode, 0, res2.stderr)
            self.assertEqual(srv.node_sets(), ["fss_node_2"])
            self.assertEqual(b64_decode_json(srv.data["fss_node_1"])["password"], "pass-a")
            self.assertEqual(b64_decode_json(srv.data["fss_node_2"])["password"], "pass-b-new")

            # Verify Shell wrapper sub_write_nodes_schema2 preserves webtest results when plan reports 0 data changes
            side = Path(tmp) / "side.log"
            side.write_text("", encoding="utf-8")
            noop_plan = Path(tmp) / "noop.plan"
            noop_plan.write_text("summary\t0\t0\t0\t0\t2\t0\n", encoding="utf-8")
            changed_plan = Path(tmp) / "changed.plan"
            changed_plan.write_text("summary\t0\t1\t0\t0\t2\t0\n", encoding="utf-8")
            helper = extract_shell_fn("fancyss/scripts/ss_node_subscribe.sh", "sub_node_tool_plan_has_data_change")
            chk = subprocess.run(
                [
                    "sh", "-e", "-c",
                    helper + f"""
! sub_node_tool_plan_has_data_change "{noop_plan}"
sub_node_tool_plan_has_data_change "{changed_plan}"
""",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(chk.returncode, 0, chk.stderr)

    def test_append_same_name_different_server_preserves_both_subscribe_and_manual_nodes(self):
        # P1-1 regression: appending two same-name different-server nodes without _profile_id
        # must keep both records instead of overwriting the first node in the same batch.
        for kind, source, extra in (
            ("subscribe", "subscribe", {"group": "AirportA_aaaa"}),
            ("manual", "user", {}),
        ):
            with self.subTest(kind=kind):
                srv = RecordingSkipdServer({"fss_data_schema": "2"})
                self.addCleanup(srv.close)
                with tempfile.TemporaryDirectory() as tmp:
                    inp = Path(tmp) / "dup.jsonl"
                    docs = [
                        {
                            "name": "Same-Name-Node",
                            "type": "5",
                            "mode": "2",
                            "server": "s1.example.com",
                            "port": "443",
                            "password": "p1",
                            "_b64_mode": "raw",
                            "_source": source,
                            **extra,
                        },
                        {
                            "name": "Same-Name-Node",
                            "type": "5",
                            "mode": "2",
                            "server": "s2.example.com",
                            "port": "443",
                            "password": "p2",
                            "_b64_mode": "raw",
                            "_source": source,
                            **extra,
                        },
                    ]
                    write_jsonl(inp, docs)
                    res = self._run_nt(srv, ["json2node", "--input", str(inp), "--mode", "append", "--reuse-ids"])
                    self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                    ids = srv.data["fss_node_order"].split(",")
                    self.assertEqual(len(ids), 2, f"{kind} lost a same-name node: order={ids}")
                    self.assertEqual(len(set(ids)), 2)
                    servers = {b64_decode_json(srv.data[f"fss_node_{i}"])["server"] for i in ids}
                    self.assertEqual(servers, {"s1.example.com", "s2.example.com"})

    def test_sync_source_cannot_clobber_other_source_id_or_duplicate_order(self):
        # P1-2 regression: syncing source A with an incoming node carrying _id=2 (owned by source B)
        # must preserve source B's fss_node_2 and produce globally unique IDs in fss_node_order.
        srv = RecordingSkipdServer({"fss_data_schema": "2"})
        self.addCleanup(srv.close)
        with tempfile.TemporaryDirectory() as tmp:
            inp = Path(tmp) / "nodes.jsonl"
            node_a = {
                "name": "A-1",
                "type": "5",
                "mode": "2",
                "server": "a1.example.com",
                "port": "443",
                "password": "pa1",
                "group": "SubA_1111",
                "_b64_mode": "raw",
                "_source": "subscribe",
                "_profile_id": "1",
            }
            node_b = {
                "name": "B-1",
                "type": "5",
                "mode": "2",
                "server": "b1.example.com",
                "port": "443",
                "password": "pb1",
                "group": "SubB_2222",
                "_b64_mode": "raw",
                "_source": "subscribe",
                "_profile_id": "2",
            }
            write_jsonl(inp, [node_a, node_b])
            res1 = self._run_nt(srv, ["json2node", "--input", str(inp), "--mode", "replace", "--reuse-ids"])
            self.assertEqual(res1.returncode, 0, res1.stderr)
            self.assertEqual(srv.data["fss_node_order"], "1,2")

            # Sync source A with existing A-1 + new A-2 falsely carrying _id="2"
            srv.reset_ops()
            node_a2_spoof = dict(node_a, _id="2", name="A-2", server="a2.example.com", password="pa2")
            write_jsonl(inp, [node_a, node_a2_spoof])
            res2 = self._run_nt(srv, ["sync-source", "--source-tag", "1111", "--input", str(inp), "--reuse-ids"])
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            ids = srv.data["fss_node_order"].split(",")
            self.assertEqual(len(ids), 3)
            self.assertEqual(len(set(ids)), 3, f"duplicate IDs in fss_node_order: {ids}")
            # Source B's node 2 MUST remain completely untouched!
            self.assertEqual(b64_decode_json(srv.data["fss_node_2"])["server"], "b1.example.com")
            self.assertNotIn("fss_node_2", srv.node_sets())
            self.assertEqual(srv.node_sets(), ["fss_node_3"])
            self.assertEqual(b64_decode_json(srv.data["fss_node_3"])["server"], "a2.example.com")

    def test_same_name_port_edit_preserves_id_and_current_node_across_sync_and_replace(self):
        # P1-1 regression: editing port of one of two same-name nodes in a subscription must keep
        # its ID (order 1,2,3) and current/failover selection instead of deleting & reallocating ID 4.
        for cmd_kind in ("sync-source", "replace"):
            with self.subTest(cmd_kind=cmd_kind), tempfile.TemporaryDirectory() as tmp:
                srv = RecordingSkipdServer({"fss_data_schema": "2"})
                self.addCleanup(srv.close)
                inp = Path(tmp) / "nodes.jsonl"
                n1 = {
                    "name": "Node-1",
                    "type": "5",
                    "mode": "2",
                    "server": "s1.example.com",
                    "port": "443",
                    "password": "p1",
                    "group": "SubA_1111",
                    "_b64_mode": "raw",
                    "_source": "subscribe",
                    "_profile_id": "1",
                }
                n2 = {
                    "name": "SameName",
                    "type": "5",
                    "mode": "2",
                    "server": "s2.example.com",
                    "port": "443",
                    "password": "p2",
                    "group": "SubA_1111",
                    "_b64_mode": "raw",
                    "_source": "subscribe",
                    "_profile_id": "1",
                }
                n3 = {
                    "name": "SameName",
                    "type": "5",
                    "mode": "2",
                    "server": "s3.example.com",
                    "port": "443",
                    "password": "p3",
                    "group": "SubA_1111",
                    "_b64_mode": "raw",
                    "_source": "subscribe",
                    "_profile_id": "1",
                }
                write_jsonl(inp, [n1, n2, n3])
                res1 = self._run_nt(srv, ["json2node", "--input", str(inp), "--mode", "replace", "--reuse-ids"])
                self.assertEqual(res1.returncode, 0, res1.stderr)
                self.assertEqual(srv.data["fss_node_order"], "1,2,3")
                # Select node 2 as current and node 3 as failover backup
                srv.data["fss_node_current"] = "2"
                srv.data["ssconf_basic_node"] = "2"
                srv.data["fss_node_current_identity"] = b64_decode_json(srv.data["fss_node_2"])["_identity"]
                srv.data["fss_node_failover_backup"] = "3"
                srv.data["ss_failover_s4_3"] = "3"
                srv.data["fss_node_failover_identity"] = b64_decode_json(srv.data["fss_node_3"])["_identity"]

                # Edit ONLY node 2's port without _id fields
                srv.reset_ops()
                n2_edited = dict(n2, port="8443")
                write_jsonl(inp, [n1, n2_edited, n3])
                args = (
                    ["sync-source", "--source-tag", "1111", "--input", str(inp), "--reuse-ids"]
                    if cmd_kind == "sync-source"
                    else ["json2node", "--input", str(inp), "--mode", "replace", "--reuse-ids"]
                )
                res2 = self._run_nt(srv, args)
                self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
                self.assertEqual(srv.data["fss_node_order"], "1,2,3")
                self.assertEqual(srv.data["fss_node_current"], "2")
                self.assertEqual(srv.data["ssconf_basic_node"], "2")
                self.assertEqual(srv.data["fss_node_failover_backup"], "3")
                self.assertEqual(srv.node_sets(), ["fss_node_2"])
                self.assertEqual(srv.node_removes(), [])
                n2_after = b64_decode_json(srv.data["fss_node_2"])
                self.assertEqual(n2_after["port"], "8443")
                self.assertEqual(n2_after["_rev"], 2)

    def test_append_mode_cannot_clobber_other_source_id(self):
        # P1-2 regression: json2node --mode append --reuse-ids with an incoming _id owned by
        # another subscription (or different source) must NOT overwrite that node.
        with tempfile.TemporaryDirectory() as tmp:
            srv = RecordingSkipdServer({"fss_data_schema": "2"})
            self.addCleanup(srv.close)
            inp = Path(tmp) / "nodes.jsonl"
            node_a = {
                "name": "A-1",
                "type": "5",
                "mode": "2",
                "server": "a1.example.com",
                "port": "443",
                "password": "pa1",
                "group": "SubA_1111",
                "_b64_mode": "raw",
                "_source": "subscribe",
                "_profile_id": "1",
            }
            node_b = {
                "name": "B-1",
                "type": "5",
                "mode": "2",
                "server": "b1.example.com",
                "port": "443",
                "password": "pb1",
                "group": "SubB_2222",
                "_b64_mode": "raw",
                "_source": "subscribe",
                "_profile_id": "2",
            }
            write_jsonl(inp, [node_a, node_b])
            res1 = self._run_nt(srv, ["json2node", "--input", str(inp), "--mode", "replace", "--reuse-ids"])
            self.assertEqual(res1.returncode, 0, res1.stderr)
            self.assertEqual(srv.data["fss_node_order"], "1,2")

            # Append a SubA node carrying _id="2" (which belongs to SubB)
            srv.reset_ops()
            node_a2_spoof = dict(node_a, _id="2", name="A-2", server="a2.example.com", password="pa2")
            write_jsonl(inp, [node_a2_spoof])
            res2 = self._run_nt(srv, ["json2node", "--input", str(inp), "--mode", "append", "--reuse-ids"])
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            self.assertEqual(srv.data["fss_node_order"], "1,2,3")
            self.assertEqual(b64_decode_json(srv.data["fss_node_2"])["server"], "b1.example.com")
            self.assertNotIn("fss_node_2", srv.node_sets())
            self.assertEqual(srv.node_sets(), ["fss_node_3"])
            self.assertEqual(b64_decode_json(srv.data["fss_node_3"])["server"], "a2.example.com")

            # Also test manual user node carrying _id="2" (owned by SubB)
            srv.reset_ops()
            user_spoof = {
                "_id": "2",
                "name": "Manual-1",
                "type": "5",
                "mode": "2",
                "server": "m1.example.com",
                "port": "443",
                "password": "pm1",
                "_b64_mode": "raw",
                "_source": "user",
            }
            write_jsonl(inp, [user_spoof])
            res3 = self._run_nt(srv, ["json2node", "--input", str(inp), "--mode", "append", "--reuse-ids"])
            self.assertEqual(res3.returncode, 0, res3.stdout + res3.stderr)
            self.assertEqual(srv.data["fss_node_order"], "1,2,3,4")
            self.assertEqual(b64_decode_json(srv.data["fss_node_2"])["server"], "b1.example.com")
            self.assertNotIn("fss_node_2", srv.node_sets())
            self.assertEqual(b64_decode_json(srv.data["fss_node_4"])["server"], "m1.example.com")


if __name__ == "__main__":
    unittest.main()
