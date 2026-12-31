"""
Управление дополнительными выходами (multi-outbound) WARPER.

Позволяет настраивать несколько независимых выходов (VLESS, Hysteria2,
Shadowsocks/Slave, WireGuard, OpenVPN, WARP) с собственными списками доменов,
IPv4 CIDR, привязкой встроенных списков и каталогов, приоритетом правил
и проверкой реальной связности.
"""

from __future__ import annotations

import json
from typing import Any

from ._result import WarperResult, _strip_ansi
from ._runner import run_warper

VALID_PROTOCOLS = ("vless", "hy2", "ss", "slave", "wg", "openvpn", "warp")
VALID_BUILTIN_LISTS = ("gemini", "chatgpt")


def _clean_id(exit_id: str) -> str:
    return str(exit_id or "").strip().lower()


def _parse_json_result(
    result: WarperResult,
    ok_message: str | None = None,
    parse_on_error: bool = False,
) -> WarperResult:
    """Разбирает JSON из stdout команды warper exit ... --json."""
    parsed: Any = None
    if result.raw_stdout:
        try:
            parsed = json.loads(result.raw_stdout)
        except json.JSONDecodeError:
            parsed = None

    if not result.ok:
        err_msg = _strip_ansi(result.raw_stderr or result.raw_stdout).strip()
        if parse_on_error and isinstance(parsed, dict):
            err_msg = parsed.get("error") or err_msg or "Ошибка выполнения"
            return WarperResult(
                ok=False,
                message=str(err_msg),
                data=parsed,
                raw_stdout=result.raw_stdout,
                raw_stderr=result.raw_stderr,
                return_code=result.return_code,
            )
        return WarperResult(
            ok=False,
            message=err_msg or result.message or "Ошибка выполнения",
            data=parsed if parse_on_error else None,
            raw_stdout=result.raw_stdout,
            raw_stderr=result.raw_stderr,
            return_code=result.return_code,
        )

    if parsed is None:
        return WarperResult(
            ok=False,
            message="Невалидный JSON в ответе warper exit",
            data=None,
            raw_stdout=result.raw_stdout,
            raw_stderr=result.raw_stderr,
            return_code=result.return_code,
        )

    return WarperResult(
        ok=True,
        message=ok_message if ok_message is not None else result.message,
        data=parsed,
        raw_stdout=result.raw_stdout,
        raw_stderr=result.raw_stderr,
        return_code=result.return_code,
    )


# ==================== Просмотр и диагностика ====================

def list_exits() -> WarperResult:
    """
    Список всех дополнительных выходов (в порядке приоритета, без секретов).

    Returns:
        WarperResult с data=list[dict].
    """
    res = run_warper("exit", "list", "--json", timeout=15)
    parsed = _parse_json_result(res)
    if parsed.ok and isinstance(parsed.data, list):
        parsed.message = f"Выходов: {len(parsed.data)}"
    return parsed


def get_exit(exit_id: str) -> WarperResult:
    """
    Подробная информация о выходе (без секретов).

    Returns:
        WarperResult с data=dict (поля сводки + position, total_exits,
        custom_domains, ip_ranges, conflicts).
    """
    eid = _clean_id(exit_id)
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    res = run_warper("exit", "show", eid, "--json", timeout=15)
    parsed = _parse_json_result(res)
    if parsed.ok and isinstance(parsed.data, dict):
        parsed.message = f"Выход '{eid}'"
    return parsed


def get_exit_conflicts() -> WarperResult:
    """
    Список пересечений доменов и CIDR между включёнными выходами.

    Returns:
        WarperResult с data=list[dict].
    """
    res = run_warper("exit", "conflicts", "--json", timeout=15)
    parsed = _parse_json_result(res)
    if parsed.ok and isinstance(parsed.data, list):
        parsed.message = f"Пересечений: {len(parsed.data)}"
    return parsed


