#!/usr/bin/env python3
"""Сборка конфигурации sing-box и управление дополнительными выходами WARPER.

Подкоманды:
    config-build.py build         — собрать config.json и rule_set для активных выходов
    config-build.py domains       — объединённый (или по --exit ID) список валидных доменов
    config-build.py ip-ranges     — объединённый (или по --exit ID) список валидных IPv4 CIDR
    config-build.py conflicts     — проверка пересечений доменов/CIDR между активными выходами
    config-build.py summary       — сводка всех выходов без секретов (JSON)
    config-build.py rules-hash    — проверка актуальности rule_set на диске (JSON)
    config-build.py manage ...    — атомарное управление exits.json и exits/<id>/*.txt
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import ipaddress
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

EXITS_SCHEMA_VERSION = 1

RESERVED_EXIT_IDS = {
    "default", "direct", "local", "proxy", "warp", "wg", "slave",
    "server-slave", "dns-in", "tun-in", "real-dns", "fakeip-dns",
    "all", "none",
}
EXIT_ID_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,31}$")
VALID_PROTOCOLS = {"vless", "hy2", "ss", "wg", "openvpn", "warp"}
VALID_BUILTIN_LISTS = {"gemini", "chatgpt"}
ENDPOINT_PROTOCOLS = {"warp", "wg", "openvpn"}
DOMAIN_CHARS_RE = re.compile(r"^[a-z0-9._-]+$")
CIDR_RE = re.compile(r"^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]{1,2})$")
IPV4_RE = re.compile(r"^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$")

WARP_DEFAULT_ENDPOINT_HOST = "162.159.192.1"
WARP_DEFAULT_ENDPOINT_PORT = 2408
WARP_DEFAULT_PUBLIC_KEY = "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="

DEFAULT_RULES_DIR = "/var/lib/sing-box/rules"
CACHE_DB_PATH = "/var/lib/sing-box/cache.db"


class BuildError(Exception):
    pass


def fail(msg: str) -> None:
    raise BuildError(msg)


# ===== Валидация =====

def validate_exit_id(exit_id: str) -> str:
    val = (exit_id or "").strip().lower()
    if not val or not EXIT_ID_RE.match(val):
        fail(f"некорректный идентификатор выхода '{exit_id}' (допустимо [a-z0-9_-], 1-32 символа, начинается с буквы/цифры)")
    if val in RESERVED_EXIT_IDS:
        fail(f"идентификатор '{val}' зарезервирован системой")
    return val


def validate_domain(raw: str) -> str | None:
    """Точная копия правил validate_domain / filter_valid_domains_file из bash."""
    d = (raw or "").strip()
    if not d or d.startswith("#"):
        return None
    if d.endswith("."):
        d = d[:-1]
    d = d.lower()
    if "." not in d or ".." in d or not DOMAIN_CHARS_RE.match(d):
        return None
    for label in d.split("."):
        if not label or len(label) > 63 or label.startswith("-") or label.endswith("-"):
            return None
    return d


def validate_cidr(raw: str, exclude_subnet: str | None = None) -> str | None:
    """Точная копия правил extract_ip_ranges из lib/ip-routes.sh."""
    s = (raw or "").split("#", 1)[0]
    s = re.sub(r"\s+", "", s)
    m = CIDR_RE.match(s)
    if not m:
        return None
    o1, o2, o3, o4, mask = (int(g) for g in m.groups())
    if o1 > 255 or o2 > 255 or o3 > 255 or o4 > 255:
        return None
    if mask < 1 or mask > 32:
        return None
    if o1 == 127 or o1 == 0 or o1 >= 224 or (o1 == 169 and o2 == 254):
        return None
    if exclude_subnet and s == exclude_subnet:
        return None
    return s


def validate_ipv4(raw: str) -> str:
    s = (raw or "").strip()
    m = IPV4_RE.match(s)
    if not m or any(int(g) > 255 for g in m.groups()):
        fail(f"некорректный IPv4-адрес DNS: {raw!r}")
    return s


def validate_mtu(value: Any) -> int:
    try:
        m = int(value)
    except (TypeError, ValueError):
        fail(f"некорректный MTU: {value!r}")
    if not (1280 <= m <= 1500):
        fail(f"MTU вне диапазона 1280-1500: {m}")
    return m


# ===== Атомарная запись =====

def atomic_write_text(path: Path, content: str, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=str(path.parent), prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
        os.chmod(tmp_name, mode)
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def atomic_write_json(path: Path, data: Any, mode: int = 0o600) -> None:
    atomic_write_text(path, json.dumps(data, ensure_ascii=False, indent=2) + "\n", mode=mode)


# ===== Чтение exits.json и списков =====

def exits_file(warper_dir: Path) -> Path:
    return warper_dir / "exits.json"


def exit_dir(warper_dir: Path, exit_id: str) -> Path:
    return warper_dir / "exits" / exit_id


def load_exits_data(warper_dir: Path) -> dict[str, Any]:
    path = exits_file(warper_dir)
    if not path.is_file() or path.stat().st_size == 0:
        return {"version": EXITS_SCHEMA_VERSION, "exits": []}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as e:
        fail(f"ошибка чтения {path}: {e}")
    if not isinstance(data, dict) or not isinstance(data.get("exits"), list):
        fail(f"некорректный формат {path}: ожидается объект с массивом exits")
    return data


def save_exits_data(warper_dir: Path, data: dict[str, Any]) -> None:
    data["version"] = EXITS_SCHEMA_VERSION
    atomic_write_json(exits_file(warper_dir), data, mode=0o600)


def read_domains_file(path: Path) -> list[str]:
    if not path.is_file():
        return []
    out: set[str] = set()
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        d = validate_domain(line)
        if d:
            out.add(d)
    return sorted(out)


def read_cidrs_file(path: Path, exclude_subnet: str | None = None) -> list[str]:
    if not path.is_file():
        return []
    out: set[str] = set()
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        c = validate_cidr(line, exclude_subnet=exclude_subnet)
        if c:
            out.add(c)
    return sorted(out)


def read_catalog_domains(warper_dir: Path, catalog_name: str) -> list[str]:
    cat_file = warper_dir / "catalog.json"
    if not cat_file.is_file():
        return []
    try:
        data = json.loads(cat_file.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return []
    entry = (data.get("installed") or {}).get(catalog_name)
    if not isinstance(entry, dict):
        return []
    out: set[str] = set()
    for raw in entry.get("domains") or []:
        d = validate_domain(str(raw))
        if d:
            out.add(d)
    return sorted(out)


def collect_exit_domains(warper_dir: Path, entry: dict[str, Any]) -> list[str]:
    eid = entry["id"]
    domains: set[str] = set(read_domains_file(exit_dir(warper_dir, eid) / "domains.txt"))
    for list_name in entry.get("lists") or []:
        if list_name in VALID_BUILTIN_LISTS:
            domains.update(read_domains_file(warper_dir / "download" / f"{list_name}.txt"))
    for cat_name in entry.get("catalogs") or []:
        domains.update(read_catalog_domains(warper_dir, cat_name))
    return sorted(domains)


def collect_exit_ips(
    warper_dir: Path, entry: dict[str, Any], exclude_subnet: str | None = None
) -> list[str]:
    eid = entry["id"]
    return read_cidrs_file(exit_dir(warper_dir, eid) / "ip-ranges.txt", exclude_subnet=exclude_subnet)


def collect_all_domains(warper_dir: Path, include_default: bool = True) -> list[str]:
    domains: set[str] = set()
    if include_default:
        domains.update(read_domains_file(warper_dir / "domains.txt"))
    data = load_exits_data(warper_dir)
    for entry in data["exits"]:
        if not entry.get("enabled", True):
            continue
        domains.update(collect_exit_domains(warper_dir, entry))
    return sorted(domains)


def collect_all_ips(
    warper_dir: Path, include_default: bool = True, exclude_subnet: str | None = None
) -> list[str]:
    ips: set[str] = set()
    if include_default:
        ips.update(read_cidrs_file(warper_dir / "ip-ranges.txt", exclude_subnet=exclude_subnet))
    data = load_exits_data(warper_dir)
    for entry in data["exits"]:
        if not entry.get("enabled", True):
            continue
        ips.update(collect_exit_ips(warper_dir, entry, exclude_subnet=exclude_subnet))
    return sorted(ips)


# ===== Поиск пересечений между активными выходами =====

def detect_conflicts(warper_dir: Path, exclude_subnet: str | None = None) -> list[dict[str, Any]]:
    """Ищет пересечения доменов и CIDR между включёнными доп. выходами.

    В sing-box правила идут сверху вниз:
      - Выход выше с доменом 'google.com' полностью затеняет 'gemini.google.com'
        в выходе ниже (это реальный конфликт: нижнее правило никогда не сработает).
      - Выход выше с 'gemini.google.com' и выход ниже с 'google.com' — штатное
        уточнение поддомена, не считается ошибкой.
    """
    data = load_exits_data(warper_dir)
    enabled = [e for e in data["exits"] if e.get("enabled", True)]
    conflicts: list[dict[str, Any]] = []

    seen_domains: dict[str, str] = {}
    seen_nets: list[tuple[ipaddress.IPv4Network, str, str]] = []

    for entry in enabled:
        eid = entry["id"]
        for dom in collect_exit_domains(warper_dir, entry):
            if dom in seen_domains:
                higher = seen_domains[dom]
                conflicts.append({
                    "type": "domain_duplicate",
                    "severity": "warning",
                    "higher_exit": higher,
                    "lower_exit": eid,
                    "higher_entry": dom,
                    "lower_entry": dom,
                    "message": f"Домен '{dom}' есть в выходах '{higher}' и '{eid}' — сработает '{higher}'",
                })
                continue
            parts = dom.split(".")
            shadowed = False
            for i in range(1, len(parts) - 1):
                parent = ".".join(parts[i:])
                if parent in seen_domains:
                    higher = seen_domains[parent]
                    conflicts.append({
                        "type": "domain_shadowed",
                        "severity": "warning",
                        "higher_exit": higher,
                        "lower_exit": eid,
                        "higher_entry": parent,
                        "lower_entry": dom,
                        "message": f"Домен '{dom}' в выходе '{eid}' перекрыт родительским '{parent}' из '{higher}'",
                    })
                    shadowed = True
                    break
            if not shadowed:
                seen_domains[dom] = eid

        for raw_cidr in collect_exit_ips(warper_dir, entry, exclude_subnet=exclude_subnet):
            try:
                net = ipaddress.IPv4Network(raw_cidr, strict=False)
            except ValueError:
                continue
            for prev_net, prev_raw, higher in seen_nets:
                if prev_net == net:
                    conflicts.append({
                        "type": "cidr_duplicate",
                        "severity": "warning",
                        "higher_exit": higher,
                        "lower_exit": eid,
                        "higher_entry": prev_raw,
                        "lower_entry": raw_cidr,
                        "message": f"Подсеть '{raw_cidr}' есть в выходах '{higher}' и '{eid}' — сработает '{higher}'",
                    })
                    break
                if net.subnet_of(prev_net):
                    conflicts.append({
                        "type": "cidr_shadowed",
                        "severity": "warning",
                        "higher_exit": higher,
                        "lower_exit": eid,
                        "higher_entry": prev_raw,
                        "lower_entry": raw_cidr,
                        "message": f"Подсеть '{raw_cidr}' в выходе '{eid}' полностью перекрыта '{prev_raw}' из '{higher}'",
                    })
                    break
                if prev_net.subnet_of(net):
                    conflicts.append({
                        "type": "cidr_partial_overlap",
                        "severity": "info",
                        "higher_exit": higher,
                        "lower_exit": eid,
                        "higher_entry": prev_raw,
                        "lower_entry": raw_cidr,
                        "message": f"Часть '{raw_cidr}' ({eid}) уйдёт в '{higher}' из-за более приоритетной '{prev_raw}'",
                    })
            seen_nets.append((net, raw_cidr, eid))

    return conflicts


# ===== Сводка выходов без секретов =====

def protocol_label(entry: dict[str, Any]) -> str:
    proto = entry.get("protocol", "")
    obj = entry.get("object") or {}
    if proto == "vless":
        if ((obj.get("tls") or {}).get("reality") or {}).get("enabled"):
            return "VLESS+Reality"
        return "VLESS"
    labels = {
        "hy2": "Hysteria2",
        "ss": "Shadowsocks",
        "wg": "WireGuard",
        "openvpn": "OpenVPN",
        "warp": "WARP",
    }
    return labels.get(proto, proto or "?")


def summarize_exit(
    warper_dir: Path,
    entry: dict[str, Any],
    exclude_subnet: str | None = None,
    position: int | None = None,
) -> dict[str, Any]:
    obj = entry.get("object") or {}
    eid = entry["id"]
    edir = exit_dir(warper_dir, eid)
    custom_domains = read_domains_file(edir / "domains.txt")
    domains = collect_exit_domains(warper_dir, entry)
    ips = collect_exit_ips(warper_dir, entry, exclude_subnet=exclude_subnet)
    out: dict[str, Any] = {
        "id": eid,
        "name": entry.get("name") or eid,
        "enabled": bool(entry.get("enabled", True)),
        "protocol": entry.get("protocol"),
        "protocol_label": protocol_label(entry),
        "kind": entry.get("kind"),
        "server": entry.get("server"),
        "port": entry.get("port"),
        "ports": obj.get("server_ports"),
        "transport": (obj.get("transport") or {}).get("type"),
        "dns_server": entry.get("dns_server"),
        "dns_transport": entry.get("dns_transport"),
        "mtu": entry.get("mtu"),
        "lists": list(entry.get("lists") or []),
        "catalogs": list(entry.get("catalogs") or []),
        "custom_domains_count": len(custom_domains),
        "domains_count": len(domains),
        "ip_ranges_count": len(ips),
        "domains_file": str(edir / "domains.txt"),
        "ip_ranges_file": str(edir / "ip-ranges.txt"),
    }
    if position is not None:
        out["position"] = position
    return out


# ===== Генерация rule-sets и хэширование =====

def build_rulesets_map(
    warper_dir: Path, exclude_subnet: str | None = None
) -> tuple[list[dict[str, Any]], dict[str, dict[str, Any]]]:
    data = load_exits_data(warper_dir)
    enabled = [e for e in data["exits"] if e.get("enabled", True)]
    rulesets: dict[str, dict[str, Any]] = {}

    for entry in enabled:
        eid = entry["id"]
        domains = collect_exit_domains(warper_dir, entry)
        if domains:
            rulesets[f"exit-{eid}-domains.json"] = {
                "version": 3,
                "rules": [{"domain_suffix": domains}],
            }
        ips = collect_exit_ips(warper_dir, entry, exclude_subnet=exclude_subnet)
        if ips:
            rulesets[f"exit-{eid}-ips.json"] = {
                "version": 3,
                "rules": [{"ip_cidr": ips}],
            }
    return enabled, rulesets


def hash_rulesets(rulesets: dict[str, dict[str, Any]]) -> str:
    h = hashlib.sha256()
    for fname in sorted(rulesets.keys()):
        h.update(fname.encode("utf-8"))
        h.update(b"\0")
        h.update(json.dumps(rulesets[fname], sort_keys=True, separators=(",", ":")).encode("utf-8"))
        h.update(b"\0")
    return h.hexdigest()


def hash_rules_dir_on_disk(rules_dir: Path) -> str:
    if not rules_dir.is_dir():
        return hash_rulesets({})
    on_disk: dict[str, dict[str, Any]] = {}
    for p in sorted(rules_dir.glob("exit-*.json")):
        if not p.is_file():
            continue
        try:
            on_disk[p.name] = json.loads(p.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return "invalid"
    return hash_rulesets(on_disk)


# ===== Сборка default-выхода =====

def build_default_exit(args: argparse.Namespace, warper_dir: Path) -> dict[str, Any]:
    mode = args.mode
    default_mtu = args.default_mtu or 1420

    if mode == "warp":
        addr = os.environ.get("WARPER_BUILD_WARP_ADDRESS", "").strip()
        priv = os.environ.get("WARPER_BUILD_WARP_PRIVATE_KEY", "").strip()
        if not addr or not priv:
            fail("не переданы WARP-ключи (WARPER_BUILD_WARP_ADDRESS / WARPER_BUILD_WARP_PRIVATE_KEY)")
        obj = {
            "type": "wireguard",
            "tag": "warp",
            "name": "warp-tun",
            "system": False,
            "mtu": default_mtu,
            "address": [addr],
            "private_key": priv,
            "peers": [
                {
                    "address": WARP_DEFAULT_ENDPOINT_HOST,
                    "port": WARP_DEFAULT_ENDPOINT_PORT,
                    "public_key": WARP_DEFAULT_PUBLIC_KEY,
                    "allowed_ips": ["0.0.0.0/0"],
                    "reserved": [0, 0, 0],
                }
            ],
        }
        return {"tag": "warp", "kind": "endpoint", "object": obj, "dns_server": "1.1.1.1", "tun_mtu": None}

    if mode == "wg":
        addr = os.environ.get("WARPER_BUILD_WG_ADDRESS", "").strip()
        priv = os.environ.get("WARPER_BUILD_WG_PRIVATE_KEY", "").strip()
        pub = os.environ.get("WARPER_BUILD_WG_PUBLIC_KEY", "").strip()
        psk = os.environ.get("WARPER_BUILD_WG_PRESHARED_KEY", "").strip()
        host = os.environ.get("WARPER_BUILD_WG_ENDPOINT_HOST", "").strip()
        port_s = os.environ.get("WARPER_BUILD_WG_ENDPOINT_PORT", "").strip()
        ka_s = os.environ.get("WARPER_BUILD_WG_KEEPALIVE", "15").strip() or "15"
        wg_mtu_s = os.environ.get("WARPER_BUILD_WG_MTU", "").strip()
        wg_dns = os.environ.get("WARPER_BUILD_WG_DNS", "").strip() or "1.1.1.1"
        if not addr or not priv or not pub or not host or not port_s:
            fail("не настроены обязательные параметры WG")
        try:
            port = int(port_s)
            keepalive = int(ka_s)
        except ValueError:
            fail(f"некорректный порт/keepalive WG: {port_s!r} / {ka_s!r}")
        mtu = validate_mtu(wg_mtu_s) if wg_mtu_s else default_mtu
        peer: dict[str, Any] = {
            "address": host,
            "port": port,
            "public_key": pub,
            "allowed_ips": ["0.0.0.0/0"],
            "persistent_keepalive_interval": keepalive,
        }
        if psk:
            peer["pre_shared_key"] = psk
        obj = {
            "type": "wireguard",
            "tag": "wg",
            "name": "wg-tun",
            "system": False,
            "mtu": mtu,
            "address": [addr],
            "private_key": priv,
            "peers": [peer],
        }
        return {"tag": "wg", "kind": "endpoint", "object": obj, "dns_server": wg_dns, "tun_mtu": None}

    if mode == "slave":
        server = os.environ.get("WARPER_BUILD_SLAVE_SERVER", "").strip()
        port_s = os.environ.get("WARPER_BUILD_SLAVE_PORT", "8444").strip()
        password = os.environ.get("WARPER_BUILD_SLAVE_PASSWORD", "")
        if not server or not password:
            fail("не настроены параметры slave-сервера")
        try:
            port = int(port_s)
        except ValueError:
            fail(f"некорректный порт slave: {port_s!r}")
        obj = {
            "type": "shadowsocks",
            "tag": "server-slave",
            "server": server,
            "server_port": port,
            "method": "2022-blake3-aes-128-gcm",
            "password": password,
        }
        return {"tag": "server-slave", "kind": "outbound", "object": obj, "dns_server": "1.1.1.1", "tun_mtu": default_mtu}

    if mode in ("vless", "hy2", "openvpn"):
        ob_path = warper_dir / "outbound.json"
        if not ob_path.is_file() or ob_path.stat().st_size == 0:
            fail(f"нет параметров подключения ({ob_path})")
        try:
            ob_data = json.loads(ob_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as e:
            fail(f"ошибка чтения {ob_path}: {e}")
        if ob_data.get("protocol") != mode:
            fail(f"outbound.json содержит {ob_data.get('protocol')}, а режим — {mode}")
        obj = copy.deepcopy(ob_data["object"])
        obj["tag"] = "proxy"
        kind = ob_data.get("kind") or ("endpoint" if mode == "openvpn" else "outbound")
        return {"tag": "proxy", "kind": kind, "object": obj, "dns_server": "1.1.1.1", "tun_mtu": default_mtu}

    fail(f"неизвестный режим: {mode}")
    raise AssertionError("unreachable")


# ===== Сборка полного sing-box config.json =====

def cmd_build(args: argparse.Namespace) -> int:
    warper_dir = Path(args.warper_dir)
    rules_dir = Path(args.rules_dir)
    stage_rules_dir = Path(args.stage_rules_dir) if args.stage_rules_dir else rules_dir
    path_ref_dir = stage_rules_dir if args.use_stage_paths else rules_dir

    dns_transport = args.dns_transport if args.dns_transport in ("tcp", "udp") else "tcp"
    log_level = args.log_level if args.log_level in ("debug", "info", "warn", "error") else "info"

    default_info = build_default_exit(args, warper_dir)
    enabled_exits, rulesets = build_rulesets_map(warper_dir, exclude_subnet=args.subnet)

    dns_servers: list[dict[str, Any]] = [
        {
            "tag": "real-dns",
            "type": dns_transport,
            "server": default_info["dns_server"],
            "detour": default_info["tag"],
        }
    ]

    endpoints: list[dict[str, Any]] = []
    outbounds: list[dict[str, Any]] = []

    if default_info["kind"] == "endpoint":
        endpoints.append(default_info["object"])
    else:
        outbounds.append(default_info["object"])

    route_rule_sets: list[dict[str, Any]] = []
    route_rules: list[dict[str, Any]] = [
        {"inbound": "dns-in", "action": "hijack-dns"},
        {"protocol": "dns", "action": "hijack-dns"},
    ]

    for entry in enabled_exits:
        eid = validate_exit_id(entry["id"])
        tag = f"exit-{eid}"
        kind = entry.get("kind") or ("endpoint" if entry.get("protocol") in ENDPOINT_PROTOCOLS else "outbound")
        obj = copy.deepcopy(entry["object"])
        obj["tag"] = tag

        if kind == "endpoint":
            if obj.get("type") == "wireguard":
                obj["system"] = False
                obj.pop("name", None)
            if entry.get("mtu"):
                obj["mtu"] = validate_mtu(entry["mtu"])
            endpoints.append(obj)

            exit_dns_tag = f"dns-{tag}"
            exit_dns_server = entry.get("dns_server") or "1.1.1.1"
            exit_dns_transport = entry.get("dns_transport") or dns_transport
            dns_servers.append({
                "tag": exit_dns_tag,
                "type": exit_dns_transport,
                "server": exit_dns_server,
                "detour": tag,
            })
        else:
            outbounds.append(obj)

        dom_fname = f"exit-{eid}-domains.json"
        if dom_fname in rulesets:
            rs_tag = f"rs-exit-{eid}-domains"
            route_rule_sets.append({
                "tag": rs_tag,
                "type": "local",
                "format": "source",
                "path": str(path_ref_dir / dom_fname),
            })
            if kind == "endpoint":
                route_rules.append({
                    "inbound": "tun-in",
                    "rule_set": [rs_tag],
                    "action": "resolve",
                    "server": f"dns-{tag}",
                })
            route_rules.append({
                "inbound": "tun-in",
                "rule_set": [rs_tag],
                "outbound": tag,
            })

        ip_fname = f"exit-{eid}-ips.json"
        if ip_fname in rulesets:
            rs_tag = f"rs-exit-{eid}-ips"
            route_rule_sets.append({
                "tag": rs_tag,
                "type": "local",
                "format": "source",
                "path": str(path_ref_dir / ip_fname),
            })
            route_rules.append({
                "inbound": "tun-in",
                "rule_set": [rs_tag],
                "outbound": tag,
            })

    if default_info["kind"] == "endpoint":
        route_rules.append({
            "inbound": "tun-in",
            "action": "resolve",
            "server": "real-dns",
        })
    route_rules.append({
        "inbound": "tun-in",
        "outbound": default_info["tag"],
    })

    dns_servers.append({"tag": "local", "type": "udp", "server": "8.8.8.8"})
    dns_servers.append({"tag": "fakeip-dns", "type": "fakeip", "inet4_range": args.subnet})
    outbounds.append({"type": "direct", "tag": "direct"})

    tun_inbound: dict[str, Any] = {
        "type": "tun",
        "tag": "tun-in",
        "interface_name": "singbox-tun",
        "address": [args.tun_ip],
    }
    if default_info["tun_mtu"] is not None:
        tun_inbound["mtu"] = default_info["tun_mtu"]
    tun_inbound["auto_route"] = False
    tun_inbound["strict_route"] = False
    tun_inbound["stack"] = "system"
    if args.dns_mode_disabled:
        tun_inbound["dns_mode"] = "disabled"

    route_section: dict[str, Any] = {}
    if route_rule_sets:
        route_section["rule_set"] = route_rule_sets
    route_section["rules"] = route_rules
    route_section["default_domain_resolver"] = "local"
    route_section["auto_detect_interface"] = True
    route_section["final"] = "direct"

    config: dict[str, Any] = {
        "log": {"level": log_level},
        "dns": {
            "servers": dns_servers,
            "rules": [{"query_type": ["A"], "server": "fakeip-dns"}],
            "strategy": "ipv4_only",
        },
    }
    if endpoints:
        config["endpoints"] = endpoints
    config["inbounds"] = [
        {
            "type": "direct",
            "tag": "dns-in",
            "listen": "127.0.0.1",
            "listen_port": 40000,
            "network": "udp",
        },
        tun_inbound,
    ]
    config["outbounds"] = outbounds
    config["route"] = route_section
    config["experimental"] = {
        "cache_file": {
            "enabled": True,
            "path": CACHE_DB_PATH,
            "store_fakeip": True,
        }
    }

    if rulesets or stage_rules_dir.exists():
        stage_rules_dir.mkdir(parents=True, exist_ok=True)
        expected_names = set(rulesets.keys())
        for old_file in stage_rules_dir.glob("exit-*.json"):
            if old_file.name not in expected_names:
                old_file.unlink(missing_ok=True)
        for fname, rs_data in rulesets.items():
            atomic_write_json(stage_rules_dir / fname, rs_data, mode=0o644)

    atomic_write_json(Path(args.out), config, mode=0o600)

    report = {
        "enabled_exits": len(enabled_exits),
        "rulesets": sorted(rulesets.keys()),
        "rules_hash": hash_rulesets(rulesets),
        "conflicts": detect_conflicts(warper_dir, exclude_subnet=args.subnet),
    }
    json.dump(report, sys.stdout, ensure_ascii=False)
    print()
    return 0


# ===== Подкоманды запросов =====

def cmd_domains(args: argparse.Namespace) -> int:
    warper_dir = Path(args.warper_dir)
    if args.exit_id:
        eid = validate_exit_id(args.exit_id)
        data = load_exits_data(warper_dir)
        entry = next((e for e in data["exits"] if e["id"] == eid), None)
        if not entry:
            fail(f"выход '{eid}' не найден")
        if args.raw:
            dom_file = exit_dir(warper_dir, eid) / "domains.txt"
            if dom_file.is_file():
                sys.stdout.write(dom_file.read_text(encoding="utf-8", errors="replace"))
            return 0
        if args.custom_only:
            domains = read_domains_file(exit_dir(warper_dir, eid) / "domains.txt")
        else:
            domains = collect_exit_domains(warper_dir, entry)
    else:
        domains = collect_all_domains(warper_dir, include_default=not args.no_default)
    for d in domains:
        print(d)
    return 0


def cmd_ip_ranges(args: argparse.Namespace) -> int:
    warper_dir = Path(args.warper_dir)
    if args.exit_id:
        eid = validate_exit_id(args.exit_id)
        data = load_exits_data(warper_dir)
        entry = next((e for e in data["exits"] if e["id"] == eid), None)
        if not entry:
            fail(f"выход '{eid}' не найден")
        if args.raw:
            ip_file = exit_dir(warper_dir, eid) / "ip-ranges.txt"
            if ip_file.is_file():
                sys.stdout.write(ip_file.read_text(encoding="utf-8", errors="replace"))
            return 0
        ips = collect_exit_ips(warper_dir, entry, exclude_subnet=args.subnet)
    else:
        ips = collect_all_ips(warper_dir, include_default=not args.no_default, exclude_subnet=args.subnet)
    for c in ips:
        print(c)
    return 0


def cmd_conflicts(args: argparse.Namespace) -> int:
    warper_dir = Path(args.warper_dir)
    conflicts = detect_conflicts(warper_dir, exclude_subnet=args.subnet)
    json.dump(conflicts, sys.stdout, ensure_ascii=False, indent=2)
    print()
    return 0


def cmd_summary(args: argparse.Namespace) -> int:
    warper_dir = Path(args.warper_dir)
    data = load_exits_data(warper_dir)
    items = [
        summarize_exit(warper_dir, e, exclude_subnet=args.subnet, position=i + 1)
        for i, e in enumerate(data["exits"])
    ]
    json.dump(items, sys.stdout, ensure_ascii=False, indent=2)
    print()
    return 0


def cmd_show(args: argparse.Namespace) -> int:
    warper_dir = Path(args.warper_dir)
    eid = validate_exit_id(args.id)
    data = load_exits_data(warper_dir)
    exits = data["exits"]
    idx = find_exit_index(exits, eid)
    entry = exits[idx]
    info = summarize_exit(warper_dir, entry, exclude_subnet=args.subnet, position=idx + 1)
    edir = exit_dir(warper_dir, eid)
    info["total_exits"] = len(exits)
    info["custom_domains"] = read_domains_file(edir / "domains.txt")
    info["ip_ranges"] = collect_exit_ips(warper_dir, entry, exclude_subnet=args.subnet)
    all_conflicts = detect_conflicts(warper_dir, exclude_subnet=args.subnet)
    info["conflicts"] = [
        c for c in all_conflicts
        if c.get("higher_exit") == eid or c.get("lower_exit") == eid
    ]
    json.dump(info, sys.stdout, ensure_ascii=False, indent=2)
    print()
    return 0


def _pick_free_loopback_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _wait_tcp_port(host: str, port: int, proc: subprocess.Popen, timeout: float = 4.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            return False
        try:
            with socket.create_connection((host, port), timeout=0.2):
                return True
        except OSError:
            time.sleep(0.05)
    return False


def cmd_test(args: argparse.Namespace) -> int:
    """Проверяет реальную связность выхода через изолированный временный sing-box.

    Использует только mixed-инбаунд на свободном порту 127.0.0.1 (без TUN,
    без cache.db и без вмешательства в боевые сервисы sing-box / sing-box-slave).
    """
    warper_dir = Path(args.warper_dir)
    eid = validate_exit_id(args.id)
    data = load_exits_data(warper_dir)
    exits = data["exits"]
    idx = find_exit_index(exits, eid)
    entry = exits[idx]

    url = (args.url or "https://api.ipify.org").strip()
    if not (url.startswith("http://") or url.startswith("https://")):
        fail(f"некорректный URL для проверки: {url!r} (ожидается http:// или https://)")
    timeout = int(args.timeout)
    if not (1 <= timeout <= 60):
        fail(f"таймаут должен быть от 1 до 60 сек (получено: {timeout})")

    sb_bin = shutil.which("sing-box")
    if not sb_bin:
        fail("бинарник sing-box не найден в PATH")
    curl_bin = shutil.which("curl")
    if not curl_bin:
        fail("утилита curl не найдена в PATH")

    dns_transport = args.dns_transport if args.dns_transport in ("tcp", "udp") else "tcp"
    kind = entry.get("kind") or ("endpoint" if entry.get("protocol") in ENDPOINT_PROTOCOLS else "outbound")
    obj = copy.deepcopy(entry["object"])
    obj["tag"] = "test-exit"

    port = _pick_free_loopback_port()

    dns_servers: list[dict[str, Any]] = []
    endpoints: list[dict[str, Any]] = []
    outbounds: list[dict[str, Any]] = []
    route_rules: list[dict[str, Any]] = []

    if kind == "endpoint":
        if obj.get("type") == "wireguard":
            obj["system"] = False
            obj.pop("name", None)
        if entry.get("mtu"):
            obj["mtu"] = validate_mtu(entry["mtu"])
        endpoints.append(obj)
        exit_dns_server = entry.get("dns_server") or "1.1.1.1"
        exit_dns_transport = entry.get("dns_transport") or dns_transport
        dns_servers.append({
            "tag": "test-dns",
            "type": exit_dns_transport,
            "server": exit_dns_server,
            "detour": "test-exit",
        })
        route_rules.append({"inbound": "test-in", "action": "resolve", "server": "test-dns"})
        route_rules.append({"inbound": "test-in", "outbound": "test-exit"})
    else:
        outbounds.append(obj)
        route_rules.append({"inbound": "test-in", "outbound": "test-exit"})

    dns_servers.append({"tag": "local", "type": "udp", "server": "8.8.8.8"})
    outbounds.append({"type": "direct", "tag": "direct"})

    cfg: dict[str, Any] = {
        "log": {"level": "warn"},
        "dns": {
            "servers": dns_servers,
            "strategy": "ipv4_only",
        },
        "inbounds": [
            {
                "type": "mixed",
                "tag": "test-in",
                "listen": "127.0.0.1",
                "listen_port": port,
            }
        ],
        "outbounds": outbounds,
        "route": {
            "rules": route_rules,
            "default_domain_resolver": "local",
            "auto_detect_interface": True,
            "final": "direct",
        },
    }
    if endpoints:
        cfg["endpoints"] = endpoints

    result_obj: dict[str, Any] = {
        "id": eid,
        "name": entry.get("name") or eid,
        "protocol": entry.get("protocol"),
        "protocol_label": protocol_label(entry),
        "server": entry.get("server"),
        "port": entry.get("port"),
        "url": url,
        "ok": False,
        "ip": None,
        "http_code": None,
        "latency_ms": None,
        "error": None,
    }

    tmp_dir = Path(tempfile.mkdtemp(prefix="warper-exit-test-"))
    cfg_path = tmp_dir / "test-config.json"
    log_path = tmp_dir / "sing-box.log"
    proc: subprocess.Popen | None = None

    try:
        atomic_write_json(cfg_path, cfg, mode=0o600)
        chk = subprocess.run([sb_bin, "check", "-c", str(cfg_path)], capture_output=True, text=True)
        if chk.returncode != 0:
            err = (chk.stderr or chk.stdout or "sing-box check failed").strip()
            result_obj["error"] = err.splitlines()[-1][:300]
            json.dump(result_obj, sys.stdout, ensure_ascii=False, indent=2)
            print()
            return 1

        with open(log_path, "wb") as log_f:
            proc = subprocess.Popen(
                [sb_bin, "run", "-c", str(cfg_path)],
                stdin=subprocess.DEVNULL,
                stdout=log_f,
                stderr=log_f,
            )

        if not _wait_tcp_port("127.0.0.1", port, proc, timeout=4.0):
            sb_log = ""
            if log_path.is_file():
                lines = [ln.strip() for ln in log_path.read_text(encoding="utf-8", errors="replace").splitlines() if ln.strip()]
                if lines:
                    sb_log = lines[-1][:300]
            result_obj["error"] = sb_log or "временный sing-box не успел открыться для проверки"
            json.dump(result_obj, sys.stdout, ensure_ascii=False, indent=2)
            print()
            return 1

        deadline = time.monotonic() + float(timeout)
        last_err_parts: list[str] = []
        last_http_code: int | None = None
        last_latency_ms: int | None = None

        while True:
            remaining = deadline - time.monotonic()
            if remaining < 1.0:
                break
            req_timeout = max(2, int(round(remaining)))
            conn_timeout = min(req_timeout, 10)
            curl_cmd = [
                curl_bin, "-sS",
                "--max-time", str(req_timeout),
                "--connect-timeout", str(conn_timeout),
                "--proxy", f"socks5h://127.0.0.1:{port}",
                "-w", "\n%{http_code}\n%{time_total}",
                url,
            ]
            t0 = time.monotonic()
            res = subprocess.run(curl_cmd, capture_output=True, text=True)
            elapsed = time.monotonic() - t0

            lines = res.stdout.splitlines()
            http_code: int | None = None
            latency_ms: int | None = None
            body = ""
            if len(lines) >= 2:
                try:
                    http_code = int(lines[-2].strip())
                except ValueError:
                    http_code = None
                try:
                    latency_ms = int(round(float(lines[-1].strip().replace(",", ".")) * 1000))
                except ValueError:
                    latency_ms = None
                body = "\n".join(lines[:-2]).strip()

            last_http_code = http_code
            last_latency_ms = latency_ms

            if res.returncode == 0 and http_code is not None and 200 <= http_code < 400:
                result_obj["ok"] = True
                if body:
                    first_tok = body.splitlines()[0].strip()
                    try:
                        ipaddress.ip_address(first_tok)
                        result_obj["ip"] = first_tok
                    except ValueError:
                        pass
                break

            sb_last_line = ""
            if log_path.is_file():
                sb_lines = [
                    ln.strip()
                    for ln in log_path.read_text(encoding="utf-8", errors="replace").splitlines()
                    if ln.strip()
                ]
                if sb_lines:
                    sb_last_line = sb_lines[-1]

            last_err_parts = []
            if res.stderr.strip():
                last_err_parts.append(res.stderr.strip().splitlines()[-1])
            elif http_code is not None:
                last_err_parts.append(f"HTTP {http_code}")
            if sb_last_line:
                last_err_parts.append(sb_last_line)

            # L3-туннели (OpenVPN/WireGuard/WARP) открывают mixed-порт до завершения
            # TLS/handshake — при «endpoint is not ready yet» ждём и повторяем попытку.
            not_ready = "endpoint is not ready" in sb_last_line.lower()
            can_retry = (
                kind == "endpoint"
                and proc.poll() is None
                and (not_ready or elapsed < 2.0)
                and (deadline - time.monotonic()) > 1.5
            )
            if can_retry:
                time.sleep(0.6)
                continue
            break

        result_obj["http_code"] = last_http_code
        result_obj["latency_ms"] = last_latency_ms
        if not result_obj["ok"]:
            result_obj["error"] = ("; ".join(last_err_parts) or "нет ответа через выход")[:400]
    finally:
        if proc is not None:
            try:
                proc.terminate()
                proc.wait(timeout=2.0)
            except Exception:
                try:
                    proc.kill()
                    proc.wait(timeout=2.0)
                except Exception:
                    pass
        shutil.rmtree(tmp_dir, ignore_errors=True)

    json.dump(result_obj, sys.stdout, ensure_ascii=False, indent=2)
    print()
    return 0 if result_obj["ok"] else 1


def cmd_rules_hash(args: argparse.Namespace) -> int:
    warper_dir = Path(args.warper_dir)
    rules_dir = Path(args.rules_dir)
    enabled, rulesets = build_rulesets_map(warper_dir, exclude_subnet=args.subnet)
    expected = hash_rulesets(rulesets)
    actual = hash_rules_dir_on_disk(rules_dir)
    out = {
        "enabled_exits": len(enabled),
        "rulesets_count": len(rulesets),
        "expected": expected,
        "actual": actual,
        "in_sync": expected == actual,
    }
    json.dump(out, sys.stdout, ensure_ascii=False)
    print()
    return 0


# ===== Управление exits.json и exits/<id>/*.txt =====

def ensure_exit_files(warper_dir: Path, exit_id: str) -> None:
    edir = exit_dir(warper_dir, exit_id)
    edir.mkdir(parents=True, exist_ok=True)
    dom_file = edir / "domains.txt"
    if not dom_file.exists():
        atomic_write_text(
            dom_file,
            f"# Домены для выхода '{exit_id}' (по одному на строку).\n"
            f"# Строки, начинающиеся с '#', игнорируются.\n"
            f"# После редактирования выполните: warper sync\n",
            mode=0o644,
        )
    ip_file = edir / "ip-ranges.txt"
    if not ip_file.exists():
        atomic_write_text(
            ip_file,
            f"# IPv4-подсети (CIDR) для выхода '{exit_id}' (формат A.B.C.D/M).\n"
            f"# Строки, начинающиеся с '#', игнорируются.\n"
            f"# После редактирования выполните: warper ipsync\n",
            mode=0o644,
        )


def load_parsed_object(path_str: str) -> dict[str, Any]:
    try:
        raw = sys.stdin.read() if path_str == "-" else Path(path_str).read_text(encoding="utf-8")
        parsed = json.loads(raw)
    except (OSError, json.JSONDecodeError) as e:
        fail(f"не удалось прочитать разобранный конфиг: {e}")
    proto = parsed.get("protocol")
    if proto not in VALID_PROTOCOLS:
        fail(f"неподдерживаемый протокол: {proto!r}")
    if not isinstance(parsed.get("object"), dict):
        fail("в разобранном конфиге отсутствует object")
    return parsed


def find_exit_index(exits: list[dict[str, Any]], exit_id: str) -> int:
    for i, e in enumerate(exits):
        if e.get("id") == exit_id:
            return i
    fail(f"выход '{exit_id}' не найден")
    return -1


def cmd_manage(args: argparse.Namespace) -> int:
    warper_dir = Path(args.warper_dir)
    action = args.manage_action
    data = load_exits_data(warper_dir)
    exits = data["exits"]

    if action == "add":
        eid = validate_exit_id(args.id)
        if any(e.get("id") == eid for e in exits):
            fail(f"выход '{eid}' уже существует")
        parsed = load_parsed_object(args.parsed_json)
        obj = copy.deepcopy(parsed["object"])
        obj["tag"] = f"exit-{eid}"
        kind = parsed.get("kind") or ("endpoint" if parsed["protocol"] in ENDPOINT_PROTOCOLS else "outbound")
        if kind == "endpoint" and obj.get("type") == "wireguard":
            obj["system"] = False
            obj.pop("name", None)

        dns_server = validate_ipv4(args.dns_server) if args.dns_server else parsed.get("dns")
        dns_transport = None
        if args.dns_transport:
            if args.dns_transport not in ("tcp", "udp"):
                fail("dns-transport должен быть tcp или udp")
            dns_transport = args.dns_transport
        mtu = validate_mtu(args.mtu) if args.mtu else None

        entry = {
            "id": eid,
            "name": (args.name or parsed.get("name") or eid).strip(),
            "enabled": not args.disabled,
            "protocol": parsed["protocol"],
            "kind": kind,
            "server": parsed.get("server"),
            "port": parsed.get("port"),
            "source": parsed.get("source"),
            "dns_server": dns_server,
            "dns_transport": dns_transport,
            "mtu": mtu,
            "lists": [],
            "catalogs": [],
            "object": obj,
        }
        exits.append(entry)
        ensure_exit_files(warper_dir, eid)
        save_exits_data(warper_dir, data)
        json.dump(summarize_exit(warper_dir, entry, position=len(exits)), sys.stdout, ensure_ascii=False)
        print()
        return 0

    if action == "update":
        eid = validate_exit_id(args.id)
        idx = find_exit_index(exits, eid)
        entry = exits[idx]
        if args.parsed_json:
            parsed = load_parsed_object(args.parsed_json)
            obj = copy.deepcopy(parsed["object"])
            obj["tag"] = f"exit-{eid}"
            kind = parsed.get("kind") or ("endpoint" if parsed["protocol"] in ENDPOINT_PROTOCOLS else "outbound")
            if kind == "endpoint" and obj.get("type") == "wireguard":
                obj["system"] = False
                obj.pop("name", None)
            entry["protocol"] = parsed["protocol"]
            entry["kind"] = kind
            entry["server"] = parsed.get("server")
            entry["port"] = parsed.get("port")
            entry["source"] = parsed.get("source")
            entry["object"] = obj
            if parsed.get("dns") and args.dns_server is None:
                entry["dns_server"] = parsed["dns"]
        if args.name is not None:
            name = args.name.strip()
            if not name:
                fail("имя выхода не может быть пустым")
            entry["name"] = name
        if args.dns_server is not None:
            entry["dns_server"] = validate_ipv4(args.dns_server) if args.dns_server else None
        if args.dns_transport is not None:
            if args.dns_transport == "":
                entry["dns_transport"] = None
            elif args.dns_transport in ("tcp", "udp"):
                entry["dns_transport"] = args.dns_transport
            else:
                fail("dns-transport должен быть tcp, udp или пустым")
        if args.mtu is not None:
            entry["mtu"] = validate_mtu(args.mtu) if args.mtu != "" else None
        save_exits_data(warper_dir, data)
        json.dump(summarize_exit(warper_dir, entry, position=idx + 1), sys.stdout, ensure_ascii=False)
        print()
        return 0

    if action == "remove":
        eid = validate_exit_id(args.id)
        idx = find_exit_index(exits, eid)
        exits.pop(idx)
        save_exits_data(warper_dir, data)
        if not args.keep_files:
            edir = exit_dir(warper_dir, eid)
            if edir.is_dir():
                for child in sorted(edir.rglob("*"), reverse=True):
                    if child.is_file() or child.is_symlink():
                        child.unlink(missing_ok=True)
                    elif child.is_dir():
                        child.rmdir()
                edir.rmdir()
        print(json.dumps({"removed": eid}, ensure_ascii=False))
        return 0

    if action in ("enable", "disable"):
        eid = validate_exit_id(args.id)
        idx = find_exit_index(exits, eid)
        exits[idx]["enabled"] = (action == "enable")
        save_exits_data(warper_dir, data)
        json.dump(summarize_exit(warper_dir, exits[idx], position=idx + 1), sys.stdout, ensure_ascii=False)
        print()
        return 0

    if action == "move":
        eid = validate_exit_id(args.id)
        idx = find_exit_index(exits, eid)
        pos = args.position
        if pos < 1 or pos > len(exits):
            fail(f"позиция должна быть от 1 до {len(exits)}")
        entry = exits.pop(idx)
        exits.insert(pos - 1, entry)
        save_exits_data(warper_dir, data)
        print(json.dumps({"id": eid, "position": pos, "order": [e["id"] for e in exits]}, ensure_ascii=False))
        return 0

    if action in ("bind-list", "unbind-list"):
        eid = validate_exit_id(args.id)
        idx = find_exit_index(exits, eid)
        lname = (args.list_name or "").strip().lower()
        if lname not in VALID_BUILTIN_LISTS:
            fail(f"неизвестный встроенный список '{lname}' (допустимо: gemini, chatgpt)")
        lists = list(exits[idx].get("lists") or [])
        if action == "bind-list":
            if lname not in lists:
                lists.append(lname)
        else:
            lists = [x for x in lists if x != lname]
        exits[idx]["lists"] = lists
        save_exits_data(warper_dir, data)
        json.dump(summarize_exit(warper_dir, exits[idx], position=idx + 1), sys.stdout, ensure_ascii=False)
        print()
        return 0

    if action in ("bind-catalog", "unbind-catalog"):
        eid = validate_exit_id(args.id)
        idx = find_exit_index(exits, eid)
        cname = (args.catalog_name or "").strip()
        if not cname:
            fail("имя каталога не указано")
        cats = list(exits[idx].get("catalogs") or [])
        if action == "bind-catalog":
            if cname not in cats:
                cats.append(cname)
        else:
            cats = [x for x in cats if x != cname]
        exits[idx]["catalogs"] = cats
        save_exits_data(warper_dir, data)
        json.dump(summarize_exit(warper_dir, exits[idx], position=idx + 1), sys.stdout, ensure_ascii=False)
        print()
        return 0

    if action == "get":
        eid = validate_exit_id(args.id)
        idx = find_exit_index(exits, eid)
        json.dump(summarize_exit(warper_dir, exits[idx], position=idx + 1), sys.stdout, ensure_ascii=False)
        print()
        return 0

    if action in ("add-domain", "remove-domain"):
        eid = validate_exit_id(args.id)
        find_exit_index(exits, eid)
        dom = validate_domain(args.domain)
        if not dom:
            fail(f"некорректный домен: {args.domain!r}")
        ensure_exit_files(warper_dir, eid)
        dom_file = exit_dir(warper_dir, eid) / "domains.txt"
        lines = dom_file.read_text(encoding="utf-8", errors="replace").splitlines()
        if action == "add-domain":
            existing = {validate_domain(line) for line in lines}
            if dom not in existing:
                lines.append(dom)
                atomic_write_text(dom_file, "\n".join(lines) + "\n", mode=0o644)
                print(json.dumps({"id": eid, "domain": dom, "changed": True}, ensure_ascii=False))
            else:
                print(json.dumps({"id": eid, "domain": dom, "changed": False}, ensure_ascii=False))
        else:
            new_lines = [line for line in lines if validate_domain(line) != dom]
            changed = len(new_lines) != len(lines)
            if changed:
                atomic_write_text(dom_file, "\n".join(new_lines) + "\n", mode=0o644)
            print(json.dumps({"id": eid, "domain": dom, "changed": changed}, ensure_ascii=False))
        return 0

    if action in ("add-ip", "remove-ip"):
        eid = validate_exit_id(args.id)
        find_exit_index(exits, eid)
        cidr = validate_cidr(args.cidr, exclude_subnet=args.subnet if action == "add-ip" else None)
        if not cidr:
            fail(f"некорректный CIDR: {args.cidr!r}")
        ensure_exit_files(warper_dir, eid)
        ip_file = exit_dir(warper_dir, eid) / "ip-ranges.txt"
        lines = ip_file.read_text(encoding="utf-8", errors="replace").splitlines()
        if action == "add-ip":
            existing = {validate_cidr(line) for line in lines}
            if cidr not in existing:
                lines.append(cidr)
                atomic_write_text(ip_file, "\n".join(lines) + "\n", mode=0o644)
                print(json.dumps({"id": eid, "cidr": cidr, "changed": True}, ensure_ascii=False))
            else:
                print(json.dumps({"id": eid, "cidr": cidr, "changed": False}, ensure_ascii=False))
        else:
            new_lines = [line for line in lines if validate_cidr(line) != cidr]
            changed = len(new_lines) != len(lines)
            if changed:
                atomic_write_text(ip_file, "\n".join(new_lines) + "\n", mode=0o644)
            print(json.dumps({"id": eid, "cidr": cidr, "changed": changed}, ensure_ascii=False))
        return 0

    if action == "save-domains":
        eid = validate_exit_id(args.id)
        idx = find_exit_index(exits, eid)
        raw_text = sys.stdin.read() if args.input_file == "-" else Path(args.input_file).read_text(encoding="utf-8", errors="replace")
        out_lines: list[str] = []
        seen_doms: set[str] = set()
        for lineno, raw_line in enumerate(raw_text.splitlines(), start=1):
            line = raw_line.rstrip("\r")
            stripped = line.strip()
            if not stripped:
                out_lines.append("")
                continue
            if stripped.startswith("#"):
                out_lines.append(line)
                continue
            dom = validate_domain(stripped)
            if not dom:
                fail(f"некорректный домен в строке {lineno}: {stripped!r}")
            if dom not in seen_doms:
                seen_doms.add(dom)
                out_lines.append(dom)
        ensure_exit_files(warper_dir, eid)
        dom_file = exit_dir(warper_dir, eid) / "domains.txt"
        content = ("\n".join(out_lines) + "\n") if out_lines else ""
        atomic_write_text(dom_file, content, mode=0o644)
        print(json.dumps({
            "id": eid,
            "custom_domains_count": len(seen_doms),
            "domains_count": len(collect_exit_domains(warper_dir, exits[idx])),
        }, ensure_ascii=False))
        return 0

    if action == "save-ips":
        eid = validate_exit_id(args.id)
        find_exit_index(exits, eid)
        raw_text = sys.stdin.read() if args.input_file == "-" else Path(args.input_file).read_text(encoding="utf-8", errors="replace")
        out_lines = []
        seen_cidrs: set[str] = set()
        for lineno, raw_line in enumerate(raw_text.splitlines(), start=1):
            line = raw_line.rstrip("\r")
            stripped = line.strip()
            if not stripped:
                out_lines.append("")
                continue
            if stripped.startswith("#"):
                out_lines.append(line)
                continue
            cidr_part, has_hash, note = stripped.partition("#")
            cidr_clean = re.sub(r"\s+", "", cidr_part)
            if "/" not in cidr_clean:
                cidr_clean = f"{cidr_clean}/32"
            cidr = validate_cidr(cidr_clean, exclude_subnet=args.subnet)
            if not cidr:
                fail(f"некорректный CIDR в строке {lineno}: {stripped!r}")
            if cidr not in seen_cidrs:
                seen_cidrs.add(cidr)
                out_lines.append(f"{cidr} #{note}" if has_hash else cidr)
        ensure_exit_files(warper_dir, eid)
        ip_file = exit_dir(warper_dir, eid) / "ip-ranges.txt"
        content = ("\n".join(out_lines) + "\n") if out_lines else ""
        atomic_write_text(ip_file, content, mode=0o644)
        print(json.dumps({
            "id": eid,
            "ip_ranges_count": len(seen_cidrs),
        }, ensure_ascii=False))
        return 0

    fail(f"неизвестное действие manage: {action}")
    return 1


# ===== CLI =====

def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="AZ-WARP sing-box config builder & multi-exit manager")
    p.add_argument("--warper-dir", default=os.environ.get("WARPER_DIR", "/root/warper"))
    sub = p.add_subparsers(dest="cmd", required=True)

    pb = sub.add_parser("build")
    pb.add_argument("--mode", required=True)
    pb.add_argument("--subnet", required=True)
    pb.add_argument("--tun-ip", required=True)
    pb.add_argument("--dns-transport", default="tcp")
    pb.add_argument("--log-level", default="info")
    pb.add_argument("--default-mtu", type=int, default=1420)
    pb.add_argument("--dns-mode-disabled", action="store_true")
    pb.add_argument("--rules-dir", default=DEFAULT_RULES_DIR)
    pb.add_argument("--stage-rules-dir", default=None)
    pb.add_argument("--use-stage-paths", action="store_true")
    pb.add_argument("--out", required=True)

    pd = sub.add_parser("domains")
    pd.add_argument("--exit", dest="exit_id", default=None)
    pd.add_argument("--no-default", action="store_true")
    pd.add_argument("--custom-only", action="store_true")
    pd.add_argument("--raw", action="store_true")

    pi = sub.add_parser("ip-ranges")
    pi.add_argument("--exit", dest="exit_id", default=None)
    pi.add_argument("--subnet", default=None)
    pi.add_argument("--no-default", action="store_true")
    pi.add_argument("--raw", action="store_true")

    pc = sub.add_parser("conflicts")
    pc.add_argument("--subnet", default=None)

    ps = sub.add_parser("summary")
    ps.add_argument("--subnet", default=None)

    psh = sub.add_parser("show")
    psh.add_argument("--id", required=True)
    psh.add_argument("--subnet", default=None)

    pt = sub.add_parser("test")
    pt.add_argument("--id", required=True)
    pt.add_argument("--url", default="https://api.ipify.org")
    pt.add_argument("--timeout", type=int, default=15)
    pt.add_argument("--dns-transport", default="tcp")

    ph = sub.add_parser("rules-hash")
    ph.add_argument("--rules-dir", default=DEFAULT_RULES_DIR)
    ph.add_argument("--subnet", default=None)

    pm = sub.add_parser("manage")
    msub = pm.add_subparsers(dest="manage_action", required=True)

    ma = msub.add_parser("add")
    ma.add_argument("--id", required=True)
    ma.add_argument("--parsed-json", required=True)
    ma.add_argument("--name", default=None)
    ma.add_argument("--dns-server", default=None)
    ma.add_argument("--dns-transport", default=None)
    ma.add_argument("--mtu", default=None)
    ma.add_argument("--disabled", action="store_true")

    mu = msub.add_parser("update")
    mu.add_argument("--id", required=True)
    mu.add_argument("--parsed-json", default=None)
    mu.add_argument("--name", default=None)
    mu.add_argument("--dns-server", default=None)
    mu.add_argument("--dns-transport", default=None)
    mu.add_argument("--mtu", default=None)

    mr = msub.add_parser("remove")
    mr.add_argument("--id", required=True)
    mr.add_argument("--keep-files", action="store_true")

    for act in ("enable", "disable", "get"):
        mx = msub.add_parser(act)
        mx.add_argument("--id", required=True)

    mm = msub.add_parser("move")
    mm.add_argument("--id", required=True)
    mm.add_argument("--position", type=int, required=True)

    for act in ("bind-list", "unbind-list"):
        ml = msub.add_parser(act)
        ml.add_argument("--id", required=True)
        ml.add_argument("--list", dest="list_name", required=True)

    for act in ("bind-catalog", "unbind-catalog"):
        mc = msub.add_parser(act)
        mc.add_argument("--id", required=True)
        mc.add_argument("--catalog", dest="catalog_name", required=True)

    for act in ("add-domain", "remove-domain"):
        md = msub.add_parser(act)
        md.add_argument("--id", required=True)
        md.add_argument("--domain", required=True)

    for act in ("add-ip", "remove-ip"):
        mi = msub.add_parser(act)
        mi.add_argument("--id", required=True)
        mi.add_argument("--cidr", required=True)
        mi.add_argument("--subnet", default=None)

    msd = msub.add_parser("save-domains")
    msd.add_argument("--id", required=True)
    msd.add_argument("--input", dest="input_file", default="-")

    msi = msub.add_parser("save-ips")
    msi.add_argument("--id", required=True)
    msi.add_argument("--input", dest="input_file", default="-")
    msi.add_argument("--subnet", default=None)

    return p


def main(argv: list[str]) -> int:
    args = build_parser().parse_args(argv[1:])
    try:
        if args.cmd == "build":
            return cmd_build(args)
        if args.cmd == "domains":
            return cmd_domains(args)
        if args.cmd == "ip-ranges":
            return cmd_ip_ranges(args)
        if args.cmd == "conflicts":
            return cmd_conflicts(args)
        if args.cmd == "summary":
            return cmd_summary(args)
        if args.cmd == "show":
            return cmd_show(args)
        if args.cmd == "test":
            return cmd_test(args)
        if args.cmd == "rules-hash":
            return cmd_rules_hash(args)
        if args.cmd == "manage":
            return cmd_manage(args)
        fail(f"неизвестная команда: {args.cmd}")
    except BuildError as e:
        print(f"ERROR: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

