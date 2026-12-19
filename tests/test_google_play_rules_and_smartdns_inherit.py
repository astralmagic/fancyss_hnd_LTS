from __future__ import annotations

import base64
import gzip
import hashlib
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SSCONFIG = ROOT / "fancyss/ss/ssconfig.sh"
UPDATE_RULES = ROOT / "rules_ng/update_rules.sh"
UPDATE_GEODATA = ROOT / "scripts/update_geodata_assets.sh"

EXCLUDED_GOOGLE_PLAY_DOMAINS = (
    "redirector.xn--ngstr-lra8j.com",
    "redirector.gvt1.com",
    "redirector.gcpcdn.gvt1.com",
    "redirector.offline-maps.gvt1.com",
    "redirector.snap.gvt1.com",
    "redirector.c.play.google.com",
    "c.android.clients.google.com",
    "safebrowsing.googleapis.com",
)
KEPT_DIRECT_GOOGLE_DOMAINS = (
    "dl.google.com",
    "fonts.googleapis.com",
)


def read_varint(buf: bytes, pos: int) -> tuple[int, int]:
    val = 0
    shift = 0
    while True:
        b = buf[pos]
        pos += 1
        val |= (b & 0x7F) << shift
        if not (b & 0x80):
            return val, pos
        shift += 7


def iter_pb_fields(buf: bytes):
    pos = 0
    n = len(buf)
    while pos < n:
        raw, pos = read_varint(buf, pos)
        num, wt = raw >> 3, raw & 0x07
        if wt == 0:
            val, pos = read_varint(buf, pos)
            yield num, wt, val
        elif wt == 1:
            yield num, wt, buf[pos : pos + 8]
            pos += 8
        elif wt == 2:
            ln, pos = read_varint(buf, pos)
            yield num, wt, buf[pos : pos + ln]
            pos += ln
        elif wt == 5:
            yield num, wt, buf[pos : pos + 4]
            pos += 4
        else:
            raise ValueError(f"unsupported protobuf wire type: {wt}")


def parse_geosite_categories(dat_path: Path, wanted: set[str]) -> dict[str, set[str]]:
    raw = dat_path.read_bytes()
    result: dict[str, set[str]] = {}
    for num, wt, entry in iter_pb_fields(raw):
        if num != 1 or wt != 2:
            continue
        cc = ""
        code = ""
        domains: list[bytes] = []
        for fnum, fwt, fval in iter_pb_fields(entry):
            if fnum == 1 and fwt == 2:
                cc = fval.decode("utf-8")
            elif fnum == 4 and fwt == 2:
                code = fval.decode("utf-8")
            elif fnum == 2 and fwt == 2:
                domains.append(fval)
        cat = (cc or code).lower()
        if cat not in wanted:
            continue
        vals: set[str] = set()
        for dom_msg in domains:
            for dnum, dwt, dval in iter_pb_fields(dom_msg):
                if dnum == 2 and dwt == 2:
                    vals.add(dval.decode("utf-8").lower())
        result[cat] = vals
    return result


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