def test_exit(
    exit_id: str,
    url: str = "https://api.ipify.org",
    timeout: int = 15,
) -> WarperResult:
    """
    Проверить реальную связность выхода через изолированный временный sing-box.

    Args:
        exit_id: Идентификатор выхода (можно проверять даже выключенный).
        url: URL для HTTP/HTTPS-запроса (по умолчанию https://api.ipify.org).
        timeout: Таймаут запроса в секундах (1-60).

    Returns:
        WarperResult с data=dict (ok, ip, http_code, latency_ms, error, ...).
    """
    eid = _clean_id(exit_id)
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    if not isinstance(timeout, int) or not 1 <= timeout <= 60:
        return WarperResult(ok=False, message="Таймаут должен быть от 1 до 60 сек")

    args = [
        "exit", "test", eid,
        "--url", str(url).strip(),
        "--timeout", str(timeout),
        "--json",
    ]
    res = run_warper(*args, timeout=timeout + 20)
    parsed = _parse_json_result(res, parse_on_error=True)
    if parsed.ok and isinstance(parsed.data, dict):
        parts = []
        if parsed.data.get("ip"):
            parts.append(f"IP: {parsed.data['ip']}")
        if parsed.data.get("http_code"):
            parts.append(f"HTTP {parsed.data['http_code']}")
        if parsed.data.get("latency_ms") is not None:
            parts.append(f"{parsed.data['latency_ms']} мс")
        details = ", ".join(parts) if parts else "OK"
        parsed.message = f"Выход '{eid}' доступен ({details})"
    return parsed


# ==================== CRUD и приоритет ====================

def add_exit(
    exit_id: str,
    protocol: str,
    source: str,
    *,
    name: str | None = None,
    dns: str | None = None,
    dns_transport: str | None = None,
    mtu: int | str | None = None,
    username: str | None = None,
    password: str | None = None,
    port: int | str | None = None,
    disabled: bool = False,
) -> WarperResult:
    """
    Добавить новый дополнительный выход.

    Args:
        exit_id: Идентификатор [a-z0-9_-], 1-32 символа.
        protocol: 'vless' | 'hy2' | 'ss' | 'slave' | 'wg' | 'openvpn' | 'warp'.
        source: Ссылка (vless://, hy2://, ss://), путь к .conf/.ovpn,
            WARP-источник ('wgcf', 'system', 'root', путь) или хост Shadowsocks.
        name: Отображаемое имя (опционально).
        dns: IPv4 DNS-сервера для L3-выхода (wg/openvpn/warp).
        dns_transport: 'tcp' или 'udp' для L3-выхода.
        mtu: MTU 1280-1500 для L3-выхода.
        username: Логин OpenVPN (или порт Shadowsocks при вводе без ss://).
        password: Пароль OpenVPN или ключ Shadowsocks.
        port: Порт Shadowsocks (альтернатива username при ручном вводе slave/ss).
        disabled: True — добавить выключенным.

    Returns:
        WarperResult с data=dict (сводка созданного выхода).
    """
    eid = _clean_id(exit_id)
    proto = str(protocol or "").strip().lower()
    src = str(source or "").strip()

    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    if proto not in VALID_PROTOCOLS:
        return WarperResult(
            ok=False,
            message=f"Неизвестный протокол: {proto}. Допустимо: {', '.join(VALID_PROTOCOLS)}",
        )
    if not src:
        return WarperResult(ok=False, message="Источник подключения не может быть пустым")

    args = ["exit", "add", eid, proto, src, "--json"]
    if name is not None and str(name).strip():
        args += ["--name", str(name).strip()]
    if dns is not None and str(dns).strip():
        args += ["--dns", str(dns).strip()]
    if dns_transport is not None and str(dns_transport).strip():
        args += ["--dns-transport", str(dns_transport).strip().lower()]
    if mtu is not None and str(mtu).strip():
        args += ["--mtu", str(mtu).strip()]

    eff_user = str(port).strip() if (proto in ("ss", "slave") and port is not None and not username) else username
    if eff_user is not None and str(eff_user) != "":
        args += ["--user", str(eff_user)]
    if password is not None and str(password) != "":
        args += ["--pass", str(password)]
    if disabled:
        args.append("--disabled")

    res = run_warper(*args, timeout=120)
    return _parse_json_result(res, ok_message=f"Выход '{eid}' добавлен")


