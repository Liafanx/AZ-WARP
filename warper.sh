#!/bin/bash
# WARPER – точечная маршрутизация доменов и IP-подсетей через WARP/Slave/WG
# Подробности: https://github.com/Liafanx/AZ-WARP

set -uo pipefail

# ===== Пути =====
WARPER_DIR="/root/warper"
DOWNLOAD_DIR="$WARPER_DIR/download"
WGCF_DIR="$WARPER_DIR/wgcf"
MASTER_FILE="$WARPER_DIR/domains.txt"
ACTIVE_FILE="/etc/knot-resolver/warper-domains.txt"
KRESD_CONF="/etc/knot-resolver/kresd.conf"
KRESD_BACKUP="/etc/knot-resolver/kresd.conf.warper.bak"
AZ_INC="/root/antizapret/config/include-ips.txt"
SINGBOX_CONF="/etc/sing-box/config.json"
SINGBOX_TEMPLATE="$WARPER_DIR/config.json.template"
SLAVE_TEMPLATE="$WARPER_DIR/config-slave-master.json.template"
SLAVE_MODE_FILE="$WARPER_DIR/slave_mode.conf"
REPO_URL="https://raw.githubusercontent.com/Liafanx/AZ-WARP/main"
SB_VERSION="1.14.12"
LOCAL_VER=$(cat "$WARPER_DIR/version" 2>/dev/null | tr -d '\r\n' || echo "0.0.0")
CONF_FILE="$WARPER_DIR/warper.conf"
# Системный WARP-конфиг AntiZapret. Актуальные версии поднимают
# warp-vpn/warp-antizapret, старые — единый warp. Порядок = приоритет.
WARP_SYSTEM_CANDIDATES="/etc/wireguard/warp-vpn.conf /etc/wireguard/warp-antizapret.conf /etc/wireguard/warp.conf"
WARP_SYSTEM_CONF="/etc/wireguard/warp.conf"
LOCK_FILE="/var/run/warper.lock"
WG_TEMPLATE="$WARPER_DIR/config-wg.json.template"
WG_MODE_FILE="$WARPER_DIR/wg_mode.conf"
# Режимы vless / hy2 / openvpn: результат разбора ссылки или .ovpn —
# готовый объект sing-box плюс сервер, имя и источник. Отдельно от
# slave_mode.conf, который save_slave_config перезаписывает целиком.
OUTBOUND_JSON="$WARPER_DIR/outbound.json"
OVPN_AUTH_JSON="$WARPER_DIR/ovpn-auth.json"
PROXY_TEMPLATE="$WARPER_DIR/config-proxy.json.template"
EXITS_FILE="$WARPER_DIR/exits.json"
EXITS_DIR="$WARPER_DIR/exits"
RULES_DIR="/var/lib/sing-box/rules"
CONFIG_BUILDER="$WARPER_DIR/lib/config-build.py"
IP_RANGES_FILE="$WARPER_DIR/ip-ranges.txt"
AZ_WARPER_INCLUDE_IPS="/root/antizapret/config/warper-include-ips.txt"
WEB_DIR="$WARPER_DIR/web"
WEB_SERVICE="warper-web"
IP_ROUTE_TABLE=100
# После локальных правил AntiZapret (30), до WARP (100/200).
IP_ROUTE_PRIO=50
IP_ROUTE_LEGACY_PRIO=500

# ===== Цвета =====
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