class GooglePlayRulesAndGeodataTests(unittest.TestCase):
    def test_committed_rules_and_compiled_geosite_dat_match_policy(self):
        # 1. Verify rules_ng and fancyss/ss/rules mirrors are identical
        for rel in ("chnlist.gz", "gfwlist.gz", "google_china.txt", "rules.json.js"):
            self.assertEqual(
                (ROOT / "rules_ng" / rel).read_bytes(),
                (ROOT / "fancyss/ss/rules" / rel).read_bytes(),
                f"package mirror out of sync for {rel}",
            )

        chnlist = set(gzip.decompress((ROOT / "rules_ng/chnlist.gz").read_bytes()).decode("utf-8").splitlines())
        gfwlist = set(gzip.decompress((ROOT / "rules_ng/gfwlist.gz").read_bytes()).decode("utf-8").splitlines())
        google_china = set((ROOT / "rules_ng/google_china.txt").read_text(encoding="utf-8").splitlines())

        for dom in EXCLUDED_GOOGLE_PLAY_DOMAINS:
            self.assertNotIn(dom, chnlist, f"{dom} must be removed from chnlist.gz")
            self.assertNotIn(dom, google_china, f"{dom} must be removed from google_china.txt")
        for dom in KEPT_DIRECT_GOOGLE_DOMAINS:
            self.assertIn(dom, chnlist, f"{dom} must remain in chnlist.gz")
            self.assertIn(dom, google_china, f"{dom} must remain in google_china.txt")
        self.assertIn("googleapis.cn", gfwlist)

        # 2. Verify rules.json.js hashes and counts
        manifest = json.loads((ROOT / "rules_ng/rules.json.js").read_text(encoding="utf-8"))
        self.assertEqual(
            manifest["chnlist"]["md5"],
            hashlib.md5((ROOT / "rules_ng/chnlist.gz").read_bytes()).hexdigest(),
        )
        self.assertEqual(manifest["chnlist"]["count"], str(len(chnlist)))
        self.assertEqual(
            manifest["gfwlist"]["md5"],
            hashlib.md5((ROOT / "rules_ng/gfwlist.gz").read_bytes()).hexdigest(),
        )
        self.assertEqual(manifest["gfwlist"]["count"], str(len(gfwlist)))
        self.assertEqual(
            manifest["google_china"]["md5"],
            hashlib.md5((ROOT / "rules_ng/google_china.txt").read_bytes()).hexdigest(),
        )
        self.assertEqual(manifest["google_china"]["count"], str(len(google_china)))

        # 3. Verify rules_ng2/site/{cn,google-cn,gfw}.txt and compiled geosite.dat + mirror
        self.assertEqual(
            (ROOT / "rules_ng2/dat/geosite.dat").read_bytes(),
            (ROOT / "fancyss/ss/rules_ng2/dat/geosite.dat").read_bytes(),
        )
        site_cn = set((ROOT / "rules_ng2/site/cn.txt").read_text(encoding="utf-8").splitlines())
        site_gcn = set((ROOT / "rules_ng2/site/google-cn.txt").read_text(encoding="utf-8").splitlines())
        site_gfw = set((ROOT / "rules_ng2/site/gfw.txt").read_text(encoding="utf-8").splitlines())

        dat_cats = parse_geosite_categories(ROOT / "rules_ng2/dat/geosite.dat", {"cn", "google-cn", "gfw"})
        self.assertEqual(set(dat_cats.keys()), {"cn", "google-cn", "gfw"})

        for dom in EXCLUDED_GOOGLE_PLAY_DOMAINS:
            self.assertNotIn(f"domain:{dom}", site_cn)
            self.assertNotIn(f"domain:{dom}", site_gcn)
            self.assertNotIn(dom, dat_cats["cn"], f"{dom} must not exist in compiled geosite.dat:cn")
            self.assertNotIn(dom, dat_cats["google-cn"], f"{dom} must not exist in compiled geosite.dat:google-cn")
        for dom in KEPT_DIRECT_GOOGLE_DOMAINS:
            self.assertIn(f"domain:{dom}", site_cn)
            self.assertIn(f"domain:{dom}", site_gcn)
            self.assertIn(dom, dat_cats["cn"])
            self.assertIn(dom, dat_cats["google-cn"])
        self.assertIn("domain:googleapis.cn", site_gfw)
        self.assertIn("googleapis.cn", dat_cats["gfw"])

        # Mode 7 DAT export and gzip fallback must have equivalent suffix-match semantics
        # (domain-list-community compacts redundant subdomains when a parent suffix is present)
        def covered_by(domain: str, domain_set: set[str]) -> bool:
            parts = domain.split(".")
            for i in range(len(parts)):
                if ".".join(parts[i:]) in domain_set:
                    return True
            return False

        self.assertTrue(dat_cats["gfw"].issubset(gfwlist))
        for dom in {line.split(":", 1)[1] for line in site_gfw}:
            self.assertTrue(covered_by(dom, dat_cats["gfw"]), f"{dom} not covered by geosite.dat:gfw")
        self.assertTrue(dat_cats["cn"].issubset(chnlist))
        self.assertTrue(dat_cats["google-cn"].issubset(google_china))
        for dom in EXCLUDED_GOOGLE_PLAY_DOMAINS:
            self.assertFalse(covered_by(dom, dat_cats["cn"]), f"{dom} must not match geosite.dat:cn")
            self.assertFalse(covered_by(dom, dat_cats["google-cn"]), f"{dom} must not match geosite.dat:google-cn")
        for dom in KEPT_DIRECT_GOOGLE_DOMAINS:
            self.assertTrue(covered_by(dom, dat_cats["cn"]))
            self.assertTrue(covered_by(dom, dat_cats["google-cn"]))
        self.assertTrue(covered_by("googleapis.cn", dat_cats["gfw"]))

    def test_daily_update_guard_strips_reintroduced_google_play_domains_and_forces_googleapis_cn(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            work = root / "rules_ng"
            work.mkdir()
            (work / "rules.json.js").write_text("{}\n")
            fixtures = root / "fixtures"
            fixtures.mkdir()

            autoproxy = base64.b64encode(b"[AutoProxy 0.2.9]\n||google.com\n||gvt1.com\n").decode("ascii")
            (fixtures / "official").write_text(autoproxy)
            (fixtures / "loukky").write_text(autoproxy)
            (fixtures / "loyal").write_text("googleapis.com\n")
            (fixtures / "pexcn").write_text("youtube.com\n")
            (fixtures / "chn.conf").write_text("server=/baidu.com/114.114.114.114\nserver=/cn.bing.com/114.114.114.114\n")
            (fixtures / "apple.conf").write_text("server=/icloud.com/114.114.114.114\n")
            # Simulate upstream re-inserting all 8 excluded Google Play domains!
            google_lines = [f"server=/{d}/114.114.114.114" for d in EXCLUDED_GOOGLE_PLAY_DOMAINS + KEPT_DIRECT_GOOGLE_DOMAINS]
            (fixtures / "google.conf").write_text("\n".join(google_lines) + "\n")

            script = f"""
set -euo pipefail
source "{UPDATE_RULES}"
CURR_PATH="{work}"
RULE_FILE="{work}/rules.json.js"
curl_download() {{
    local url="$1" dest="$2"
    case "$url" in
    *pexcn*) cp "{fixtures}/pexcn" "$dest" ;;
    *gfwlist/gfwlist*) cp "{fixtures}/official" "$dest" ;;
    *Loukky*) cp "{fixtures}/loukky" "$dest" ;;
    *Loyalsoldier*) cp "{fixtures}/loyal" "$dest" ;;
    *accelerated-domains*) cp "{fixtures}/chn.conf" "$dest" ;;
    *apple.china*) cp "{fixtures}/apple.conf" "$dest" ;;
    *google.china*) cp "{fixtures}/google.conf" "$dest" ;;
    *) return 1 ;;
    esac
}}
tmpd="$(mktemp -d)"
trap 'rm -rf "$tmpd"' EXIT
update_gfwlist "$tmpd"
update_chnlist_and_related "$tmpd"
"""
            res = subprocess.run(["bash", "-c", script], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr)

            chn = set(gzip.decompress((work / "chnlist.gz").read_bytes()).decode("utf-8").splitlines())
            gfw = set(gzip.decompress((work / "gfwlist.gz").read_bytes()).decode("utf-8").splitlines())
            gcn = set((work / "google_china.txt").read_text(encoding="utf-8").splitlines())

            for dom in EXCLUDED_GOOGLE_PLAY_DOMAINS:
                self.assertNotIn(dom, chn)
                self.assertNotIn(dom, gcn)
            for dom in KEPT_DIRECT_GOOGLE_DOMAINS:
                self.assertIn(dom, chn)
                self.assertIn(dom, gcn)
            self.assertIn("googleapis.cn", gfw)

            manifest = json.loads((work / "rules.json.js").read_text(encoding="utf-8"))
            self.assertEqual(manifest["chnlist"]["count"], str(len(chn)))
            self.assertEqual(manifest["gfwlist"]["count"], str(len(gfw)))
            self.assertEqual(manifest["google_china"]["count"], str(len(gcn)))
            self.assertEqual(manifest["chnlist"]["md5"], hashlib.md5((work / "chnlist.gz").read_bytes()).hexdigest())
            self.assertEqual(manifest["gfwlist"]["md5"], hashlib.md5((work / "gfwlist.gz").read_bytes()).hexdigest())

    def test_geodata_no_fetch_still_regenerates_pure_local_site_assets(self):
        # Ensure --no-fetch does NOT keep stale site files when local rules_ng sources changed
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "rules_ng").mkdir()
            (root / "rules_ng2/site").mkdir(parents=True)
            (root / "rules_ng/google_china.txt").write_text("dl.google.com\nfonts.googleapis.com\n")
            # Plant a stale site/google-cn.txt that still contains redirector.gvt1.com
            (root / "rules_ng2/site/google-cn.txt").write_text("domain:redirector.gvt1.com\ndomain:dl.google.com\n")
            assets = root / "assets.json"
            assets.write_text(json.dumps({
                "site": [{
                    "id": "google-cn",
                    "mode": "generated",
                    "sources": [{"type": "local_plain_domain_suffix", "path": "rules_ng/google_china.txt"}],
                }]
            }))

            funcs = extract_shell_functions(
                UPDATE_GEODATA,
                "normalize_site_tokens",
                "normalize_site_plain_suffix",
                "emit_source",
                "build_asset_family",
            )
            script = funcs + f"""
REPO_ROOT="{root}"
RULES_ROOT="{root}/rules_ng2"
ASSETS_JSON="{assets}"
TMP_DIR="{root}/tmp"
mkdir -p "$TMP_DIR"
DO_FETCH=0
build_asset_family site
"""
            res = subprocess.run(["bash", "-eu", "-c", script], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr)
            refreshed = set((root / "rules_ng2/site/google-cn.txt").read_text(encoding="utf-8").splitlines())
            self.assertEqual(refreshed, {"domain:dl.google.com", "domain:fonts.googleapis.com"})