def update_exit(
    exit_id: str,
    *,
    protocol: str | None = None,
    source: str | None = None,
    name: str | None = None,
    dns: str | None = None,
    dns_transport: str | None = None,
    mtu: int | str | None = None,
    username: str | None = None,
    password: str | None = None,
    port: int | str | None = None,
) -> WarperResult:
    """
    Обновить параметры и/или источник существующего выхода.

    Передача пустой строки ("") для dns, dns_transport или mtu сбрасывает
    параметр к значению по умолчанию; None оставляет без изменений.
    """
    eid = _clean_id(exit_id)
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")

    args = ["exit", "update", eid, "--json"]
    changed = False

    if source is not None and str(source).strip():
        proto = str(protocol or "").strip().lower()
        if proto not in VALID_PROTOCOLS:
            return WarperResult(
                ok=False,
                message=f"Укажите корректный протокол для --source ({', '.join(VALID_PROTOCOLS)})",
            )
        args += ["--source", proto, str(source).strip()]
        eff_user = str(port).strip() if (proto in ("ss", "slave") and port is not None and not username) else username
        if eff_user is not None and str(eff_user) != "":
            args += ["--user", str(eff_user)]
        if password is not None and str(password) != "":
            args += ["--pass", str(password)]
        changed = True

    if name is not None:
        args += ["--name", str(name).strip()]
        changed = True
    if dns is not None:
        args += ["--dns", str(dns).strip()]
        changed = True
    if dns_transport is not None:
        args += ["--dns-transport", str(dns_transport).strip().lower()]
        changed = True
    if mtu is not None:
        args += ["--mtu", str(mtu).strip()]
        changed = True

    if not changed:
        return WarperResult(ok=False, message="Не указано ни одного параметра для обновления")

    res = run_warper(*args, timeout=120)
    return _parse_json_result(res, ok_message=f"Выход '{eid}' обновлён")


def remove_exit(exit_id: str, keep_files: bool = False) -> WarperResult:
    """Удалить дополнительный выход."""
    eid = _clean_id(exit_id)
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    args = ["exit", "remove", eid, "--json"]
    if keep_files:
        args.append("--keep-files")
    res = run_warper(*args, timeout=120)
    return _parse_json_result(res, ok_message=f"Выход '{eid}' удалён")


def enable_exit(exit_id: str) -> WarperResult:
    """Включить дополнительный выход."""
    eid = _clean_id(exit_id)
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    res = run_warper("exit", "enable", eid, "--json", timeout=120)
    return _parse_json_result(res, ok_message=f"Выход '{eid}' включён")


def disable_exit(exit_id: str) -> WarperResult:
    """Выключить дополнительный выход (файлы и настройки сохраняются)."""
    eid = _clean_id(exit_id)
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    res = run_warper("exit", "disable", eid, "--json", timeout=120)
    return _parse_json_result(res, ok_message=f"Выход '{eid}' выключен")


def move_exit(exit_id: str, position: int) -> WarperResult:
    """
    Изменить позицию (приоритет) выхода (1..N, 1 = высший приоритет).

    Returns:
        WarperResult с data={"id": ..., "position": int, "order": list[str]}.
    """
    eid = _clean_id(exit_id)
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    if not isinstance(position, int) or position < 1:
        return WarperResult(ok=False, message="Позиция должна быть положительным целым числом")
    res = run_warper("exit", "move", eid, str(position), "--json", timeout=120)
    return _parse_json_result(res, ok_message=f"Приоритет выхода '{eid}' изменён (#{position})")


# ==================== Домены выхода ====================

def list_exit_domains(exit_id: str, include_all: bool = False) -> WarperResult:
    """
    Список доменов выхода.

    Args:
        exit_id: Идентификатор выхода.
        include_all: False — только свои домены из exits/<id>/domains.txt;
            True — все эффективные (включая привязанные списки и каталоги).

    Returns:
        WarperResult с data=list[str].
    """
    eid = _clean_id(exit_id)
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    args = ["exit", "domains", eid, "list"]
    if include_all:
        args.append("--all")
    res = run_warper(*args, timeout=15)
    if not res.ok:
        return res
    items = [ln.strip() for ln in res.raw_stdout.splitlines() if ln.strip()]
    return WarperResult(
        ok=True,
        message=f"{len(items)} доменов",
        data=items,
        raw_stdout=res.raw_stdout,
        return_code=0,
    )