# ===== Глобальные переменные состояния =====
# Fake-подсеть по умолчанию. Занятые диапазоны, которые брать нельзя:
#   198.18.0.0/15  — AntiZapret пушит его клиентам целиком как fake-IP
#   198.20.0.0/16  — реальное публичное пространство ARIN
#   172.17.0.0/12  — пул Docker (172.17 — дефолтный bridge docker0)
#   172.16.0.0/16  — адреса интерфейсов Cloudflare WARP
#   172.28-172.29, 10.28-10.30 — подсети клиентов AntiZapret
DEFAULT_SUBNET="10.224.0.0/16"
SUBNET="$DEFAULT_SUBNET"
TUN_IP="10.224.0.1/16"
FULLVPN_WARP_RESOLVE="n"
# Источник WARP-ключей: system | local. Только при system warper
# следует за ключами AntiZapret и пересобирает конфиг при их смене.
WARP_KEY_SOURCE="local"
# DNS через туннель (real-dns): tcp | udp
DNS_TRANSPORT="tcp"
CURRENT_OUTBOUND_MODE="warp"
SLAVE_SERVER=""
SLAVE_PORT="8444"
SLAVE_PASSWORD=""
WG_CONF_FILE=""
WG_ADDRESS=""
WG_PRIVATE_KEY=""
WG_PUBLIC_KEY=""
WG_PRESHARED_KEY=""
WG_ENDPOINT_HOST=""
WG_ENDPOINT_PORT=""
WG_KEEPALIVE="15"
WG_MTU=""
WG_DNS=""
IP_ROUTE_MODE="antizapret"
IP_EXPORT_TO_ANTIZAPRET="y"
AZ_CLIENT_NET=""
FULLVPN_CLIENT_NET=""
ALL_CLIENT_NET=""
AZ_FAKE_NET=""
REMOTE_VER_CACHE=""
REMOTE_VER_TIME=0
MENU_UPDATE_AVAILABLE=false
MENU_REMOTE_VER="$LOCAL_VER"

# ===== Lock-файл =====
# Lock берётся для команд, которые меняют состояние. Чтение (status, list,
# TUI-меню) идёт без него, чтобы веб-панель могла параллельно вызывать warper.
# WARPER_LOCK_HELD наследуют дочерние вызовы warper (update → ipsync,
# sync → doall.sh → resync) — иначе они ждали бы сами себя.
# Файл блокировки не удаляется: процесс, ждущий на старом файле, и новый на
# свежем получили бы блокировку одновременно.

acquire_lock() {
    [ -n "${WARPER_LOCK_HELD:-}" ] && return 0
    exec 9>"$LOCK_FILE"
    if ! flock -w 30 9; then
        echo -e "${RED}Не удалось получить блокировку (другая операция > 30 сек)${NC}" >&2
        exit 1
    fi
    export WARPER_LOCK_HELD=$$
}

release_lock() {
    [ "${WARPER_LOCK_HELD:-}" = "$$" ] && flock -u 9 2>/dev/null
    return 0
}

trap 'release_lock' EXIT

_needs_lock() {
    case "${1:-}" in
        toggle|sync|ipsync|patch|mode|subnet|update|resync|resolvesync|resolveclean) return 0 ;;
        add|remove|enable|disable|ipadd|ipremove) return 0 ;;
        domains)  [[ "${2:-}" =~ ^(save|edit)$ ]] ;;
        ipranges) [ "${2:-}" = "save" ] ;;
        catalog)  [[ "${2:-}" =~ ^(add|remove|update|updateall)$ ]] ;;
        config)   [ "${2:-}" = "set" ] ;;
        resolve)  [[ "${2:-}" =~ ^(on|off|enable|disable)$ ]] ;;
        iproutes) [ "${2:-}" = "clear" ] ;;
        exit)
            case "${2:-}" in
                add|update|remove|rm|enable|disable|move|bind-list|unbind-list|bind-catalog|unbind-catalog)
                    return 0 ;;
                domains|ips)
                    [[ "${4:-}" =~ ^(add|remove|rm|save|edit)$ ]] ;;
                *) return 1 ;;
            esac
            ;;
        *) return 1 ;;
    esac
}

# Вызов из custom-doall.sh идёт внутри уже запущенного warper
if _needs_lock "$@" && [ "${WARPER_FROM_DOALL:-}" != "1" ]; then
    acquire_lock
fi

# ===== Подключение модулей =====
WARPER_LIB="$WARPER_DIR/lib"
WARPER_MENUS="$WARPER_DIR/menus"