class SmartDNSAntiInheritanceTests(unittest.TestCase):
    def test_explicit_direct_subdomains_do_not_inherit_parent_proxy_across_cold_and_hot_reloads(self):
        funcs = extract_shell_functions(
            SSCONFIG,
            "smartdns_format_addr",
            "smartdns_server_flags",
            "fss_dns_sanitize_token",
            "smartdns_append_server_line",
            "smartdns_append_group_servers",
            "smartdns_airport_group_name",
            "smartdns_airport_dns_group_name",
            "smartdns_append_airport_node_servers_by_identity",
            "smartdns_append_ipv6_policy",
            "smartdns_write_chnlist_noipset_domains",
            "smartdns_generate_runtime_conf",
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dns_dir = root / "dns"
            rules_dir = root / "rules"
            dns_dir.mkdir()
            rules_dir.mkdir()

            (dns_dir / "chnlist.txt").write_text(
                "baidu.com\n"
                "dl.google.com\n"
                "fonts.googleapis.com\n"
                "cn.bing.com\n"
            )
            (dns_dir / "gfwlist.txt").write_text(
                "google.com\n"
                "googleapis.com\n"
                "googleapis.cn\n"
                "gvt1.com\n"
            )
            (dns_dir / "black_list.txt").write_text("bing.com\n")
            (dns_dir / "white_list.txt").write_text("apple.com\n")
            (rules_dir / "rotlist.txt").write_text("github.com\n")
            shunt_proxy = root / "shunt_proxy.txt"
            shunt_proxy.write_text("example.org\n")

            patched = funcs.replace("/tmp/ss_node_domains.txt", str(root / "ss_node_domains.txt"))
            patched = patched.replace("/tmp/smartdns_", str(dns_dir / "smartdns_"))

            def render(out_name: str, mode: str = "1") -> tuple[str, set[str]]:
                conf = root / out_name
                script = patched + f"""
FSS_DNS_TMP_DIR="{dns_dir}"
FSS_DNS_RULES_DIR="{rules_dir}"
ss_basic_dns_serverx=0
get_runtime_proxy_mode() {{ echo 7; }}
ipv6_proxy_allows_proxy_aaaa() {{ return 1; }}
proxy_core_supports_udp() {{ return 0; }}
fss_shunt_resolve_proxy_domain_file() {{ FSS_SHUNT_PROXY_DOMAIN_FILE_RESULT="{shunt_proxy}"; }}
fss_airport_special_iter_active_tsv() {{ :; }}
smartdns_group_items_tsv() {{
    if [ "$1" = "chn" ]; then
        printf '1\\037udp\\037ali\\037\\037\\037\\037223.5.5.5\\03753\\037\\037\\037\\037\\n'
    else
        printf '2\\037tcp\\037cf\\037\\037\\037\\0371.1.1.1\\03753\\037\\037\\037\\037\\n'
    fi
}}
smartdns_generate_runtime_conf "{conf}" "{mode}"
"""
                res = subprocess.run(["bash", "-e", "-c", script], capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, res.stderr)
                noipset_path = dns_dir / "smartdns_chnlist_noipset.txt"
                derived = set(noipset_path.read_text(encoding="utf-8").splitlines()) if noipset_path.exists() else set()
                return conf.read_text(encoding="utf-8"), derived

            # 1. Cold start: dl.google.com, fonts.googleapis.com, cn.bing.com derived; baidu.com not needed
            conf_cold, derived_cold = render("cold.conf", mode="1")
            self.assertEqual(derived_cold, {"dl.google.com", "fonts.googleapis.com", "cn.bing.com"})
            self.assertIn(f"domain-set -name chnlist_noipset -file {dns_dir}/smartdns_chnlist_noipset.txt", conf_cold)
            self.assertIn(
                "domain-rules /domain-set:chnlist_noipset/ -p #4:chnlist,#6:chnlist6 -c ping,tcp:80,tcp:443 -r first-ping -d yes -n chn",
                conf_cold,
            )
            # chnlist_noipset rule must appear AFTER proxy domain-rules
            self.assertGreater(
                conf_cold.index("domain-rules /domain-set:chnlist_noipset/"),
                conf_cold.index("domain-rules /domain-set:rotlist/"),
            )
            # Mode 1 AAAA policy must exempt chnlist_noipset from parent #6 blocking
            self.assertIn("address /domain-set:chnlist_noipset/-6", conf_cold)

            # 2a. Adding a descendant subdomain (foo.dl.google.com) to shunt_proxy or black_list
            # must NOT drop parent direct exception dl.google.com from chnlist_noipset!
            shunt_proxy.write_text("example.org\nfoo.dl.google.com\n")
            conf_sub_proxy, derived_sub_proxy = render("sub_proxy.conf", mode="1")
            self.assertEqual(derived_sub_proxy, {"dl.google.com", "fonts.googleapis.com", "cn.bing.com"})
            self.assertIn("address /domain-set:chnlist_noipset/-6", conf_sub_proxy)

            (dns_dir / "black_list.txt").write_text("bing.com\nbar.dl.google.com\n")
            conf_sub_black, derived_sub_black = render("sub_black.conf", mode="1")
            self.assertEqual(derived_sub_black, {"dl.google.com", "fonts.googleapis.com", "cn.bing.com"})
            (dns_dir / "black_list.txt").write_text("bing.com\n")

            # 2b. Shunt hot reload adds dl.google.com explicitly to shunt_proxy -> removed from chnlist_noipset!
            shunt_proxy.write_text("example.org\ndl.google.com\n")
            conf_hot_override, derived_override = render("hot_override.conf", mode="1")
            self.assertEqual(derived_override, {"fonts.googleapis.com", "cn.bing.com"})
            self.assertIn("domain-set -name chnlist_noipset", conf_hot_override)

            # 3. Shunt hot reload reverts shunt_proxy -> byte-identical to cold start!
            shunt_proxy.write_text("example.org\n")
            conf_hot_reverted, derived_reverted = render("hot_reverted.conf", mode="1")
            self.assertEqual(derived_reverted, derived_cold)
            self.assertEqual(conf_hot_reverted, conf_cold)

            # 4. When no direct subdomains have proxy parents -> chnlist_noipset omitted cleanly
            (dns_dir / "chnlist.txt").write_text("baidu.com\n")
            conf_empty, derived_empty = render("empty.conf", mode="1")
            self.assertEqual(derived_empty, set())
            self.assertNotIn("chnlist_noipset", conf_empty)


if __name__ == "__main__":
    unittest.main()
