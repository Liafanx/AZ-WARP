#!/usr/bin/env python3
"""Автотесты ядра мульти-выходов WARPER (Этап 1).

Запуск:
    python3 -m unittest discover -s tests -v
"""

from __future__ import annotations

import base64
import json
import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
OUTBOUND_PARSE = REPO_ROOT / "lib" / "outbound-parse.py"
CONFIG_BUILD = REPO_ROOT / "lib" / "config-build.py"
HAS_SINGBOX = shutil.which("sing-box") is not None

TEST_UUID = "08c63e21-646d-448d-913c-dd99739b28d9"
TEST_PBK = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"  # 32 zero bytes base64url
TEST_WG_PRIV = base64.b64encode(b"\x11" * 32).decode()
TEST_WG_PUB = base64.b64encode(b"\x22" * 32).decode()
TEST_WG_PSK = base64.b64encode(b"\x33" * 32).decode()
TEST_SS_PASS = "AAAAAAAAAAAAAAAAAAAAAA=="


def run_cmd(cmd: list[str], env: dict[str, str] | None = None, check: bool = False) -> subprocess.CompletedProcess:
    full_env = os.environ.copy()
    if env:
        full_env.update(env)
    return subprocess.run(cmd, capture_output=True, text=True, env=full_env, check=check)


def singbox_check(cfg_path: Path) -> None:
    if not HAS_SINGBOX:
        return
    res = run_cmd(["sing-box", "check", "-c", str(cfg_path)])
    if res.returncode != 0:
        raise AssertionError(f"sing-box check failed for {cfg_path}:\n{res.stdout}\n{res.stderr}")


def make_dummy_ovpn(dest: Path) -> Path:
    """Создаёт валидный .ovpn с временным самоподписанным CA и auth-user-pass."""
    cert_path = dest.with_suffix(".crt")
    key_path = dest.with_suffix(".key")
    run_cmd([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
        "-keyout", str(key_path), "-out", str(cert_path),
        "-days", "1", "-subj", "/CN=warper-test-ca",
    ], check=True)
    ca_pem = cert_path.read_text(encoding="utf-8")
    ovpn = (
        "client\n"
        "dev tun\n"
        "proto udp\n"
        "remote 198.51.100.55 1194\n"
        "auth-user-pass\n"
        "cipher AES-256-GCM\n"
        "auth SHA512\n"
        "<ca>\n"
        f"{ca_pem}"
        "</ca>\n"
    )
    dest.write_text(ovpn, encoding="utf-8")
    cert_path.unlink(missing_ok=True)
    key_path.unlink(missing_ok=True)
    return dest


def make_dummy_wg(dest: Path, endpoint: str = "198.51.100.10:51820", mtu: int = 1400, dns: str = "10.2.0.1") -> Path:
    dest.write_text(
        "[Interface]\n"
        f"PrivateKey = {TEST_WG_PRIV}\n"
        "Address = 10.2.0.2/32\n"
        f"DNS = {dns}\n"
        f"MTU = {mtu}\n\n"
        "[Peer]\n"
        f"PublicKey = {TEST_WG_PUB}\n"
        f"PresharedKey = {TEST_WG_PSK}\n"
        f"Endpoint = {endpoint}\n"
        "AllowedIPs = 0.0.0.0/0\n"
        "PersistentKeepalive = 15\n",
        encoding="utf-8",
    )
    return dest


def make_dummy_warp(dest: Path, endpoint: str = "engage.cloudflareclient.com:2408", mtu: int = 1280) -> Path:
    dest.write_text(
        "[Interface]\n"
        f"PrivateKey = {TEST_WG_PRIV}\n"
        "Address = 172.16.0.2/32\n"
        "Address = 2606:4700:110:82e1::2/128\n"
        "DNS = 1.1.1.1\n"
        f"MTU = {mtu}\n"
        "[Peer]\n"
        "PublicKey = bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=\n"
        "AllowedIPs = 0.0.0.0/0\n"
        "AllowedIPs = ::/0\n"
        f"Endpoint = {endpoint}\n",
        encoding="utf-8",
    )
    return dest


class MultiExitTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="warper-test-"))
        self.warper_dir = self.tmp / "warper"
        self.rules_dir = self.tmp / "rules"
        self.warper_dir.mkdir(parents=True)
        (self.warper_dir / "download").mkdir()
        (self.warper_dir / "download" / "gemini.txt").write_text(
            "# Gemini\ngemini.google.com\naistudio.google.com\n", encoding="utf-8"
        )
        (self.warper_dir / "download" / "chatgpt.txt").write_text(
            "# ChatGPT\nchatgpt.com\nopenai.com\n", encoding="utf-8"
        )
        (self.warper_dir / "domains.txt").write_text(
            "# Пользовательские домены:\ndefault-only.example.com\n", encoding="utf-8"
        )
        (self.warper_dir / "ip-ranges.txt").write_text(
            "# Default CIDRs\n1.1.1.1/32\n", encoding="utf-8"
        )
        (self.warper_dir / "catalog.json").write_text(
            json.dumps({
                "installed": {
                    "customcat": {
                        "domains_count": 2,
                        "domains": ["cat-one.example.org", "cat-two.example.org"],
                    }
                }
            }),
            encoding="utf-8",
        )

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _cb(self, *args: str, env: dict[str, str] | None = None, expect_ok: bool = True) -> subprocess.CompletedProcess:
        res = run_cmd(["python3", str(CONFIG_BUILD), "--warper-dir", str(self.warper_dir), *args], env=env)
        if expect_ok and res.returncode != 0:
            self.fail(f"config-build.py {' '.join(args)} failed:\nSTDOUT: {res.stdout}\nSTDERR: {res.stderr}")
        return res

    def _parse(self, *args: str, expect_ok: bool = True) -> dict:
        res = run_cmd(["python3", str(OUTBOUND_PARSE), *args])
        if expect_ok and res.returncode != 0:
            self.fail(f"outbound-parse.py {' '.join(args)} failed:\nSTDERR: {res.stderr}")
        return json.loads(res.stdout) if res.returncode == 0 else {}

    def _add_exit_parsed(self, exit_id: str, parsed: dict, extra_args: list[str] | None = None) -> dict:
        pfile = self.tmp / f"parsed-{exit_id}.json"
        pfile.write_text(json.dumps(parsed), encoding="utf-8")
        res = self._cb("manage", "add", "--id", exit_id, "--parsed-json", str(pfile), *(extra_args or []))
        return json.loads(res.stdout)

    # ===== 1. parse_warp =====

    def test_parse_warp(self) -> None:
        wf = make_dummy_warp(self.tmp / "wgcf-profile.conf")
        parsed = self._parse("warp", str(wf))
        self.assertEqual(parsed["protocol"], "warp")
        self.assertEqual(parsed["kind"], "endpoint")
        self.assertEqual(parsed["server"], "162.159.192.1")
        self.assertEqual(parsed["port"], 2408)
        self.assertEqual(parsed["object"]["mtu"], 1280)
        self.assertEqual(parsed["object"]["address"], ["172.16.0.2/32"])
        self.assertEqual(parsed["object"]["peers"][0]["reserved"], [0, 0, 0])

        wf_custom = make_dummy_warp(self.tmp / "warp-custom.conf", endpoint="162.159.192.56:500", mtu=1420)
        parsed2 = self._parse("warp", str(wf_custom))
        self.assertEqual(parsed2["server"], "162.159.192.56")
        self.assertEqual(parsed2["port"], 500)

        bad = self.tmp / "bad-warp.conf"
        bad.write_text("[Interface]\nAddress = 172.16.0.2/32\n", encoding="utf-8")
        res = run_cmd(["python3", str(OUTBOUND_PARSE), "warp", str(bad)])
        self.assertNotEqual(res.returncode, 0)

    # ===== 2. All 6 default modes (single-exit backwards compatibility) =====

    def test_all_six_default_modes_pass_singbox_check(self) -> None:
        out_cfg = self.tmp / "single.json"

        # WARP
        self._cb(
            "build", "--mode", "warp", "--subnet", "10.224.0.0/16", "--tun-ip", "10.224.0.1/16",
            "--dns-mode-disabled", "--rules-dir", str(self.rules_dir), "--out", str(out_cfg),
            env={"WARPER_BUILD_WARP_ADDRESS": "172.16.0.2/32", "WARPER_BUILD_WARP_PRIVATE_KEY": TEST_WG_PRIV},
        )
        singbox_check(out_cfg)
        cfg = json.loads(out_cfg.read_text())
        self.assertNotIn("rule_set", cfg["route"])
        self.assertEqual(cfg["endpoints"][0]["tag"], "warp")
        self.assertEqual(cfg["inbounds"][1]["dns_mode"], "disabled")

        # Slave
        self._cb(
            "build", "--mode", "slave", "--subnet", "10.224.0.0/16", "--tun-ip", "10.224.0.1/16",
            "--dns-mode-disabled", "--rules-dir", str(self.rules_dir), "--out", str(out_cfg),
            env={"WARPER_BUILD_SLAVE_SERVER": "203.0.113.5", "WARPER_BUILD_SLAVE_PORT": "8444", "WARPER_BUILD_SLAVE_PASSWORD": TEST_SS_PASS},
        )
        singbox_check(out_cfg)
        cfg = json.loads(out_cfg.read_text())
        self.assertNotIn("endpoints", cfg)
        self.assertEqual(cfg["outbounds"][0]["tag"], "server-slave")

        # WG
        self._cb(
            "build", "--mode", "wg", "--subnet", "10.224.0.0/16", "--tun-ip", "10.224.0.1/16",
            "--dns-mode-disabled", "--rules-dir", str(self.rules_dir), "--out", str(out_cfg),
            env={
                "WARPER_BUILD_WG_ADDRESS": "10.2.0.2/32",
                "WARPER_BUILD_WG_PRIVATE_KEY": TEST_WG_PRIV,
                "WARPER_BUILD_WG_PUBLIC_KEY": TEST_WG_PUB,
                "WARPER_BUILD_WG_PRESHARED_KEY": "",
                "WARPER_BUILD_WG_ENDPOINT_HOST": "198.51.100.10",
                "WARPER_BUILD_WG_ENDPOINT_PORT": "51820",
                "WARPER_BUILD_WG_MTU": "1380",
                "WARPER_BUILD_WG_DNS": "10.2.0.1",
            },
        )
        singbox_check(out_cfg)
        cfg = json.loads(out_cfg.read_text())
        self.assertEqual(cfg["endpoints"][0]["mtu"], 1380)
        self.assertNotIn("pre_shared_key", cfg["endpoints"][0]["peers"][0])
        self.assertEqual(cfg["dns"]["servers"][0]["server"], "10.2.0.1")

        # VLESS
        vless_link = f"vless://{TEST_UUID}@203.0.113.10:443?security=reality&sni=www.microsoft.com&fp=chrome&pbk={TEST_PBK}&sid=a1b2#NL"
        (self.warper_dir / "outbound.json").write_text(json.dumps(self._parse("vless", vless_link)), encoding="utf-8")
        self._cb(
            "build", "--mode", "vless", "--subnet", "10.224.0.0/16", "--tun-ip", "10.224.0.1/16",
            "--dns-mode-disabled", "--rules-dir", str(self.rules_dir), "--out", str(out_cfg),
        )
        singbox_check(out_cfg)

        # Hysteria2
        hy2_link = "hy2://mypass@203.0.113.20:8444?sni=example.com&insecure=1&obfs=salamander&obfs-password=obfspw#HY2"
        (self.warper_dir / "outbound.json").write_text(json.dumps(self._parse("hy2", hy2_link)), encoding="utf-8")
        self._cb(
            "build", "--mode", "hy2", "--subnet", "10.224.0.0/16", "--tun-ip", "10.224.0.1/16",
            "--dns-mode-disabled", "--rules-dir", str(self.rules_dir), "--out", str(out_cfg),
        )
        singbox_check(out_cfg)

        # OpenVPN
        ovpn_file = make_dummy_ovpn(self.tmp / "default.ovpn")
        (self.warper_dir / "outbound.json").write_text(
            json.dumps(self._parse("ovpn", str(ovpn_file), "--user", "u1", "--pass", "p1")), encoding="utf-8"
        )
        self._cb(
            "build", "--mode", "openvpn", "--subnet", "10.224.0.0/16", "--tun-ip", "10.224.0.1/16",
            "--dns-mode-disabled", "--rules-dir", str(self.rules_dir), "--out", str(out_cfg),
        )
        singbox_check(out_cfg)
        cfg = json.loads(out_cfg.read_text())
        self.assertEqual(cfg["endpoints"][0]["tag"], "proxy")
        self.assertTrue(any(r.get("action") == "resolve" for r in cfg["route"]["rules"]))

    # ===== 3. Full multi-exit scenario + sing-box check =====

    def test_multi_exit_full_build_and_rules_sync(self) -> None:
        vless_link = f"vless://{TEST_UUID}@203.0.113.10:443?security=reality&sni=www.microsoft.com&fp=chrome&pbk={TEST_PBK}&sid=a1b2#NL-Slave"
        ovpn_file = make_dummy_ovpn(self.tmp / "proton.ovpn")
        wg_file = make_dummy_wg(self.tmp / "eu.conf")
        hy2_link = "hy2://mypass@203.0.113.20:8444?sni=example.com&insecure=1#HY2-Backup"
        warp_file = make_dummy_warp(self.tmp / "warp2.conf")

        self._add_exit_parsed("slave1", self._parse("vless", vless_link))
        self._add_exit_parsed(
            "proton",
            self._parse("ovpn", str(ovpn_file), "--user", "protonuser", "--pass", "protonpass"),
            ["--dns-server", "10.8.0.1", "--dns-transport", "udp"],
        )
        self._add_exit_parsed("wg_eu", self._parse("wg", str(wg_file)), ["--mtu", "1380"])
        self._add_exit_parsed("hy2_bak", self._parse("hy2", hy2_link), ["--disabled"])
        self._add_exit_parsed("warp2", self._parse("warp", str(warp_file)))

        # Check chmod 600 on exits.json
        mode = stat.S_IMODE((self.warper_dir / "exits.json").stat().st_mode)
        self.assertEqual(mode, 0o600)

        # Assign domains, lists, catalogs, and CIDRs
        self._cb("manage", "add-domain", "--id", "slave1", "--domain", "api.anthropic.com")
        self._cb("manage", "bind-list", "--id", "slave1", "--list", "chatgpt")
        self._cb("manage", "add-ip", "--id", "slave1", "--cidr", "91.108.4.0/22", "--subnet", "10.224.0.0/16")

        self._cb("manage", "bind-list", "--id", "proton", "--list", "gemini")

        self._cb("manage", "bind-catalog", "--id", "wg_eu", "--catalog", "customcat")
        self._cb("manage", "add-ip", "--id", "wg_eu", "--cidr", "104.24.0.0/14", "--subnet", "10.224.0.0/16")

        self._cb("manage", "add-domain", "--id", "hy2_bak", "--domain", "disabled.example.com")
        self._cb("manage", "add-ip", "--id", "hy2_bak", "--cidr", "198.51.100.0/24", "--subnet", "10.224.0.0/16")

        self._cb("manage", "add-domain", "--id", "warp2", "--domain", "claude.ai")

        # Build config + validate with real sing-box 1.14.12
        out_cfg = self.tmp / "multi.json"
        res = self._cb(
            "build", "--mode", "warp", "--subnet", "10.224.0.0/16", "--tun-ip", "10.224.0.1/16",
            "--dns-transport", "tcp", "--log-level", "warn", "--default-mtu", "1410",
            "--dns-mode-disabled", "--rules-dir", str(self.rules_dir), "--out", str(out_cfg),
            env={"WARPER_BUILD_WARP_ADDRESS": "172.16.0.2/32", "WARPER_BUILD_WARP_PRIVATE_KEY": TEST_WG_PRIV},
        )
        report = json.loads(res.stdout)
        self.assertEqual(report["enabled_exits"], 4)
        self.assertEqual(report["conflicts"], [])
        singbox_check(out_cfg)

        cfg = json.loads(out_cfg.read_text())
        self.assertEqual(cfg["log"]["level"], "warn")

        # Endpoints: default warp + proton + wg_eu + warp2 (hy2_bak disabled!)
        ep_tags = [e["tag"] for e in cfg["endpoints"]]
        self.assertEqual(ep_tags, ["warp", "exit-proton", "exit-wg_eu", "exit-warp2"])
        self.assertEqual(cfg["endpoints"][0]["mtu"], 1410)
        wg_eu_ep = next(e for e in cfg["endpoints"] if e["tag"] == "exit-wg_eu")
        self.assertEqual(wg_eu_ep["mtu"], 1380)
        self.assertNotIn("name", wg_eu_ep)

        # Outbounds: slave1 + direct (hy2_bak omitted!)
        ob_tags = [o["tag"] for o in cfg["outbounds"]]
        self.assertEqual(ob_tags, ["exit-slave1", "direct"])

        # DNS servers: per-exit DNS only for L3 endpoints + per-exit override on proton
        dns_by_tag = {s["tag"]: s for s in cfg["dns"]["servers"]}
        self.assertIn("dns-exit-proton", dns_by_tag)
        self.assertEqual(dns_by_tag["dns-exit-proton"]["type"], "udp")
        self.assertEqual(dns_by_tag["dns-exit-proton"]["server"], "10.8.0.1")
        self.assertEqual(dns_by_tag["dns-exit-proton"]["detour"], "exit-proton")
        self.assertIn("dns-exit-wg_eu", dns_by_tag)
        self.assertEqual(dns_by_tag["dns-exit-wg_eu"]["type"], "tcp")
        self.assertEqual(dns_by_tag["dns-exit-wg_eu"]["server"], "10.2.0.1")
        self.assertNotIn("dns-exit-slave1", dns_by_tag)
        self.assertNotIn("dns-exit-hy2_bak", dns_by_tag)

        # Route rules ordering: slave1 -> proton (resolve+outbound) -> wg_eu -> warp2 -> default warp
        rules = cfg["route"]["rules"]
        tun_rules = [r for r in rules if r.get("inbound") == "tun-in"]
        self.assertEqual(tun_rules[0], {"inbound": "tun-in", "rule_set": ["rs-exit-slave1-domains"], "outbound": "exit-slave1"})
        self.assertEqual(tun_rules[1], {"inbound": "tun-in", "rule_set": ["rs-exit-slave1-ips"], "outbound": "exit-slave1"})
        self.assertEqual(tun_rules[2], {"inbound": "tun-in", "rule_set": ["rs-exit-proton-domains"], "action": "resolve", "server": "dns-exit-proton"})
        self.assertEqual(tun_rules[3], {"inbound": "tun-in", "rule_set": ["rs-exit-proton-domains"], "outbound": "exit-proton"})
        self.assertEqual(tun_rules[-2], {"inbound": "tun-in", "action": "resolve", "server": "real-dns"})
        self.assertEqual(tun_rules[-1], {"inbound": "tun-in", "outbound": "warp"})

        # Unified domains & ip-ranges exclude disabled exit
        all_domains = self._cb("domains").stdout.splitlines()
        for expected in ("default-only.example.com", "api.anthropic.com", "chatgpt.com", "gemini.google.com", "cat-one.example.org", "claude.ai"):
            self.assertIn(expected, all_domains)
        self.assertNotIn("disabled.example.com", all_domains)

        all_ips = self._cb("ip-ranges", "--subnet", "10.224.0.0/16").stdout.splitlines()
        self.assertEqual(all_ips, ["1.1.1.1/32", "104.24.0.0/14", "91.108.4.0/22"])

        # Summary must NOT leak secrets
        summary_raw = self._cb("summary", "--subnet", "10.224.0.0/16").stdout
        for secret in (TEST_UUID, TEST_WG_PRIV, TEST_WG_PSK, "protonpass", "mypass"):
            self.assertNotIn(secret, summary_raw)

        # rules-hash sync check
        rh = json.loads(self._cb("rules-hash", "--rules-dir", str(self.rules_dir), "--subnet", "10.224.0.0/16").stdout)
        self.assertTrue(rh["in_sync"])

        # Mutate exit domain -> rules-hash immediately detects out-of-sync
        self._cb("manage", "add-domain", "--id", "slave1", "--domain", "new-domain.example.net")
        rh2 = json.loads(self._cb("rules-hash", "--rules-dir", str(self.rules_dir), "--subnet", "10.224.0.0/16").stdout)
        self.assertFalse(rh2["in_sync"])

        # Reorder exits via move
        mv = json.loads(self._cb("manage", "move", "--id", "warp2", "--position", "1").stdout)
        self.assertEqual(mv["order"][0], "warp2")

    # ===== 4. Conflict detection =====

    def test_conflict_detection(self) -> None:
        vless = self._parse("vless", f"vless://{TEST_UUID}@203.0.113.10:443?security=none#A")
        self._add_exit_parsed("exit_hi", vless)
        self._add_exit_parsed("exit_lo", vless)
        self._add_exit_parsed("exit_off", vless, ["--disabled"])

        # exit_hi has parent google.com and exact dup.com, plus supernet 91.108.0.0/16
        # exit_hi also has specific sub.allow.org while exit_lo has allow.org (intentional -> NOT a warning)
        self._cb("manage", "add-domain", "--id", "exit_hi", "--domain", "google.com")
        self._cb("manage", "add-domain", "--id", "exit_hi", "--domain", "dup.com")
        self._cb("manage", "add-domain", "--id", "exit_hi", "--domain", "sub.allow.org")
        self._cb("manage", "add-ip", "--id", "exit_hi", "--cidr", "91.108.0.0/16")

        self._cb("manage", "add-domain", "--id", "exit_lo", "--domain", "gemini.google.com")
        self._cb("manage", "add-domain", "--id", "exit_lo", "--domain", "dup.com")
        self._cb("manage", "add-domain", "--id", "exit_lo", "--domain", "allow.org")
        self._cb("manage", "add-ip", "--id", "exit_lo", "--cidr", "91.108.4.0/22")

        # Disabled exit should be ignored
        self._cb("manage", "add-domain", "--id", "exit_off", "--domain", "dup.com")

        conflicts = json.loads(self._cb("conflicts").stdout)
        types = {c["type"] for c in conflicts}
        self.assertIn("domain_duplicate", types)
        self.assertIn("domain_shadowed", types)
        self.assertIn("cidr_shadowed", types)
        self.assertFalse(any(c["lower_exit"] == "exit_off" for c in conflicts))
        self.assertFalse(any(c["lower_entry"] == "allow.org" for c in conflicts))

    # ===== 5. Validation & CRUD =====

    def test_validation_and_crud(self) -> None:
        vless = self._parse("vless", f"vless://{TEST_UUID}@203.0.113.10:443?security=none#A")
        pfile = self.tmp / "v.json"
        pfile.write_text(json.dumps(vless), encoding="utf-8")

        for bad_id in ("default", "warp", "proxy", "direct", "../hack", "-bad", "Has Space"):
            res = self._cb("manage", "add", "--id", bad_id, "--parsed-json", str(pfile), expect_ok=False)
            self.assertNotEqual(res.returncode, 0, f"expected failure for id={bad_id!r}")

        self._add_exit_parsed("s1", vless)
        res_dup = self._cb("manage", "add", "--id", "s1", "--parsed-json", str(pfile), expect_ok=False)
        self.assertNotEqual(res_dup.returncode, 0)

        self._cb("manage", "disable", "--id", "s1")
        self.assertFalse(json.loads(self._cb("manage", "get", "--id", "s1").stdout)["enabled"])
        self._cb("manage", "enable", "--id", "s1")
        self.assertTrue(json.loads(self._cb("manage", "get", "--id", "s1").stdout)["enabled"])

        self._cb("manage", "remove", "--id", "s1")
        self.assertFalse((self.warper_dir / "exits" / "s1").exists())
        self.assertEqual(json.loads(self._cb("summary").stdout), [])

    # ===== 6. Bash integration: lib/exits.sh + lib/domains.sh + lib/ip-routes.sh + lib/singbox.sh =====

    def test_bash_libs_integration(self) -> None:
        vless_link = f"vless://{TEST_UUID}@203.0.113.10:443?security=reality&sni=www.microsoft.com&fp=chrome&pbk={TEST_PBK}&sid=a1b2#NL"
        wg_file = make_dummy_wg(self.tmp / "extra-wg.conf", mtu=1360)
        sb_conf = self.tmp / "sing-box-config.json"
        active_file = self.tmp / "warper-domains.txt"

        script = f"""
set -uo pipefail
WARPER_DIR="{self.warper_dir}"
DOWNLOAD_DIR="$WARPER_DIR/download"
WGCF_DIR="$WARPER_DIR/wgcf"
MASTER_FILE="$WARPER_DIR/domains.txt"
ACTIVE_FILE="{active_file}"
IP_RANGES_FILE="$WARPER_DIR/ip-ranges.txt"
SINGBOX_CONF="{sb_conf}"
CONF_FILE="$WARPER_DIR/warper.conf"
SLAVE_MODE_FILE="$WARPER_DIR/slave_mode.conf"
WG_MODE_FILE="$WARPER_DIR/wg_mode.conf"
OUTBOUND_JSON="$WARPER_DIR/outbound.json"
OVPN_AUTH_JSON="$WARPER_DIR/ovpn-auth.json"
EXITS_FILE="$WARPER_DIR/exits.json"
EXITS_DIR="$WARPER_DIR/exits"
RULES_DIR="{self.rules_dir}"
OUTBOUND_PARSER="{OUTBOUND_PARSE}"
CONFIG_BUILDER="{CONFIG_BUILD}"
SUBNET="10.224.0.0/16"
TUN_IP="10.224.0.1/16"
DNS_TRANSPORT="tcp"
CURRENT_OUTBOUND_MODE="vless"
IP_ROUTE_MODE="antizapret"
IP_EXPORT_TO_ANTIZAPRET="n"
FULLVPN_WARP_RESOLVE="n"
WARP_KEY_SOURCE="local"
RED=''; GREEN=''; YELLOW=''; CYAN=''; NC=''

source "{REPO_ROOT}/lib/utils.sh"
source "{REPO_ROOT}/lib/config.sh"
source "{REPO_ROOT}/lib/domains.sh"
source "{REPO_ROOT}/lib/singbox.sh"
source "{REPO_ROOT}/lib/outbound.sh"
source "{REPO_ROOT}/lib/exits.sh"
source "{REPO_ROOT}/lib/ip-routes.sh"

# Hermetic stubs so tests never touch host systemd/kresd/routes
systemctl() {{ return 1; }}
is_warper_active() {{ return 1; }}

# Setup default = vless (outbound, NOT endpoint!)
printf 'OUTBOUND_MODE=vless\\nSLAVE_SERVER=\\nSLAVE_PORT=8444\\nSLAVE_PASSWORD=\\n' > "$SLAVE_MODE_FILE"
_set_outbound vless '{vless_link}' || exit 1

# Add extra exit = wg (endpoint with MTU 1360)
exit_add wg_extra wg '{wg_file}' >/dev/null || exit 1
exits_apply_mutation none add-domain --id wg_extra --domain extra-wg.example.com >/dev/null || exit 1
exits_apply_mutation none add-ip --id wg_extra --cidr 104.24.0.0/14 --subnet "$SUBNET" >/dev/null || exit 1

# Build unified config and verify get_mtu reads tun-in (1420), NOT wg_extra (1360)!
build_singbox_config_unified || exit 1
mtu_val=$(get_mtu)
[ "$mtu_val" = "1420" ] || {{ echo "WRONG MTU: $mtu_val" >&2; exit 1; }}

# Verify sync_domains + domains_in_sync + cache invalidation
sync_domains || exit 1
grep -qxF "default-only.example.com" "$ACTIVE_FILE" || exit 1
grep -qxF "extra-wg.example.com" "$ACTIVE_FILE" || exit 1
domains_in_sync || exit 1
domains_in_sync_cached || exit 1

# Add another domain -> cache must detect out-of-sync!
sleep 1
exits_apply_mutation none add-domain --id wg_extra --domain another-wg.example.com >/dev/null || exit 1
if domains_in_sync_cached; then
    echo "ERROR: domains_in_sync_cached should be stale!" >&2
    exit 1
fi
sync_domains || exit 1
domains_in_sync_cached || exit 1

# Verify extract_ip_ranges union vs single-file arg
union_ips=$(extract_ip_ranges | tr '\\n' ',')
single_ips=$(extract_ip_ranges "$IP_RANGES_FILE" | tr '\\n' ',')
[ "$union_ips" = "1.1.1.1/32,104.24.0.0/14," ] || {{ echo "BAD UNION IPS: $union_ips" >&2; exit 1; }}
[ "$single_ips" = "1.1.1.1/32," ] || {{ echo "BAD SINGLE IPS: $single_ips" >&2; exit 1; }}

# Verify exits_rules_in_sync
exits_rules_in_sync || exit 1

# Verify atomic rollback on sing-box check failure:
# inject a broken parsed object (invalid outbound type) and confirm state stays unchanged
bad_parsed="{self.tmp}/bad-parsed.json"
printf '{{"protocol":"vless","kind":"outbound","server":"1.2.3.4","port":443,"name":"bad","source":"vless://bad","object":{{"type":"invalid-protocol-type","tag":"proxy"}}}}\\n' > "$bad_parsed"
if exits_apply_mutation none add --id broken --parsed-json "$bad_parsed" >/dev/null 2>&1; then
    echo "ERROR: broken exit should have failed sing-box check!" >&2
    exit 1
fi
[ "$(exits_count)" = "1" ] || {{ echo "ERROR: rollback failed, exits_count=$(exits_count)" >&2; exit 1; }}
exits_rules_in_sync || exit 1

# Remove exit -> stale rule-set files must be cleaned up!
exits_apply_mutation none remove --id wg_extra >/dev/null || exit 1
[ -z "$(find "$RULES_DIR" -maxdepth 1 -name 'exit-*.json' 2>/dev/null)" ] || exit 1
exits_rules_in_sync || exit 1
echo "BASH_INTEGRATION_OK"
"""
        res = run_cmd(["bash", "-c", script])
        if res.returncode != 0:
            self.fail(f"Bash integration test failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
        self.assertIn("BASH_INTEGRATION_OK", res.stdout)
        singbox_check(sb_conf)


if __name__ == "__main__":
    unittest.main()