def get_exit_domains_text(exit_id: str) -> WarperResult:
    """Исходный текст файла exits/<id>/domains.txt (с комментариями)."""
    eid = _clean_id(exit_id)
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    res = run_warper("exit", "domains", eid, "raw", timeout=15)
    if res.ok:
        res.data = res.raw_stdout
    return res


def save_exit_domains_text(exit_id: str, text: str) -> WarperResult:
    """Заменить exits/<id>/domains.txt новым текстом и применить правила."""
    eid = _clean_id(exit_id)
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    payload = text if (not text or text.endswith("\n")) else text + "\n"
    res = run_warper("exit", "domains", eid, "save", "--json", timeout=120, input_data=payload)
    parsed = _parse_json_result(res)
    if parsed.ok and isinstance(parsed.data, dict):
        cnt = parsed.data.get("custom_domains_count", 0)
        parsed.message = f"Сохранено доменов для '{eid}': {cnt}"
    return parsed


def add_exit_domain(exit_id: str, domain: str) -> WarperResult:
    """Добавить домен в конкретный выход."""
    eid = _clean_id(exit_id)
    dom = str(domain or "").strip().lower()
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    if not dom:
        return WarperResult(ok=False, message="Домен не может быть пустым")
    res = run_warper("exit", "domains", eid, "add", dom, "--json", timeout=120)
    parsed = _parse_json_result(res)
    if parsed.ok and isinstance(parsed.data, dict):
        norm = parsed.data.get("domain", dom)
        if parsed.data.get("changed"):
            parsed.message = f"Домен добавлен в '{eid}': {norm}"
        else:
            parsed.message = f"Домен уже есть в '{eid}': {norm}"
    return parsed


def remove_exit_domain(exit_id: str, domain: str) -> WarperResult:
    """Удалить домен из конкретного выхода."""
    eid = _clean_id(exit_id)
    dom = str(domain or "").strip().lower()
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    if not dom:
        return WarperResult(ok=False, message="Домен не может быть пустым")
    res = run_warper("exit", "domains", eid, "remove", dom, "--json", timeout=120)
    parsed = _parse_json_result(res)
    if parsed.ok and isinstance(parsed.data, dict):
        norm = parsed.data.get("domain", dom)
        if parsed.data.get("changed"):
            parsed.message = f"Домен удалён из '{eid}': {norm}"
        else:
            parsed.message = f"Домен не найден в '{eid}': {norm}"
    return parsed


# ==================== IP-подсети (CIDR) выхода ====================

def list_exit_ips(exit_id: str) -> WarperResult:
    """Список IPv4 CIDR конкретного выхода."""
    eid = _clean_id(exit_id)
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    res = run_warper("exit", "ips", eid, "list", timeout=15)
    if not res.ok:
        return res
    items = [ln.strip() for ln in res.raw_stdout.splitlines() if ln.strip()]
    return WarperResult(
        ok=True,
        message=f"{len(items)} подсетей",
        data=items,
        raw_stdout=res.raw_stdout,
        return_code=0,
    )


def get_exit_ips_text(exit_id: str) -> WarperResult:
    """Исходный текст файла exits/<id>/ip-ranges.txt (с комментариями)."""
    eid = _clean_id(exit_id)
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    res = run_warper("exit", "ips", eid, "raw", timeout=15)
    if res.ok:
        res.data = res.raw_stdout
    return res


def save_exit_ips_text(exit_id: str, text: str) -> WarperResult:
    """Заменить exits/<id>/ip-ranges.txt новым текстом и применить маршруты."""
    eid = _clean_id(exit_id)
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    payload = text if (not text or text.endswith("\n")) else text + "\n"
    res = run_warper("exit", "ips", eid, "save", "--json", timeout=180, input_data=payload)
    parsed = _parse_json_result(res)
    if parsed.ok and isinstance(parsed.data, dict):
        cnt = parsed.data.get("ip_ranges_count", 0)
        parsed.message = f"Сохранено подсетей для '{eid}': {cnt}"
    return parsed


