#!/usr/bin/env python3
"""Автотесты Этапа 3: Python API (warper_api.exits) и адаптеры/шаблоны веб-панели.

Запуск:
    python3 -m unittest discover -s tests -v
"""

from __future__ import annotations

import base64
from http.server import BaseHTTPRequestHandler, HTTPServer
import importlib
import json
import os
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
PY_ROOT = REPO_ROOT / "py"
WEB_ROOT = REPO_ROOT / "web"
HAS_SINGBOX = shutil.which("sing-box") is not None

if str(PY_ROOT) not in sys.path:
    sys.path.insert(0, str(PY_ROOT))

from tests.test_multi_exit import (  # noqa: E402
    TEST_PBK,
    TEST_SS_PASS,
    TEST_UUID,
    make_dummy_ovpn,
    make_dummy_warp,
    make_dummy_wg,
)


def make_hermetic_warper_shim(
    tmp_dir: Path,
    warper_dir: Path,
    rules_dir: Path,
    sb_conf: Path,
    active_file: Path,
) -> Path:
    """Создаёт автономную обёртку CLI `warper` для тестов без касания хоста."""
    shim = tmp_dir / "warper-shim"
    shim.write_text(
        f"""#!/bin/bash
set -uo pipefail
WARPER_DIR="{warper_dir}"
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
RULES_DIR="{rules_dir}"
OUTBOUND_PARSER="{REPO_ROOT}/lib/outbound-parse.py"
CONFIG_BUILDER="{REPO_ROOT}/lib/config-build.py"
LOCAL_VER="1.6.3"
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
source "{REPO_ROOT}/lib/catalog.sh"
source "{REPO_ROOT}/lib/cli.sh"

systemctl() {{ return 1; }}
is_warper_active() {{ return 1; }}

case "${{1:-}}" in
    version) echo "$LOCAL_VER" ;;
    exit)
        shift
        cli_exit "$@"
        exit $?
        ;;
    add)
        shift
        _parse_exit_target_args "$@" || exit 1
        if [ -n "$_EXIT_ARG_ID" ] && [ "$_EXIT_ARG_ID" != "default" ]; then
            cli_exit domains "$_EXIT_ARG_ID" add "$_EXIT_ARG_VAL"; exit $?
        fi
        cli_add_domain "$_EXIT_ARG_VAL"; exit $?
        ;;
    remove)
        shift
        _parse_exit_target_args "$@" || exit 1
        if [ -n "$_EXIT_ARG_ID" ] && [ "$_EXIT_ARG_ID" != "default" ]; then
            cli_exit domains "$_EXIT_ARG_ID" remove "$_EXIT_ARG_VAL"; exit $?
        fi
        cli_remove_domain "$_EXIT_ARG_VAL"; exit $?
        ;;
    enable)
        shift
        _parse_exit_target_args "$@" || exit 1
        if [ -n "$_EXIT_ARG_ID" ] && [ "$_EXIT_ARG_ID" != "default" ]; then
            cli_exit bind-list "$_EXIT_ARG_ID" "$_EXIT_ARG_VAL"; exit $?
        fi
        cli_enable_list "$_EXIT_ARG_VAL"; exit $?
        ;;
    disable)
        shift
        _parse_exit_target_args "$@" || exit 1
        if [ -n "$_EXIT_ARG_ID" ] && [ "$_EXIT_ARG_ID" != "default" ]; then
            cli_exit unbind-list "$_EXIT_ARG_ID" "$_EXIT_ARG_VAL"; exit $?
        fi
        cli_disable_list "$_EXIT_ARG_VAL"; exit $?
        ;;
    ipadd)
        shift
        _parse_exit_target_args "$@" || exit 1
        if [ -n "$_EXIT_ARG_ID" ] && [ "$_EXIT_ARG_ID" != "default" ]; then
            cli_exit ips "$_EXIT_ARG_ID" add "$_EXIT_ARG_VAL"; exit $?
        fi
        add_ip_range "$_EXIT_ARG_VAL"; exit $?
        ;;
    ipremove)
        shift
        _parse_exit_target_args "$@" || exit 1
        if [ -n "$_EXIT_ARG_ID" ] && [ "$_EXIT_ARG_ID" != "default" ]; then
            cli_exit ips "$_EXIT_ARG_ID" remove "$_EXIT_ARG_VAL"; exit $?
        fi
        remove_ip_range "$_EXIT_ARG_VAL"; exit $?
        ;;
    *)
        echo "Unsupported test shim cmd: $*" >&2
        exit 1
        ;;
esac
""",
        encoding="utf-8",
    )
    os.chmod(shim, 0o755)
    return shim