# Автоматическое восстановление модулей после обновления со старой версии
if [ ! -d "$WARPER_LIB" ] || [ ! -f "$WARPER_LIB/utils.sh" ]; then
    echo -e "${YELLOW}Обнаружена старая версия WARPER. Загружаю модули...${NC}"
    mkdir -p "$WARPER_LIB" "$WARPER_MENUS"

    _fetch_module() {
        local url="$1" dest="$2" desc="$3"
        if curl -fsSL --retry 3 --connect-timeout 10 "${url}?t=$(date +%s)" -o "$dest"; then
            if [ -s "$dest" ]; then
                return 0
            fi
        fi
        echo -e "${RED}Не удалось загрузить ${desc}${NC}" >&2
        return 1
    }

    for _libfile in utils config domains domains-resolve singbox outbound exits kresd warp-keys wg ip-routes diagnostics update cli traffic catalog; do
        _fetch_module "$REPO_URL/lib/${_libfile}.sh" "$WARPER_LIB/${_libfile}.sh" "lib/${_libfile}.sh" || exit 1
    done
    _fetch_module "$REPO_URL/lib/config-build.py" "$WARPER_LIB/config-build.py" "lib/config-build.py" || exit 1
    chmod 755 "$WARPER_LIB/config-build.py" 2>/dev/null || true

    for _menufile in main settings singbox-menu ip-menu catalog-menu exits-menu web-menu; do
        _fetch_module "$REPO_URL/menus/${_menufile}.sh" "$WARPER_MENUS/${_menufile}.sh" "menus/${_menufile}.sh" || exit 1
    done

    echo -e "${GREEN}Модули успешно загружены. Перезапустите WARPER.${NC}"
    exit 0
fi

# Обязательные модули - без них warper не работает.
# Если модуль отсутствует - пытаемся скачать (для обновления со старых версий).
for _lib in \
    "$WARPER_LIB/utils.sh" \
    "$WARPER_LIB/config.sh" \
    "$WARPER_LIB/domains.sh" \
    "$WARPER_LIB/domains-resolve.sh" \
    "$WARPER_LIB/singbox.sh" \
    "$WARPER_LIB/outbound.sh" \
    "$WARPER_LIB/exits.sh" \
    "$WARPER_LIB/kresd.sh" \
    "$WARPER_LIB/warp-keys.sh" \
    "$WARPER_LIB/wg.sh" \
    "$WARPER_LIB/ip-routes.sh" \
    "$WARPER_LIB/diagnostics.sh" \
    "$WARPER_LIB/update.sh" \
    "$WARPER_LIB/cli.sh" \
    "$WARPER_LIB/traffic.sh" \
    "$WARPER_LIB/catalog.sh" \
    "$WARPER_MENUS/settings.sh" \
    "$WARPER_MENUS/singbox-menu.sh" \
    "$WARPER_MENUS/ip-menu.sh" \
    "$WARPER_MENUS/catalog-menu.sh" \
    "$WARPER_MENUS/exits-menu.sh" \
    "$WARPER_MENUS/main.sh"
do
    if [ ! -f "$_lib" ]; then
        # Пытаемся скачать недостающий модуль
        _rel_path="${_lib#"$WARPER_DIR"/}"  # lib/cli.sh или menus/main.sh
        echo -e "${YELLOW}Отсутствует модуль: $_lib — пытаюсь скачать...${NC}" >&2
        mkdir -p "$(dirname "$_lib")"
        if ! curl -fsSL --retry 4 --retry-delay 3 --connect-timeout 15 \
            "${REPO_URL}/${_rel_path}?t=$(date +%s)" -o "$_lib.tmp"; then
            rm -f "$_lib.tmp"
            echo -e "${RED}Не удалось скачать ${REPO_URL}/${_rel_path}${NC}" >&2
            # update сам скачает полный набор модулей
            if [ "${1:-}" = "update" ]; then
                echo -e "${YELLOW}Продолжаю: обновление загрузит модули целиком.${NC}" >&2
                continue
            fi
            echo -e "${RED}Проверьте интернет и REPO_URL в warper.sh, затем: warper update${NC}" >&2
            exit 1
        fi
        mv -f "$_lib.tmp" "$_lib"
        chmod 644 "$_lib"
        echo -e "${GREEN}✓ $_rel_path скачан${NC}" >&2
    fi
    # shellcheck disable=SC1090
    source "$_lib"