def add_exit_ip(exit_id: str, cidr: str) -> WarperResult:
    """Добавить IPv4 CIDR в конкретный выход (без маски — /32)."""
    eid = _clean_id(exit_id)
    c = str(cidr or "").strip()
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    if not c:
        return WarperResult(ok=False, message="CIDR не может быть пустым")
    if "/" not in c:
        c = f"{c}/32"
    res = run_warper("exit", "ips", eid, "add", c, "--json", timeout=120)
    parsed = _parse_json_result(res)
    if parsed.ok and isinstance(parsed.data, dict):
        norm = parsed.data.get("cidr", c)
        if parsed.data.get("changed"):
            parsed.message = f"Подсеть добавлена в '{eid}': {norm}"
        else:
            parsed.message = f"Подсеть уже есть в '{eid}': {norm}"
    return parsed


def remove_exit_ip(exit_id: str, cidr: str) -> WarperResult:
    """Удалить IPv4 CIDR из конкретного выхода."""
    eid = _clean_id(exit_id)
    c = str(cidr or "").strip()
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    if not c:
        return WarperResult(ok=False, message="CIDR не может быть пустым")
    if "/" not in c:
        c = f"{c}/32"
    res = run_warper("exit", "ips", eid, "remove", c, "--json", timeout=120)
    parsed = _parse_json_result(res)
    if parsed.ok and isinstance(parsed.data, dict):
        norm = parsed.data.get("cidr", c)
        if parsed.data.get("changed"):
            parsed.message = f"Подсеть удалена из '{eid}': {norm}"
        else:
            parsed.message = f"Подсеть не найдена в '{eid}': {norm}"
    return parsed


# ==================== Встроенные списки и каталоги ====================

def bind_exit_list(exit_id: str, list_name: str) -> WarperResult:
    """Привязать встроенный список ('gemini' или 'chatgpt') к выходу."""
    eid = _clean_id(exit_id)
    lname = str(list_name or "").strip().lower()
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    if lname not in VALID_BUILTIN_LISTS:
        return WarperResult(ok=False, message=f"Неизвестный список: {lname}")
    res = run_warper("exit", "bind-list", eid, lname, "--json", timeout=120)
    return _parse_json_result(res, ok_message=f"Список '{lname}' привязан к '{eid}'")


def unbind_exit_list(exit_id: str, list_name: str) -> WarperResult:
    """Отвязать встроенный список ('gemini' или 'chatgpt') от выхода."""
    eid = _clean_id(exit_id)
    lname = str(list_name or "").strip().lower()
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    if lname not in VALID_BUILTIN_LISTS:
        return WarperResult(ok=False, message=f"Неизвестный список: {lname}")
    res = run_warper("exit", "unbind-list", eid, lname, "--json", timeout=120)
    return _parse_json_result(res, ok_message=f"Список '{lname}' отвязан от '{eid}'")


def bind_exit_catalog(exit_id: str, catalog_name: str) -> WarperResult:
    """Привязать установленный каталог v2fly к выходу."""
    eid = _clean_id(exit_id)
    cname = str(catalog_name or "").strip()
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    if not cname:
        return WarperResult(ok=False, message="Имя каталога не может быть пустым")
    res = run_warper("exit", "bind-catalog", eid, cname, "--json", timeout=120)
    return _parse_json_result(res, ok_message=f"Каталог '{cname}' привязан к '{eid}'")


def unbind_exit_catalog(exit_id: str, catalog_name: str) -> WarperResult:
    """Отвязать каталог v2fly от выхода."""
    eid = _clean_id(exit_id)
    cname = str(catalog_name or "").strip()
    if not eid:
        return WarperResult(ok=False, message="ID выхода не может быть пустым")
    if not cname:
        return WarperResult(ok=False, message="Имя каталога не может быть пустым")
    res = run_warper("exit", "unbind-catalog", eid, cname, "--json", timeout=120)
    return _parse_json_result(res, ok_message=f"Каталог '{cname}' отвязан от '{eid}'")
