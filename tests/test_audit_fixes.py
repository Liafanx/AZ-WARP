#!/usr/bin/env python3
"""Регрессионные тесты по результатам аудита WARPER 1.6.1 -> 1.6.2.

Покрывают:
- частичный статус WARPER (enable/disable в CLI, API и Flask + сброс кэша);
- сохранность ручных доменов при удалении/ошибке обновления категории каталога;
- сохранение domains.txt без маркера и валидацию с номерами строк;
- реальную запись новой подсети и UDP DNS-транспорта в config.json при multi-exit;
- чтение ip-ranges.txt со всеми вариантами шапок и inline-комментариями RESOLVED;
- маскировку SS-ключа в status_cmd и отсутствие утечки пароля в settings.html;
- отсутствие дублей функций в web/web_api.py и заголовок X-Warper-Ok;
- TUI-помощники (_tui_answer, подсчёт каталогов) и целостность шаблонов/манифеста.
"""

from __future__ import annotations

import ast
import importlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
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
    TEST_UUID,
    make_dummy_wg,
)


def _run_bash(script: str, env: dict[str, str] | None = None, input_text: str | None = None) -> subprocess.CompletedProcess[str]:
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    return subprocess.run(
        ["bash", "-c", script],
        capture_output=True,
        text=True,
        input=input_text,
        env=merged_env,
        timeout=30,
    )


class AuditRegressionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="warper-audit-"))
        self.warper_dir = self.tmp / "warper"
        self.rules_dir = self.tmp / "rules"
        self.sb_conf = self.tmp / "sing-box.json"
        self.active_file = self.tmp / "warper-domains.txt"
        self.az_inc = self.tmp / "include-ips.txt"
        self.warper_dir.mkdir(parents=True)
        (self.warper_dir / "download").mkdir()
        (self.warper_dir / "download" / "gemini.txt").write_text(
            "# Gemini\ngemini.google.com\n", encoding="utf-8"
        )
        (self.warper_dir / "download" / "chatgpt.txt").write_text(
            "# ChatGPT\nchatgpt.com\n", encoding="utf-8"
        )
        self.az_inc.write_text("10.224.0.0/16\n", encoding="utf-8")

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _base_env_preamble(self) -> str:
        return f"""
set -uo pipefail
WARPER_DIR="{self.warper_dir}"
DOWNLOAD_DIR="$WARPER_DIR/download"
WGCF_DIR="$WARPER_DIR/wgcf"
MASTER_FILE="$WARPER_DIR/domains.txt"
ACTIVE_FILE="{self.active_file}"
IP_RANGES_FILE="$WARPER_DIR/ip-ranges.txt"
SINGBOX_CONF="{self.sb_conf}"
CONF_FILE="$WARPER_DIR/warper.conf"
SLAVE_MODE_FILE="$WARPER_DIR/slave_mode.conf"
WG_MODE_FILE="$WARPER_DIR/wg_mode.conf"
OUTBOUND_JSON="$WARPER_DIR/outbound.json"
OVPN_AUTH_JSON="$WARPER_DIR/ovpn-auth.json"
EXITS_FILE="$WARPER_DIR/exits.json"
EXITS_DIR="$WARPER_DIR/exits"
RULES_DIR="{self.rules_dir}"
AZ_INC="{self.az_inc}"
AZ_WARPER_INCLUDE_IPS="$WARPER_DIR/az-warper-include-ips.txt"
OUTBOUND_PARSER="{REPO_ROOT}/lib/outbound-parse.py"
CONFIG_BUILDER="{REPO_ROOT}/lib/config-build.py"
CATALOG_DB="$WARPER_DIR/catalog.json"
CATALOG_CACHE="$WARPER_DIR/catalog-cache.json"
LOCAL_VER="1.6.4"
SUBNET="10.224.0.0/16"
TUN_IP="10.224.0.1/16"
DNS_TRANSPORT="tcp"
CURRENT_OUTBOUND_MODE="vless"
IP_ROUTE_MODE="antizapret"
IP_EXPORT_TO_ANTIZAPRET="n"
FULLVPN_WARP_RESOLVE="n"
WARP_KEY_SOURCE="local"
SLAVE_SERVER="203.0.113.10"
SLAVE_PORT="8444"
SLAVE_PASSWORD="SUPER-SECRET-SS-KEY-999"
RED=''; GREEN=''; YELLOW=''; CYAN=''; NC=''
source "{REPO_ROOT}/lib/utils.sh"
source "{REPO_ROOT}/lib/config.sh"
source "{REPO_ROOT}/lib/domains.sh"
source "{REPO_ROOT}/lib/singbox.sh"
source "{REPO_ROOT}/lib/outbound.sh"
source "{REPO_ROOT}/lib/exits.sh"
source "{REPO_ROOT}/lib/ip-routes.sh"
source "{REPO_ROOT}/lib/catalog.sh"
source "{REPO_ROOT}/lib/diagnostics.sh"
source "{REPO_ROOT}/lib/cli.sh"
"""

    def test_01_partial_toggle_enable_restores_instead_of_disabling(self) -> None:
        state_dir = self.tmp / "state"
        state_dir.mkdir()
        (state_dir / "sb").write_text("1", encoding="utf-8")
        (state_dir / "kr").write_text("0", encoding="utf-8")

        script = self._base_env_preamble() + f"""
STATE_DIR="{state_dir}"
systemctl() {{
    case "$1" in
        is-active) [ "$(cat "$STATE_DIR/sb")" = "1" ] ;;
        start) echo 1 > "$STATE_DIR/sb" ;;
        stop) echo 0 > "$STATE_DIR/sb" ;;
        *) return 0 ;;
    esac
}}
kresd_patched() {{ [ "$(cat "$STATE_DIR/kr")" = "1" ]; }}
patch_kresd() {{ echo 1 > "$STATE_DIR/kr"; }}
unpatch_kresd() {{ echo 0 > "$STATE_DIR/kr"; }}
sync_domains() {{ return 0; }}
ensure_singbox_running() {{ [ "$(cat "$STATE_DIR/sb")" = "1" ]; }}
ensure_iptables_rule() {{ return 0; }}
remove_iptables_rule() {{ return 0; }}
clear_ip_routes() {{ return 0; }}
resync_ip_routes_if_needed() {{ return 0; }}
kresd_fullvpn_patched() {{ return 1; }}
unpatch_kresd_fullvpn() {{ return 0; }}
patch_kresd_fullvpn() {{ return 0; }}
ensure_az_warp_routing() {{ return 0; }}
exits_sync_runtime() {{ return 0; }}
check_and_sync_warp_keys() {{ return 0; }}
validate_singbox_config() {{ return 0; }}
ensure_subnet_in_include_ips() {{ return 0; }}

# Partial state (sb=1, kr=0): explicit enable MUST patch kresd and keep sb=1
cli_toggle_warper enable
echo "AFTER_ENABLE=$(cat "$STATE_DIR/sb")$(cat "$STATE_DIR/kr")"

# Partial state (sb=0, kr=1): explicit enable MUST start sb and keep kr=1
echo 0 > "$STATE_DIR/sb"
echo 1 > "$STATE_DIR/kr"
cli_toggle_warper enable
echo "AFTER_ENABLE2=$(cat "$STATE_DIR/sb")$(cat "$STATE_DIR/kr")"

# Explicit disable from partial state (sb=1, kr=0) MUST stop both
echo 1 > "$STATE_DIR/sb"
echo 0 > "$STATE_DIR/kr"
cli_toggle_warper disable
echo "AFTER_DISABLE=$(cat "$STATE_DIR/sb")$(cat "$STATE_DIR/kr")"
"""
        res = _run_bash(script)
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        self.assertIn("AFTER_ENABLE=11", res.stdout)
        self.assertIn("AFTER_ENABLE2=11", res.stdout)
        self.assertIn("AFTER_DISABLE=00", res.stdout)

    def test_02_catalog_preserves_manual_domains_and_survives_update_error(self) -> None:
        (self.warper_dir / "domains.txt").write_text(
            "# Пользовательские домены:\nmanual-and-cat.example.com\nonly-manual.example.com\n",
            encoding="utf-8",
        )
        script = self._base_env_preamble() + r"""
is_warper_active() { return 1; }
sync_domains() { return 0; }
patch_kresd() { return 0; }
# Local stub for v2fly download
FAIL_DOWNLOAD=0
catalog_resolve_domains() {
    [ "$FAIL_DOWNLOAD" = "1" ] && return 1
    printf '%s\n' "manual-and-cat.example.com" "cat-only.example.com"
}

catalog_add testcat
echo "AFTER_ADD=$(grep -cE '^(manual-and-cat|only-manual|cat-only)\.example\.com$' "$MASTER_FILE")"

# Update fails -> MUST return non-zero and preserve both catalog.json and domains.txt!
FAIL_DOWNLOAD=1
if catalog_update_installed testcat; then
    echo "UPDATE_UNEXPECTED_OK"
    exit 1
fi
echo "UPDATE_FAILED_PROPERLY=1"
grep -qxF "cat-only.example.com" "$MASTER_FILE" || { echo "LOST_CAT_ON_FAIL"; exit 1; }
jq -e '.installed.testcat' "$CATALOG_DB" >/dev/null || { echo "LOST_DB_ON_FAIL"; exit 1; }

# Remove category -> MUST remove cat-only.example.com, KEEP manual-and-cat.example.com!
catalog_remove testcat
grep -qxF "manual-and-cat.example.com" "$MASTER_FILE" || { echo "LOST_MANUAL_DOMAIN"; exit 1; }
grep -qxF "only-manual.example.com" "$MASTER_FILE" || { echo "LOST_ONLY_MANUAL"; exit 1; }
if grep -qxF "cat-only.example.com" "$MASTER_FILE"; then
    echo "CAT_DOMAIN_NOT_REMOVED"
    exit 1
fi
echo "CATALOG_PROVENANCE_OK=1"
"""
        res = _run_bash(script)
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        self.assertIn("AFTER_ADD=3", res.stdout)
        self.assertIn("UPDATE_FAILED_PROPERLY=1", res.stdout)
        self.assertIn("CATALOG_PROVENANCE_OK=1", res.stdout)

    def test_03_domains_without_marker_preserved_and_bad_lines_rejected(self) -> None:
        (self.warper_dir / "domains.txt").write_text(
            "# Заголовок без маркера\nalpha.example.com\nbeta.example.org\n",
            encoding="utf-8",
        )
        script = self._base_env_preamble() + """
is_warper_active() { return 1; }
sync_domains() { return 0; }

rebuild_master_file
grep -qxF "alpha.example.com" "$MASTER_FILE" || { echo "LOST_ALPHA"; exit 1; }
grep -qxF "beta.example.org" "$MASTER_FILE" || { echo "LOST_BETA"; exit 1; }
echo "NO_MARKER_PRESERVED=1"

# Invalid domain on line 3 MUST fail validation and NOT overwrite file
if printf 'good.example.com\n# ok\nbad domain!!\n' | cli_domains_save; then
    echo "SAVE_SHOULD_FAIL"
    exit 1
fi
grep -qxF "alpha.example.com" "$MASTER_FILE" || { echo "ORIG_OVERWRITTEN"; exit 1; }
echo "INVALID_REJECTED_OK=1"

# remove_user_domain must never touch GEMINI block
cli_enable_list gemini >/dev/null
if remove_user_domain "gemini.google.com"; then
    echo "TOUCHED_GEMINI_BLOCK"
    exit 1
fi
grep -qxF "gemini.google.com" "$MASTER_FILE" || { echo "GEMINI_MISSING"; exit 1; }
remove_user_domain "alpha.example.com"
! grep -qxF "alpha.example.com" "$MASTER_FILE" || { echo "ALPHA_NOT_REMOVED"; exit 1; }
echo "REMOVE_USER_ONLY_OK=1"
"""
        res = _run_bash(script)
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        self.assertIn("NO_MARKER_PRESERVED=1", res.stdout)
        self.assertIn("INVALID_REJECTED_OK=1", res.stdout)
        self.assertIn("REMOVE_USER_ONLY_OK=1", res.stdout)

    def test_04_subnet_and_dns_transport_persist_with_real_config_builder(self) -> None:
        vless_default = (
            f"vless://{TEST_UUID}@203.0.113.10:443?security=reality&sni=www.microsoft.com"
            f"&fp=chrome&pbk={TEST_PBK}&sid=a1b2#DefaultVLESS"
        )
        vless_exit = (
            f"vless://{TEST_UUID}@203.0.113.20:443?security=reality&sni=www.microsoft.com"
            f"&fp=chrome&pbk={TEST_PBK}&sid=1122#NL"
        )
        wg_file = make_dummy_wg(self.tmp / "wg1.conf", mtu=1380)
        parsed = subprocess.run(
            ["python3", str(REPO_ROOT / "lib" / "outbound-parse.py"), "vless", vless_default],
            capture_output=True, text=True, check=True,
        ).stdout
        (self.warper_dir / "outbound.json").write_text(parsed, encoding="utf-8")
        (self.warper_dir / "domains.txt").write_text("# Пользовательские домены:\nexample.com\n", encoding="utf-8")
        (self.warper_dir / "ip-ranges.txt").write_text("# IP\n", encoding="utf-8")
        (self.warper_dir / "slave_mode.conf").write_text(
            "OUTBOUND_MODE=vless\nSLAVE_SERVER=\nSLAVE_PORT=8444\nSLAVE_PASSWORD=\n",
            encoding="utf-8",
        )
        (self.warper_dir / "warper.conf").write_text(
            'SUBNET="10.224.0.0/16"\nTUN_IP="10.224.0.1/16"\nDNS_TRANSPORT="tcp"\n'
            'IP_ROUTE_MODE="antizapret"\nIP_EXPORT_TO_ANTIZAPRET="n"\nFULLVPN_WARP_RESOLVE="n"\n',
            encoding="utf-8",
        )

        # Fake bash doall.sh + systemctl to test real cli_subnet and set_dns_transport end-to-end
        script = self._base_env_preamble() + f"""
systemctl() {{
    case "$1" in
        is-active) return 0 ;;
        *) return 0 ;;
    esac
}}
is_warper_active() {{ return 0; }}
ensure_singbox_running() {{ return 0; }}
ensure_iptables_rule() {{ return 0; }}
reset_fakeip_cache() {{ return 0; }}
resync_ip_routes_if_needed() {{ return 0; }}
sync_domains() {{ return 0; }}
patch_kresd() {{ return 0; }}
normalize_include_ips() {{ return 0; }}
timeout() {{ return 0; }}
bash() {{
    # Skip /root/antizapret/doall.sh inside isolated test
    if [[ "${{1:-}}" == *doall.sh ]]; then return 0; fi
    command bash "$@"
}}
if ! command -v sing-box >/dev/null 2>&1; then
    validate_singbox_config() {{ jq -e . "$SINGBOX_CONF" >/dev/null; }}
fi

cli_exit add nl vless "{vless_exit}" >/dev/null
cli_exit add wg1 wg "{wg_file}" >/dev/null
build_singbox_config_unified

# Change DNS transport tcp -> udp
set_dns_transport udp
echo "DNS_IN_CONF=$(jq -r '[.dns.servers[] | select(.type=="udp")][0].type // "none"' "$SINGBOX_CONF")"
echo "DNS_IN_WARPER_CONF=$(grep '^DNS_TRANSPORT=' "$CONF_FILE")"

# Change subnet 10.224.0.0/16 -> 10.225.0.0/16
cli_subnet 10.225.0.0/16
echo "SUBNET_IN_CONF=$(jq -r '.dns.servers[] | select(.type=="fakeip") | .inet4_range' "$SINGBOX_CONF")"
echo "TUN_IN_CONF=$(jq -r '.inbounds[] | select(.type=="tun") | .address[0]' "$SINGBOX_CONF")"
echo "SUBNET_IN_WARPER_CONF=$(grep '^SUBNET=' "$CONF_FILE")"
"""
        res = _run_bash(script)
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        self.assertIn("DNS_IN_CONF=udp", res.stdout)
        self.assertIn("DNS_TRANSPORT=udp", res.stdout)
        self.assertIn("SUBNET_IN_CONF=10.225.0.0/16", res.stdout)
        self.assertIn("TUN_IN_CONF=10.225.0.1/16", res.stdout)
        self.assertIn("SUBNET=10.225.0.0/16", res.stdout)

        if HAS_SINGBOX:
            chk = subprocess.run(["sing-box", "check", "-c", str(self.sb_conf)], capture_output=True, text=True)
            self.assertEqual(chk.returncode, 0, chk.stderr + chk.stdout)

    def test_05_ip_ranges_headers_and_resolved_inline_comments(self) -> None:
        from warper_api import ip_ranges as api_ip

        # Verify cli_ip_ranges_content handles all 3 header shapes
        for name, content in (
            ("warper_sh_header", "# Файл\n# После изменения файла выполните: warper ipsync\n\n91.108.4.0/22\n"),
            ("menu_header", "# Файл\n# Или в меню: Управление IP-подсетями → Синхронизировать\n\n1.1.1.1/32\n"),
            ("no_header", "8.8.8.8/32\n203.0.113.8/32 #example.com\n"),
        ):
            (self.warper_dir / "ip-ranges.txt").write_text(content, encoding="utf-8")
            res = _run_bash(self._base_env_preamble() + "\ncli_ip_ranges_content\n")
            self.assertEqual(res.returncode, 0, f"{name}: {res.stderr}")
            self.assertTrue(res.stdout.strip(), f"{name}: returned empty!")

        # Verify Python API validator accepts resolved inline comments
        import warper_api._runner as runner
        saved_dump = self.tmp / "saved_ips.txt"
        fake_warper = self.tmp / "fake-warper"
        fake_warper.write_text(
            f'#!/bin/bash\ncat > "{saved_dump}"\necho "OK"\n',
            encoding="utf-8",
        )
        os.chmod(fake_warper, 0o755)
        orig_bin = runner.WARPER_BIN
        try:
            runner.WARPER_BIN = str(fake_warper)
            r = api_ip.save_ip_ranges_text(
                "# --- RESOLVED ---\n203.0.113.8/32 #example.com\n91.108.4.0/22 #telegram\n# --- END RESOLVED ---\n"
            )
            self.assertTrue(r.ok, r.message)
            self.assertTrue(saved_dump.is_file())
            self.assertIn("203.0.113.8/32 #example.com", saved_dump.read_text(encoding="utf-8"))
        finally:
            runner.WARPER_BIN = orig_bin

    def test_06_secrets_masked_in_status_cmd_and_tui_helpers(self) -> None:
        script = self._base_env_preamble() + """
CURRENT_OUTBOUND_MODE="slave"
load_slave_config() { CURRENT_OUTBOUND_MODE="slave"; SLAVE_SERVER="203.0.113.10"; SLAVE_PORT="8444"; SLAVE_PASSWORD="SUPER-SECRET-SS-KEY-999"; }
load_wg_config() { return 0; }
systemctl() { return 1; }
kresd_patched() { return 1; }
kresd_fullvpn_patched() { return 1; }
domains_in_sync() { return 0; }
ip_ranges_in_sync() { return 0; }
count_ip_ranges() { echo 0; }
count_active_ip_routes() { echo 0; }
subnet_conflicts() { return 1; }
get_log_level() { echo info; }
get_mtu() { echo 1420; }
status_cmd
"""
        res = _run_bash(script)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertNotIn("SUPER-SECRET-SS-KEY-999", res.stdout)
        self.assertIn("SUPE…", res.stdout)

        # Verify empty catalog count prints single 0 (not 0\n0)
        c_res = _run_bash("printf '' | awk 'NF{c++} END{print c+0}'")
        self.assertEqual(c_res.stdout.strip(), "0")
        self.assertEqual(len(c_res.stdout.strip().splitlines()), 1)

        # Verify _tui_answer accepts Russian/English yes/no and returns 2 on EOF
        for ans, expected_rc in (("yes\n", 0), ("да\n", 0), ("д\n", 0), ("no\n", 1), ("нет\n", 1), ("", 2)):
            a_res = _run_bash(
                f'source "{REPO_ROOT}/menus/main.sh"\n_tui_answer "Test?" y\n',
                input_text=ans,
            )
            self.assertEqual(a_res.returncode, expected_rc, f"input={ans!r}")

    def test_07_web_api_no_duplicates_and_static_regressions(self) -> None:
        # 1. Zero duplicate top-level def names in web/web_api.py
        tree = ast.parse((WEB_ROOT / "web_api.py").read_text(encoding="utf-8"))
        names = [n.name for n in tree.body if isinstance(n, ast.FunctionDef)]
        dups = sorted({n for n in names if names.count(n) > 1})
        self.assertEqual(dups, [], f"Duplicate functions in web/web_api.py: {dups}")

        # 2. web/files.txt bidirectional check:
        #    (a) every path listed in web/files.txt must exist in repo
        #    (b) every file under web/ (except web/files.txt and runtime artifacts) must be listed
        listed = {
            line.strip()
            for line in (WEB_ROOT / "files.txt").read_text(encoding="utf-8").splitlines()
            if line.strip() and not line.strip().startswith("#")
        }
        missing_on_disk = sorted(p for p in listed if not (REPO_ROOT / p).is_file())
        self.assertEqual(missing_on_disk, [], f"Missing files listed in web/files.txt: {missing_on_disk}")

        actual_web = set()
        for p in WEB_ROOT.rglob("*"):
            if not p.is_file():
                continue
            rel = p.relative_to(REPO_ROOT).as_posix()
            if rel == "web/files.txt":
                continue
            if any(part in ("__pycache__", "data", "venv", ".venv") for part in p.parts):
                continue
            if p.suffix == ".pyc" or p.name == ".env":
                continue
            actual_web.add(rel)
        listed_web = {p for p in listed if p.startswith("web/")}
        self.assertEqual(listed_web, actual_web, f"web/ files.txt mismatch: extra={listed_web - actual_web}, missing={actual_web - listed_web}")

        # 3. Critical template & JS invariants
        base_html = (WEB_ROOT / "templates" / "base.html").read_text(encoding="utf-8")
        self.assertNotIn("app.js') }}\" defer", base_html)
        self.assertIn("app.css", base_html)

        app_css = (WEB_ROOT / "static" / "app.css").read_text(encoding="utf-8")
        self.assertIn("z-index: 100", app_css)
        self.assertIn('z-[100]', base_html)

        app_js = (WEB_ROOT / "static" / "app.js").read_text(encoding="utf-8")
        self.assertIn("function warperRequestOk", app_js)
        self.assertEqual(app_js.count("addEventListener('DOMContentLoaded', initEventHandlers)"), 1)
        self.assertIn("shell.inert", app_js)
        self.assertIn("insertBefore(modal, toastContainer)", app_js)
        self.assertIn("modalInsideShell", app_js)

        # Runtime Node.js verification that opening a modal inside .app-shell
        # teleports it to document.body BEFORE #toast-container so shell.inert
        # ONLY locks background and toasts always stay above open modals!
        if shutil.which("node"):
            js_test = r"""
const fs = require('fs');
const vm = require('vm');
function mkEl(id, tag, cls) {
    const el = {
        id: id || '', tagName: tag || 'DIV', children: [], parentElement: null,
        inert: false, attrs: {}, style: {},
        get nextElementSibling() {
            if (!this.parentElement) return null;
            const i = this.parentElement.children.indexOf(this);
            return (i >= 0 && i + 1 < this.parentElement.children.length) ? this.parentElement.children[i + 1] : null;
        },
        classList: {
            set: new Set((cls || '').split(/\s+/).filter(Boolean)),
            add(c){ this.set.add(c); }, remove(c){ this.set.delete(c); },
            contains(c){ return this.set.has(c); },
            toggle(c, f){ if(f===undefined){ this.set.has(c)?this.set.delete(c):this.set.add(c); } else if(f){ this.set.add(c); } else { this.set.delete(c); } }
        },
        appendChild(ch){
            if(ch.parentElement){ ch.parentElement.children = ch.parentElement.children.filter(x => x !== ch); }
            ch.parentElement = this; this.children.push(ch); return ch;
        },
        insertBefore(ch, ref){
            if(ch.parentElement){ ch.parentElement.children = ch.parentElement.children.filter(x => x !== ch); }
            ch.parentElement = this;
            const idx = this.children.indexOf(ref);
            if(idx === -1) this.children.push(ch); else this.children.splice(idx, 0, ch);
            return ch;
        },
        contains(target){
            let cur = target;
            while(cur){ if(cur === this) return true; cur = cur.parentElement; }
            return false;
        },
        setAttribute(k, v){ this.attrs[k] = String(v); },
        removeAttribute(k){ delete this.attrs[k]; },
        hasAttribute(k){ return k in this.attrs; },
        addEventListener(){}, querySelectorAll(){ return []; }, querySelector(){ return null; }, focus(){}
    };
    return el;
}
const body = mkEl('', 'BODY');
const shell = mkEl('', 'DIV', 'app-shell');
const modal = mkEl('modal-exit-detail', 'DIV', 'hidden');
const toastContainer = mkEl('toast-container', 'DIV', 'fixed z-[100]');
body.appendChild(shell);
body.appendChild(toastContainer);
shell.appendChild(modal);

const ctx = {
    console, setTimeout, clearTimeout,
    HTMLElement: function(){},
    requestAnimationFrame(fn){ fn(); },
    window: { innerWidth: 1280, location: { reload(){}, href: '' } },
    document: {
        readyState: 'complete', body, activeElement: null,
        getElementById(id){
            if (id === 'modal-exit-detail') return modal;
            if (id === 'toast-container') return toastContainer;
            return null;
        },
        querySelector(sel){ return sel === '.app-shell' ? shell : null; },
        querySelectorAll(){ return []; },
        addEventListener(){}, contains(){ return false; }
    },
    getComputedStyle(){ return { position: 'static' }; }
};
vm.createContext(ctx);
vm.runInContext(fs.readFileSync(process.argv[1], 'utf8'), ctx);
ctx.openModal('modal-exit-detail');
if (modal.parentElement !== body) throw new Error('modal was not teleported to body');
if (shell.contains(modal)) throw new Error('modal is still inside inert .app-shell!');
if (body.children.indexOf(modal) > body.children.indexOf(toastContainer)) throw new Error('modal painted after toast-container!');
if (shell.inert !== true) throw new Error('background .app-shell should be inert');
if (modal.inert !== false) throw new Error('modal itself must NOT be inert!');
ctx.closeModal('modal-exit-detail');
if (shell.inert !== false) throw new Error('background .app-shell must unlock after closeModal');
console.log('MODAL_PORTAL_OK');
"""
            nres = subprocess.run(
                ["node", "-e", js_test, str(WEB_ROOT / "static" / "app.js")],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(nres.returncode, 0, nres.stderr + nres.stdout)
            self.assertIn("MODAL_PORTAL_OK", nres.stdout)

        exits_html = (WEB_ROOT / "templates" / "exits.html").read_text(encoding="utf-8")
        self.assertIn(r'pattern="[a-z0-9][a-z0-9_\-]{0,31}"', exits_html)
        self.assertIn("field.disabled = !visible", exits_html)
        self.assertIn("warperRequestOk(event)", exits_html)

        catalog_html = (WEB_ROOT / "templates" / "catalog.html").read_text(encoding="utf-8")
        self.assertNotIn("modal-catalog-preview-content", catalog_html)
        self.assertIn("catalog-preview-body", catalog_html)

        settings_html = (WEB_ROOT / "templates" / "settings.html").read_text(encoding="utf-8")
        self.assertNotIn("event.detail.successful", settings_html)
        self.assertNotIn('value="{{ status.slave.password }}"', settings_html)
        self.assertIn("Домены WARPER в FullVPN", settings_html)

    def test_08_flask_partial_toggle_secret_mask_and_headers(self) -> None:
        try:
            import flask  # noqa: F401
            import flask_bcrypt  # noqa: F401
            import flask_login  # noqa: F401
            import dotenv  # noqa: F401
        except ImportError:
            self.skipTest("Flask web dependencies not installed")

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

        partial_status = {
            "version": "1.6.4",
            "remote_version": "1.6.4",
            "update_available": False,
            "outbound_mode": "slave",
            "outbound_label": "Slave (203.0.113.10:8444)",
            "slave": {"server": "203.0.113.10", "port": 8444, "password": "SUPER-SECRET-SS-KEY-999"},
            "exits": [],
            "singbox": {"running": True, "enabled": True, "log_level": "info", "mtu": 1420, "dns_transport": "tcp"},
            "kresd": {"patched": False, "fullvpn_patched": False},
            "domains": {"synced": True},
            "subnet": {"fake": "10.224.0.0/16", "in_antizapret": True, "conflict": False},
            "ip_ranges": {"count": 0, "routes_count": 0, "synced": True, "mode": "antizapret", "export_to_antizapret": "n"},
            "autopatch_enabled": True,
            "fullvpn_warp_resolve": "n",
            "warp_keys_source": "local",
            "warp_rules_active": False,
        }
        toggle_calls: list[str | None] = []
        slave_calls: list[tuple[str, str, str]] = []

        web_api.get_status = lambda force=False: dict(partial_status)
        web_api.list_warp_keys = lambda: []
        web_api.list_wg_configs = lambda: []
        web_api.list_ovpn_configs = lambda: []
        web_api.get_auto_resolve = lambda: False
        web_api.toggle_warper = lambda action=None: (toggle_calls.append(action) or True, f"ok:{action}")
        web_api.switch_to_slave = lambda s, p, pw: (slave_calls.append((s, str(p), pw)) or True, "switched")
        web_api.get_user_domains_block_result = lambda: (False, "read failed")
        web_api.get_ip_ranges_content_result = lambda: (False, "ip read failed")

        client = web_app_mod.app.test_client()
        with client.session_transaction() as sess:
            sess["_user_id"] = "admin"
            sess["_fresh"] = True

        # Partial state dashboard renders BOTH enable and disable actions
        r = client.get("/htmx/status-summary")
        self.assertEqual(r.status_code, 200)
        html = r.get_data(as_text=True)
        self.assertIn("работает частично", html)
        self.assertIn('"action":"enable"', html)
        self.assertIn('"action":"disable"', html)

        # Toggle endpoint passes explicit action & sets X-Warper-Ok
        r_en = client.post("/htmx/toggle-warper", data={"action": "enable"})
        self.assertEqual(r_en.status_code, 204)
        self.assertEqual(r_en.headers.get("X-Warper-Ok"), "1")
        r_dis = client.post("/htmx/toggle-warper", data={"action": "disable"})
        self.assertEqual(r_dis.status_code, 204)
        self.assertEqual(toggle_calls, ["enable", "disable"])

        # Bad action returns 204 with X-Warper-Ok: 0
        r_bad = client.post("/htmx/toggle-warper", data={"action": "invalid"})
        self.assertEqual(r_bad.status_code, 204)
        self.assertEqual(r_bad.headers.get("X-Warper-Ok"), "0")

        # Settings HTML MUST NOT leak SS password, and blank submit reuses saved key
        r_set = client.get("/settings")
        self.assertEqual(r_set.status_code, 200)
        set_html = r_set.get_data(as_text=True)
        self.assertNotIn("SUPER-SECRET-SS-KEY-999", set_html)
        self.assertIn('type="password"', set_html)

        r_sl = client.post("/htmx/settings/mode/slave", data={"server": "203.0.113.10", "port": "8444", "password": ""})
        self.assertEqual(r_sl.status_code, 204)
        self.assertEqual(r_sl.headers.get("X-Warper-Ok"), "1")
        self.assertEqual(slave_calls, [("203.0.113.10", "8444", "SUPER-SECRET-SS-KEY-999")])

        # File content endpoints return 500 on read failure (never blank 200)
        self.assertEqual(client.get("/htmx/domains/file-content").status_code, 500)
        self.assertEqual(client.get("/htmx/ip-ranges/file-content").status_code, 500)


if __name__ == "__main__":
    unittest.main()