done
unset _lib _rel_path

# Обязательные Python-помощники (при обновлении со старой версии добираются сразу)
for _pyhelper in \
    "$WARPER_LIB/outbound-parse.py" \
    "$WARPER_LIB/config-build.py"
do
    if [ ! -f "$_pyhelper" ]; then
        _rel_path="${_pyhelper#"$WARPER_DIR"/}"
        echo -e "${YELLOW}Отсутствует модуль: $_pyhelper — пытаюсь скачать...${NC}" >&2
        mkdir -p "$(dirname "$_pyhelper")"
        if curl -fsSL --retry 4 --retry-delay 3 --connect-timeout 15 \
            "${REPO_URL}/${_rel_path}?t=$(date +%s)" -o "$_pyhelper.tmp"; then
            mv -f "$_pyhelper.tmp" "$_pyhelper"
            chmod 755 "$_pyhelper"
            echo -e "${GREEN}✓ $_rel_path скачан${NC}" >&2
        else
            rm -f "$_pyhelper.tmp"
            echo -e "${RED}Не удалось скачать ${REPO_URL}/${_rel_path}${NC}" >&2
            [ "${1:-}" = "update" ] || exit 1
        fi
    fi
done
unset _pyhelper _rel_path

# Опциональные модули
_opt_module="$WARPER_MENUS/web-menu.sh"
if [ ! -f "$_opt_module" ]; then
    if curl -fsSL --connect-timeout 5 \
        "$REPO_URL/menus/web-menu.sh?t=$(date +%s)" \
        -o "$_opt_module" 2>/dev/null; then
        chmod 644 "$_opt_module"
    fi
fi
if [ -f "$_opt_module" ]; then
    # shellcheck disable=SC1090
    source "$_opt_module"
fi
unset _opt_module

# Системный WARP-конфиг определяем после загрузки модулей
# shellcheck disable=SC2034  # используется в lib/*.sh
WARP_SYSTEM_CONF=$(resolve_warp_system_conf)

# ===== Инициализация файлов =====
if [ ! -f "$MASTER_FILE" ]; then
cat << 'EOF' > "$MASTER_FILE"
# ==========================================
# СПИСОК ДОМЕНОВ ДЛЯ МАРШРУТИЗАЦИИ WARPER
# Строки, начинающиеся с '#', игнорируются.
# ⚠️ НЕ удаляйте служебные маркеры блоков GEMINI/CHATGPT
# ==========================================

# Пользовательские домены:
EOF
fi

if [ ! -f "$IP_RANGES_FILE" ]; then
cat << 'IPEOF' > "$IP_RANGES_FILE"
# Добавление IPv4-адресов для маршрутизации через Warper (Sing-box tun)
#
# Формат записи: A.B.C.D/M
# Примеры: 5.255.255.242/32  66.22.192.0/18  104.24.0.0/14
#
# Строки начинающиеся с # - комментарии, не обрабатываются.
# После изменения файла выполните: warper ipsync
# Или в меню: Управление IP-подсетями → Синхронизировать

IPEOF
fi

# ===== Загрузка настроек =====
load_config
load_slave_config
load_wg_config

