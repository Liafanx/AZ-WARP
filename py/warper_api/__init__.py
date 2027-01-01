"""
WARPER API — Python-интерфейс для управления WARPER (AZ-WARP).

Использование:
    from warper_api import WarperAPI

    w = WarperAPI()
    status = w.get_status()
    print(status.data["version"])

    result = w.add_domain("example.com")
    if result:
        print("Домен добавлен!")

Требования:
    - WARPER установлен на сервере (/usr/local/bin/warper)
    - Python 3.9+
    - Запуск от root

Репозиторий: https://github.com/Liafanx/AZ-WARP
"""

from __future__ import annotations


from ._result import WarperResult
from ._runner import read_version
from . import domains
from . import ip_ranges
from . import catalog
from . import singbox
from . import settings
from . import traffic
from . import status
from . import updates
try:
    from . import web
except ImportError:
    # Обновлятор 1.4.x не знает про web.py — до завершения обновления
    # (`warper update`) методы веб-панели недоступны, остальное работает
    web = None  # type: ignore[assignment]
try:
    from . import exits
except ImportError:
    exits = None  # type: ignore[assignment]

__version__: str = read_version()


class WarperAPI:
    """
    Фасад для управления WARPER из Python.

    Все методы возвращают WarperResult — объект с полями:
        .ok (bool) — успешно ли
        .message (str) — человекочитаемое сообщение
        .data (Any) — структурированные данные (если есть)

    WarperResult поддерживает bool: `if result:` эквивалентно `if result.ok:`.

    Example:
        >>> w = WarperAPI()
        >>> w.is_active()
        True
        >>> w.add_domain("openai.com")
        WarperResult(OK, 'Домен добавлен: openai.com')
    """

    def __init__(self) -> None:
        """Инициализация API. Не требует аргументов."""
        self._version = __version__

    @property
    def version(self) -> str:
        """Версия WARPER."""
        return self._version

    # ==================== Статус ====================

    def get_status(self) -> WarperResult:
        """
        Полный статус WARPER в JSON.

        Returns:
            WarperResult с data=dict со всеми параметрами.
        """
        return status.get_status()

    def is_active(self) -> bool:
        """Проверяет: WARPER полностью активен (sing-box + kresd patched)."""
        return status.is_active()

    def get_version(self) -> str:
        """Возвращает версию WARPER."""
        return self._version

    def doctor(self) -> WarperResult:
        """
        Запускает полную диагностику.

        Returns:
            WarperResult с data=list[dict] результатов проверок.
        """
        return status.doctor()

    def resync(self) -> WarperResult:
        """
        Идемпотентно восстановить состояние WARPER.

        Переприменяет правила FORWARD, ipset, маршруты и патч kresd.
        Ничего не меняет, если всё на месте.

        Returns:
            WarperResult.
        """
        return status.resync()

    # ==================== WARPER toggle ====================

    def toggle(self, action: str | None = None) -> WarperResult:
        """Включить, выключить или переключить WARPER целиком."""
        return status.toggle(action)

    def enable(self) -> WarperResult:
        """Включить WARPER полностью (восстанавливает и при частичной работе)."""
        if self.is_active():
            return WarperResult(ok=True, message="WARPER уже активен")
        return status.toggle("enable")

    def disable(self) -> WarperResult:
        """Выключить WARPER полностью (останавливает и при частичной работе)."""
        return status.toggle("disable")

    # ==================== Домены ====================

    def add_domain(self, domain: str, exit_id: str | None = None) -> WarperResult:
        """
        Добавить домен в список маршрутизации.

        Args:
            domain: Доменное имя (например 'openai.com').
            exit_id: ID доп. выхода (опционально; None/'default' — основной).
        """
        return domains.add_domain(domain, exit_id=exit_id)

    def remove_domain(self, domain: str, exit_id: str | None = None) -> WarperResult:
        """Удалить домен из списка маршрутизации."""
        return domains.remove_domain(domain, exit_id=exit_id)

    def list_domains(self) -> WarperResult:
        """
        Список всех доменов.

        Returns:
            WarperResult с data=list[dict] с полями name, type, enabled.
        """
        return domains.list_domains()

    def update_lists(self) -> WarperResult:
        """Обновить встроенные списки доменов (gemini/chatgpt)."""
        return domains.update_lists()

    def sync_domains(self) -> WarperResult:
        """Синхронизировать домены и применить патч DNS."""
        return domains.sync_domains()

    def enable_list(self, name: str, exit_id: str | None = None) -> WarperResult:
        """
        Включить встроенный список доменов.

        Args:
            name: 'gemini' или 'chatgpt'.
            exit_id: ID доп. выхода (опционально).
        """
        return domains.enable_list(name, exit_id=exit_id)

    def disable_list(self, name: str, exit_id: str | None = None) -> WarperResult:
        """Выключить встроенный список доменов."""
        return domains.disable_list(name, exit_id=exit_id)

    def patch_kresd(self) -> WarperResult:
        """Переприменить патч DNS (kresd)."""
        return domains.patch_kresd()

    def get_user_domains_text(self) -> WarperResult:
        """
        Возвращает текст domains.txt для редактирования в textarea.

        Returns:
            WarperResult с data=str — содержимое без шапки и встроенных блоков.
        """
        return domains.get_user_domains_text()

    def save_user_domains_text(self, text: str) -> WarperResult:
        """
        Сохраняет текст в domains.txt и запускает синхронизацию.

        Args:
            text: Содержимое для записи (с комментариями и пустыми строками).
        """
        return domains.save_user_domains_text(text)    

    # ==================== IP-подсети ====================

    def add_ip_range(self, cidr: str, exit_id: str | None = None) -> WarperResult:
        """
        Добавить IP-подсеть для маршрутизации.

        Args:
            cidr: Подсеть в формате A.B.C.D/M (например '91.108.4.0/22').
            exit_id: ID доп. выхода (опционально).
        """
        return ip_ranges.add_ip_range(cidr, exit_id=exit_id)

    def remove_ip_range(self, cidr: str, exit_id: str | None = None) -> WarperResult:
        """Удалить IP-подсеть."""
        return ip_ranges.remove_ip_range(cidr, exit_id=exit_id)

    def sync_ip_ranges(self) -> WarperResult:
        """Синхронизировать IP-маршруты (файл → ядро)."""
        return ip_ranges.sync_ip_ranges()

    def clear_ip_routes(self) -> WarperResult:
        """Удалить все применённые IP-маршруты (файл не трогается)."""
        return ip_ranges.clear_ip_routes()

    def resolve_sync(self, force: bool = False) -> WarperResult:
        """
        Резолвить домены в IP и обновить накопительный блок RESOLVED.

        Args:
            force: Синхронизировать маршруты даже без изменений.
        """
        return ip_ranges.resolve_sync(force)

    def resolve_clean(self, domain: str | None = None) -> WarperResult:
        """
        Очистить блок RESOLVED целиком или записи одного домена.

        Args:
            domain: Домен-источник. Без него удаляется весь блок.
        """
        return ip_ranges.resolve_clean(domain)

    def set_auto_resolve(self, enabled: bool) -> WarperResult:
        """Включить или выключить почасовой авто-резолв."""
        return ip_ranges.set_auto_resolve(enabled)

    def get_auto_resolve(self) -> WarperResult:
        """Состояние авто-резолва: "enabled" или "disabled"."""
        return ip_ranges.get_auto_resolve()

    def list_ip_ranges(self) -> WarperResult:
        """
        Список подсетей из файла.

        Returns:
            WarperResult с data=list[str] CIDR.
        """
        return ip_ranges.list_ip_ranges()

    def list_ip_routes(self) -> WarperResult:
        """
        Список применённых маршрутов в ядре.

        Returns:
            WarperResult с data=list[str] CIDR.
        """
        return ip_ranges.list_ip_routes()

    def set_ip_route_mode(self, mode: str) -> WarperResult:
        """
        Режим применения IP-маршрутов.

        Args:
            mode: 'antizapret' | 'all_vpn' | 'all'.
        """
        return ip_ranges.set_ip_route_mode(mode)

    def set_ip_export(self, enable: bool) -> WarperResult:
        """Включить/выключить экспорт CIDR в AntiZapret."""
        return ip_ranges.set_ip_export(enable)

    def get_ip_ranges_text(self) -> WarperResult:
        """
        Возвращает текст ip-ranges.txt для редактирования в textarea.

        Returns:
            WarperResult с data=str — содержимое без стандартной шапки.
        """
        return ip_ranges.get_ip_ranges_text()

    def save_ip_ranges_text(self, text: str) -> WarperResult:
        """
        Сохраняет текст в ip-ranges.txt и запускает синхронизацию маршрутов.

        Args:
            text: Содержимое для записи (с комментариями и пустыми строками).
        """
        return ip_ranges.save_ip_ranges_text(text)

    # ==================== Каталог ====================

    def catalog_search(self, query: str = "") -> WarperResult:
        """
        Поиск категорий в каталоге доменов.

        Args:
            query: Строка поиска (пустая = популярные).

        Returns:
            WarperResult с data=list[dict] найденных категорий.
        """
        return catalog.search(query)

    def catalog_show(self, name: str) -> WarperResult:
        """
        Предпросмотр доменов категории.

        Args:
            name: Имя категории (например 'tiktok').

        Returns:
            WarperResult с data=dict{name, count, domains}.
        """
        return catalog.show(name)

    def catalog_add(self, name: str) -> WarperResult:
        """Добавить каталог доменов в WARPER."""
        return catalog.add(name)

    def catalog_remove(self, name: str) -> WarperResult:
        """Удалить ранее добавленный каталог."""
        return catalog.remove(name)

    def catalog_update(self, name: str = "") -> WarperResult:
        """
        Обновить каталог(и).

        Args:
            name: Конкретный каталог или пустая строка = все.
        """
        return catalog.update(name)

    def catalog_list_installed(self) -> WarperResult:
        """
        Список установленных каталогов.

        Returns:
            WarperResult с data=list[dict].
        """
        return catalog.list_installed()

    def catalog_refresh_cache(self) -> WarperResult:
        """Принудительно обновить кэш списка категорий."""
        return catalog.refresh_cache()

    # ==================== Обновления ====================

    def check_for_updates(self, force: bool = False) -> WarperResult:
        """
        Проверить наличие новой версии WARPER.

        Args:
            force: True — игнорировать кэш и сделать новый запрос.

        Returns:
            WarperResult с data={current, remote, update_available, error}.
        """
        return updates.check_for_updates(force=force)

    def update(self, timeout: int = 600) -> WarperResult:
        """
        Запустить обновление WARPER (blocking, до 5 минут).

        Args:
            timeout: Максимальное время выполнения в секундах.
        """
        return updates.update(timeout=timeout)

    def update_async(self) -> WarperResult:
        """
        Запустить обновление WARPER в фоне (non-blocking).

        Returns:
            WarperResult с data={"pid": int}.
        """
        return updates.update_async()

    def update_stream(self):
        """
        Запустить обновление с возможностью стриминга логов.

        Returns:
            tuple[subprocess.Popen | None, str | None]: (proc, error).

        Example:
            >>> proc, err = w.update_stream()
            >>> if proc:
            ...     for line in iter(proc.stdout.readline, ""):
            ...         print(line.strip())
        """
        return updates.update_stream()

    def invalidate_version_cache(self) -> None:
        """Сбросить кэш проверки версии (после обновления)."""
        updates.invalidate_version_cache()
    
    # ==================== Sing-box ====================

    def singbox_start(self) -> WarperResult:
        """Запустить sing-box."""
        return singbox.start()

    def singbox_stop(self) -> WarperResult:
        """Остановить sing-box."""
        return singbox.stop()

    def singbox_restart(self) -> WarperResult:
        """Перезапустить sing-box."""
        return singbox.restart()

    def singbox_enable(self) -> WarperResult:
        """Включить автозагрузку sing-box."""
        return singbox.enable()

    def singbox_disable(self) -> WarperResult:
        """Выключить автозагрузку sing-box."""
        return singbox.disable()

    def singbox_status(self) -> WarperResult:
        """Состояние службы sing-box: active, enabled, version, log_level, mtu."""
        return singbox.status()

    def singbox_version(self) -> WarperResult:
        """Установленная версия sing-box."""
        return singbox.version()

    def singbox_upgrade(self, target: str | None = None) -> WarperResult:
        """
        Обновить бинарь sing-box.

        Бинарь общий с sing-box-slave — перезапускаются обе службы.

        Args:
            target: Версия. По умолчанию — версия из установщика.
        """
        return singbox.upgrade(target)

    # ==================== Веб-панель ====================

    def web_status(self) -> WarperResult:
        """Состояние панели: installed, active, enabled, mode, external_port."""
        return web.status()

    def web_install(self) -> WarperResult:
        """Установить панель (установщик интерактивный)."""
        return web.install()

    def web_uninstall(self) -> WarperResult:
        """Удалить панель."""
        return web.uninstall()

    def web_start(self) -> WarperResult:
        """Запустить службу панели."""
        return web.start()

    def web_stop(self) -> WarperResult:
        """Остановить службу панели."""
        return web.stop()

    def web_restart(self) -> WarperResult:
        """Перезапустить службу панели."""
        return web.restart()

    def web_set_autostart(self, enabled: bool) -> WarperResult:
        """Включить или выключить автозагрузку панели."""
        return web.set_autostart(enabled)

    def web_get_port(self) -> WarperResult:
        """Внешний порт панели."""
        return web.get_port()

    def web_set_port(self, port: int) -> WarperResult:
        """
        Сменить внешний порт панели.

        Args:
            port: Новый порт 1-65535.
        """
        return web.set_port(port)

    def web_get_logs(self, lines: int = 50) -> WarperResult:
        """Логи службы панели."""
        return web.get_logs(lines)

    def web_get_auth_log(self, lines: int = 30) -> WarperResult:
        """Журнал авторизаций панели."""
        return web.get_auth_log(lines)

    def web_update(self) -> WarperResult:
        """Обновить файлы панели из репозитория."""
        return web.update()

    def get_logs(self, lines: int = 100) -> WarperResult:
        """
        Получить логи sing-box.

        Args:
            lines: Количество строк (по умолчанию 100, макс 2000).

        Returns:
            WarperResult с data=list[str] строк лога.
        """
        return singbox.get_logs(lines)

    # ==================== Настройки ====================

    def set_mode_warp(self, key_source: str = "") -> WarperResult:
        """
        Переключить на режим WARP.

        Args:
            key_source: '' | 'system' | 'wgcf' | 'root' | 'generate'.
        """
        return settings.set_mode_warp(key_source)

    def set_mode_slave(
        self, server: str, port: str | int = "", password: str = ""
    ) -> WarperResult:
        """
        Переключить на режим Slave.

        Args:
            server: IP или домен донор-сервера, либо ссылка ss:// из
                `warperslave link` — тогда port и password не нужны.
            port: Порт Shadowsocks.
            password: Ключ Shadowsocks.
        """
        return settings.set_mode_slave(server, port, password)

    def set_mode_wg(self, conf_path: str) -> WarperResult:
        """
        Переключить на режим WireGuard.

        Args:
            conf_path: Путь к .conf файлу WireGuard.
        """
        return settings.set_mode_wg(conf_path)

    def get_mode(self) -> str:
        """Текущий режим маршрутизации: 'warp' | 'slave' | 'wg' | 'vless' | 'hy2' | 'openvpn'."""
        return settings.get_mode()

    def set_subnet(self, subnet: str) -> WarperResult:
        """
        Изменить fake-подсеть.

        Args:
            subnet: Подсеть формата X.X.X.0/M (например '10.224.0.0/16').
        """
        return settings.set_subnet(subnet)

    def set_mtu(self, mtu: int) -> WarperResult:
        """
        Изменить MTU sing-box (1280-1500).

        Args:
            mtu: Значение MTU.
        """
        return settings.set_mtu(mtu)

    def set_mode_vless(self, link: str) -> WarperResult:
        """VLESS / VLESS+Reality по ссылке vless://."""
        return settings.set_mode_vless(link)

    def set_mode_hy2(self, link: str) -> WarperResult:
        """Hysteria2 по ссылке hy2:// или hysteria2://."""
        return settings.set_mode_hy2(link)

    def set_mode_openvpn(self, conf_path: str, username: str | None = None,
                         password: str | None = None) -> WarperResult:
        """OpenVPN по .ovpn на сервере (логин/пароль — если auth-user-pass)."""
        return settings.set_mode_openvpn(conf_path, username, password)

    def list_ovpn_configs(self) -> WarperResult:
        """Файлы .ovpn в /root/ и /root/warper/."""
        return settings.list_ovpn_configs()

    def forget_ovpn_credentials(self, conf_path: str) -> WarperResult:
        """Удалить сохранённые логин и пароль для файла .ovpn."""
        return settings.forget_ovpn_credentials(conf_path)

    def get_outbound(self) -> WarperResult:
        """Текущий режим и сервер без секретов."""
        return settings.get_outbound()

    def get_subnets(self) -> WarperResult:
        """Подсети VPN-клиентов и режим маршрутизации."""
        return settings.get_subnets()

    def config_get(self, key: str) -> WarperResult:
        """
        Прочитать параметр конфигурации.

        Args:
            key: Имя параметра.
        """
        return settings.config_get(key)

    def config_set(self, key: str, value: str) -> WarperResult:
        """
        Изменить параметр конфигурации.

        Args:
            key: SUBNET | IP_ROUTE_MODE | IP_EXPORT_TO_ANTIZAPRET |
                 FULLVPN_WARP_RESOLVE | LOG_LEVEL | MTU | DNS_TRANSPORT |
                 WARP_KEY_SOURCE.
            value: Новое значение.
        """
        return settings.config_set(key, value)

    def get_mtu(self) -> WarperResult:
        """Текущий MTU sing-box."""
        return settings.get_mtu()

    def get_log_level(self) -> WarperResult:
        """Текущий log level sing-box."""
        return settings.get_log_level()

    def set_log_level(self, level: str) -> WarperResult:
        """
        Изменить log level sing-box.

        Args:
            level: 'debug' | 'info' | 'warn' | 'error'.
        """
        return settings.set_log_level(level)

    def get_dns_transport(self) -> str:
        """Транспорт DNS через туннель: 'tcp' | 'udp'."""
        return settings.get_dns_transport()

    def set_dns_transport(self, transport: str) -> WarperResult:
        """
        Транспорт DNS через туннель (по умолчанию TCP).

        Args:
            transport: 'tcp' | 'udp'.
        """
        return settings.set_dns_transport(transport)

    def set_autopatch(self, enable: bool) -> WarperResult:
        """Включить/выключить автопатч DNS при загрузке."""
        return settings.set_autopatch(enable)

    def set_fullvpn(self, enable: bool) -> WarperResult:
        """Включить/выключить FullVPN WARP-резолвинг."""
        return settings.set_fullvpn(enable)

    def list_warp_keys(self) -> WarperResult:
        """
        Доступные источники WARP-ключей.

        Returns:
            WarperResult с data=list[dict].
        """
        return settings.list_warp_keys()

    def list_wg_configs(self) -> WarperResult:
        """
        Доступные WireGuard-конфиги.

        Returns:
            WarperResult с data=list[dict].
        """
        return settings.list_wg_configs()

    # ==================== Трафик ====================

    def get_traffic(self, period: str = "today") -> WarperResult:
        """
        Статистика трафика за период.

        Args:
            period: 'today' | 'week' | 'month' | 'all'.

        Returns:
            WarperResult с data=dict с полями current_session, period_rx, period_tx и т.д.
        """
        return traffic.get_traffic(period)

    def get_traffic_today(self) -> str:
        """Краткая строка трафика за сегодня: '↑ 1.2 GB ↓ 3.4 GB'."""
        return traffic.get_traffic_today()

    # ==================== Дополнительные выходы (multi-outbound) ====================

    def list_exits(self) -> WarperResult:
        """Список всех дополнительных выходов в порядке приоритета (без секретов)."""
        return exits.list_exits()

    def get_exit(self, exit_id: str) -> WarperResult:
        """Подробная информация о выходе без секретов."""
        return exits.get_exit(exit_id)

    def add_exit(
        self,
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
        """Добавить дополнительный выход (vless/hy2/ss/slave/wg/openvpn/warp)."""
        return exits.add_exit(
            exit_id,
            protocol,
            source,
            name=name,
            dns=dns,
            dns_transport=dns_transport,
            mtu=mtu,
            username=username,
            password=password,
            port=port,
            disabled=disabled,
        )

    def update_exit(
        self,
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
        """Обновить параметры и/или подключение существующего выхода."""
        return exits.update_exit(
            exit_id,
            protocol=protocol,
            source=source,
            name=name,
            dns=dns,
            dns_transport=dns_transport,
            mtu=mtu,
            username=username,
            password=password,
            port=port,
        )

    def remove_exit(self, exit_id: str, keep_files: bool = False) -> WarperResult:
        """Удалить дополнительный выход."""
        return exits.remove_exit(exit_id, keep_files=keep_files)

    def enable_exit(self, exit_id: str) -> WarperResult:
        """Включить дополнительный выход."""
        return exits.enable_exit(exit_id)

    def disable_exit(self, exit_id: str) -> WarperResult:
        """Выключить дополнительный выход."""
        return exits.disable_exit(exit_id)

    def move_exit(self, exit_id: str, position: int) -> WarperResult:
        """Изменить приоритет выхода (позиция 1..N)."""
        return exits.move_exit(exit_id, position)

    def list_exit_domains(self, exit_id: str, include_all: bool = False) -> WarperResult:
        """Список доменов выхода (своих или всех с учётом списков/каталогов)."""
        return exits.list_exit_domains(exit_id, include_all=include_all)

    def get_exit_domains_text(self, exit_id: str) -> WarperResult:
        """Исходный текст exits/<id>/domains.txt для редактирования."""
        return exits.get_exit_domains_text(exit_id)

    def save_exit_domains_text(self, exit_id: str, text: str) -> WarperResult:
        """Сохранить exits/<id>/domains.txt и применить изменения."""
        return exits.save_exit_domains_text(exit_id, text)

    def add_exit_domain(self, exit_id: str, domain: str) -> WarperResult:
        """Добавить домен в конкретный выход."""
        return exits.add_exit_domain(exit_id, domain)

    def remove_exit_domain(self, exit_id: str, domain: str) -> WarperResult:
        """Удалить домен из конкретного выхода."""
        return exits.remove_exit_domain(exit_id, domain)

    def list_exit_ips(self, exit_id: str) -> WarperResult:
        """Список IPv4 CIDR конкретного выхода."""
        return exits.list_exit_ips(exit_id)

    def get_exit_ips_text(self, exit_id: str) -> WarperResult:
        """Исходный текст exits/<id>/ip-ranges.txt для редактирования."""
        return exits.get_exit_ips_text(exit_id)

    def save_exit_ips_text(self, exit_id: str, text: str) -> WarperResult:
        """Сохранить exits/<id>/ip-ranges.txt и применить маршруты."""
        return exits.save_exit_ips_text(exit_id, text)

    def add_exit_ip(self, exit_id: str, cidr: str) -> WarperResult:
        """Добавить IPv4 CIDR в конкретный выход."""
        return exits.add_exit_ip(exit_id, cidr)

    def remove_exit_ip(self, exit_id: str, cidr: str) -> WarperResult:
        """Удалить IPv4 CIDR из конкретного выхода."""
        return exits.remove_exit_ip(exit_id, cidr)

    def bind_exit_list(self, exit_id: str, list_name: str) -> WarperResult:
        """Привязать встроенный список ('gemini' или 'chatgpt') к выходу."""
        return exits.bind_exit_list(exit_id, list_name)

    def unbind_exit_list(self, exit_id: str, list_name: str) -> WarperResult:
        """Отвязать встроенный список от выхода."""
        return exits.unbind_exit_list(exit_id, list_name)

    def bind_exit_catalog(self, exit_id: str, catalog_name: str) -> WarperResult:
        """Привязать каталог доменов v2fly к выходу."""
        return exits.bind_exit_catalog(exit_id, catalog_name)

    def unbind_exit_catalog(self, exit_id: str, catalog_name: str) -> WarperResult:
        """Отвязать каталог доменов v2fly от выхода."""
        return exits.unbind_exit_catalog(exit_id, catalog_name)

    def get_exit_conflicts(self) -> WarperResult:
        """Пересечения доменов и CIDR между активными выходами."""
        return exits.get_exit_conflicts()

    def test_exit(
        self,
        exit_id: str,
        url: str = "https://api.ipify.org",
        timeout: int = 15,
    ) -> WarperResult:
        """Проверить реальную связность выхода через изолированный sing-box."""
        return exits.test_exit(exit_id, url=url, timeout=timeout)
