"""Exercise the actual installer in private directories, without router privileges."""
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest

from test_p2_regressions import ROOT, shell_function


class XrayInstallTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.core = self.root / "bin/xray"
        self.data = self.root / "data/xray"
        self.src = self.root / "new"
        self.core.parent.mkdir()
        self.data.parent.mkdir()
        self.src.write_text("#!/bin/sh\necho Xray new\n")
        self.lib = (ROOT / "fancyss/scripts/ss_xray_install.sh").read_text()
        self.lib = self.lib.replace("/koolshare/bin/xray", str(self.core))
        self.lib = self.lib.replace("=/data/xray", "=" + str(self.data))
        self.lib = self.lib.replace("/tmp/fancyss_xray_install.lock", str(self.root / "lock"))
        self.lib += """
echo_date(){ echo "$@"; }
df(){ echo "ubi:data 17200 5412 10876 33% /data"; }
"""
        self.shell = ["busybox", "sh"] if shutil.which("busybox") else ["sh"]

    def run_script(self, code, ok=True):
        result = subprocess.run(self.shell + ["-c", self.lib + code], cwd=self.root,
                                capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode == 0, ok, result)
        self.assertFalse((self.root / "lock").exists())
        self.assertFalse(list(self.root.glob("*/xray.install.*")))
        return result.stdout

    plan = 'xri_stage ./new && xri_activate && xri_commit\n'

    def test_missing_and_repeat(self):
        self.run_script(self.plan)
        self.assertEqual(self.core.readlink(), self.data)
        self.assertEqual(self.core.read_bytes(), self.src.read_bytes())
        inode = self.core.stat().st_ino
        self.run_script("cp(){ return 1; }\n" + self.plan)
        self.assertEqual(self.core.stat().st_ino, inode)

    def test_data_copy_link_and_space_fallback(self):
        for mock in ['cp(){ case "$2" in */data/*) return 1;; esac; /bin/cp "$@"; }',
                     'ln(){ return 1; }', 'df(){ echo "ubi:data 100 99 1 99% /data"; }']:
            with self.subTest(mock=mock):
                self.run_script(mock + "\n" + self.plan)
                self.assertFalse(self.core.is_symlink())
                self.assertEqual(self.core.read_bytes(), self.src.read_bytes())
                self.assertFalse(self.data.exists())
                self.core.unlink()

    def test_bad_input_or_write_preserves_old(self):
        self.core.write_text("old")
        for mock in ["cp(){ return 1; }", "chmod(){ return 1; }", "mv(){ return 1; }",
                     "cp(){ echo truncated > \"$2\"; }",
                     "echo broken > new", "rm new"]:
            with self.subTest(mock=mock):
                self.run_script(mock + "\n" + self.plan, ok=False)
                self.assertEqual(self.core.read_text(), "old")

    def test_post_install_probe_failure_rolls_back(self):
        self.data.write_text("old")
        self.core.symlink_to(self.data)
        self.src.write_text('#!/bin/sh\ncase "$0" in */bin/xray) exit 1;; esac\necho Xray new\n')
        self.run_script(self.plan, ok=False)
        self.assertEqual(self.core.readlink(), self.data)
        self.assertEqual(self.data.read_text(), "old")

    def test_link_publish_failure(self):
        self.run_script('mv(){ [ "$3" != "$xri_bin" ] && /bin/mv "$@"; }\n' + self.plan, ok=False)
        self.assertFalse(self.core.is_symlink())
        self.assertFalse(self.data.exists())

    def test_broken_link_and_failed_offload(self):
        self.core.symlink_to(self.data)
        self.run_script('df(){ :; }\n' + self.plan)
        self.assertFalse(self.core.is_symlink())
        self.assertEqual(self.core.read_bytes(), self.src.read_bytes())

    def test_abort_after_activation_restores_regular_and_symlink(self):
        self.core.write_text("old")
        for layout in ["regular", "link"]:
            with self.subTest(layout=layout):
                if layout == "link":
                    self.core.rename(self.data)
                    self.core.symlink_to(self.data)
                self.run_script("df(){ :; }\nxri_stage ./new && xri_activate || exit 2\n"
                                'grep -q new "$xri_bin" || exit 3\nexit 9\n', ok=False)
                self.assertEqual(self.core.is_symlink(), layout == "link")
                self.assertEqual(self.core.read_text(), "old")

    def test_standalone_download_and_checksum_errors(self):
        self.core.write_text("old")
        code = shell_function("fancyss/scripts/ss_xray.sh", "update_now")
        code = code.replace("/tmp/xray-update.", str(self.root / "xray-update."))
        for failure in ["network", "checksum"]:
            out = self.run_script(code + "\nfailure=" + failure + """
ARCH=armv7
curl(){
    [ "$failure" != network ] || return 1
    for last do :; done
    case "$last" in
        */md5sum.txt) echo "bad  xray_armv7" > "$last";;
        *) cp ./new "$last";;
    esac
}
install_binary(){ echo installed; }
update_now v1
""", ok=False)
            self.assertNotIn("installed", out)
            self.assertEqual(self.core.read_text(), "old")
            self.assertFalse(list(self.root.glob("xray-update.*")))

    def test_standalone_restart_failure(self):
        self.core.write_text("#!/bin/sh\necho Xray old\n")
        self.core.chmod(0o755)
        code = shell_function("fancyss/scripts/ss_xray.sh", "install_binary")
        code = code.replace("/koolshare/perp", str(self.root / "perp"))
        out = self.run_script(code + """
pidof(){ [ -f stopped ] || echo 123; }
killall(){ touch stopped; }
sleep(){ :; }
start_xray(){ "$xri_bin" -version | tee -a attempts | grep -q old; }
xri_stage ./new && install_binary
""", ok=False)
        self.assertNotIn("更新成功", out)
        self.assertEqual((self.root / "attempts").read_text(), "Xray new\nXray old\n")
        self.assertIn("Xray old", self.core.read_text())

    def test_failed_package_extraction_and_exit_status(self):
        code = shell_function("fancyss/scripts/ss_update.sh", "install_fancyss")
        code = code.replace("/tmp/", str(self.root) + "/") + "\ninstall_fancyss\n"
        (self.root / "installer").write_text("touch executed; exit 17\n")
        archive = self.root / "shadowsocks.tar.gz"
        archive.write_bytes(b"bad")
        self.run_script(code, ok=False)
        for has_core in [False, True]:
            with tarfile.open(archive, "w:gz") as tar:
                tar.add(self.root / "installer", "shadowsocks/install.sh")
                if has_core:
                    tar.add(self.src, "shadowsocks/bin/xray")
            out = self.run_script(code, ok=False)
            self.assertEqual((self.root / "executed").exists(), has_core)
            if has_core:
                self.assertIn("17", out)

    def test_installer_order(self):
        installer = shell_function("fancyss/install.sh", "install_now")
        self.assertNotIn("rm -rf /koolshare/bin/xray", installer)
        self.assertNotIn("rm -rf /data/xray", installer)
        self.assertNotIn('_BINS="xray ', installer)
        steps = [
            'precheck_install_space "readonly"',
            'xri_stage ',
            'precheck_install_space "post_stage"',
            'ssconfig.sh stop',
            'rm -rf /koolshare/ss/*',
            'xri_activate',
            'xri_verify ',
            'xri_commit',
            'dbus set ss_basic_version_local=',
        ]
        indices = [installer.index(step) for step in steps]
        self.assertEqual(indices, sorted(indices))


class InstallSpacePrecheckTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.ks = self.root / "koolshare"
        self.data = self.root / "data"
        self.pkg = self.root / "shadowsocks"
        for sub in ("bin", "ss/postscripts", "scripts", "webs", "res"):
            (self.ks / sub).mkdir(parents=True)
        self.data.mkdir()
        for sub in ("bin", "ss", "scripts", "webs", "res"):
            (self.pkg / sub).mkdir(parents=True)
        self.shell = ["busybox", "sh"] if shutil.which("busybox") else ["sh"]
        self.funcs = "\n\n".join(
            shell_function("fancyss/install.sh", name)
            for name in (
                "md5_file",
                "install_fs_avail_kb",
                "install_path_size_kb",
                "install_path_size_kb_strict",
                "install_reclaimable_jffs_kb",
                "install_reclaimable_data_kb",
                "install_data_offload_bins",
                "precheck_install_space",
            )
        )
        self.xri_lib = (ROOT / "fancyss/scripts/ss_xray_install.sh").read_text()
        self.xri_lib = self.xri_lib.replace("/koolshare/bin/xray", str(self.ks / "bin/xray"))
        self.xri_lib = self.xri_lib.replace("=/data/xray", "=" + str(self.data / "xray"))
        self.xri_lib = self.xri_lib.replace("/tmp/fancyss_xray_install.lock", str(self.root / "xri.lock"))

    def write_sized(self, path: Path, kb: int, header: bytes = b"") -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        payload = header + b"A" * max(0, kb * 1024 - len(header))
        path.write_bytes(payload)

    def make_exec_xray(self, path: Path, kb: int, tag: str) -> None:
        hdr = f"#!/bin/sh\necho Xray {tag}\n# ".encode("ascii")
        self.write_sized(path, kb, hdr)
        path.chmod(0o755)

    def run_precheck(self, df_body: str, extra: str, fs_type: str = "ext4") -> subprocess.CompletedProcess:
        script = f"""
set -u
FSS_INSTALL_KS_ROOT="{self.ks}"
FSS_INSTALL_DATA_ROOT="{self.data}"
TMPDIR="{self.root}"
DIR="{self.pkg}"
echo_date() {{ echo "$@"; }}
mount() {{ echo "/dev/mtdblock0 on /jffs type {fs_type} (rw)"; }}
curl() {{ echo "Features: none"; }}
which() {{ return 1; }}
df() {{
cat <<'EOF'
Filesystem 1024-blocks Used Available Capacity Mounted on
{df_body}
EOF
}}
{self.funcs}
{self.xri_lib}
{extra}
"""
        return subprocess.run(self.shell + ["-c", script], cwd=self.root, capture_output=True, text=True, timeout=15)

    def test_reclaimable_excludes_kept_core_symlinks_and_user_pscripts(self):
        self.make_exec_xray(self.ks / "bin/xray", 400, "old")
        self.make_exec_xray(self.data / "xray", 400, "old-data")
        self.write_sized(self.ks / "ss/postscripts/P01custom.sh", 300)
        self.write_sized(self.ks / "ss/ssconfig.sh", 200)
        self.write_sized(self.data / "hysteria2", 500)
        (self.ks / "bin/hysteria2").symlink_to(self.data / "hysteria2")
        self.write_sized(self.ks / "bin/smartdns", 150)

        res = self.run_precheck(
            "/dev/jffs 10000 5000 5000 50% /jffs\n/dev/data 10000 5000 5000 50% /data",
            'echo "JFFS=$(install_reclaimable_jffs_kb)"\necho "DATA=$(install_reclaimable_data_kb)"\n',
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        vals = dict(line.split("=", 1) for line in res.stdout.splitlines() if "=" in line)
        jffs_rec = int(vals["JFFS"])
        data_rec = int(vals["DATA"])
        # JFFS reclaim should include ssconfig.sh (~200KB) + smartdns (~150KB) = ~350KB,
        # NOT xray (400KB), NOT P01custom.sh (300KB), NOT symlinked hysteria2 (500KB).
        self.assertGreaterEqual(jffs_rec, 300)
        self.assertLess(jffs_rec, 500)
        # DATA reclaim should include hysteria2 (~500KB), NOT /data/xray (400KB).
        self.assertGreaterEqual(data_rec, 450)
        self.assertLess(data_rec, 650)

    def test_fresh_upgrade_reuse_data_fallback_and_no_double_count(self):
        self.make_exec_xray(self.pkg / "bin/xray", 400, "v2")
        self.write_sized(self.pkg / "bin/hysteria2", 300)
        self.write_sized(self.pkg / "ss/payload.bin", 200)

        # 1. Fresh install with /data available: Xray + hysteria2 go to /data, only ~200KB + 2048KB margin on /jffs
        for fs_type in ("ext4", "jffs2"):
            with self.subTest(fs_type=fs_type):
                res = self.run_precheck(
                    "/dev/jffs 10000 7500 2500 75% /jffs\n/dev/data 10000 8000 2000 80% /data",
                    'precheck_install_space readonly "$DIR"',
                    fs_type=fs_type,
                )
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertIn("Xray计划=stage:/data", res.stdout)
                self.assertFalse(list(self.root.glob("fss_precheck_size.*.tar.gz")))
                self.assertFalse(list(self.root.glob("fss_precheck_tree.*")))

        # 2. Same fresh install when /data is unavailable: must count Xray (400) + hysteria2 (300) + payload (200) + 2048 on /jffs
        res_nodata = self.run_precheck(
            "/dev/jffs 10000 7500 2500 75% /jffs",
            f'FSS_INSTALL_DATA_ROOT="{self.root}/missing_data"\nprecheck_install_space readonly "$DIR"',
        )
        self.assertNotEqual(res_nodata.returncode, 0)
        self.assertIn("/data 不可用或不可写", res_nodata.stdout)
        self.assertIn("/jffs 分区空间不足", res_nodata.stdout)

        # 3. Same-core reuse: identical Xray already installed on /jffs -> Xray delta is 0!
        shutil.copy2(self.pkg / "bin/xray", self.ks / "bin/xray")
        res_reuse = self.run_precheck(
            "/dev/jffs 10000 7400 2600 74% /jffs\n/dev/data 10000 9000 1000 90% /data",
            'precheck_install_space readonly "$DIR"',
        )
        self.assertEqual(res_reuse.returncode, 0, res_reuse.stdout + res_reuse.stderr)
        self.assertIn("Xray计划=reuse", res_reuse.stdout)
        self.assertIn("Xray暂存0KB", res_reuse.stdout)

        # 4. Different-core staging on /jffs: post_stage must NOT double-count already-staged Xray
        self.make_exec_xray(self.ks / "bin/xray", 400, "v1")
        res_stage = self.run_precheck(
            "/dev/jffs 10000 7000 3000 70% /jffs\n/dev/data 10000 9900 100 99% /data",
            'precheck_install_space readonly "$DIR" && xri_stage "$DIR/bin/xray" && rm -f "$DIR/bin/xray" && precheck_install_space post_stage "$DIR" && xri_commit',
        )
        self.assertEqual(res_stage.returncode, 0, res_stage.stdout + res_stage.stderr)
        self.assertIn("安装前空间预检(post_stage)：Xray计划=staged:", res_stage.stdout)
        self.assertIn("Xray暂存0KB", res_stage.stdout)
        self.assertFalse((self.root / "xri.lock").exists())

    def test_tight_space_and_abnormal_df_abort_cleanly_without_touching_service_or_files(self):
        self.make_exec_xray(self.pkg / "bin/xray", 400, "v2")
        self.write_sized(self.pkg / "ss/payload.bin", 300)
        self.make_exec_xray(self.data / "xray", 400, "v1")
        (self.ks / "bin/xray").symlink_to(self.data / "xray")
        pscript = self.ks / "ss/postscripts/P01keep.sh"
        pscript.write_text("#!/bin/sh\necho keep\n")
        old_cfg = self.ks / "ss/ssconfig.sh"
        old_cfg.write_text("#!/bin/sh\necho old\n")

        # Tight space after xri_stage: post_stage fails -> xri_rollback cleans lock & stage dir, old link/files/service untouched
        res_tight = self.run_precheck(
            "/dev/jffs 10000 8000 2000 80% /jffs\n/dev/data 10000 8000 2000 80% /data",
            """
precheck_install_space readonly "$DIR" && touch "$ROOT_STOP_CALLED"
exit_code=$?
exit $exit_code
""",
        )
        self.assertNotEqual(res_tight.returncode, 0)
        self.assertFalse((self.root / "xri.lock").exists())
        self.assertEqual((self.ks / "bin/xray").readlink(), self.data / "xray")
        self.assertEqual(pscript.read_text(), "#!/bin/sh\necho keep\n")
        self.assertEqual(old_cfg.read_text(), "#!/bin/sh\necho old\n")
        self.assertFalse(list(self.root.glob("fss_precheck_size.*.tar.gz")))

        # Stage succeeds on /data, then post_stage fails because /jffs dropped -> xri_rollback cleans lock & staged copy!
        res_post_fail = self.run_precheck(
            "/dev/jffs 10000 7000 3000 70% /jffs\n/dev/data 10000 8000 2000 80% /data",
            """
xri_stage "$DIR/bin/xray" || exit 2
df() {
cat <<'EOF'
Filesystem 1024-blocks Used Available Capacity Mounted on
/dev/jffs 10000 8500 1500 85% /jffs
/dev/data 10000 8500 1500 85% /data
EOF
}
precheck_install_space post_stage "$DIR" || exit 1
touch should_not_reach
""",
        )
        self.assertNotEqual(res_post_fail.returncode, 0)
        self.assertFalse((self.root / "should_not_reach").exists())
        self.assertFalse((self.root / "xri.lock").exists())
        self.assertFalse(list(self.data.glob("xray.install.*")))
        self.assertFalse(list((self.ks / "bin").glob("xray.install.*")))
        self.assertEqual((self.ks / "bin/xray").readlink(), self.data / "xray")
        self.assertIn("Xray v1", (self.data / "xray").read_text())

        # Abnormal df readings (empty, non-numeric, negative) must all fail non-zero cleanly
        for bad_df in ("", "/dev/jffs 10000 5000 NaN 50% /jffs", "/dev/jffs 10000 5000 -10 50% /jffs"):
            with self.subTest(bad_df=bad_df):
                res_bad = self.run_precheck(bad_df, 'precheck_install_space readonly "$DIR"')
                self.assertNotEqual(res_bad.returncode, 0)
                self.assertIn("df 读数异常", res_bad.stdout)
                self.assertFalse(list(self.root.glob("fss_precheck_size.*.tar.gz")))
                self.assertFalse(list(self.root.glob("fss_precheck_tree.*")))

    def test_jffs2_precheck_matches_final_compressed_tar_size_exactly(self):
        # P1-4 regression: subtracting uncompressed offload size from compressed tar underestimated JFFS2 need.
        # Mix compressible offload bins (high compression ratio) with incompressible JFFS payload so any
        # naive subtraction severely underestimates the remaining tar.gz size!
        import os as _os
        import re as _re

        # Ensure reclaimable JFFS is 0 across both APFS and Linux ext4 (empty dirs take 4KB on ext4)
        shutil.rmtree(self.ks / "ss/postscripts", ignore_errors=True)
        self.make_exec_xray(self.pkg / "bin/xray", 400, "same")
        shutil.copy2(self.pkg / "bin/xray", self.ks / "bin/xray")
        # Compressible 1000KB hysteria2 (goes to /data) — compresses down to ~4KB in tar.gz!
        self.write_sized(self.pkg / "bin/hysteria2", 1000)
        # Incompressible 600KB payload staying on /jffs — stays ~600KB in tar.gz!
        (self.pkg / "ss/random.bin").write_bytes(_os.urandom(600 * 1024))

        # Compute exact final check tar.gz size (shadowsocks without xray & hysteria2)
        final_stage = self.root / "final_check/shadowsocks"
        shutil.copytree(self.pkg, final_stage)
        (final_stage / "bin/xray").unlink()
        (final_stage / "bin/hysteria2").unlink()
        final_tar = self.root / "final_check/test_size.tar.gz"
        subprocess.run(["tar", "-cz", "-f", str(final_tar), "-C", str(self.root / "final_check"), "shadowsocks"], check=True)
        final_pack_kb = int(subprocess.check_output(["du", "-sk", str(final_tar)], text=True).split()[0])
        final_margin = max(2048, final_pack_kb // 10)
        final_need = final_pack_kb + final_margin

        # Test at final_need (tight boundary): precheck MUST reject (never pass precheck then fail final check!)
        res_tight = self.run_precheck(
            f"/dev/jffs 20000 10000 {final_need} 50% /jffs\n/dev/data 20000 10000 5000 50% /data",
            'precheck_install_space readonly "$DIR"',
            fs_type="jffs2",
        )
        self.assertNotEqual(res_tight.returncode, 0, res_tight.stdout)
        m = _re.search(r"预计峰值需(\d+)KB（候选包大小(\d+)KB", res_tight.stdout)
        self.assertIsNotNone(m, res_tight.stdout)
        self.assertEqual(int(m.group(2)), final_pack_kb)
        self.assertEqual(int(m.group(1)), final_need)

        # Test at final_need + 1: BOTH readonly and post_stage MUST pass with identical exact need!
        res_ok = self.run_precheck(
            f"/dev/jffs 20000 10000 {final_need + 1} 50% /jffs\n/dev/data 20000 10000 5000 50% /data",
            'precheck_install_space readonly "$DIR" && xri_stage "$DIR/bin/xray" && rm -f "$DIR/bin/xray" && precheck_install_space post_stage "$DIR" && xri_commit',
            fs_type="jffs2",
        )
        self.assertEqual(res_ok.returncode, 0, res_ok.stdout + res_ok.stderr)
        needs = [int(x) for x in _re.findall(r"预计峰值需(\d+)KB", res_ok.stdout)]
        self.assertEqual(needs, [final_need, final_need])
        self.assertFalse(list(self.root.glob("fss_precheck_tree.*")))
        self.assertFalse(list(self.root.glob("fss_precheck_size.*.tar.gz")))

    def test_du_failure_on_required_space_aborts_precheck_while_reclaim_degrades_to_zero(self):
        # P1-3 regression: du failure/garbage/0 on required candidate package, tar, xray, or offload
        # binary MUST fail precheck (never degrade to 0KB and pass!), while du failure on reclaimable
        # old files safely degrades to 0KB.
        self.make_exec_xray(self.pkg / "bin/xray", 400, "v2")
        self.write_sized(self.pkg / "bin/hysteria2", 300)
        self.write_sized(self.pkg / "ss/payload.bin", 500)
        self.write_sized(self.ks / "ss/old.bin", 200)

        for label, du_stub in (
            ("all_fail", "du() { return 1; }"),
            ("nan_output", "du() { echo 'NaN /tmp'; }"),
            ("zero_output", "du() { echo '0 /tmp'; }"),
            (
                "tar_only_fail",
                'du() { case "$*" in *fss_precheck_size*.tar.gz*) return 1 ;; *) command du "$@" ;; esac; }',
            ),
            (
                "tree_only_fail",
                'du() { case "$*" in *fss_precheck_tree*) return 1 ;; *) command du "$@" ;; esac; }',
            ),
        ):
            with self.subTest(case=label):
                res = self.run_precheck(
                    "/dev/jffs 20000 10000 9000 50% /jffs\n/dev/data 20000 10000 5000 50% /data",
                    f"{du_stub}\nprecheck_install_space readonly \"$DIR\"\n",
                    fs_type="jffs2",
                )
                self.assertNotEqual(res.returncode, 0, res.stdout)
                self.assertIn("du 读数异常", res.stdout)
                self.assertFalse(list(self.root.glob("fss_precheck_tree.*")))
                self.assertFalse(list(self.root.glob("fss_precheck_size.*.tar.gz")))

        # Reclaimable du failure ONLY (required paths succeed) -> reclaim degrades to 0KB safely
        res_reclaim_fail = self.run_precheck(
            "/dev/jffs 20000 10000 9000 50% /jffs\n/dev/data 20000 10000 5000 50% /data",
            f'du() {{ case "$*" in *{self.ks}*|*{self.data}*) return 1 ;; *) command du "$@" ;; esac; }}\nprecheck_install_space readonly "$DIR"\n',
            fs_type="jffs2",
        )
        self.assertEqual(res_reclaim_fail.returncode, 0, res_reclaim_fail.stdout + res_reclaim_fail.stderr)
        self.assertIn("可回收0KB", res_reclaim_fail.stdout)


if __name__ == "__main__":
    unittest.main()
