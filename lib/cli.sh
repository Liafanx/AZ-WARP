#!/bin/bash
# warper lib: cli.sh
# CLI-обёртки для команд веб-панели и автоматизации.
# Возвращают exit code 0 при успехе, ненулевой при ошибке.
# Подключается через source из warper.sh

# ===== TOGGLE =====

# Включает, выключает или переключает WARPER (без интерактивности).
# Аргумент: enable | disable | (пусто — переключить по текущему состоянию).
cli_toggle_warper() {
    local desired="${1:-}"
    case "$desired" in
        ""|enable|disable) ;;
        *)
            echo "Usage: warper toggle [enable|disable]" >&2
            return 1
            ;;
    esac

    if needs_down_sh; then
        echo "ERROR: WARP rules from up.sh are active. Run /root/antizapret/down.sh && /root/antizapret/up.sh" >&2
        return 1
    fi

    local target="$desired"
    if [ -z "$target" ]; then
        if systemctl is-active --quiet sing-box || kresd_patched; then
            target="disable"
        else
            target="enable"
        fi
    fi

    if [ "$target" = "disable" ]; then
        # Выключаем
        traffic_finalize_session 2>/dev/null || true
        systemctl stop sing-box
        systemctl disable sing-box 2>/dev/null
        systemctl disable warper-autopatch 2>/dev/null
        remove_iptables_rule FORWARD -o singbox-tun
        remove_iptables_rule FORWARD -i singbox-tun
        unpatch_kresd || return 1

        if [ "$(count_ip_ranges)" -gt 0 ]; then
            remove_all_ip_routes >/dev/null 2>&1 || true
        fi

        if [ -f "$AZ_WARPER_INCLUDE_IPS" ]; then
            rm -f "$AZ_WARPER_INCLUDE_IPS"
            export DEBIAN_FRONTEND=noninteractive
            export SYSTEMD_PAGER=""
            bash /root/antizapret/doall.sh ip </dev/null >/dev/null 2>&1 || true
        fi

        echo "WARPER disabled"
        return 0
    else
        # Включаем (и восстанавливаем при частичном запуске)
        check_and_sync_warp_keys || return 1
        if ! validate_singbox_config; then
            echo "ERROR: invalid sing-box config" >&2
            return 1
        fi
        systemctl enable sing-box 2>/dev/null
        if ! systemctl is-active --quiet sing-box; then
            systemctl start sing-box
        fi
        if ! ensure_singbox_running; then
            echo "ERROR: sing-box failed to start" >&2
            return 1
        fi
        systemctl enable warper-autopatch 2>/dev/null
        ensure_iptables_rule FORWARD -o singbox-tun
        ensure_iptables_rule FORWARD -i singbox-tun
        if ! patch_kresd >/dev/null 2>&1; then
            echo "ERROR: failed to patch kresd" >&2
            return 1
        fi
        ensure_subnet_in_include_ips
        resync_ip_routes_if_needed
        echo "WARPER enabled"
        return 0
    fi
}

# ===== РЕЖИМ МАРШРУТИЗАЦИИ =====

# Переключает на режим WARP.
# Опционально принимает source: system | wgcf | root | generate
# Выбирает ключ WARP из явного источника и запоминает его для сборки.
# Без источника ничего не делает: сборка возьмёт текущий ключ.
_select_warp_key() {
    local key_source="${1:-}"
    [ -z "$key_source" ] && return 0

    local new_address="" new_private_key=""
    case "$key_source" in
        system)
            if [ ! -f "$WARP_SYSTEM_CONF" ]; then
                echo "ERROR: $WARP_SYSTEM_CONF not found" >&2
                return 1
            fi
            new_private_key=$(grep -m 1 '^PrivateKey' "$WARP_SYSTEM_CONF" \
                | awk -F'= ' '{print $2}' | tr -d ' \r\n')
            new_address=$(grep -m 1 '^Address' "$WARP_SYSTEM_CONF" \
                | awk -F'= ' '{print $2}' | tr -d ' \r\n')
            [ -z "$new_address" ] && new_address="172.16.0.2/32"
            [[ ! "$new_address" =~ / ]] && new_address="${new_address}/32"
            ;;
        wgcf)
            local wgcf_file="$WGCF_DIR/wgcf-profile.conf"
            if [ ! -f "$wgcf_file" ]; then
                echo "ERROR: $wgcf_file not found" >&2
                return 1
            fi
            new_private_key=$(grep -m 1 '^PrivateKey = ' "$wgcf_file" \
                | awk '{print $3}' | tr -d '\r\n')
            new_address=$(grep -m 1 '^Address = ' "$wgcf_file" \
                | awk '{print $3}' | tr -d '\r\n')
            ;;
        root)
            local root_file="/root/wgcf-profile.conf"
            if [ ! -f "$root_file" ]; then
                echo "ERROR: $root_file not found" >&2
                return 1
            fi
            new_private_key=$(grep -m 1 '^PrivateKey = ' "$root_file" \
                | awk '{print $3}' | tr -d '\r\n')
            new_address=$(grep -m 1 '^Address = ' "$root_file" \
                | awk '{print $3}' | tr -d '\r\n')
            ;;
        generate)
            cli_generate_warp_key || return 1
            new_private_key=$(grep -m 1 '^PrivateKey = ' "$WGCF_DIR/wgcf-profile.conf" \
                | awk '{print $3}' | tr -d '\r\n')
            new_address=$(grep -m 1 '^Address = ' "$WGCF_DIR/wgcf-profile.conf" \
                | awk '{print $3}' | tr -d '\r\n')
            ;;
        *)
            echo "ERROR: unknown key_source '$key_source' (use: system|wgcf|root|generate)" >&2
            return 1
            ;;
    esac

    if [ -z "$new_private_key" ] || [ -z "$new_address" ]; then
        echo "ERROR: failed to extract WARP keys" >&2
        return 1
    fi

    WARP_OVERRIDE_ADDRESS="$new_address"
    WARP_OVERRIDE_KEY="$new_private_key"

    # Следовать за ключами AntiZapret только при явном выборе system
    if [ "$key_source" = "system" ]; then
        WARP_KEY_SOURCE="system"
    else
        WARP_KEY_SOURCE="local"
    fi
    save_main_config
}

cli_mode_warp() {
    local key_source="${1:-}"

    if [ ! -f "$SINGBOX_TEMPLATE" ]; then
        download_file_safe "$REPO_URL/templates/config.json.template" \
            "$SINGBOX_TEMPLATE" "config.json.template" || return 1
    fi

    if ! apply_outbound_mode warp _select_warp_key "$key_source"; then
        echo "ERROR: failed to switch to WARP mode" >&2
        return 1
    fi

    echo "Mode switched to WARP"
    return 0
}

# Переключает на режим Slave.
# Аргументы: SERVER PORT PASSWORD
_set_slave_params() {
    SLAVE_SERVER="$1"
    SLAVE_PORT="$2"
    SLAVE_PASSWORD="$3"
}

cli_mode_slave() {
    local server="$1"
    local port="$2"
    local password="$3"

    if [[ "$server" == ss://* ]]; then
        if ! apply_outbound_mode slave _set_slave_from_link "$server"; then
            echo "ERROR: failed to switch to slave mode" >&2
            return 1
        fi
        echo "Mode switched to Slave ($SLAVE_SERVER:$SLAVE_PORT)"
        return 0
    fi

    if [ -z "$server" ] || [ -z "$port" ] || [ -z "$password" ]; then
        echo "Usage: warper mode slave SERVER PORT PASSWORD | 'ss://...'" >&2
        return 1
    fi

    if ! validate_port_simple "$port"; then
        echo "ERROR: invalid port: $port" >&2
        return 1
    fi

    if [[ ! "$server" =~ ^[0-9a-zA-Z._:-]+$ ]]; then
        echo "ERROR: invalid server address" >&2
        return 1
    fi

    if ! apply_outbound_mode slave _set_slave_params "$server" "$port" "$password"; then
        echo "ERROR: failed to switch to slave mode" >&2
        return 1
    fi

    echo "Mode switched to Slave ($server:$port)"
    return 0
}

# Переключает на режим WG из указанного .conf файла.
_set_wg_params() {
    parse_wg_conf "$1" && save_wg_config
}

cli_mode_wg() {
    local conf_path="$1"

    if [ -z "$conf_path" ]; then
        echo "Usage: warper mode wg /path/to/file.conf" >&2
        return 1
    fi

    if [ ! -f "$conf_path" ]; then
        echo "ERROR: file not found: $conf_path" >&2
        return 1
    fi

    if ! is_valid_wg_conf "$conf_path"; then
        echo "ERROR: not a valid WireGuard config (or it's a Cloudflare WARP file)" >&2
        return 1
    fi

    if ! apply_outbound_mode wg _set_wg_params "$conf_path"; then
        echo "ERROR: failed to switch to WG mode" >&2
        return 1
    fi

    echo "Mode switched to WG ($WG_ENDPOINT_HOST:$WG_ENDPOINT_PORT)"
    return 0
}

# ===== ГЕНЕРАЦИЯ WARP-КЛЮЧА =====

# Генерирует новый wgcf-profile.conf через wgcf.
# Используется при "warper mode warp generate".
cli_generate_warp_key() {
    mkdir -p "$WGCF_DIR"
    cd "$WGCF_DIR" || return 1

    if [ ! -f "/usr/local/bin/wgcf" ]; then
        local sys_arch
        sys_arch=$(uname -m)
        case "$sys_arch" in
            x86_64)  sys_arch="amd64" ;;
            aarch64) sys_arch="arm64" ;;
            armv7l)  sys_arch="armv7" ;;
            *) echo "ERROR: unsupported arch" >&2; return 1 ;;
        esac
        if ! wget -qO wgcf \
            "https://github.com/ViRb3/wgcf/releases/download/v2.2.22/wgcf_2.2.22_linux_${sys_arch}"; then
            echo "ERROR: failed to download wgcf" >&2
            return 1
        fi
        chmod +x wgcf
        mv wgcf /usr/local/bin/wgcf
    fi

    /usr/local/bin/wgcf register --accept-tos > /dev/null 2>&1
    /usr/local/bin/wgcf generate > /dev/null 2>&1

    if [ ! -f "wgcf-profile.conf" ]; then
        echo "ERROR: wgcf-profile.conf not generated (Cloudflare may have blocked this IP)" >&2
        return 1
    fi

    chmod 600 wgcf-profile.conf wgcf-account.toml 2>/dev/null || true
    echo "WARP key generated: $WGCF_DIR/wgcf-profile.conf"
    return 0
}

# ===== ЛОГИ =====

# Возвращает последние N строк логов sing-box.
cli_logs() {
    local lines="${1:-100}"
    if [[ ! "$lines" =~ ^[0-9]+$ ]]; then
        echo "ERROR: invalid line count" >&2
        return 1
    fi
    journalctl -u sing-box -n "$lines" --no-pager
}