# Метку читают сторонние панели (AdminPanelAZ) как признак завершённого
# обновления. Сам warper проверяет состояние, а метку поддерживает по нему —
# так она появляется и после обновления кодом 1.5.0, который её не пишет.
UPDATE_MARKER="$WARPER_DIR/.update-complete"
if [ "$(cat "$UPDATE_MARKER" 2>/dev/null)" != "$LOCAL_VER" ] && ! update_incomplete; then
    echo "$LOCAL_VER" > "$UPDATE_MARKER" 2>/dev/null || true
fi

# Обновление кодом прежней версии оставляет блоки в kresd.conf — переносим
# в custom*.lua при первом запуске новой
if kresd_needs_migration && is_warper_active; then
    patch_kresd >/dev/null 2>&1 || true
fi

# Конфиг, собранный прежней версией, получает транспорт DNS из настроек.
# flock: панель запускает несколько warper одновременно
if dns_transport_mismatch; then
    (
        flock -n 9 || exit 0
        dns_transport_mismatch && _reapply_dns_transport >/dev/null 2>&1
    ) 9>/run/warper-dns-transport.lock || true
fi

# ===== CLI-обработка =====
case "${1:-}" in
    patch)    patch_kresd "${2:-}" >/dev/null 2>&1; exit $? ;;
    resync)   cli_resync "${2:-}"; exit $? ;;
    singbox)  cli_singbox "${2:-}" "${3:-}"; exit $? ;;
    resolvesync)  cli_resolve_sync "${2:-}"; exit $? ;;
    resolveclean) cli_resolve_clean "${2:-}"; exit $? ;;
    resolve)      cli_resolve "${2:-}"; exit $? ;;
    doctor)   doctor; exit $? ;;
    status)
        if [ "${2:-}" = "json" ]; then
            cli_status_json; exit $?
        else
            status_cmd; exit $?
        fi
        ;;
    sync)
        rebuild_master_file
        if is_warper_active; then
            patch_kresd "${2:-}" || exit 1
            exits_sync_runtime || exit 1
            [ "${KRESD_RESTART_SKIPPED:-0}" = 1 ] \
                && echo "Список доменов не изменился, kresd не перезапускался (--force — перезапустить)"
            exit 0
        else
            sync_domains
            if [ -f "$SINGBOX_CONF" ] && ! exits_rules_in_sync; then
                build_singbox_config_unified >/dev/null 2>&1 || true
            fi
            echo -e "${GREEN}Домены синхронизированы.${NC}"
        fi
        exit 0
        ;;
    add)
        shift
        _parse_exit_target_args "$@" || { echo "Использование: warper add DOMAIN [--exit ID]" >&2; exit 1; }
        if [ -n "$_EXIT_ARG_ID" ] && [ "$_EXIT_ARG_ID" != "default" ]; then
            cli_exit domains "$_EXIT_ARG_ID" add "$_EXIT_ARG_VAL"; exit $?
        fi
        cli_add_domain "$_EXIT_ARG_VAL"; exit $? ;;
    remove)
        shift
        _parse_exit_target_args "$@" || { echo "Использование: warper remove DOMAIN [--exit ID]" >&2; exit 1; }
        if [ -n "$_EXIT_ARG_ID" ] && [ "$_EXIT_ARG_ID" != "default" ]; then
            cli_exit domains "$_EXIT_ARG_ID" remove "$_EXIT_ARG_VAL"; exit $?
        fi
        cli_remove_domain "$_EXIT_ARG_VAL"; exit $? ;;
    enable)
        shift
        _parse_exit_target_args "$@" || { echo "Использование: warper enable gemini|chatgpt [--exit ID]" >&2; exit 1; }
        if [ -n "$_EXIT_ARG_ID" ] && [ "$_EXIT_ARG_ID" != "default" ]; then
            cli_exit bind-list "$_EXIT_ARG_ID" "$_EXIT_ARG_VAL"; exit $?
        fi
        cli_enable_list "$_EXIT_ARG_VAL"; exit $? ;;
    disable)
        shift
        _parse_exit_target_args "$@" || { echo "Использование: warper disable gemini|chatgpt [--exit ID]" >&2; exit 1; }
        if [ -n "$_EXIT_ARG_ID" ] && [ "$_EXIT_ARG_ID" != "default" ]; then
            cli_exit unbind-list "$_EXIT_ARG_ID" "$_EXIT_ARG_VAL"; exit $?
        fi
        cli_disable_list "$_EXIT_ARG_VAL"; exit $? ;;
    ipadd)
        shift
        _parse_exit_target_args "$@" || { echo "Использование: warper ipadd A.B.C.D/M [--exit ID]" >&2; exit 1; }
        if [ -n "$_EXIT_ARG_ID" ] && [ "$_EXIT_ARG_ID" != "default" ]; then
            cli_exit ips "$_EXIT_ARG_ID" add "$_EXIT_ARG_VAL"; exit $?
        fi
        add_ip_range "$_EXIT_ARG_VAL" || exit $?
        if is_warper_active; then sync_ip_ranges; fi
        exit $? ;;
    ipremove)
        shift
        _parse_exit_target_args "$@" || { echo "Использование: warper ipremove A.B.C.D/M [--exit ID]" >&2; exit 1; }
        if [ -n "$_EXIT_ARG_ID" ] && [ "$_EXIT_ARG_ID" != "default" ]; then
            cli_exit ips "$_EXIT_ARG_ID" remove "$_EXIT_ARG_VAL"; exit $?
        fi
        remove_ip_range "$_EXIT_ARG_VAL" || exit $?
        if is_warper_active; then sync_ip_ranges; fi
        exit $? ;;
    exit)
        shift
        cli_exit "$@"
        exit $? ;;
    ipsync)   sync_ip_ranges; exit $? ;;
    iplist)   extract_ip_ranges; exit 0 ;;
    iproutes)
        case "${2:-}" in
            "")    get_current_tun_routes; exit 0 ;;
            clear) remove_all_ip_routes; exit $? ;;
            *)     echo "Использование: warper iproutes [clear]" >&2; exit 1 ;;
        esac
        ;;
    warpkeysync)
        auto_sync_warp_keys_on_boot
        exit $?
        ;;
    trafficfinalize)
        traffic_finalize_session 2>/dev/null || true
        exit $?
        ;;
    catalog)
        shift
        cli_catalog "$@"
        exit $?
        ;;

    # ===== Команды для веб-панели =====
    toggle)   cli_toggle_warper "${2:-}"; exit $? ;;
    mode)
        case "${2:-}" in
            warp)  cli_mode_warp "${3:-}"; exit $? ;;
            slave) cli_mode_slave "${3:-}" "${4:-}" "${5:-}"; exit $? ;;
            wg)    cli_mode_wg "${3:-}"; exit $? ;;
            vless|hy2|openvpn)
                cli_mode_proxy "$2" "${3:-}" "${4:-}" "${5:-}"; exit $? ;;
            *)
                echo "Использование: warper mode warp [system|wgcf|root|generate]" >&2
                echo "               warper mode slave СЕРВЕР ПОРТ ПАРОЛЬ | 'ss://...'" >&2
                echo "               warper mode wg /path/to.conf" >&2
                echo "               warper mode vless 'vless://...'" >&2
                echo "               warper mode hy2 'hy2://...'" >&2
                echo "               warper mode openvpn /path/file.ovpn [ЛОГИН ПАРОЛЬ]" >&2
                exit 1
                ;;
        esac
        ;;
    update)
        update_warper
        exit $?
        ;;
    logs)        cli_logs "${2:-100}"; exit $? ;;
    config)
        case "${2:-}" in
            get) cli_config_get "${3:-}"; exit $? ;;
            set) cli_config_set "${3:-}" "${4:-}"; exit $? ;;
            *)   echo "Использование: warper config get КЛЮЧ | set КЛЮЧ ЗНАЧЕНИЕ" >&2; exit 1 ;;
        esac
        ;;
    subnet)      cli_subnet "${2:-}"; exit $? ;;
    loglevel)    cli_loglevel "${2:-}"; exit $? ;;
    mtu)         cli_mtu "${2:-}"; exit $? ;;
    dns)         cli_dns "${2:-}"; exit $? ;;
    autopatch)   cli_autopatch "${2:-}"; exit $? ;;
    fullvpn)     cli_fullvpn "${2:-}"; exit $? ;;
    iproutemode) cli_iproutemode "${2:-}"; exit $? ;;
    ipexport)    cli_ipexport "${2:-}"; exit $? ;;
    traffic)
        cli_traffic "${2:-today}" "${3:-}"
        exit $?
        ;;
    warpkey)
        case "${2:-}" in
            list)     cli_warpkey_list; exit $? ;;
            generate) cli_generate_warp_key; exit $? ;;
            *)        echo "Использование: warper warpkey list|generate"; exit 1 ;;
        esac
        ;;
    wgconfig)
        case "${2:-}" in
            list) cli_wg_list; exit $? ;;
            *)    echo "Использование: warper wgconfig list"; exit 1 ;;
        esac
        ;;
    domainslist) cli_domains_list; exit 0 ;;
    domains)
        case "${2:-}" in
            list) cli_domains_text; exit 0 ;;
            save) cli_domains_save; exit $? ;;
            edit)
                is_interactive || { echo "ERROR: edit requires a terminal" >&2; exit 1; }
                "${EDITOR:-nano}" "$MASTER_FILE"
                rebuild_master_file
                if is_warper_active; then patch_kresd >/dev/null 2>&1 || true
                else sync_domains; fi
                echo "Domains updated"
                exit 0
                ;;
            *) echo "Использование: warper domains list|save|edit" >&2; exit 1 ;;
        esac
        ;;
    subnets)     cli_subnets; exit $? ;;
    outbound)    cli_outbound; exit $? ;;
    ovpnconfig)
        case "${2:-}" in
            list)   cli_ovpn_list; exit 0 ;;
            forget) cli_ovpn_forget "${3:-}"; exit $? ;;
            *)      echo "Использование: warper ovpnconfig list | forget ФАЙЛ" >&2; exit 1 ;;
        esac
        ;;
    listupdate)  cli_list_update; exit $? ;;
    uninstall)   cli_uninstall "${2:-}"; exit $? ;;
    web)
        shift
        cli_web "$@"
        exit $?
        ;;
    help|--help|-h)     cli_help; exit 0 ;;
    version|--version|-v) echo "$LOCAL_VER"; exit 0 ;;
    ipranges)
        case "${2:-}" in
            list) cli_ip_ranges_content; exit 0 ;;
            save) cli_ip_ranges_save; exit $? ;;
            *)    echo "Использование: warper ipranges list|save"; exit 1 ;;
        esac
        ;;
    webpass)
        shift
        cli_webpass "$@"
        exit $?
        ;;
    webupdate)
        cli_web_update
        exit $?
        ;;
    webhttps)
        shift
        cli_web_https "$@"
        exit $?
        ;;
    "")
        : # без аргументов — ниже откроется интерактивное меню
        ;;
    *)
        echo "Неизвестная команда: $1" >&2
        echo "Список команд: warper help" >&2
        exit 1
        ;;
esac

# ===== Главное меню =====
# Обновлятор 1.4.x ставит новые файлы, но не sing-box, юниты, модули
# Python и панели — после него старое меню делает exec warper, и новая
# версия доделывает обновление своим обновлятором.
if [ -z "${1:-}" ] && is_interactive && \
   update_incomplete; then
    echo -e "${CYAN}Завершение обновления до ${LOCAL_VER}...${NC}"
    update_warper
    echo -e "${YELLOW}Обновление не завершено. Повторить: warper update${NC}"
    read -r -p "Нажмите Enter для продолжения..."
fi

if [ -z "${1:-}" ] && is_interactive; then
    check_and_sync_warp_keys
fi
run_main_menu