class Stage3PythonApiAndWebTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="warper-stage3-"))
        self.warper_dir = self.tmp / "warper"
        self.rules_dir = self.tmp / "rules"
        self.sb_conf = self.tmp / "sing-box.json"
        self.active_file = self.tmp / "warper-domains.txt"
        self.warper_dir.mkdir(parents=True)
        (self.warper_dir / "download").mkdir()
        (self.warper_dir / "download" / "gemini.txt").write_text(
            "# Gemini\ngemini.google.com\n", encoding="utf-8"
        )
        (self.warper_dir / "download" / "chatgpt.txt").write_text(
            "# ChatGPT\nchatgpt.com\nopenai.com\n", encoding="utf-8"
        )
        (self.warper_dir / "domains.txt").write_text(
            "# Пользовательские домены:\ndefault-site.example.com\n", encoding="utf-8"
        )
        (self.warper_dir / "ip-ranges.txt").write_text(
            "# Default CIDRs\n1.1.1.1/32\n", encoding="utf-8"
        )
        (self.warper_dir / "catalog.json").write_text(
            json.dumps({
                "installed": {
                    "openai_cat": {
                        "domains_count": 2,
                        "domains": ["api.openai.com", "oaistatic.com"],
                    }
                }
            }),
            encoding="utf-8",
        )
        (self.warper_dir / "slave_mode.conf").write_text(
            "OUTBOUND_MODE=vless\nSLAVE_SERVER=\nSLAVE_PORT=8444\nSLAVE_PASSWORD=\n",
            encoding="utf-8",
        )

        # Populate default outbound.json via outbound-parse.py
        vless_default = f"vless://{TEST_UUID}@203.0.113.10:443?security=reality&sni=www.microsoft.com&fp=chrome&pbk={TEST_PBK}&sid=a1b2#DefaultVLESS"
        parsed = subprocess.run(
            ["python3", str(REPO_ROOT / "lib" / "outbound-parse.py"), "vless", vless_default],
            capture_output=True, text=True, check=True,
        ).stdout
        (self.warper_dir / "outbound.json").write_text(parsed, encoding="utf-8")

        self.shim = make_hermetic_warper_shim(
            self.tmp, self.warper_dir, self.rules_dir, self.sb_conf, self.active_file
        )

        import warper_api._runner as runner
        self._orig_bin = runner.WARPER_BIN
        runner.WARPER_BIN = str(self.shim)

    def tearDown(self) -> None:
        import warper_api._runner as runner
        runner.WARPER_BIN = self._orig_bin
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_warper_api_exits_full_crud_and_routing(self) -> None:
        from warper_api import WarperAPI

        w = WarperAPI()
        vless_link = f"vless://{TEST_UUID}@203.0.113.20:443?security=reality&sni=www.microsoft.com&fp=chrome&pbk={TEST_PBK}&sid=1122#NL"
        vless_link2 = f"vless://{TEST_UUID}@203.0.113.21:8443?security=reality&sni=www.microsoft.com&fp=chrome&pbk={TEST_PBK}&sid=3344#DE"
        wg_file = make_dummy_wg(self.tmp / "wg-api.conf", mtu=1380)
        ovpn_file = make_dummy_ovpn(self.tmp / "proton-api.ovpn")
        warp_file = make_dummy_warp(self.tmp / "warp-api.conf")

        r0 = w.list_exits()
        self.assertTrue(r0.ok, r0.message)
        self.assertEqual(r0.data, [])

        # Add exits across protocols
        r1 = w.add_exit("slave1", "vless", vless_link, name="NL Slave")
        self.assertTrue(r1.ok, r1.message)
        self.assertEqual(r1.data["id"], "slave1")
        self.assertEqual(r1.data["position"], 1)

        r2 = w.add_exit("ss1", "slave", "203.0.113.30", port=8444, password=TEST_SS_PASS)
        self.assertTrue(r2.ok, r2.message)
        self.assertEqual(r2.data["protocol"], "ss")

        r3 = w.add_exit("wg1", "wg", str(wg_file), dns="10.2.0.1", dns_transport="udp", mtu=1360)
        self.assertTrue(r3.ok, r3.message)

        r4 = w.add_exit("proton", "openvpn", str(ovpn_file), username="u1", password="secret-password-xyz")
        self.assertTrue(r4.ok, r4.message)

        r5 = w.add_exit("warp2", "warp", str(warp_file), disabled=True)
        self.assertTrue(r5.ok, r5.message)
        self.assertFalse(r5.data["enabled"])

        # get_exit must not leak secrets
        detail = w.get_exit("proton")
        self.assertTrue(detail.ok, detail.message)
        self.assertEqual(detail.data["position"], 4)
        self.assertEqual(detail.data["total_exits"], 5)
        self.assertNotIn("secret-password-xyz", json.dumps(detail.data))

        # Domains via both dedicated exit methods and --exit flag on add_domain/remove_domain
        self.assertTrue(w.add_exit_domain("slave1", "claude.ai").ok)
        self.assertTrue(w.add_domain("anthropic.com", exit_id="slave1").ok)
        self.assertEqual(w.list_exit_domains("slave1").data, ["anthropic.com", "claude.ai"])

        self.assertTrue(w.save_exit_domains_text("slave1", "# AI\nclaude.ai\nperplexity.ai\n").ok)
        self.assertIn("# AI", w.get_exit_domains_text("slave1").data)
        self.assertFalse(w.save_exit_domains_text("slave1", "bad domain!\n").ok)
        self.assertEqual(w.list_exit_domains("slave1").data, ["claude.ai", "perplexity.ai"])

        # Bind list & catalog
        self.assertTrue(w.bind_exit_list("slave1", "chatgpt").ok)
        self.assertTrue(w.enable_list("gemini", exit_id="proton").ok)
        self.assertTrue(w.bind_exit_catalog("slave1", "openai_cat").ok)
        all_s1 = w.list_exit_domains("slave1", include_all=True).data
        self.assertIn("openai.com", all_s1)
        self.assertIn("oaistatic.com", all_s1)
        self.assertTrue(w.unbind_exit_catalog("slave1", "openai_cat").ok)
        self.assertTrue(w.disable_list("gemini", exit_id="proton").ok)

        # IPs via dedicated methods and --exit flag on add_ip_range/remove_ip_range
        self.assertTrue(w.add_exit_ip("slave1", "91.108.4.0/22").ok)
        self.assertTrue(w.add_ip_range("5.255.255.242", exit_id="slave1").ok)
        self.assertEqual(w.list_exit_ips("slave1").data, ["5.255.255.242/32", "91.108.4.0/22"])
        self.assertTrue(w.save_exit_ips_text("slave1", "# TG\n91.108.4.0/22\n8.8.4.4\n").ok)
        self.assertIn("# TG", w.get_exit_ips_text("slave1").data)
        self.assertTrue(w.remove_ip_range("8.8.4.4", exit_id="slave1").ok)
        self.assertEqual(w.list_exit_ips("slave1").data, ["91.108.4.0/22"])

        # Update exit metadata & source while preserving lists/domains/CIDRs
        ru = w.update_exit("slave1", name="DE Slave", protocol="vless", source=vless_link2)
        self.assertTrue(ru.ok, ru.message)
        self.assertEqual(ru.data["server"], "203.0.113.21")
        self.assertEqual(ru.data["name"], "DE Slave")
        s1_after = w.get_exit("slave1").data
        self.assertEqual(s1_after["lists"], ["chatgpt"])
        self.assertEqual(s1_after["ip_ranges"], ["91.108.4.0/22"])

        # Priority move + conflicts
        self.assertTrue(w.add_exit_domain("wg1", "ai").ok is False)  # invalid domain
        self.assertTrue(w.add_exit_domain("wg1", "perplexity.ai").ok)
        rmv = w.move_exit("wg1", 1)
        self.assertTrue(rmv.ok, rmv.message)
        self.assertEqual(rmv.data["order"][0], "wg1")

        conf = w.get_exit_conflicts()
        self.assertTrue(conf.ok)
        self.assertTrue(any(c["type"] == "domain_duplicate" and c["higher_exit"] == "wg1" for c in conf.data))

        # Enable / disable / remove
        self.assertTrue(w.enable_exit("warp2").ok)
        self.assertTrue(w.disable_exit("warp2").ok)
        self.assertTrue(w.remove_exit("ss1", keep_files=True).ok)
        self.assertTrue((self.warper_dir / "exits" / "ss1").is_dir())
        self.assertTrue(w.remove_exit("warp2", keep_files=False).ok)
        self.assertFalse((self.warper_dir / "exits" / "warp2").exists())

    @unittest.skipUnless(HAS_SINGBOX, "sing-box binary required")
    def test_warper_api_test_exit_live_and_dead(self) -> None:
        from warper_api import WarperAPI

        class IpHandler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                body = b"198.51.100.88\n"
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format: str, *args: object) -> None:
                pass

        httpd = HTTPServer(("127.0.0.1", 0), IpHandler)
        http_port = httpd.server_address[1]
        threading.Thread(target=httpd.serve_forever, daemon=True).start()

        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.bind(("127.0.0.1", 0))
            ss_port = s.getsockname()[1]
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.bind(("127.0.0.1", 0))
            dead_port = s.getsockname()[1]

        ss_cfg = self.tmp / "ss-srv.json"
        ss_cfg.write_text(json.dumps({
            "log": {"level": "error"},
            "inbounds": [{
                "type": "shadowsocks",
                "tag": "ss-in",
                "listen": "127.0.0.1",
                "listen_port": ss_port,
                "method": "2022-blake3-aes-128-gcm",
                "password": TEST_SS_PASS,
            }],
            "outbounds": [{"type": "direct", "tag": "direct"}],
        }), encoding="utf-8")
        proc = subprocess.Popen(
            ["sing-box", "run", "-c", str(ss_cfg)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        try:
            deadline = time.monotonic() + 4.0
            while time.monotonic() < deadline:
                try:
                    with socket.create_connection(("127.0.0.1", ss_port), timeout=0.2):
                        break
                except OSError:
                    time.sleep(0.05)

            w = WarperAPI()
            self.assertTrue(w.add_exit("live1", "slave", "127.0.0.1", port=ss_port, password=TEST_SS_PASS, disabled=True).ok)
            self.assertTrue(w.add_exit("dead1", "slave", "127.0.0.1", port=dead_port, password=TEST_SS_PASS).ok)

            ok_res = w.test_exit("live1", url=f"http://127.0.0.1:{http_port}/ip", timeout=8)
            self.assertTrue(ok_res.ok, ok_res.message)
            self.assertEqual(ok_res.data["ip"], "198.51.100.88")
            self.assertEqual(ok_res.data["http_code"], 200)

            bad_res = w.test_exit("dead1", url=f"http://127.0.0.1:{http_port}/ip", timeout=3)
            self.assertFalse(bad_res.ok)
            self.assertIsInstance(bad_res.data, dict)
            self.assertFalse(bad_res.data["ok"])
            self.assertTrue(bool(bad_res.data.get("error")))
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=2)
            httpd.shutdown()
            httpd.server_close()

    def test_web_api_and_templates_syntax(self) -> None:
        # Check web/web_api.py functions against our hermetic WarperAPI
        os.environ["WARPER_PY_PATH"] = str(PY_ROOT)
        if str(WEB_ROOT) not in sys.path:
            sys.path.insert(0, str(WEB_ROOT))
        import web_api  # type: ignore[import-not-found]
        importlib.reload(web_api)

        vless_link = f"vless://{TEST_UUID}@203.0.113.40:443?security=reality&sni=www.microsoft.com&fp=chrome&pbk={TEST_PBK}&sid=aa11#WebTest"
        ok, msg = web_api.add_exit("web1", "vless", vless_link, name="Web Exit")
        self.assertTrue(ok, msg)
        exits = web_api.list_exits()
        self.assertEqual(len(exits), 1)
        self.assertEqual(exits[0]["id"], "web1")

        ok, msg = web_api.save_exit_domains_text("web1", "# Web\nexample.org\n")
        self.assertTrue(ok, msg)
        self.assertIn("example.org", web_api.get_exit_domains_text("web1"))

        ok, msg = web_api.toggle_exit("web1", False)
        self.assertTrue(ok, msg)
        self.assertFalse(web_api.get_exit("web1")["enabled"])

        # Compile Jinja2 templates if jinja2 is installed
        try:
            import jinja2
            env = jinja2.Environment(loader=jinja2.FileSystemLoader(str(WEB_ROOT / "templates")))
            for tpl in (
                "base.html",
                "exits.html",
                "partials/status_summary.html",
                "partials/exits_list.html",
                "partials/exit_detail.html",
                "partials/exit_test_result.html",
            ):
                env.get_template(tpl)
        except ImportError:
            pass

    def test_flask_exits_routes_if_installed(self) -> None:
        try:
            import flask  # noqa: F401
            import flask_bcrypt  # noqa: F401
            import flask_login  # noqa: F401
            import dotenv  # noqa: F401
        except ImportError:
            self.skipTest("Flask web dependencies not installed in this Python interpreter")

        os.environ["WARPER_PY_PATH"] = str(PY_ROOT)
        if str(WEB_ROOT) not in sys.path:
            sys.path.insert(0, str(WEB_ROOT))

        import auth  # type: ignore[import-not-found]
        webdata = self.tmp / "webdata"
        webdata.mkdir(parents=True, exist_ok=True)
        auth.DATA_DIR = webdata
        auth.USERS_FILE = webdata / "users.json"
        auth.SECRET_FILE = webdata / "secret.key"
        auth.BLOCKS_FILE = webdata / "blocks.json"
        auth.AUTH_LOG = webdata / "auth.log"
        auth.SECURITY_FILE = webdata / "security.json"
        auth.USERS_FILE.write_text(
            json.dumps({"admin": {"password_hash": auth._FAKE_BCRYPT_HASH}}),
            encoding="utf-8",
        )

        import web_api  # type: ignore[import-not-found]
        importlib.reload(web_api)
        import app as web_app_mod  # type: ignore[import-not-found]
        web_app_mod.api = web_api
        web_app_mod.app.config["TESTING"] = True
        web_app_mod.app.config["SESSION_COOKIE_SECURE"] = False

        # Stub read-only host queries that need live systemd/kresd
        dummy_status = {
            "version": "1.6.3",
            "remote_version": "1.6.3",
            "update_available": False,
            "outbound_mode": "vless",
            "outbound_label": "VLESS+Reality (DefaultVLESS, 203.0.113.10:443)",
            "outbound": {"protocol": "vless", "server": "203.0.113.10", "port": 443, "name": "DefaultVLESS"},
            "exits": [],
            "singbox": {"running": True, "enabled": True, "log_level": "info", "mtu": 1420, "dns_transport": "tcp"},
            "kresd": {"patched": True, "fullvpn_patched": False},
            "domains": {"synced": True},
            "subnet": {"fake": "10.224.0.0/16", "in_antizapret": True, "conflict": False},
            "ip_ranges": {"count": 1, "routes_count": 1, "synced": True, "mode": "antizapret", "export_to_antizapret": "y"},
            "autopatch_enabled": True,
            "fullvpn_warp_resolve": "n",
            "warp_keys_source": "local",
            "warp_rules_active": False,
        }
        web_api.get_status = lambda force=False: {**dummy_status, "exits": web_api.list_exits()}
        web_api.list_warp_keys = lambda: []
        web_api.list_wg_configs = lambda: []
        web_api.list_ovpn_configs = lambda: []
        web_api.catalog_get_installed = lambda: [{"name": "openai_cat", "domains_count": 2}]

        client = web_app_mod.app.test_client()
        # Authenticate session as admin so base.html renders full authenticated layout
        with client.session_transaction() as sess:
            sess["_user_id"] = "admin"
            sess["_fresh"] = True

        vless_link = f"vless://{TEST_UUID}@203.0.113.50:443?security=reality&sni=www.microsoft.com&fp=chrome&pbk={TEST_PBK}&sid=bb22#FlaskExit"

        # 1. GET /exits & /htmx/exits/list & /htmx/status-summary
        r = client.get("/exits")
        self.assertEqual(r.status_code, 200)
        exits_html = r.get_data(as_text=True)
        self.assertIn("Дополнительные выходы", exits_html)
        self.assertIn("Доп. выходы", exits_html)

        r = client.get("/htmx/exits/list")
        self.assertEqual(r.status_code, 200)
        self.assertIn("Дополнительных выходов пока нет", r.get_data(as_text=True))

        # 2. POST /htmx/exits/add (enabled checked -> enabled=True)
        r = client.post("/htmx/exits/add", data={
            "exit_id": "fl1",
            "name": "Flask One",
            "protocol": "vless",
            "link": vless_link,
            "enabled_present": "1",
            "enabled": "1",
        })
        self.assertEqual(r.status_code, 204)
        trig = json.loads(r.headers["HX-Trigger"])
        self.assertEqual(trig["showToast"]["category"], "success")
        self.assertTrue(trig.get("refreshExits"))
        self.assertNotIn("refreshAll", trig)

        # 3. POST /htmx/exits/add (checkbox unchecked -> enabled_present=1, no enabled -> disabled=True)
        r = client.post("/htmx/exits/add", data={
            "exit_id": "fl2",
            "protocol": "vless",
            "link": vless_link,
            "enabled_present": "1",
        })
        self.assertEqual(r.status_code, 204)
        self.assertFalse(web_api.get_exit("fl2")["enabled"])

        # 4. List & detail & status summary render cleanly
        r = client.get("/htmx/exits/list")
        self.assertEqual(r.status_code, 200)
        body = r.get_data(as_text=True)
        self.assertIn("fl1", body)
        self.assertIn("fl2", body)

        r = client.get("/htmx/status-summary")
        self.assertEqual(r.status_code, 200)
        self.assertIn("1/2 вкл", r.get_data(as_text=True))

        r = client.get("/htmx/exits/fl1/detail")
        self.assertEqual(r.status_code, 200)
        self.assertIn("openai_cat", r.get_data(as_text=True))

        # 5. Save domains, IPs, bind list & catalog, move, toggle, update, test partial, remove
        r = client.post("/htmx/exits/fl1/domains-save", data={"content": "# Flask\nexample.net\n"})
        self.assertEqual(r.status_code, 204)
        self.assertEqual(client.get("/htmx/exits/fl1/domains-content").get_data(as_text=True).strip(), "# Flask\nexample.net")

        r = client.post("/htmx/exits/fl1/ips-save", data={"content": "91.108.4.0/22\n"})
        self.assertEqual(r.status_code, 204)
        self.assertIn("91.108.4.0/22", client.get("/htmx/exits/fl1/ips-content").get_data(as_text=True))

        r = client.post("/htmx/exits/fl1/list-toggle", data={"list": "chatgpt", "enable": "1"})
        self.assertEqual(r.status_code, 204)
        r = client.post("/htmx/exits/fl1/catalog-toggle", data={"catalog": "openai_cat", "enable": "1"})
        self.assertEqual(r.status_code, 204)
        r = client.post("/htmx/exits/fl2/move", data={"position": "1"})
        self.assertEqual(r.status_code, 204)
        r = client.post("/htmx/exits/fl1/update", data={"name": "Flask Updated"})
        self.assertEqual(r.status_code, 204)
        self.assertEqual(web_api.get_exit("fl1")["name"], "Flask Updated")

        # Test endpoint renders exit_test_result.html cleanly (mocked probe response)
        orig_test = web_api.test_exit
        try:
            web_api.test_exit = lambda eid: {"id": eid, "ok": True, "ip": "203.0.113.99", "http_code": 200, "latency_ms": 123, "error": None}
            r = client.post("/htmx/exits/fl1/test")
            self.assertEqual(r.status_code, 200)
            thtml = r.get_data(as_text=True)
            self.assertIn("203.0.113.99", thtml)
            self.assertIn("123 мс", thtml)
        finally:
            web_api.test_exit = orig_test

        r = client.post("/htmx/exits/fl1/remove", data={"keep_files": "0"})
        self.assertEqual(r.status_code, 204)
        self.assertIsNone(web_api.get_exit("fl1"))


if __name__ == "__main__":
    unittest.main()