# ===== КОНФИГУРАЦИЯ =====

# Читает значение из warper.conf.
# Доступные ключи: SUBNET, TUN_IP, IP_ROUTE_MODE, IP_EXPORT_TO_ANTIZAPRET, FULLVPN_WARP_RESOLVE
cli_config_get() {
    local key="$1"
    if [ -z "$key" ]; then
        echo "Usage: warper config get KEY" >&2
        return 1
    fi
    case "$key" in
        SUBNET) echo "$SUBNET" ;;
        TUN_IP) echo "$TUN_IP" ;;
        IP_ROUTE_MODE) echo "$IP_ROUTE_MODE" ;;
        IP_EXPORT_TO_ANTIZAPRET) echo "$IP_EXPORT_TO_ANTIZAPRET" ;;
        FULLVPN_WARP_RESOLVE) echo "$FULLVPN_WARP_RESOLVE" ;;
        WARP_KEY_SOURCE) echo "$WARP_KEY_SOURCE" ;;
        OUTBOUND_MODE) echo "$CURRENT_OUTBOUND_MODE" ;;
        SLAVE_SERVER) echo "$SLAVE_SERVER" ;;
        SLAVE_PORT) echo "$SLAVE_PORT" ;;
        WG_ENDPOINT_HOST) load_wg_config; echo "$WG_ENDPOINT_HOST" ;;
        WG_ENDPOINT_PORT) load_wg_config; echo "$WG_ENDPOINT_PORT" ;;
        WG_ADDRESS) load_wg_config; echo "$WG_ADDRESS" ;;
        WG_CONF_FILE) load_wg_config; echo "$WG_CONF_FILE" ;;
        OUTBOUND_SERVER) jq -r '.server // empty' "$OUTBOUND_JSON" 2>/dev/null ;;
        OUTBOUND_NAME) jq -r '.name // empty' "$OUTBOUND_JSON" 2>/dev/null ;;
        LOG_LEVEL) get_log_level ;;
        MTU) get_mtu ;;
        DNS_TRANSPORT) echo "$DNS_TRANSPORT" ;;
        *) echo "ERROR: unknown key: $key" >&2; return 1 ;;
    esac
}

# ===== СМЕНА ПОДСЕТИ =====

# Меняет fake-подсеть и пересобирает конфиг + AntiZapret routes.
cli_subnet() {
    local new_subnet="$1"

    if [ -z "$new_subnet" ]; then
        echo "Usage: warper subnet NEW_SUBNET (e.g. 10.224.0.0/16)" >&2
        return 1
    fi

    if ! validate_subnet "$new_subnet"; then
        echo "ERROR: invalid subnet format. Expected X.X.X.0/XX" >&2
        return 1
    fi

    local old_subnet="$SUBNET"
    local old_tun="$TUN_IP"
    local new_tun
    new_tun=$(calculate_tun_ip "$new_subnet")

    # Если та же подсеть - ничего не делаем
    if [ "$new_subnet" = "$old_subnet" ]; then
        echo "Subnet unchanged: $new_subnet"
        return 0
    fi

    local snap
    snap=$(mktemp -d /tmp/warper-subnet.XXXXXX) || return 1
    [ -f "$SINGBOX_CONF" ] && cp -a "$SINGBOX_CONF" "$snap/config.json"
    [ -d "${RULES_DIR:-}" ] && cp -a "$RULES_DIR" "$snap/rules"
    [ -f "$CONF_FILE" ] && cp -a "$CONF_FILE" "$snap/warper.conf"
    [ -f "$AZ_INC" ] && cp -a "$AZ_INC" "$snap/include-ips.txt"

    _cli_subnet_rollback() {
        SUBNET="$old_subnet"
        TUN_IP="$old_tun"
        [ -f "$snap/config.json" ] && { cp -a "$snap/config.json" "$SINGBOX_CONF"; chmod 600 "$SINGBOX_CONF"; }
        if [ -d "$snap/rules" ]; then
            rm -rf "$RULES_DIR"
            cp -a "$snap/rules" "$RULES_DIR"
        fi
        [ -f "$snap/warper.conf" ] && { cp -a "$snap/warper.conf" "$CONF_FILE"; chmod 600 "$CONF_FILE"; }
        [ -f "$snap/include-ips.txt" ] && cp -a "$snap/include-ips.txt" "$AZ_INC"
        rm -rf "$snap"
    }

    SUBNET="$new_subnet"
    TUN_IP="$new_tun"

    # Пересобираем конфиг
    if [ -f "${CONFIG_BUILDER:-}" ] || { [ -n "${SINGBOX_TEMPLATE:-}" ] && [ -f "$SINGBOX_TEMPLATE" ] && [ -s "$SINGBOX_TEMPLATE" ]; }; then
        if ! rebuild_config "${SINGBOX_TEMPLATE:-}" >/dev/null 2>&1; then
            _cli_subnet_rollback
            echo "ERROR: failed to rebuild config, rolled back" >&2
            return 1
        fi
    else
        sed -i "s|\"$old_subnet\"|\"$new_subnet\"|g" "$SINGBOX_CONF"
        sed -i "s|\"$old_tun\"|\"$new_tun\"|g" "$SINGBOX_CONF"
        if ! validate_singbox_config; then
            _cli_subnet_rollback
            echo "ERROR: invalid config after subnet change, rolled back" >&2
            return 1
        fi
    fi

    # Проверяем, что новая подсеть действительно попала в config.json
    if [ -f "$SINGBOX_CONF" ] && command -v jq >/dev/null 2>&1; then
        if ! jq -e --arg s "$new_subnet" --arg t "$new_tun" \
            '(.dns.servers[]? | select(.type=="fakeip") | .inet4_range == $s) and (.inbounds[]? | select(.type=="tun") | (.address | index($t) != null))' \
            "$SINGBOX_CONF" >/dev/null 2>&1; then
            _cli_subnet_rollback
            echo "ERROR: config.json did not receive new subnet $new_subnet, rolled back" >&2
            return 1
        fi
    fi

    # Обновляем include-ips и warper.conf
    if [ -f "$AZ_INC" ]; then
        sed -i "\|$old_subnet|d" "$AZ_INC" 2>/dev/null || true
        grep -qxF "$new_subnet" "$AZ_INC" 2>/dev/null || echo "$new_subnet" >> "$AZ_INC"
        normalize_include_ips "$AZ_INC"
    fi
    save_main_config

    # Обновляем маршруты AntiZapret. Запускаем "doall.sh ip" (только маршруты)
    # вместо полного "doall.sh", который намного дольше и может зависнуть
    if [ -x /root/antizapret/doall.sh ]; then
        export DEBIAN_FRONTEND=noninteractive
        export SYSTEMD_PAGER=""
        timeout 180 bash /root/antizapret/doall.sh ip </dev/null >/dev/null 2>&1 || {
            echo "WARNING: doall.sh ip exited non-zero or timed out" >&2
        }
    fi

    if systemctl is-active --quiet sing-box; then
        reset_fakeip_cache
        if ! ensure_singbox_running; then
            _cli_subnet_rollback
            reset_fakeip_cache >/dev/null 2>&1 || true
            systemctl restart sing-box >/dev/null 2>&1 || true
            echo "ERROR: sing-box failed to restart, rolled back" >&2
            return 1
        fi
        ensure_iptables_rule FORWARD -o singbox-tun
        ensure_iptables_rule FORWARD -i singbox-tun
        resync_ip_routes_if_needed
    else
        reset_fakeip_cache
    fi

    rm -rf "$snap"
    echo "Subnet changed: $old_subnet -> $new_subnet"
    return 0
}

# ===== LOG LEVEL =====

# Wrapper для set_log_level (тихий режим).
cli_loglevel() {
    local level="$1"
    if [ -z "$level" ]; then
        echo "Usage: warper loglevel debug|info|warn|error" >&2
        return 1
    fi
    if set_log_level "$level" >/dev/null 2>&1; then
        echo "Log level set to: $level"
        return 0
    else
        echo "ERROR: failed to set log level" >&2
        return 1
    fi
}

# ===== DNS ЧЕРЕЗ ТУННЕЛЬ =====

# warper dns [tcp|udp] — без аргумента печатает текущий транспорт.
cli_dns() {
    case "${1:-}" in
        "") echo "$DNS_TRANSPORT" ;;
        tcp|udp)
            if set_dns_transport "$1" >/dev/null 2>&1; then
                echo "DNS transport set to: $1"
            else
                echo "ERROR: failed to set DNS transport" >&2
                return 1
            fi
            ;;
        *) echo "Usage: warper dns [tcp|udp]" >&2; return 1 ;;
    esac
}

# ===== MTU =====

cli_mtu() {
    local mtu="$1"
    if [ -z "$mtu" ]; then
        echo "Usage: warper mtu 1280-1500" >&2
        return 1
    fi
    if set_mtu "$mtu" >/dev/null 2>&1; then
        echo "MTU set to: $mtu"
        return 0
    else
        echo "ERROR: failed to set MTU" >&2
        return 1
    fi
}

# ===== АВТОПАТЧ =====

cli_autopatch() {
    local action="$1"
    case "$action" in
        on|enable)
            systemctl enable warper-autopatch >/dev/null 2>&1
            echo "Autopatch enabled"
            ;;
        off|disable)
            systemctl disable warper-autopatch >/dev/null 2>&1
            echo "Autopatch disabled"
            ;;
        *)
            echo "Usage: warper autopatch on|off" >&2
            return 1
            ;;
    esac
}

# ===== FULLVPN WARP-РЕЗОЛВИНГ =====

cli_fullvpn() {
    local action="$1"
    case "$action" in
        on|enable)
            if patch_kresd_fullvpn; then
                FULLVPN_WARP_RESOLVE="y"
                save_main_config
                echo "FullVPN WARP resolve enabled"
                return 0
            else
                echo "ERROR: failed to patch kresd@2" >&2
                return 1
            fi
            ;;
        off|disable)
            unpatch_kresd_fullvpn
            FULLVPN_WARP_RESOLVE="n"
            save_main_config
            echo "FullVPN WARP resolve disabled"
            ;;
        *)
            echo "Usage: warper fullvpn on|off" >&2
            return 1
            ;;
    esac
}

# ===== РЕЖИМ IP-МАРШРУТОВ =====

cli_iproutemode() {
    local mode="$1"
    case "$mode" in
        antizapret|all_vpn|all)
            IP_ROUTE_MODE="$mode"
            save_main_config
            if [ "$(count_ip_ranges)" -gt 0 ] && is_warper_active; then
                sync_ip_ranges >/dev/null 2>&1 || true
            fi
            echo "IP route mode: $mode"
            ;;
        *)
            echo "Usage: warper iproutemode antizapret|all_vpn|all" >&2
            return 1
            ;;
    esac
}

# ===== ЭКСПОРТ В АНТИЗАПРЕТ =====

