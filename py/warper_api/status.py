"""
Статус и диагностика WARPER.
Полный статус в JSON, проверка активности, doctor.
"""

from __future__ import annotations


from ._runner import run_warper, run_warper_json
from ._result import WarperResult, _strip_ansi


def get_status() -> WarperResult:
    """
    Полный статус WARPER в JSON.

    Returns:
        WarperResult с data=dict со всеми параметрами системы.

    Example:
        >>> result = get_status()
        >>> print(result.data["version"])
        '1.3.8'
        >>> print(result.data["singbox"]["running"])
        True
        >>> print(result.data["outbound_mode"])
        'warp'
    """
    return run_warper_json("status", "json", timeout=30)


def is_active() -> bool:
    """
    Проверяет: WARPER полностью активен
    (sing-box запущен И патч DNS применён).

    Returns:
        True если WARPER активен.

    Example:
        >>> if is_active():
        ...     print("WARPER работает")
    """
    result = get_status()
    if not result.ok or not result.data:
        return False

    sb = result.data.get("singbox", {})
    kr = result.data.get("kresd", {})
    return bool(sb.get("running")) and bool(kr.get("patched"))


def toggle(action: str | None = None) -> WarperResult:
    """
    Включить, выключить или переключить WARPER целиком.

    Args:
        action: 'enable' | 'disable' | None (переключить по текущему состоянию).

    Returns:
        WarperResult.
    """
    if action in ("enable", "disable"):
        return run_warper("toggle", action, timeout=180)
    return run_warper("toggle", timeout=180)


def doctor() -> WarperResult:
    """
    Запускает полную диагностику всех компонентов WARPER.

    Returns:
        WarperResult с data=list[dict].
        Каждый dict содержит:
            - status (str): 'ok' | 'warn' | 'error' | 'info'
            - text (str): описание проверки

    Example:
        >>> result = doctor()
        >>> for check in result.data:
        ...     icon = "✓" if check["status"] == "ok" else "✕"
        ...     print(f"{icon} {check['text']}")
    """
    import re

    result = run_warper("doctor", timeout=60)

    checks: list[dict] = []
    ansi_re = re.compile(r"\x1b\[[0-9;]*[a-zA-Z]")

    for raw_line in result.raw_stdout.splitlines():
        line = ansi_re.sub("", raw_line).strip()
        if not line:
            continue
        if line.startswith("==") or line.startswith("--") or "WARPER DOCTOR" in line:
            continue
        if "Диагностика завершена" in line:
            continue

        check_status = "info"
        if line.startswith("✔"):
            check_status = "ok"
        elif line.startswith("✘"):
            check_status = "error"
        elif line.startswith("!"):
            check_status = "warn"

        text = re.sub(r"^[✔✘!]\s*", "", line)
        checks.append({"status": check_status, "text": text})

    return WarperResult(
        ok=result.ok,
        message=_strip_ansi(result.message),
        data=checks,
        raw_stdout=result.raw_stdout,
        raw_stderr=result.raw_stderr,
        return_code=result.return_code,
    )


def resync(timeout: int = 300) -> WarperResult:
    """
    Идемпотентно восстановить состояние WARPER.

    Переприменяет правила FORWARD, ipset antizapret-forward, ip rule,
    маршруты (включая fake-подсеть в таблицах AntiZapret) и патч kresd.
    Ничего не меняет, если всё на месте.

    Вызывается автоматически таймером warper-resync.timer раз в 10 минут
    и из /root/antizapret/custom-doall.sh после пересборки правил AntiZapret.

    Args:
        timeout: Таймаут в секундах.

    Returns:
        WarperResult.
    """
    return run_warper("resync", "-v", timeout=timeout)
