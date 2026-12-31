#!/usr/bin/env python3
"""Compatibility tests against latest upstream AntiZapret-VPN (Dec 2026)."""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent


def run_bash(script: str, env: dict | None = None) -> subprocess.CompletedProcess:
    full_env = os.environ.copy()
    if env:
        full_env.update(env)
    return subprocess.run(
        ["bash", "-euo", "pipefail", "-c", script],
        capture_output=True,
        text=True,
        env=full_env,
        cwd=str(REPO_ROOT),
    )


class AntiZapretCompatTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = Path(tempfile.mkdtemp(prefix="warper-az-compat-"))

    def tearDown(self) -> None:
        shutil.rmtree(self.tmpdir, ignore_errors=True)

    def _write_setup(self, content: str) -> Path:
        p = self.tmpdir / "setup"
        p.write_text(content, encoding="utf-8")
        return p

    def test_detect_client_and_fake_subnets(self) -> None:
        cases = [
            # (setup_content, az_client, fullvpn, all_client, az_fake)
            (
                "ALTERNATIVE_CLIENT_IP=n\nALTERNATIVE_FAKE_IP=y\nCLIENT_IP=\nFAKE_IP=\n",
                "10.29.0.0/16", "10.28.0.0/16", "10.28.0.0/15", "198.18.0.0/15",
            ),
            # AntiZapret ignores CLIENT_IP when ALTERNATIVE_CLIENT_IP=n
            (
                "ALTERNATIVE_CLIENT_IP=n\nALTERNATIVE_FAKE_IP=n\nCLIENT_IP=100\nFAKE_IP=198.18\n",
                "10.29.0.0/16", "10.28.0.0/16", "10.28.0.0/15", "10.30.0.0/15",
            ),
            (
                "ALTERNATIVE_CLIENT_IP=y\nALTERNATIVE_FAKE_IP=y\nCLIENT_IP=\nFAKE_IP=\n",
                "172.29.0.0/16", "172.28.0.0/16", "172.28.0.0/15", "198.18.0.0/15",
            ),
            (
                "ALTERNATIVE_CLIENT_IP=y\nALTERNATIVE_FAKE_IP=n\nCLIENT_IP=100\nFAKE_IP=\n",
                "100.29.0.0/16", "100.28.0.0/16", "100.28.0.0/15", "100.30.0.0/15",
            ),
            (
                "ALTERNATIVE_CLIENT_IP=y\nALTERNATIVE_FAKE_IP=y\nCLIENT_IP=172\nFAKE_IP=10.224\n",
                "172.29.0.0/16", "172.28.0.0/16", "172.28.0.0/15", "10.224.0.0/15",
            ),
            # Duplicate assignment: last line wins (matches bash `source setup`)
            (
                "ALTERNATIVE_CLIENT_IP=n\nALTERNATIVE_CLIENT_IP=y\nCLIENT_IP=172\nCLIENT_IP=100\nALTERNATIVE_FAKE_IP=y\nFAKE_IP=198.18\n",
                "100.29.0.0/16", "100.28.0.0/16", "100.28.0.0/15", "198.18.0.0/15",
            ),
        ]
        for idx, (content, exp_az, exp_fv, exp_all, exp_fake) in enumerate(cases):
            setup = self._write_setup(content)
            r = run_bash(
                f"""
                source lib/utils.sh
                source lib/config.sh
                AZ_SETUP_FILE='{setup}'
                detect_client_subnets
                printf '%s|%s|%s|%s\\n' "$AZ_CLIENT_NET" "$FULLVPN_CLIENT_NET" "$ALL_CLIENT_NET" "$AZ_FAKE_NET"
                """
            )
            self.assertEqual(r.returncode, 0, msg=f"case {idx}: {r.stderr}")
            self.assertEqual(
                r.stdout.strip(),
                f"{exp_az}|{exp_fv}|{exp_all}|{exp_fake}",
                msg=f"case {idx}",
            )

    def test_cidr_overlaps_and_subnet_conflicts_against_antizapret(self) -> None:
        setup = self._write_setup(
            "ALTERNATIVE_CLIENT_IP=y\nALTERNATIVE_FAKE_IP=n\nCLIENT_IP=172\nFAKE_IP=\n"
        )
        # Active AntiZapret nets: client=172.28.0.0/15, fake=172.30.0.0/15
        r = run_bash(
            f"""
            source lib/utils.sh
            source lib/config.sh
            AZ_SETUP_FILE='{setup}'
            # Stub ip/docker so host interfaces never affect pure AntiZapret check
            ip() {{ return 0; }}
            docker() {{ return 1; }}
            for sub in 10.224.0.0/16 172.29.0.0/16 172.30.0.0/16 172.31.10.0/24 198.18.0.0/24; do
                if subnet_conflicts "$sub"; then
                    echo "$sub=CONFLICT"
                else
                    echo "$sub=OK"
                fi
            done
            """
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        lines = dict(line.split("=") for line in r.stdout.strip().splitlines())
        self.assertEqual(lines["10.224.0.0/16"], "OK")
        self.assertEqual(lines["172.29.0.0/16"], "CONFLICT")
        self.assertEqual(lines["172.30.0.0/16"], "CONFLICT")
        self.assertEqual(lines["172.31.10.0/24"], "CONFLICT")
        self.assertEqual(lines["198.18.0.0/24"], "OK")

        # Now with ALTERNATIVE_FAKE_IP=y and custom FAKE_IP=10.224
        setup2 = self._write_setup(
            "ALTERNATIVE_CLIENT_IP=n\nALTERNATIVE_FAKE_IP=y\nCLIENT_IP=\nFAKE_IP=10.224\n"
        )
        r2 = run_bash(
            f"""
            source lib/utils.sh
            source lib/config.sh
            AZ_SETUP_FILE='{setup2}'
            ip() {{ return 0; }}
            docker() {{ return 1; }}
            subnet_conflicts 10.224.0.0/16 && echo "CONFLICT" || echo "OK"
            subnet_conflicts 10.225.0.0/16 && echo "CONFLICT" || echo "OK"
            subnet_conflicts 10.226.0.0/16 && echo "CONFLICT" || echo "OK"
            """
        )
        self.assertEqual(r2.returncode, 0, msg=r2.stderr)
        self.assertEqual(r2.stdout.strip().splitlines(), ["CONFLICT", "CONFLICT", "OK"])

    def test_az_warp_mode_and_tables(self) -> None:
        setup = self._write_setup(
            "ANTIZAPRET_WARP=4\nVPN_WARP=2\nDNS_WARP=y\n"
        )
        up_latest = self.tmpdir / "up_latest.sh"
        up_latest.write_text("Table = 1\nTable = 2\nTable = 3\n", encoding="utf-8")
        up_mid = self.tmpdir / "up_mid.sh"
        up_mid.write_text("Table = 1000\nTable = 2000\n", encoding="utf-8")
        up_old = self.tmpdir / "up_old.sh"
        up_old.write_text("Table = 13335\nTable = 13336\n", encoding="utf-8")

        r = run_bash(
            f"""
            source lib/utils.sh
            source lib/diagnostics.sh
            source lib/ip-routes.sh
            AZ_SETUP_FILE='{setup}'
            printf 'az=%s vpn=%s latest=%s mid=%s old=%s\\n' \
                "$(az_warp_mode ANTIZAPRET_WARP)" \
                "$(az_warp_mode VPN_WARP)" \
                "$(az_warp_tables '{up_latest}')" \
                "$(az_warp_tables '{up_mid}')" \
                "$(az_warp_tables '{up_old}')"
            """
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        self.assertEqual(
            r.stdout.strip(),
            "az=selective vpn=all latest=1 2 mid=1000 2000 old=13335 13336",
        )

    def test_kresd_custom_lua_with_latest_antizapret_kresd_conf(self) -> None:
        kdir = self.tmpdir / "knot-resolver"
        kdir.mkdir()
        kresd_conf = kdir / "kresd.conf"
        # Minimal mirror of Dec 2026 AntiZapret kresd.conf
        kresd_conf.write_text(
            """
policy.PASS = function(state, _)
\treturn nil
end
if string.match(systemd_instance, '^1') then
\tmodules = { 'view', 'fallback < cache' }
\tdofile('/etc/knot-resolver/custom.lua')
\tpolicy.add(policy.rpz(policy.STUB('127.5.5.5'), '/etc/knot-resolver/warp.rpz', true))
elseif string.match(systemd_instance, '^2') then
\tmodules = { 'view', 'fallback < cache' }
\tdofile('/etc/knot-resolver/custom2.lua')
\tpolicy.add(policy.rpz(policy.STUB('127.5.5.5'), '/etc/knot-resolver/warp2.rpz', true))
elseif string.match(systemd_instance, '^3') then
\tdofile('/etc/knot-resolver/custom3.lua')
end
""",
            encoding="utf-8",
        )
        custom1 = kdir / "custom.lua"
        custom1.write_text("-- user custom rule\n", encoding="utf-8")
        custom2 = kdir / "custom2.lua"
        custom2.write_text("-- user custom2 rule\n", encoding="utf-8")
        active = kdir / "warper-domains.txt"
        active.write_text("example.com\n", encoding="utf-8")

        r = run_bash(
            f"""
            KRESD_DIR='{kdir}'
            KRESD_CONF='{kresd_conf}'
            KRESD_BACKUP='{kdir}/kresd.conf.bak'
            ACTIVE_FILE='{active}'
            source lib/utils.sh
            source lib/kresd.sh
            kresd_uses_custom || exit 10
            _KRESD_CHANGED=0
            _azw_install 1 || exit 11
            _azw_install 2 || exit 12
            kresd_patched || exit 13
            kresd_fullvpn_patched || exit 14
            kresd_patch_unique || exit 15
            # Idempotent reinstall must keep exactly one block
            _KRESD_CHANGED=0
            _azw_install 1 || exit 16
            [ "$_KRESD_CHANGED" = 0 ] || exit 17
            kresd_patch_unique || exit 18
            # Clean removal preserves user comments
            _azw_remove 1 || exit 19
            _azw_remove 2 || exit 20
            ! kresd_patched || exit 21
            ! kresd_fullvpn_patched || exit 22
            echo "KRESD_COMPAT_OK"
            """
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        self.assertIn("KRESD_COMPAT_OK", r.stdout)
        self.assertIn("-- user custom rule", custom1.read_text(encoding="utf-8"))
        self.assertNotIn("AZ-WARP-START", custom1.read_text(encoding="utf-8"))
        self.assertFalse((kdir / "custom_az-warp.lua").exists())
        self.assertFalse((kdir / "custom2_az-warp.lua").exists())

    def test_custom_doall_and_custom_up_hooks_idempotent_and_safe(self) -> None:
        doall = self.tmpdir / "custom-doall.sh"
        up = self.tmpdir / "custom-up.sh"
        doall.write_text("#!/bin/bash\n\necho user-doall\n", encoding="utf-8")
        up.write_text(
            "#!/bin/bash\n\niptables -w -I INPUT 2 -s 1.2.3.4/32 -p tcp --dport 22 -j ACCEPT\n",
            encoding="utf-8",
        )

        r = run_bash(
            f"""
            AZ_CUSTOM_DOALL='{doall}'
            AZ_CUSTOM_UP='{up}'
            source lib/utils.sh
            source lib/cli.sh
            ensure_az_doall_hook
            ensure_az_doall_hook
            grep -c '# --- WARPER ---' '{doall}'
            grep -c '# --- WARPER ---' '{up}'
            grep -q 'systemctl is-active --quiet sing-box' '{up}'
            bash -n '{doall}'
            bash -n '{up}'
            remove_az_doall_hook
            ! grep -q '# --- WARPER ---' '{doall}'
            ! grep -q '# --- WARPER ---' '{up}'
            grep -q 'echo user-doall' '{doall}'
            grep -q '1.2.3.4/32' '{up}'
            echo "HOOKS_OK"
            """
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        lines = r.stdout.strip().splitlines()
        self.assertEqual(lines, ["1", "1", "HOOKS_OK"])


if __name__ == "__main__":
    unittest.main()