cli_ipexport() {
    local action="$1"
    case "$action" in
        on|y|yes)
            IP_EXPORT_TO_ANTIZAPRET="y"
            save_main_config
            sync_ip_ranges_to_antizapret >/dev/null 2>&1 || true
            echo "IP export to AntiZapret: enabled"
            ;;
        off|n|no)
            IP_EXPORT_TO_ANTIZAPRET="n"
            save_main_config
            sync_ip_ranges_to_antizapret >/dev/null 2>&1 || true
            echo "IP export to AntiZapret: disabled"
            ;;
        *)
            echo "Usage: warper ipexport on|off" >&2
            return 1
            ;;
    esac
}

# ===== СПИСОК WARP-КЛЮЧЕЙ =====

# Возвращает доступные источники WARP-ключей в формате:
# source|path|address|is_current
cli_warpkey_list() {
    local cur_pk=""
    if command -v jq >/dev/null 2>&1 && [ -f "$SINGBOX_CONF" ]; then
        cur_pk=$(jq -r '.endpoints[] | select(.tag=="warp") | .private_key // empty' \
            "$SINGBOX_CONF" 2>/dev/null || true)
    fi

    # Системный warp.conf
    if [ -f "$WARP_SYSTEM_CONF" ] && \
       grep -q 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=' "$WARP_SYSTEM_CONF" 2>/dev/null; then
        local pk addr is_cur="0"
        pk=$(grep -m 1 '^PrivateKey' "$WARP_SYSTEM_CONF" | awk -F'= ' '{print $2}' | tr -d ' \r\n')
        addr=$(grep -m 1 '^Address' "$WARP_SYSTEM_CONF" | awk -F'= ' '{print $2}' | tr -d ' \r\n')
        [ "$pk" = "$cur_pk" ] && is_cur="1"
        echo "system|$WARP_SYSTEM_CONF|${addr:-n/a}|$is_cur"
    fi

    # Локальный wgcf
    if [ -f "$WGCF_DIR/wgcf-profile.conf" ] && \
       grep -q 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=' "$WGCF_DIR/wgcf-profile.conf" 2>/dev/null; then
        local pk addr is_cur="0"
        pk=$(grep -m 1 '^PrivateKey = ' "$WGCF_DIR/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
        addr=$(grep -m 1 '^Address = ' "$WGCF_DIR/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
        [ "$pk" = "$cur_pk" ] && is_cur="1"
        echo "wgcf|$WGCF_DIR/wgcf-profile.conf|${addr:-n/a}|$is_cur"
    fi

    # /root/wgcf-profile.conf
    if [ -f "/root/wgcf-profile.conf" ] && \
       grep -q 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=' "/root/wgcf-profile.conf" 2>/dev/null; then
        local pk addr is_cur="0"
        pk=$(grep -m 1 '^PrivateKey = ' "/root/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
        addr=$(grep -m 1 '^Address = ' "/root/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
        [ "$pk" = "$cur_pk" ] && is_cur="1"
        echo "root|/root/wgcf-profile.conf|${addr:-n/a}|$is_cur"
    fi
}

# ===== СПИСОК WG-КОНФИГОВ =====

# Возвращает список валидных WG-конфигов в формате:
# path|endpoint
cli_wg_list() {
    local file ep
    for dir in /root /root/warper; do
        if [ -d "$dir" ]; then
            while IFS= read -r -d '' file; do
                if is_valid_wg_conf "$file"; then
                    ep=$(grep -m 1 '^Endpoint' "$file" 2>/dev/null \
                        | awk -F'= ' '{print $2}' | tr -d ' \r\n')
                    echo "$file|${ep:-?}"
                fi
            done < <(find "$dir" -maxdepth 1 -name '*.conf' -print0 2>/dev/null)
        fi
    done
}

# ===== СТАТУС В JSON =====

# Возвращает полный статус WARPER в JSON.
# Используется веб-панелью для отрисовки dashboard.
cli_status_json() {
    if ! command -v jq >/dev/null 2>&1; then
        echo "ERROR: jq required for JSON output" >&2
        return 1
    fi

    load_config
    load_slave_config
    load_wg_config

    local sb_run="false" sb_en="false" kr_patched="false" dom_synced="false"
    local az_present="false" ap_en="false" sub_conflict="false"
    local az_warp_en="false" vpn_warp_en="false" warp_rules="false"
    local fullvpn_patched="false" ip_synced="false"

    systemctl is-active --quiet sing-box && sb_run="true"
    systemctl is-enabled --quiet sing-box 2>/dev/null && sb_en="true"
    kresd_patched && kr_patched="true"
    domains_in_sync_cached && dom_synced="true"
    grep -qF "$SUBNET" "$AZ_INC" 2>/dev/null && az_present="true"
    systemctl is-enabled --quiet warper-autopatch 2>/dev/null && ap_en="true"
    subnet_conflicts "$SUBNET" && sub_conflict="true"
    check_antizapret_warp && az_warp_en="true"
    check_vpn_warp && vpn_warp_en="true"
    local az_warp_mode_v vpn_warp_mode_v
    az_warp_mode_v=$(az_warp_mode ANTIZAPRET_WARP)
    vpn_warp_mode_v=$(az_warp_mode VPN_WARP)
    needs_down_sh && warp_rules="true"
    kresd_fullvpn_patched && fullvpn_patched="true"
    ip_ranges_in_sync && ip_synced="true"

    local log_level mtu warp_key_src
    log_level=$(get_log_level)
    mtu=$(get_mtu)
    warp_key_src=$(get_current_warp_key_source)

    local ip_count route_count
    ip_count=$(count_ip_ranges)
    route_count=$(count_tun_routes)

    local remote_ver update_avail="false"
    remote_ver=$(get_remote_version)
    if version_gt "$remote_ver" "$LOCAL_VER"; then
        update_avail="true"
    fi
    # Обновление старым обновлятором не завершено — панель предложит повторить
    update_incomplete && update_avail="true"

    jq -n \
        --arg version "$LOCAL_VER" \
        --arg remote_version "$remote_ver" \
        --argjson update_available "$update_avail" \
        --argjson antizapret_warp "$az_warp_en" \
        --arg antizapret_warp_mode "$az_warp_mode_v" \
        --argjson vpn_warp "$vpn_warp_en" \
        --arg vpn_warp_mode "$vpn_warp_mode_v" \
        --argjson warp_rules_active "$warp_rules" \
        --arg outbound_mode "$CURRENT_OUTBOUND_MODE" \
        --arg slave_server "$SLAVE_SERVER" \
        --arg slave_port "$SLAVE_PORT" \
        --arg slave_password "$SLAVE_PASSWORD" \
        --arg wg_endpoint_host "$WG_ENDPOINT_HOST" \
        --arg wg_endpoint_port "$WG_ENDPOINT_PORT" \
        --arg wg_address "$WG_ADDRESS" \
        --arg wg_conf_file "$WG_CONF_FILE" \
        --arg outbound_label "$(outbound_mode_label)" \
        --argjson outbound "$(outbound_summary_json)" \
        --argjson exits "$(exits_summary_json)" \
        --argjson singbox_running "$sb_run" \
        --argjson singbox_enabled "$sb_en" \
        --arg log_level "$log_level" \
        --argjson mtu "$mtu" \
        --arg dns_transport "$DNS_TRANSPORT" \
        --argjson kresd_patched "$kr_patched" \
        --argjson fullvpn_patched "$fullvpn_patched" \
        --arg fullvpn_warp_resolve "$FULLVPN_WARP_RESOLVE" \
        --argjson domains_synced "$dom_synced" \
        --arg fake_subnet "$SUBNET" \
        --argjson subnet_in_az "$az_present" \
        --argjson autopatch_enabled "$ap_en" \
        --argjson subnet_conflict "$sub_conflict" \
        --arg warp_keys_source "$warp_key_src" \
        --argjson ip_ranges_count "$ip_count" \
        --argjson ip_routes_count "$route_count" \
        --argjson ip_ranges_synced "$ip_synced" \
        --arg ip_route_mode "$IP_ROUTE_MODE" \
        --arg ip_export_to_az "$IP_EXPORT_TO_ANTIZAPRET" \
        --arg traffic_today "$(traffic_today_summary 2>/dev/null || echo '')" \
        '{
            version: $version,
            remote_version: $remote_version,
            update_available: $update_available,
            antizapret_warp: $antizapret_warp,
            antizapret_warp_mode: $antizapret_warp_mode,
            vpn_warp: $vpn_warp,
            vpn_warp_mode: $vpn_warp_mode,
            warp_rules_active: $warp_rules_active,
            outbound_mode: $outbound_mode,
            slave: {
                server: $slave_server,
                port: $slave_port,
                password: $slave_password
            },
            wg: {
                endpoint_host: $wg_endpoint_host,
                endpoint_port: $wg_endpoint_port,
                address: $wg_address,
                conf_file: $wg_conf_file
            },
            outbound_label: $outbound_label,
            outbound: $outbound,
            exits: $exits,
            singbox: {
                running: $singbox_running,
                enabled: $singbox_enabled,
                log_level: $log_level,
                mtu: $mtu,
                dns_transport: $dns_transport
            },
            kresd: {
                patched: $kresd_patched,
                fullvpn_patched: $fullvpn_patched
            },
            fullvpn_warp_resolve: $fullvpn_warp_resolve,
            domains: {
                synced: $domains_synced
            },
            subnet: {
                fake: $fake_subnet,
                in_antizapret: $subnet_in_az,
                conflict: $subnet_conflict
            },
            autopatch_enabled: $autopatch_enabled,
            warp_keys_source: $warp_keys_source,
            ip_ranges: {
                count: $ip_ranges_count,
                routes_count: $ip_routes_count,
                synced: $ip_ranges_synced,
                mode: $ip_route_mode,
                export_to_antizapret: $ip_export_to_az
            },
            "traffic_today": $traffic_today
        }'
}

# ===== СПИСКИ ДОМЕНОВ И IP =====

# Выводит все домены в формате: name|type|enabled
# type: user|gemini|chatgpt
cli_domains_list() {
    if [ ! -f "$MASTER_FILE" ]; then
        return 0
    fi

    local in_gemini=0 in_chatgpt=0
    local has_gemini=0 has_chatgpt=0

    has_list_block "gemini" && has_gemini=1
    has_list_block "chatgpt" && has_chatgpt=1

    while IFS= read -r line; do
        line=$(echo "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

        if [[ "$line" == "# --- GEMINI ---" ]]; then in_gemini=1; continue; fi
        if [[ "$line" == "# --- END GEMINI ---" ]]; then in_gemini=0; continue; fi
        if [[ "$line" == "# --- CHATGPT ---" ]]; then in_chatgpt=1; continue; fi
        if [[ "$line" == "# --- END CHATGPT ---" ]]; then in_chatgpt=0; continue; fi

        [ -z "$line" ] && continue
        [[ "$line" == \#* ]] && continue

        if [ "$in_gemini" = "1" ]; then
            echo "$line|gemini|$has_gemini"
        elif [ "$in_chatgpt" = "1" ]; then
            echo "$line|chatgpt|$has_chatgpt"
        else
            echo "$line|user|1"
        fi
    done < "$MASTER_FILE"
}

# ===== РЕДАКТИРОВАНИЕ ip-ranges.txt =====

# Возвращает содержимое ip-ranges.txt без стандартной шапки-инструкции.
# Пользовательские комментарии и пустые строки сохраняются.
# Распознаёт оба варианта шапки (полный с «Управление IP-подсетями» и краткий
# с «После изменения файла выполните: warper ipsync»); если маркера шапки нет,
# отдаёт файл целиком, чтобы пользователь никогда не получил пустой редактор.
cli_ip_ranges_content() {
    if [ ! -f "$IP_RANGES_FILE" ]; then
        return 0
    fi

    local marker_re=""
    if grep -q 'Управление IP-подсетями' "$IP_RANGES_FILE" 2>/dev/null; then
        marker_re='Управление IP-подсетями'
    elif grep -q 'После изменения файла выполните: warper ipsync' "$IP_RANGES_FILE" 2>/dev/null; then
        marker_re='После изменения файла выполните: warper ipsync'
    else
        cat "$IP_RANGES_FILE"
        return 0
    fi

    awk -v pat="$marker_re" '
    BEGIN { found_end = 0; skip_next_blank = 0 }
    {
        if (!found_end) {
            if ($0 ~ pat) {
                found_end = 1
                skip_next_blank = 1
            }
            next
        }
        # Пропускаем одну пустую строку сразу после маркера шапки
        if (skip_next_blank) {
            skip_next_blank = 0
            if ($0 ~ /^[[:space:]]*$/) {
                next
            }
        }
        print
    }
    ' "$IP_RANGES_FILE"
}

# Заменяет содержимое ip-ranges.txt на переданные строки и синкает.
# Сохраняет пользовательские комментарии (#...) и пустые строки.
# Принимает строки из stdin.
cli_ip_ranges_save() {
    local tmp
    tmp=$(mktemp)

    # Стандартная шапка - должна точно совпадать с тем что ожидает cli_ip_ranges_content
    cat << 'IPEOF' > "$tmp"
# Добавление IPv4-адресов для маршрутизации через Warper (Sing-box tun)
#
# Формат записи: A.B.C.D/M
# Примеры: 5.255.255.242/32  66.22.192.0/18  104.24.0.0/14
#
# Строки начинающиеся с # - комментарии, не обрабатываются.
# После изменения файла выполните: warper ipsync
# Или в меню: Управление IP-подсетями → Синхронизировать

IPEOF

    local invalid_count=0
    local valid_count=0
    local raw_line stripped

    while IFS= read -r raw_line || [ -n "$raw_line" ]; do
        raw_line="${raw_line%$'\r'}"
        stripped="${raw_line#"${raw_line%%[![:space:]]*}"}"
        stripped="${stripped%"${stripped##*[![:space:]]}"}"

        # Пустая строка - сохраняем
        if [ -z "$stripped" ]; then
            echo "" >> "$tmp"
            continue
        fi

        # Комментарий - сохраняем как есть
        if [[ "$stripped" == \#* ]]; then
            echo "$raw_line" >> "$tmp"
            continue
        fi

        # CIDR с необязательной аннотацией авторезолва: "1.2.3.4/32 #домен"
        local cidr note=""
        cidr="${stripped%%#*}"
        if [ "$cidr" != "$stripped" ]; then
            note=" #${stripped#*#}"
        fi
        cidr="${cidr//[[:space:]]/}"
        if [[ "$cidr" != */* ]]; then
            cidr="${cidr}/32"
        fi

        if validate_cidr "$cidr" >/dev/null 2>&1; then
            echo "${cidr}${note}" >> "$tmp"
            valid_count=$((valid_count + 1))
        else
            invalid_count=$((invalid_count + 1))
            rm -f "$tmp"
            echo "ERROR: invalid CIDR: $stripped" >&2
            return 1
        fi
    done

    mv "$tmp" "$IP_RANGES_FILE"
    chmod 644 "$IP_RANGES_FILE"

    if is_warper_active; then
        sync_ip_ranges >/dev/null 2>&1 || true
    fi

    echo "Saved $valid_count CIDR entries"
    return 0
}


# ===== СБРОС ПАРОЛЯ ВЕБ-ПАНЕЛИ =====

# Сбрасывает учётные данные веб-панели.
# Использование:
#   warper webpass                          # интерактивно
#   warper webpass USERNAME PASSWORD        # неинтерактивно
#   warper webpass --reset                  # сброс к admin/admin
#   warper webpass --unblock                # сбросить блокировки IP
cli_webpass() {
    local web_dir="/root/warper/web"
    local users_file="$web_dir/data/users.json"
    local venv_python="$web_dir/venv/bin/python3"

    if [ ! -d "$web_dir" ]; then
        echo -e "${RED}Веб-панель не установлена ($web_dir не найден)${NC}" >&2
        return 1
    fi

    if [ ! -x "$venv_python" ]; then
        echo -e "${RED}Python venv не найден: $venv_python${NC}" >&2
        return 1
    fi

    # ===== Режим: только разблокировка IP =====
    if [ "${1:-}" = "--unblock" ]; then
        echo -e "${YELLOW}Сброс всех блокировок IP...${NC}"
        rm -f "$web_dir/data/blocks.json"
        if systemctl is-active --quiet warper-web 2>/dev/null; then
            systemctl restart warper-web
            sleep 1
        fi
        echo -e "${GREEN}Готово. Все IP разблокированы.${NC}"
        return 0
    fi

    # ===== Режим полного сброса =====
    if [ "${1:-}" = "--reset" ]; then
        echo -e "${YELLOW}Сброс учётных данных и SECRET_KEY...${NC}"
        rm -f "$users_file"
        rm -f "$web_dir/data/secret.key"
        rm -f "$web_dir/data/.init.lock"
        rm -f "$web_dir/data/blocks.json"

        # Генерируем случайный безопасный пароль (12 символов, base64-like)
        local generated_pass
        generated_pass=$(openssl rand -base64 16 | tr -d '=+/' | cut -c1-12)
        if [ -z "$generated_pass" ] || [ ${#generated_pass} -lt 10 ]; then
            # Резерв: если openssl недоступен или дал слишком короткий результат
            generated_pass=$(head -c 32 /dev/urandom | base64 | tr -d '=+/' | cut -c1-12)
        fi

        echo -e "${CYAN}Создание пользователя admin со случайным паролем...${NC}"
        mkdir -p "$web_dir/data"
        chmod 700 "$web_dir/data"

        NEW_USER="admin" NEW_PASS="$generated_pass" "$venv_python" - <<'PYEOF'
import json
import os
import secrets
import sys
from datetime import datetime
from pathlib import Path

try:
    from flask_bcrypt import Bcrypt
    from flask import Flask
except ImportError as e:
    print(f"ERROR: {e}", file=sys.stderr)
    sys.exit(2)

username = os.environ.get("NEW_USER", "admin")
password = os.environ.get("NEW_PASS", "")

if not password:
    print("ERROR: empty password", file=sys.stderr)
    sys.exit(1)

app = Flask(__name__)
bcrypt = Bcrypt(app)

data_dir = Path("/root/warper/web/data")
users_file = data_dir / "users.json"
secret_file = data_dir / "secret.key"

data_dir.mkdir(mode=0o700, exist_ok=True)

password_hash = bcrypt.generate_password_hash(password).decode("utf-8")

users = {
    username: {
        "password_hash": password_hash,
        "created_at": datetime.now().isoformat(timespec="seconds"),
        "last_login": None,
    }
}

tmp = users_file.with_suffix(".tmp")
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(users, f, indent=2, ensure_ascii=False)
os.chmod(tmp, 0o600)
tmp.replace(users_file)
os.chmod(users_file, 0o600)

new_secret = secrets.token_hex(32)
secret_file.write_text(new_secret + "\n", encoding="utf-8")
os.chmod(secret_file, 0o600)

print("OK")
PYEOF

        local rc=$?
        if [ "$rc" -ne 0 ]; then
            echo -e "${RED}Ошибка создания пользователя${NC}" >&2
            return 1
        fi

        if systemctl is-active --quiet warper-web 2>/dev/null; then
            echo -e "${CYAN}Перезапуск warper-web...${NC}"
            systemctl restart warper-web
            sleep 2
        fi

        echo ""
        echo -e "${GREEN}═══════════════════════════════════════════════${NC}"
        echo -e "${GREEN} ✓ Учётные данные сброшены${NC}"
        echo -e "${GREEN}═══════════════════════════════════════════════${NC}"
        echo -e "   Логин:  ${CYAN}admin${NC}"
        echo -e "   Пароль: ${CYAN}${generated_pass}${NC}"
        echo -e "${GREEN}═══════════════════════════════════════════════${NC}"
        echo -e "${YELLOW}⚠ Сохраните пароль! После закрытия терминала его${NC}"
        echo -e "${YELLOW}  будет невозможно восстановить.${NC}"
        echo -e "${YELLOW}  Смените на свой через: warper webpass${NC}"
        return 0
    fi

    # ===== Получаем логин и пароль =====
    local new_user="${1:-}"
    local new_pass="${2:-}"

    # Интерактивный режим: спрашиваем логин
    if [ -z "$new_user" ]; then
        echo -e "${CYAN}Смена учётных данных веб-панели WARPER${NC}"
        echo ""
        read -r -p "Новый логин [admin]: " new_user
        new_user="${new_user:-admin}"
    fi

    # Валидация логина
    if ! [[ "$new_user" =~ ^[A-Za-z0-9_-]{3,32}$ ]]; then
        echo -e "${RED}Логин должен быть 3-32 символа: латиница, цифры, _ или -${NC}" >&2
        return 1
    fi

    # Интерактивный режим: спрашиваем пароль
    if [ -z "$new_pass" ]; then
        while true; do
            read -r -s -p "Новый пароль (мин. 6 симв.): " new_pass
            echo ""
            if [ ${#new_pass} -lt 6 ]; then
                echo -e "${RED}Пароль слишком короткий${NC}"
                continue
            fi
            read -r -s -p "Подтвердите пароль: " confirm
            echo ""
            if [ "$new_pass" != "$confirm" ]; then
                echo -e "${RED}Пароли не совпадают${NC}"
                continue
            fi
            break
        done
    fi

    # Валидация пароля
    if [ ${#new_pass} -lt 6 ]; then
        echo -e "${RED}Пароль должен быть минимум 6 символов${NC}" >&2
        return 1
    fi

    if [ ${#new_pass} -gt 256 ]; then
        echo -e "${RED}Пароль слишком длинный (максимум 256)${NC}" >&2
        return 1
    fi

    # ===== Сохранение через Python =====
    mkdir -p "$web_dir/data"
    chmod 700 "$web_dir/data"

    # Передаём пароль через переменную окружения, чтобы не подставлять в код напрямую
    # (защита от shell-инъекций при пароле с кавычками/спецсимволами)
    NEW_USER="$new_user" NEW_PASS="$new_pass" "$venv_python" - <<'PYEOF'
import json
import os
import secrets
import sys
from datetime import datetime
from pathlib import Path

try:
    from flask_bcrypt import Bcrypt
    from flask import Flask
except ImportError as e:
    print(f"ERROR: {e}", file=sys.stderr)
    sys.exit(2)

username = os.environ.get("NEW_USER", "")
password = os.environ.get("NEW_PASS", "")

if not username or not password:
    print("ERROR: empty credentials", file=sys.stderr)
    sys.exit(1)

app = Flask(__name__)
bcrypt = Bcrypt(app)

data_dir = Path("/root/warper/web/data")
users_file = data_dir / "users.json"
secret_file = data_dir / "secret.key"
blocks_file = data_dir / "blocks.json"

data_dir.mkdir(mode=0o700, exist_ok=True)

# Хешируем пароль
password_hash = bcrypt.generate_password_hash(password).decode("utf-8")

# Записываем нового пользователя (старая БД полностью заменяется)
users = {
    username: {
        "password_hash": password_hash,
        "created_at": datetime.now().isoformat(timespec="seconds"),
        "last_login": None,
    }
}

tmp = users_file.with_suffix(".tmp")
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(users, f, indent=2, ensure_ascii=False)
os.chmod(tmp, 0o600)
tmp.replace(users_file)
os.chmod(users_file, 0o600)

# Ротируем SECRET_KEY чтобы инвалидировать все активные сессии
new_secret = secrets.token_hex(32)
secret_file.write_text(new_secret + "\n", encoding="utf-8")
os.chmod(secret_file, 0o600)

# Сбрасываем блокировки (на всякий случай)
if blocks_file.exists():
    blocks_file.unlink()

print("OK")
PYEOF

    local rc=$?
    if [ "$rc" -ne 0 ]; then
        echo -e "${RED}Не удалось сохранить учётные данные${NC}" >&2
        return 1
    fi

    echo ""
    echo -e "${GREEN}✓ Учётные данные обновлены${NC}"
    echo -e "  Логин:  ${CYAN}$new_user${NC}"
    echo -e "  Пароль: ${CYAN}[скрыт]${NC}"

    # Перезапускаем сервис чтобы подхватить новый SECRET_KEY и сбросить старые сессии
    if systemctl is-active --quiet warper-web 2>/dev/null; then
        echo ""
        echo -e "${YELLOW}Перезапуск warper-web (сбросит активные сессии)...${NC}"
        systemctl restart warper-web
        sleep 2
        echo -e "${GREEN}Готово. Войдите в веб-панель с новыми данными.${NC}"
    fi

    return 0
}

# ===== ОБНОВЛЕНИЕ ВЕБ-ПАНЕЛИ =====

# Обновляет файлы веб-панели с GitHub.
# Сохраняет .env, data/ (пользователи, секреты), venv.
# Обновляет: Python-код (app.py, auth.py, warper_api.py),
# шаблоны (templates/), статику (static/).
# При необходимости перезапускает сервис.
# Скачивает файлы из web/files.txt в КАТАЛОГ по raw-ссылкам — тем же путём,
# что и остальное обновление. git clone с github.com проходит не везде.
#   _fetch_web_files RAW_BASE КАТАЛОГ
_fetch_web_files() {
    local base="$1" dest="$2" path
    mkdir -p "$dest"
    if ! curl -fsSL --retry 4 --retry-delay 3 --connect-timeout 15 "$base/web/files.txt?t=$(date +%s)" \
        -o "$dest/files.txt"; then
        echo -e "${RED}Не удалось скачать список файлов панели: $base/web/files.txt${NC}" >&2
        return 1
    fi
    while IFS= read -r path; do
        [ -z "$path" ] || [[ "$path" == \#* ]] && continue
        mkdir -p "$dest/$(dirname "$path")"
        if ! curl -fsSL --retry 4 --retry-delay 3 --connect-timeout 15 "$base/$path?t=$(date +%s)" \
            -o "$dest/$path"; then
            echo -e "${RED}Не удалось скачать $path${NC}" >&2
            return 1
        fi
    done < "$dest/files.txt"
}

cli_web_update() {
    local web_dir="/root/warper/web"

    if [ ! -d "$web_dir" ]; then
        echo -e "${RED}Веб-панель не установлена${NC}" >&2
        return 1
    fi

    echo -e "${CYAN}Обновление веб-панели WARPER...${NC}"

    local tmp_dir
    tmp_dir=$(mktemp -d /tmp/warper-web-update.XXXXXX)
    cd "$tmp_dir" || return 1

    echo -e "${CYAN}Скачивание с GitHub (ветка $(basename "$REPO_URL"))...${NC}"
    if ! _fetch_web_files "$REPO_URL" "$tmp_dir/repo"; then
        cd / && rm -rf "$tmp_dir"
        return 1
    fi

    if [ ! -d "repo/web" ]; then
        echo -e "${RED}В репозитории нет папки web/${NC}" >&2
        rm -rf "$tmp_dir"
        return 1
    fi

    # Бэкап критичных файлов которые НЕ должны быть перезаписаны
    local backup_dir="$tmp_dir/backup"
    mkdir -p "$backup_dir"
    [ -f "$web_dir/.env" ] && cp "$web_dir/.env" "$backup_dir/.env"
    [ -d "$web_dir/data" ] && cp -a "$web_dir/data" "$backup_dir/data"

    # Список файлов которые нужно обновить
    echo -e "${CYAN}Обновление Python-кода...${NC}"
    for f in app.py auth.py web_api.py requirements.txt; do
        if [ -f "repo/web/$f" ]; then
            cp "repo/web/$f" "$web_dir/$f"
            echo -e "  ✓ $f"
        fi
    done

    echo -e "${CYAN}Обновление шаблонов...${NC}"
    if [ -d "repo/web/templates" ]; then
        # Удаляем старые шаблоны (на случай если что-то переименовано)
        rm -rf "$web_dir/templates"
        cp -r "repo/web/templates" "$web_dir/templates"
        echo -e "  ✓ templates/"
    fi

    echo -e "${CYAN}Обновление статики...${NC}"
    if [ -d "repo/web/static" ]; then
        # Удаляем старую статику
        rm -rf "$web_dir/static"
        cp -r "repo/web/static" "$web_dir/static"
        echo -e "  ✓ static/"
    fi

    echo -e "${CYAN}Обновление Python API (source-only)...${NC}"
    if [ -d "repo/py/warper_api" ]; then
        mkdir -p "$WARPER_DIR/py/warper_api"
        cp -r "repo/py/warper_api/." "$WARPER_DIR/py/warper_api/"
        echo -e "  ✓ py/warper_api/"
    fi
    if [ -f "repo/py/setup.py" ]; then
        mkdir -p "$WARPER_DIR/py"
        cp "repo/py/setup.py" "$WARPER_DIR/py/setup.py"
        echo -e "  ✓ py/setup.py"
    fi

    # Восстанавливаем критичные файлы
    [ -f "$backup_dir/.env" ] && cp "$backup_dir/.env" "$web_dir/.env" && chmod 600 "$web_dir/.env"
    if [ -d "$backup_dir/data" ]; then
        rm -rf "$web_dir/data"
        cp -a "$backup_dir/data" "$web_dir/data"
        chmod 700 "$web_dir/data"
    fi

    # Также обновляем cli.sh и web-menu.sh если есть
    if [ -f "repo/lib/cli.sh" ]; then
        cp "repo/lib/cli.sh" "$WARPER_DIR/lib/cli.sh"
        echo -e "  ✓ lib/cli.sh"
    fi
    if [ -f "repo/menus/web-menu.sh" ]; then
        cp "repo/menus/web-menu.sh" "$WARPER_DIR/menus/web-menu.sh"
        echo -e "  ✓ menus/web-menu.sh"
    fi

    # Обновляем Python-зависимости (вдруг добавились новые)
    echo -e "${CYAN}Обновление Python-зависимостей...${NC}"
    if [ -x "$web_dir/venv/bin/pip" ]; then
        "$web_dir/venv/bin/pip" install --quiet --upgrade pip 2>/dev/null
        "$web_dir/venv/bin/pip" install --quiet -r "$web_dir/requirements.txt" 2>/dev/null
        echo -e "  ✓ pip пакеты"
    fi

    # Очистка
    cd /
    rm -rf "$tmp_dir"

    # Перезапуск сервиса (с небольшой задержкой чтобы родитель успел вернуть ответ)
    if systemctl is-active --quiet warper-web 2>/dev/null; then
        echo -e "${CYAN}Планируется перезапуск сервиса warper-web через 3 сек...${NC}"
        # Запускаем перезапуск в фоне с задержкой, чтобы текущий запрос успел завершиться
        (sleep 3 && systemctl restart warper-web) >/dev/null 2>&1 &
        echo -e "${GREEN}✓ Перезапуск запланирован${NC}"
    fi

    echo ""
    echo -e "${GREEN}✓ Веб-панель обновлена${NC}"
    return 0
}

# ===== УПРАВЛЕНИЕ HTTPS ВЕБ-ПАНЕЛИ =====

cli_web_https() {
    local web_dir="/root/warper/web"

    # В режиме без nginx TLS держит сам gunicorn — управлять vhost нечем
    if grep -qx "WEB_MODE=standalone" "$web_dir/.env" 2>/dev/null; then
        if [ "${1:-status}" = "status" ]; then
            if grep -q -- "--certfile" /etc/systemd/system/warper-web.service 2>/dev/null; then
                echo "https (standalone, gunicorn TLS)"
            else
                echo "http (standalone)"
            fi
            return 0
        fi
        echo "ERROR: панель установлена без nginx — сертификатом управляет gunicorn." >&2
        echo "Переустановите панель или правьте --certfile/--keyfile в warper-web.service" >&2
        return 1
    fi

    local nginx_conf="/etc/nginx/sites-available/warper-web"
    local nginx_link="/etc/nginx/sites-enabled/warper-web"
    local ssl_dir="/etc/nginx/ssl"
    local action="${1:-status}"

    if [ ! -f "$nginx_conf" ]; then
        echo "ERROR: nginx-конфиг не найден" >&2
        return 1
    fi

    # Определяем текущие порты
    local ext_port=""
    ext_port=$(awk '/^[[:space:]]*listen[[:space:]]+[0-9]+[[:space:]]+ssl/ {
        for(i=1; i<=NF; i++) if($i ~ /^[0-9]+$/) { print $i; exit }
    }' "$nginx_conf")
    if [ -z "$ext_port" ]; then
        ext_port=$(awk '/^[[:space:]]*listen[[:space:]]+[0-9]+/ {
            for(i=1; i<=NF; i++) if($i ~ /^[0-9]+$/ && $i != "80") { print $i; exit }
        }' "$nginx_conf")
    fi
    [ -z "$ext_port" ] && ext_port="6060"

    local backend_port=""
    backend_port=$(grep -oP 'proxy_pass\s+http://127\.0\.0\.1:\K\d+' "$nginx_conf" | head -1)
    [ -z "$backend_port" ] && backend_port="16060"

    case "$action" in

        # ===== Статус =====
        status)
            local mode="http"
            local domain=""
            local cert_file=""
            local cert_expiry=""
            local cert_issuer=""

            if grep -q "ssl_certificate" "$nginx_conf" 2>/dev/null; then
                cert_file=$(grep -oP 'ssl_certificate\s+\K[^;]+' "$nginx_conf" | head -1)

                if grep -q "letsencrypt" <<< "$cert_file"; then
                    mode="letsencrypt"
                    domain=$(echo "$cert_file" | grep -oP 'live/\K[^/]+')
                elif grep -q "warper-web" <<< "$cert_file"; then
                    mode="selfsigned"
                fi

                # Дата истечения
                if [ -f "$cert_file" ]; then
                    cert_expiry=$(openssl x509 -enddate -noout -in "$cert_file" 2>/dev/null \
                        | sed 's/notAfter=//')
                    cert_issuer=$(openssl x509 -issuer -noout -in "$cert_file" 2>/dev/null \
                        | sed 's/issuer=//')
                fi
            fi

            echo "mode=$mode"
            echo "port=$ext_port"
            echo "domain=$domain"
            echo "cert_file=$cert_file"
            echo "cert_expiry=$cert_expiry"
            echo "cert_issuer=$cert_issuer"
            ;;

        # ===== Включить самоподписанный =====
        enable-selfsigned)
            echo "Включение HTTPS (самоподписанный сертификат)..."

            mkdir -p "$ssl_dir"
            if [ ! -f "$ssl_dir/warper-web.crt" ] || [ "${2:-}" = "--force" ]; then
                echo "Генерация сертификата..."
                openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
                    -keyout "$ssl_dir/warper-web.key" \
                    -out "$ssl_dir/warper-web.crt" \
                    -subj "/CN=warper-web" 2>/dev/null
                echo "✓ Сертификат сгенерирован"
            fi

            # Бэкап
            cp -a "$nginx_conf" "${nginx_conf}.bak"

            cat > "$nginx_conf" <<SSLEOF
server {
    listen $ext_port ssl http2 default_server;
    server_name _;

    ssl_certificate $ssl_dir/warper-web.crt;
    ssl_certificate_key $ssl_dir/warper-web.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "same-origin" always;

    client_max_body_size 2M;
    access_log /var/log/nginx/warper-web.access.log;
    error_log /var/log/nginx/warper-web.error.log;

    location / {
        proxy_pass http://127.0.0.1:$backend_port;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
        proxy_buffering off;
        proxy_cache off;
        chunked_transfer_encoding on;
    }
}
SSLEOF

            if nginx -t >/dev/null 2>&1; then
                systemctl reload nginx
                rm -f "${nginx_conf}.bak"
                echo "✓ HTTPS (самоподписанный) включён на порту $ext_port"
            else
                echo "ERROR: невалидный конфиг, откат" >&2
                mv "${nginx_conf}.bak" "$nginx_conf"
                nginx -t >/dev/null 2>&1 && systemctl reload nginx
                return 1
            fi
            ;;

        # ===== Включить Let's Encrypt =====
        enable-letsencrypt)
            local domain="${2:-}"
            if [ -z "$domain" ]; then
                echo "ERROR: укажите домен" >&2
                return 1
            fi

            echo "Включение HTTPS (Let's Encrypt) для $domain..."

            # Проверяем сертификат
            if [ -f "/etc/letsencrypt/live/$domain/fullchain.pem" ] && \
               [ -f "/etc/letsencrypt/live/$domain/privkey.pem" ]; then
                echo "✓ Сертификат для $domain уже существует"
            else
                echo "Получение сертификата..."

                # Нужен порт 80 для acme-challenge
                # Временно добавляем server-блок на 80 если его нет
                local _had_port80="n"
                if grep -q "listen 80" "$nginx_conf" 2>/dev/null; then
                    _had_port80="y"
                else
                    # Добавляем временный server-блок
                    local _tmp_conf
                    _tmp_conf=$(mktemp)
                    cat > "$_tmp_conf" <<ACMEEOF
server {
    listen 80;
    server_name $domain;
    location /.well-known/acme-challenge/ { root /var/www/html; }
    location / { return 404; }
}
ACMEEOF
                    cat "$nginx_conf" >> "$_tmp_conf"
                    cp -a "$nginx_conf" "${nginx_conf}.bak"
                    mv "$_tmp_conf" "$nginx_conf"
                    nginx -t >/dev/null 2>&1 && systemctl reload nginx
                    sleep 1
                fi

                mkdir -p /var/www/html
                if ! certbot certonly --webroot --webroot-path /var/www/html \
                    -d "$domain" --non-interactive --agree-tos \
                    --register-unsafely-without-email 2>&1; then
                    echo "ERROR: certbot не смог получить сертификат" >&2
                    # Откат если добавляли временный блок
                    if [ "$_had_port80" = "n" ] && [ -f "${nginx_conf}.bak" ]; then
                        mv "${nginx_conf}.bak" "$nginx_conf"
                        nginx -t >/dev/null 2>&1 && systemctl reload nginx
                    fi
                    return 1
                fi

                if [ ! -f "/etc/letsencrypt/live/$domain/fullchain.pem" ]; then
                    echo "ERROR: файл сертификата не найден после certbot" >&2
                    return 1
                fi

                echo "✓ Сертификат получен"
            fi

            # Бэкап
            cp -a "$nginx_conf" "${nginx_conf}.bak"

            local certbot_cert="/etc/letsencrypt/live/$domain/fullchain.pem"
            local certbot_key="/etc/letsencrypt/live/$domain/privkey.pem"

            cat > "$nginx_conf" <<LEEOF
# AZ-WARP Web Panel — HTTPS (Let's Encrypt), домен $domain
server {
    listen 80;
    server_name $domain;
    location /.well-known/acme-challenge/ { root /var/www/html; }
    location / { return 404; }
}

server {
    listen $ext_port ssl http2;
    server_name $domain;

    ssl_certificate $certbot_cert;
    ssl_certificate_key $certbot_key;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;
    ssl_session_cache shared:WarperSSL:5m;
    ssl_session_timeout 1d;
    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "same-origin" always;

    client_max_body_size 2M;
    access_log /var/log/nginx/warper-web.access.log;
    error_log /var/log/nginx/warper-web.error.log;

    location / {
        proxy_pass http://127.0.0.1:$backend_port;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
        proxy_buffering off;
        proxy_cache off;
        chunked_transfer_encoding on;
    }
}
LEEOF

            if nginx -t >/dev/null 2>&1; then
                systemctl reload nginx
                rm -f "${nginx_conf}.bak"
                echo "✓ HTTPS (Let's Encrypt) включён для $domain на порту $ext_port"
            else
                echo "ERROR: невалидный конфиг, откат" >&2
                mv "${nginx_conf}.bak" "$nginx_conf"
                nginx -t >/dev/null 2>&1 && systemctl reload nginx
                return 1
            fi
            ;;

        # ===== Отключить HTTPS =====
        disable)
            echo "Переключение на HTTP..."

            cp -a "$nginx_conf" "${nginx_conf}.bak"

            cat > "$nginx_conf" <<HTTPEOF
server {
    listen $ext_port default_server;
    server_name _;

    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "same-origin" always;

    client_max_body_size 2M;
    access_log /var/log/nginx/warper-web.access.log;
    error_log /var/log/nginx/warper-web.error.log;

    location / {
        proxy_pass http://127.0.0.1:$backend_port;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
        proxy_buffering off;
        proxy_cache off;
        chunked_transfer_encoding on;
    }
}
HTTPEOF

            if nginx -t >/dev/null 2>&1; then
                systemctl reload nginx
                rm -f "${nginx_conf}.bak"
                echo "✓ HTTPS отключён, HTTP на порту $ext_port"
            else
                echo "ERROR: невалидный конфиг, откат" >&2
                mv "${nginx_conf}.bak" "$nginx_conf"
                nginx -t >/dev/null 2>&1 && systemctl reload nginx
                return 1
            fi
            ;;

        # ===== Обновить сертификат =====
        renew)
            echo "Обновление сертификата Let's Encrypt..."
            if certbot renew --quiet 2>&1; then
                systemctl reload nginx 2>/dev/null
                echo "✓ Сертификат обновлён"
            else
                echo "ERROR: не удалось обновить сертификат" >&2
                return 1
            fi
            ;;

        *)
            echo "Использование: warper webhttps status|enable-selfsigned|enable-letsencrypt DOMAIN|disable|renew" >&2
            return 1
            ;;
    esac
}

# ===== РЕСИНК СОСТОЯНИЯ =====

# Fake-подсеть должна быть в include-ips.txt, иначе kresd отдаёт клиентам
# fake-IP, а маршрута до него AntiZapret им не пушит.
# При выключении WARPER подсеть намеренно остаётся (как после установки).
ensure_subnet_in_include_ips() {
    [ -f "$AZ_INC" ] || return 0
    grep -qxF "$SUBNET" "$AZ_INC" 2>/dev/null && return 0

    echo "$SUBNET" >> "$AZ_INC"
    normalize_include_ips "$AZ_INC"

    # Вызваны из custom-doall.sh — doall.sh уже идёт, второй запуск не нужен
    [ "${WARPER_FROM_DOALL:-}" = "1" ] && return 0

    export DEBIAN_FRONTEND=noninteractive
    export SYSTEMD_PAGER=""
    timeout 180 bash /root/antizapret/doall.sh ip </dev/null >/dev/null 2>&1 || {
        echo "WARNING: doall.sh ip exited non-zero or timed out" >&2
    }
    return 0
}

# Идемпотентно переприменяет состояние WARPER, которое может затереть
# AntiZapret: правила FORWARD, ipset antizapret-forward, ip rule,
# маршруты (включая fake-подсеть в таблицах WARP AntiZapret) и патч kresd.
# Ничего не трогает, если всё на месте. Рассчитан на вызов по таймеру
# и из custom-doall.sh после ночного обновления AntiZapret.
cli_resync() {
    local verbose="${1:-}" fixed=0

    ensure_az_doall_hook

    # Отключённый WARPER не восстанавливаем — это осознанное состояние
    if ! systemctl is-enabled --quiet sing-box 2>/dev/null; then
        [ "$verbose" = "-v" ] && echo "sing-box disabled, nothing to do"
        return 0
    fi

    if ! systemctl is-active --quiet sing-box; then
        systemctl start sing-box 2>/dev/null || true
        ensure_singbox_running >/dev/null 2>&1 || true
        fixed=1
    fi

    if ! iptables -C FORWARD -o singbox-tun -j ACCEPT 2>/dev/null; then
        ensure_iptables_rule FORWARD -o singbox-tun
        fixed=1
    fi
    if ! iptables -C FORWARD -i singbox-tun -j ACCEPT 2>/dev/null; then
        ensure_iptables_rule FORWARD -i singbox-tun
        fixed=1
    fi

    # Патч пропал или остался в kresd.conf от прежней версии WARPER
    if ! kresd_patched || kresd_needs_migration; then
        patch_kresd >/dev/null 2>&1 && fixed=1
    fi

    ensure_subnet_in_include_ips

    if fakeip_cache_stale; then
        reset_fakeip_cache
        ensure_singbox_running >/dev/null 2>&1 || true
        fixed=1
    fi

    if declare -F exits_rules_in_sync >/dev/null 2>&1 && ! exits_rules_in_sync; then
        exits_sync_runtime --no-ip-resync >/dev/null 2>&1 && fixed=1
    fi

    # Маршруты и ipset: up.sh пересоздаёт antizapret-forward с нуля
    local table routes
    for table in $AZ_WARP_TABLES; do
        az_table_active "$table" || continue
        routes=$(ip route show table "$table" 2>/dev/null || true)
        grep -qF "$SUBNET" <<< "$routes" || fixed=1
    done
    resync_ip_routes_if_needed

    if [ "$verbose" = "-v" ]; then
        if [ "$fixed" -eq 1 ]; then
            echo "State restored"
        else
            echo "State OK"
        fi
    fi
    return 0
}

# ===== ХУКИ В ANTIZAPRET =====

AZ_CUSTOM_DOALL="${AZ_CUSTOM_DOALL:-/root/antizapret/custom-doall.sh}"
AZ_CUSTOM_UP="${AZ_CUSTOM_UP:-/root/antizapret/custom-up.sh}"

# Прописывает вызов warper resync в custom-doall.sh и custom-up.sh —
# официальные точки расширения AntiZapret.
# doall.sh и up.sh пересобирают ipset antizapret-forward и таблицы WARP,
# затирая маршруты WARPER. В custom-up.sh добавлена проверка активности
# sing-box, чтобы при загрузке (ExecStartPre=up.sh до старта sing-box)
# не возникал deadlock в systemd.
ensure_az_doall_hook() {
    if [ -f "$AZ_CUSTOM_DOALL" ] && ! grep -q "# --- WARPER ---" "$AZ_CUSTOM_DOALL" 2>/dev/null; then
        cat >> "$AZ_CUSTOM_DOALL" <<'EOF'

# --- WARPER ---
# Восстанавливает состояние WARPER после пересборки правил AntiZapret
if [ -x /usr/local/bin/warper ]; then
    WARPER_FROM_DOALL=1 /usr/local/bin/warper resync >/dev/null 2>&1 || true
fi
# --- END WARPER ---
EOF
        chmod +x "$AZ_CUSTOM_DOALL" 2>/dev/null || true
    fi

    if [ -f "$AZ_CUSTOM_UP" ] && ! grep -q "# --- WARPER ---" "$AZ_CUSTOM_UP" 2>/dev/null; then
        cat >> "$AZ_CUSTOM_UP" <<'EOF'

# --- WARPER ---
# Восстанавливает маршруты и ipset WARPER после запуска up.sh
if [ -x /usr/local/bin/warper ] && systemctl is-active --quiet sing-box 2>/dev/null; then
    WARPER_FROM_DOALL=1 /usr/local/bin/warper resync >/dev/null 2>&1 || true
fi
# --- END WARPER ---
EOF
        chmod +x "$AZ_CUSTOM_UP" 2>/dev/null || true
    fi
    return 0
}

# Удаляет блоки WARPER из custom-doall.sh и custom-up.sh (деинсталляция).
remove_az_doall_hook() {
    local hook_file
    for hook_file in "$AZ_CUSTOM_DOALL" "$AZ_CUSTOM_UP"; do
        [ -f "$hook_file" ] || continue
        grep -q "# --- WARPER ---" "$hook_file" 2>/dev/null || continue
        sed -i '/^# --- WARPER ---$/,/^# --- END WARPER ---$/d' "$hook_file"
    done
    return 0
}

# ===== CLI: ВЕБ-ПАНЕЛЬ =====

# Установлена ли веб-панель.
web_is_installed() {
    [ -f "$WEB_DIR/app.py" ]
}

# Запущена ли служба веб-панели.
web_is_running() {
    systemctl is-active --quiet "${WEB_SERVICE:-warper-web}" 2>/dev/null
}

# CLI: управление веб-панелью без интерактивного меню.
cli_web() {
    local action="${1:-status}"
    case "$action" in
        install)
            local installer="/tmp/warper-install-web.sh"
            rm -f "$installer"
            if ! curl -sfSL "$REPO_URL/web/install-web.sh?t=$(date +%s)" -o "$installer"; then
                echo "ERROR: failed to download install-web.sh" >&2
                return 1
            fi
            bash "$installer"
            local rc=$?
            rm -f "$installer"
            return $rc
            ;;
        uninstall)
            web_is_installed || { echo "web panel is not installed"; return 0; }
            local uninstaller="/tmp/warper-uninstall-web.sh"
            rm -f "$uninstaller"
            if ! curl -sfSL "$REPO_URL/web/uninstall-web.sh?t=$(date +%s)" -o "$uninstaller"; then
                echo "ERROR: failed to download uninstall-web.sh" >&2
                return 1
            fi
            bash "$uninstaller"
            local rc=$?
            rm -f "$uninstaller"
            return $rc
            ;;
        start|stop|restart)
            systemctl "$action" "$WEB_SERVICE" || {
                echo "ERROR: systemctl $action $WEB_SERVICE failed" >&2
                journalctl -u "$WEB_SERVICE" -n 10 --no-pager >&2
                return 1
            }
            [ "$action" != "stop" ] && sleep 2
            echo "web panel: $(systemctl is-active "$WEB_SERVICE" 2>/dev/null)"
            ;;
        enable|disable)
            systemctl "$action" "$WEB_SERVICE" >/dev/null 2>&1 || {
                echo "ERROR: systemctl $action $WEB_SERVICE failed" >&2; return 1; }
            echo "web panel autostart: $action"
            ;;
        status)
            if ! web_is_installed; then
                echo "installed=false"
                return 0
            fi
            echo "installed=true"
            echo "active=$(systemctl is-active "$WEB_SERVICE" 2>/dev/null)"
            echo "enabled=$(systemctl is-enabled "$WEB_SERVICE" 2>/dev/null || echo disabled)"
            echo "mode=$(grep -m1 '^WEB_MODE=' "$WEB_DIR/.env" 2>/dev/null | cut -d= -f2 || echo nginx)"
            echo "external_port=$(cli_web_port_get)"
            ;;
        port)
            local new_port="${2:-}"
            if [ -z "$new_port" ]; then
                cli_web_port_get
                return 0
            fi
            cli_web_port_set "$new_port"
            ;;
        logs)
            local lines="${2:-50}"
            [[ "$lines" =~ ^[0-9]+$ ]] || lines=50
            journalctl -u "$WEB_SERVICE" -n "$lines" --no-pager
            ;;
        authlog)
            local lines="${2:-30}"
            [[ "$lines" =~ ^[0-9]+$ ]] || lines=30
            local auth_log="$WEB_DIR/data/auth.log"
            if [ ! -f "$auth_log" ]; then
                echo "auth log is empty ($auth_log not found)"
                return 0
            fi
            tail -n "$lines" "$auth_log"
            ;;
        *)
            echo "Usage: warper web install|uninstall|start|stop|restart|enable|disable|status|port [PORT]|logs [N]|authlog [N]" >&2
            return 1
            ;;
    esac
}

# Внешний порт панели: из nginx-vhost или из .env в режиме без nginx.
cli_web_port_get() {
    if grep -qx "WEB_MODE=standalone" "$WEB_DIR/.env" 2>/dev/null; then
        grep -m1 '^EXTERNAL_PORT=' "$WEB_DIR/.env" 2>/dev/null | cut -d= -f2
        return 0
    fi
    local conf="/etc/nginx/sites-available/warper-web" ports
    [ -f "$conf" ] || return 1
    ports=$(grep -oE '^[[:space:]]*listen[[:space:]]+[0-9]+' "$conf" 2>/dev/null \
        | grep -oE '[0-9]+$' | grep -v '^80$' | head -1)
    [ -n "$ports" ] && echo "$ports"
}

# Смена внешнего порта панели. В режиме без nginx порт задан в юните,
# менять его на лету нельзя — переустановка панели.
cli_web_port_set() {
    local new_port="$1" conf="/etc/nginx/sites-available/warper-web"
    if ! [[ "$new_port" =~ ^[0-9]+$ ]] || (( new_port < 1 || new_port > 65535 )); then
        echo "ERROR: port must be 1-65535" >&2
        return 1
    fi
    if grep -qx "WEB_MODE=standalone" "$WEB_DIR/.env" 2>/dev/null; then
        echo "ERROR: panel runs without nginx, port is set at install time" >&2
        return 1
    fi
    [ -f "$conf" ] || { echo "ERROR: $conf not found" >&2; return 1; }

    local current
    current=$(cli_web_port_get) || true
    [ -z "$current" ] && { echo "ERROR: cannot detect current port" >&2; return 1; }
    [ "$current" = "$new_port" ] && { echo "port unchanged ($current)"; return 0; }

    if output_has ":${new_port}[[:space:]]" ss -tln; then
        echo "ERROR: port $new_port is already in use" >&2
        return 1
    fi

    cp -a "$conf" "${conf}.bak"
    sed -i -E "s|^([[:space:]]*listen[[:space:]]+)${current}\b|\1${new_port}|" "$conf"
    if ! nginx -t >/dev/null 2>&1; then
        mv -f "${conf}.bak" "$conf"
        echo "ERROR: nginx config invalid, rolled back" >&2
        return 1
    fi
    rm -f "${conf}.bak"
    systemctl reload nginx 2>/dev/null || systemctl restart nginx 2>/dev/null || true
    echo "web panel port: $current -> $new_port"
}

# ===== CLI: ДОМЕНЫ (текстовый вид) =====

# Пользовательский блок domains.txt как есть — симметрия с `ipranges list`.
cli_domains_text() {
    [ -f "$MASTER_FILE" ] || return 0
    extract_user_block_raw "$MASTER_FILE"
}

# Сохраняет пользовательский блок из stdin, сохраняя комментарии.
# Валидирует все домены до замены файла; встроенные списки (GEMINI/CHATGPT) не трогаются.
cli_domains_save() {
    local input_tmp rebuilt_tmp
    input_tmp=$(mktemp)
    rebuilt_tmp=$(mktemp)
    cat > "$input_tmp"

    local lineno=0 raw_line stripped
    while IFS= read -r raw_line || [ -n "$raw_line" ]; do
        lineno=$((lineno + 1))
        raw_line="${raw_line%$'\r'}"
        stripped="${raw_line#"${raw_line%%[![:space:]]*}"}"
        stripped="${stripped%"${stripped##*[![:space:]]}"}"
        [ -z "$stripped" ] && continue
        [[ "$stripped" == \#* ]] && continue
        if ! validate_domain "$stripped" >/dev/null 2>&1; then
            rm -f "$input_tmp" "$rebuilt_tmp"
            echo "ERROR: invalid domain at line ${lineno}: ${stripped}" >&2
            return 1
        fi
    done < "$input_tmp"

    {
        cat << 'EOF'
# ==========================================
# СПИСОК ДОМЕНОВ ДЛЯ МАРШРУТИЗАЦИИ WARPER
# Строки, начинающиеся с '#', игнорируются.
# ⚠️ НЕ удаляйте служебные маркеры блоков GEMINI/CHATGPT
# ==========================================

# Пользовательские домены:
EOF
        cat "$input_tmp"
        local name
        for name in gemini chatgpt; do
            if has_list_block "$name"; then
                echo ""
                extract_block "$MASTER_FILE" "$name"
            fi
        done
    } > "$rebuilt_tmp"

    mv "$rebuilt_tmp" "$MASTER_FILE"
    rm -f "$input_tmp"
    rebuild_master_file

    if is_warper_active; then
        patch_kresd >/dev/null 2>&1 || true
    else
        sync_domains
    fi
    echo "Saved $(extract_user_domains "$MASTER_FILE" | awk 'NF{c++} END{print c+0}') domains"
}

# ===== CLI: ПРОЧЕЕ =====

# Подсети VPN-клиентов, определённые из конфигурации AntiZapret.
cli_subnets() {
    detect_client_subnets
    echo "antizapret=$AZ_CLIENT_NET"
    echo "fullvpn=$FULLVPN_CLIENT_NET"
    echo "all=$ALL_CLIENT_NET"
    echo "route_mode=$IP_ROUTE_MODE"
    echo "route_source=$(get_rule_source_net)"
}

# Обновляет встроенные списки доменов (gemini/chatgpt) из репозитория.
cli_list_update() {
    local name updated=0
    for name in gemini chatgpt; do
        if ! download_file_safe "$REPO_URL/download/${name}.txt" \
             "$DOWNLOAD_DIR/${name}.txt" "список ${name}" >/dev/null 2>&1; then
            echo "WARNING: failed to download ${name}.txt" >&2
            continue
        fi
        updated=$((updated + 1))
    done

    [ "$updated" -eq 0 ] && { echo "ERROR: no lists updated" >&2; return 1; }

    update_list_blocks
    if is_warper_active; then
        patch_kresd >/dev/null 2>&1 || true
        if declare -F exits_sync_runtime >/dev/null 2>&1; then
            exits_sync_runtime >/dev/null 2>&1 || true
        fi
    else
        sync_domains
    fi
    echo "Lists updated: $updated"
}

# CLI: изменить параметр конфигурации.
cli_config_set() {
    local key="${1:-}" value="${2:-}"
    if [ -z "$key" ] || [ -z "$value" ]; then
        echo "Usage: warper config set KEY VALUE" >&2
        return 1
    fi
    case "$key" in
        SUBNET)                  cli_subnet "$value" ;;
        IP_ROUTE_MODE)           cli_iproutemode "$value" ;;
        IP_EXPORT_TO_ANTIZAPRET) cli_ipexport "$value" ;;
        FULLVPN_WARP_RESOLVE)    cli_fullvpn "$value" ;;
        LOG_LEVEL)               cli_loglevel "$value" ;;
        MTU)                     cli_mtu "$value" ;;
        DNS_TRANSPORT)           cli_dns "$value" ;;
        WARP_KEY_SOURCE)
            case "$value" in
                system|local) WARP_KEY_SOURCE="$value"; save_main_config
                              echo "WARP_KEY_SOURCE=$value" ;;
                *) echo "ERROR: WARP_KEY_SOURCE must be system|local" >&2; return 1 ;;
            esac
            ;;
        *)
            echo "ERROR: unknown or read-only key: $key" >&2
            echo "Writable: SUBNET IP_ROUTE_MODE IP_EXPORT_TO_ANTIZAPRET FULLVPN_WARP_RESOLVE LOG_LEVEL MTU DNS_TRANSPORT WARP_KEY_SOURCE" >&2
            return 1
            ;;
    esac
}

# CLI: полное удаление WARPER.
cli_uninstall() {
    if [ "${1:-}" != "--yes" ]; then
        echo "ERROR: destructive action, pass --yes to confirm" >&2
        echo "Usage: warper uninstall --yes" >&2
        return 1
    fi
    if [ -x "$WARPER_DIR/uninstaller.sh" ]; then
        exec bash "$WARPER_DIR/uninstaller.sh" --yes
    fi
    local tmp="/tmp/warper-uninstaller.sh"
    if ! curl -sfSL "$REPO_URL/uninstaller.sh?t=$(date +%s)" -o "$tmp"; then
        echo "ERROR: failed to download uninstaller" >&2
        return 1
    fi
    exec bash "$tmp" --yes
}

# ===== CLI: СПРАВКА =====

cli_help() {
    cat <<'EOF'
WARPER — маршрутизация доменов и IP-подсетей через WARP / Slave / WG

Использование: warper [КОМАНДА] [АРГУМЕНТЫ]
Без аргументов открывается интерактивное меню.

Домены:
  add ДОМЕН [--exit ID]        добавить домен (в default или в выход ID)
  remove ДОМЕН [--exit ID]     удалить домен
  domains list                 показать пользовательский блок как текст
  domains save                 заменить блок текстом из stdin
  domainslist                  машинный список: домен|источник|включён
  enable gemini|chatgpt [--exit ID]   включить встроенный список
  disable gemini|chatgpt [--exit ID]  выключить встроенный список
  listupdate                   обновить встроенные списки из репозитория
  sync [--force]               применить список доменов к DNS (--force — перезапустить kresd)
  patch                        переприменить патч kresd

IP-подсети:
  ipadd CIDR [--exit ID]       добавить подсеть (в default или в выход ID)
  ipremove CIDR [--exit ID]    удалить подсеть
  iplist                       подсети из файла
  ipranges list|save           файл ip-ranges.txt как текст (save — из stdin)
  ipsync                       синхронизировать маршруты
  iproutes [clear]             показать или удалить применённые маршруты
  iproutemode РЕЖИМ            antizapret | all_vpn | all
  ipexport on|off              экспорт CIDR в AntiZapret
  subnets                      подсети VPN-клиентов и режим маршрутизации

Авто-резолв доменов в IP:
  resolve on|off|status        почасовой таймер
  resolvesync [--force]        резолвить сейчас
  resolveclean [ДОМЕН]         очистить блок RESOLVED целиком или по домену

Каталог доменов:
  catalog search [ЗАПРОС]      поиск категорий
  catalog show ИМЯ             предпросмотр
  catalog add|remove ИМЯ       установить или удалить
  catalog update [ИМЯ]         обновить
  catalog list                 установленные
  catalog refresh              обновить кэш категорий

Режим работы:
  mode warp [ИСТОЧНИК]         WARP: system | wgcf | root | generate
  mode slave СЕРВЕР ПОРТ ПАРОЛЬ   подключение к донору
  mode wg /путь/к.conf         WireGuard-конфиг
  mode vless 'vless://...'     VLESS / VLESS+Reality по ссылке
  mode hy2 'hy2://...'         Hysteria2 по ссылке
  mode openvpn ФАЙЛ.ovpn [ЛОГИН ПАРОЛЬ]   OpenVPN
  mode slave 'ss://...'        донор по ссылке из warperslave link
  outbound                     текущий режим и сервер без секретов
  ovpnconfig list              найденные .ovpn
  ovpnconfig forget ФАЙЛ       забыть сохранённые логин и пароль
  warpkey list|generate        WARP-ключи
  wgconfig list                доступные WG-конфиги

Дополнительные выходы (multi-outbound):
  exit list [--json]           список выходов (порядок = приоритет правил)
  exit show ID [--json]        подробности выхода без секретов
  exit add ID ПРОТОКОЛ ИСТОЧНИК [ОПЦИИ]  добавить выход (vless/hy2/ss/wg/openvpn/warp)
  exit update ID [ОПЦИИ]       изменить имя, DNS, MTU или источник выхода
  exit remove ID [--keep-files]  удалить выход
  exit enable|disable ID       включить или выключить выход
  exit move ID ПОЗИЦИЯ         изменить приоритет (1..N)
  exit domains ID ...          list|raw|add|remove|save|edit доменов выхода
  exit ips ID ...              list|raw|add|remove|save|edit CIDR выхода
  exit bind-list|unbind-list ID gemini|chatgpt
  exit bind-catalog|unbind-catalog ID КАТАЛОГ
  exit conflicts [--json]      проверить пересечения доменов и CIDR
  exit test ID [--url URL] [--timeout СЕК] [--json]  проверить связность выхода
  exit help                    подробная справка по выходам

Служба sing-box:
  singbox start|stop|restart   управление службой
  singbox enable|disable       автозагрузка
  singbox status               состояние
  singbox version              установленная версия
  singbox upgrade [ВЕРСИЯ]     обновить бинарь
  logs [N]                     логи sing-box
  loglevel УРОВЕНЬ             debug | info | warn | error
  dns [tcp|udp]                DNS через туннель (по умолчанию tcp)
  mtu ЗНАЧЕНИЕ                 1280-1500

Веб-панель:
  web status                   состояние панели
  web install|uninstall        установка и удаление
  web start|stop|restart       управление службой
  web enable|disable           автозагрузка
  web port [ПОРТ]              показать или изменить внешний порт
  web logs [N]                 логи службы
  web authlog [N]              журнал авторизаций
  webpass [ЛОГИН ПАРОЛЬ]       смена пароля (--reset, --unblock)
  webhttps ...                 status | enable-selfsigned | enable-letsencrypt ДОМЕН
                               | disable | renew
  webupdate                    обновить панель

Состояние и обслуживание:
  status [json]                краткий статус
  doctor                       диагностика
  resync [-v]                  восстановить правила, ipset, маршруты, патч DNS
  toggle                       включить или выключить WARPER
  traffic [ПЕРИОД] [json]      today | week | month | all
  config get КЛЮЧ              прочитать параметр
  config set КЛЮЧ ЗНАЧЕНИЕ     изменить параметр
  subnet CIDR                  сменить fake-подсеть
  autopatch on|off             автопатч DNS при загрузке
  fullvpn on|off               WARP-резолвинг для FullVPN-клиентов
  update                       обновить WARPER
  uninstall --yes              полное удаление

  help, --help, -h             эта справка
  version, --version, -v       версия WARPER
EOF
}
