#!/bin/bash
# warper lib: diagnostics.sh
# Проверки состояния AntiZapret, WARPER и sing-box.
# Команды status и doctor. Вспомогательные проверки.
# Подключается через source из warper.sh

# ===== Проверки AntiZapret =====

# Читает значение параметра из /root/antizapret/setup.
az_setup_value() {
    local key="$1" setup_file="${AZ_SETUP_FILE:-/root/antizapret/setup}"
    [ -f "$setup_file" ] || return 1
    grep -E "^${key}=" "$setup_file" 2>/dev/null \
        | tail -n1 | cut -d'=' -f2 | tr -d '"'\''[:space:]'
}

# Режим WARP в AntiZapret: off | all | selective.
# Раньше параметр был y/n, в актуальных версиях это число 0-4:
# 2 — вся подсеть через WARP, 3/4 — выборочная маркировка трафика.
az_warp_mode() {
    local value
    value=$(az_setup_value "$1") || { echo "off"; return 0; }
    case "$value" in
        y|2) echo "all" ;;
        3|4) echo "selective" ;;
        *)   echo "off" ;;
    esac
}

# Проверяет: включён ли WARP для подсети AntiZapret.
check_antizapret_warp() {
    [ "$(az_warp_mode ANTIZAPRET_WARP)" != "off" ]
}

# Проверяет: включён ли WARP для подсети FullVPN.
check_vpn_warp() {
    [ "$(az_warp_mode VPN_WARP)" != "off" ]
}

# Проверяет: активны ли WARP-интерфейсы AntiZapret.
# Старые версии поднимали warp, актуальные — warp-antizapret/warp-vpn.
check_warp_rules_active() {
    local iface
    for iface in warp-antizapret warp-vpn warp; do
        ip link show "$iface" >/dev/null 2>&1 && return 0
    done
    return 1
}

# Проверяет: нужно ли выполнить down.sh + up.sh.
# Возвращает 0 если правила от up.sh активны при выключенном VPN/AZ WARP.
needs_down_sh() {
    if ! check_vpn_warp && ! check_antizapret_warp; then
        if check_warp_rules_active; then
            return 0
        fi
    fi
    return 1
}

# ===== Предупреждения =====

# Выводит предупреждение о необходимости перезапустить правила AntiZapret
show_down_sh_warning() {
    echo -e "${RED}================================================${NC}"
    echo -e "${RED}⚠️  Обнаружены активные правила от AntiZapret WARP!${NC}"
    echo -e "${RED}================================================${NC}"
    echo -e "${YELLOW}VPN_WARP и ANTIZAPRET_WARP выключены, но правила${NC}"
    echo -e "${YELLOW}от предыдущего запуска up.sh ещё активны.${NC}"
    echo -e ""
    echo -e "${CYAN}Для корректной работы WARPER выполните последовательно:${NC}"
    echo -e "  ${GREEN}/root/antizapret/down.sh${NC}"
    echo -e "  ${GREEN}/root/antizapret/up.sh${NC}"
    echo -e ""
    echo -e "${YELLOW}Это перезапустит правила AntiZapret и позволит${NC}"
    echo -e "${YELLOW}WARPER использовать локальные ключи.${NC}"
    echo -e "${RED}================================================${NC}"
}


# ===== Состояние WARPER =====

# Проверяет что WARPER полностью активен:
# sing-box запущен И патч DNS применён.
is_warper_active() {
    if systemctl is-active --quiet sing-box && \
       kresd_patched; then
        return 0
    fi
    return 1
}

# ===== Управление =====

# Предлагает применить изменения к DNS после редактирования доменов.
# Учитывает: ANTIZAPRET_WARP, needs_down_sh, is_warper_active.
prompt_apply() {
    if needs_down_sh; then
        show_down_sh_warning
        read -r -p "Нажмите Enter для продолжения..."
        return
    fi
    if ! is_warper_active; then
        echo -e "\n${YELLOW}WARPER выключен. Домены сохранены, но патч DNS не применяется.${NC}"
        echo -e "${CYAN}Синхронизация списка доменов...${NC}"
        sync_domains
        echo -e "${GREEN}Домены синхронизированы.${NC}"
        read -r -p "Нажмите Enter для продолжения..."
        return
    fi
    echo -e "\n${YELLOW}Применить изменения и перезапустить DNS?${NC}"
    read -r -e -p "Выбор [Y/n] (по умолчанию Y): " apply_choice
    if [[ -z "$apply_choice" || "$apply_choice" == "Y" || "$apply_choice" == "y" ]]; then
        if patch_kresd > /dev/null 2>&1; then
            if declare -F exits_sync_runtime >/dev/null 2>&1; then
                exits_sync_runtime >/dev/null 2>&1 || true
            fi
            echo -e "${GREEN}Изменения успешно применены!${NC}"
        else
            echo -e "${RED}Не удалось применить изменения к DNS.${NC}"
        fi
    else
        echo -e "${YELLOW}Домены сохранены в файл, но НЕ применены к DNS.${NC}"
        sync_domains
    fi
    read -r -p "Нажмите Enter для продолжения..."
}

# Запрашивает подтверждение опасного действия (y/N)
prompt_confirm() {
    if declare -F _tui_answer >/dev/null 2>&1; then
        _tui_answer "Вы уверены? [y/N] (по умолчанию N):" n
        return $?
    fi
    local conf_choice
    while true; do
        read -r -e -p "Вы уверены? [y/N] (по умолчанию N): " conf_choice || return 1
        conf_choice="${conf_choice:-n}"
        case "${conf_choice,,}" in
            да|д|yes|y) return 0 ;;
            нет|н|no|n) return 1 ;;
            *) echo -e "${YELLOW}Введите да или нет (y/n).${NC}" ;;
        esac
    done
}

# ===== Включение / выключение WARPER =====

# Переключает WARPER: включить или выключить.
# При частичной работе (активен только sing-box или только патч DNS) явно
# предлагает выбор: восстановить полностью или отключить.
toggle_warper() {
    if needs_down_sh; then
        show_down_sh_warning
        read -r -p "Нажмите Enter для продолжения..."
        return
    fi

    local sb=0 dns=0 target=""
    systemctl is-active --quiet sing-box && sb=1
    kresd_patched && dns=1

    case "$sb$dns" in
        11)
            echo -e "\n${YELLOW}Выключить WARPER?${NC}"
            if declare -F _tui_answer >/dev/null 2>&1; then
                _tui_answer "Выбор [Y/n]:" y && target="disable"
            else
                local conf
                read -r -e -p "Выбор [Y/n]: " conf || return
                [[ -z "$conf" || "${conf,,}" =~ ^(y|yes|д|да)$ ]] && target="disable"
            fi
            ;;
        00)
            echo -e "\n${YELLOW}Включить WARPER?${NC}"
            if declare -F _tui_answer >/dev/null 2>&1; then
                _tui_answer "Выбор [Y/n]:" y && target="enable"
            else
                local conf
                read -r -e -p "Выбор [Y/n]: " conf || return
                [[ -z "$conf" || "${conf,,}" =~ ^(y|yes|д|да)$ ]] && target="enable"
            fi
            ;;
        10|01)
            echo -e "\n${YELLOW}WARPER работает частично:${NC}"
            if [ "$sb" = 1 ]; then
                echo -e "  sing-box запущен, но DNS (kresd) не подключён."
            else
                echo -e "  DNS (kresd) подключён, но sing-box остановлен."
            fi
            echo -e " ${GREEN}1.${NC} Восстановить (включить WARPER полностью)"
            echo -e " ${RED}2.${NC} Отключить WARPER полностью"
            echo -e " ${CYAN}0.${NC} Отмена"
            local pchoice
            read -r -e -p "Выбор [0-2]: " pchoice || return
            case "${pchoice:-}" in
                1) target="enable" ;;
                2) target="disable" ;;
                *) return ;;
            esac
            ;;
    esac

    [ -n "$target" ] || return

    if [ "$target" = "disable" ]; then
        echo -e "${YELLOW}Отключение WARPER...${NC}"
        traffic_finalize_session 2>/dev/null || true
        systemctl stop sing-box
        systemctl disable sing-box 2>/dev/null
        systemctl disable warper-autopatch 2>/dev/null
        remove_iptables_rule FORWARD -o singbox-tun
        remove_iptables_rule FORWARD -i singbox-tun
        unpatch_kresd || {
            echo -e "${RED}Ошибка при удалении патча DNS.${NC}"
            sleep 2; return
        }

        if [ "$(count_ip_ranges)" -gt 0 ]; then
            remove_all_ip_routes || true
        fi

        if [ -f "$AZ_WARPER_INCLUDE_IPS" ]; then
            echo -e "${CYAN}Удаление экспорта WARPER из AntiZapret...${NC}"
            rm -f "$AZ_WARPER_INCLUDE_IPS"
            export DEBIAN_FRONTEND=noninteractive
            export SYSTEMD_PAGER=""
            if bash /root/antizapret/doall.sh ip </dev/null >/dev/null 2>&1; then
                echo -e "${GREEN}Маршруты AntiZapret обновлены.${NC}"
            else
                echo -e "${YELLOW}Предупреждение: не удалось обновить маршруты AntiZapret.${NC}"
            fi
        fi

        echo -e "${GREEN}WARPER успешно отключен!${NC}"
    else
        check_and_sync_warp_keys || return
        echo -e "${YELLOW}Включение WARPER...${NC}"
        if ! validate_singbox_config; then sleep 2; return; fi
        systemctl enable sing-box 2>/dev/null
        if ! systemctl is-active --quiet sing-box; then
            systemctl start sing-box
        fi
        if ! ensure_singbox_running; then sleep 2; return; fi
        systemctl enable warper-autopatch 2>/dev/null
        ensure_iptables_rule FORWARD -o singbox-tun
        ensure_iptables_rule FORWARD -i singbox-tun
        if ! patch_kresd >/dev/null 2>&1; then
            echo -e "${RED}Не удалось применить патч DNS.${NC}"
            sleep 2; return
        fi
        echo -e "${CYAN}Синхронизация IP-маршрутов...${NC}"
        ensure_subnet_in_include_ips
        resync_ip_routes_if_needed
        echo -e "${GREEN}WARPER успешно включен!${NC}"
    fi
    sleep 2
}

# ===== Версионирование =====

# Получает актуальную версию WARPER с GitHub.
# Кэширует результат на 5 минут. Валидирует формат X.Y.Z.
# При недоступности сети REMOTE_VER_CACHE остаётся пустым,
# а в stdout возвращается LOCAL_VER (для обратной совместимости).
get_remote_version() {
    local now
    now=$(date +%s)
    if (( now - REMOTE_VER_TIME > 300 )) || [ -z "$REMOTE_VER_CACHE" ]; then
        local fetched=""
        fetched=$(curl -4 -sf --max-time 2 "$REPO_URL/version" 2>/dev/null | tr -d '\r\n' || true)
        if [[ "$fetched" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            REMOTE_VER_CACHE="$fetched"
        else
            REMOTE_VER_CACHE=""
        fi
        REMOTE_VER_TIME=$now
    fi
    echo "${REMOTE_VER_CACHE:-$LOCAL_VER}"
}

# ===== Команды doctor и status =====

# Выводит краткий статус всех компонентов WARPER в машиночитаемом формате.
status_cmd() {
    load_config
    load_slave_config

    local sb_run="" sb_en="" kr_stat="" dom_stat="" az_stat=""
    local ap_stat="" subnet_conflict="" log_level="" mtu=""
    local az_warp_stat="" warp_rules_stat=""

    if systemctl is-active --quiet sing-box; then sb_run="running"
    else sb_run="stopped"; fi

    if systemctl is-enabled --quiet sing-box 2>/dev/null; then sb_en="enabled"
    else sb_en="disabled"; fi

    if kresd_patched; then kr_stat="patched"
    else kr_stat="not patched"; fi

    if domains_in_sync_cached; then dom_stat="synced"
    else dom_stat="not synced"; fi

    if grep -qF "$SUBNET" "$AZ_INC" 2>/dev/null; then az_stat="present"
    else az_stat="missing"; fi

    if systemctl is-enabled --quiet warper-autopatch 2>/dev/null; then ap_stat="enabled"
    else ap_stat="disabled"; fi

    if subnet_conflicts "$SUBNET"; then subnet_conflict="yes"
    else subnet_conflict="no"; fi

    az_warp_stat=$(az_warp_mode ANTIZAPRET_WARP)

    if needs_down_sh; then warp_rules_stat="active (run down.sh + up.sh!)"
    else warp_rules_stat="ok"; fi

    log_level=$(get_log_level)
    mtu=$(get_mtu)

    echo "Version: $LOCAL_VER"
    echo "ANTIZAPRET_WARP: $az_warp_stat"
    echo "VPN_WARP: $(az_warp_mode VPN_WARP)"
    echo "WARP rules from up.sh: $warp_rules_stat"
    echo "outbound mode: $CURRENT_OUTBOUND_MODE"
    echo "outbound: $(outbound_mode_label)"
    if declare -F exits_count >/dev/null 2>&1; then
        local _ex_total _ex_en
        _ex_total=$(exits_count)
        if [ "$_ex_total" -gt 0 ]; then
            _ex_en=$(exits_enabled_count)
            echo "extra exits: $_ex_total (enabled: $_ex_en)"
        fi
    fi

    if [ "$CURRENT_OUTBOUND_MODE" = "slave" ]; then
        echo "slave server: $SLAVE_SERVER:$SLAVE_PORT"
        if [ -n "$SLAVE_PASSWORD" ]; then
            echo "slave key: ${SLAVE_PASSWORD:0:4}… (скрыт; полный ключ: клавиша K в меню)"
        else
            echo "slave key: не задан"
        fi
    elif [ "$CURRENT_OUTBOUND_MODE" = "wg" ]; then
        load_wg_config
        echo "wg endpoint: $WG_ENDPOINT_HOST:$WG_ENDPOINT_PORT"
        echo "wg address: $WG_ADDRESS"
        if [ "$WG_CONF_FILE" = "manual" ] || [ -z "$WG_CONF_FILE" ]; then
            echo "wg source: manual"
        else
            echo "wg source: $WG_CONF_FILE"
        fi
    fi

    echo "sing-box: $sb_run"
    echo "sing-box autostart: $sb_en"
    echo "sing-box log level: $log_level"
    echo "sing-box MTU: $mtu"
    echo "DNS через туннель: ${DNS_TRANSPORT^^}"
    echo "kresd patch: $kr_stat"
    local fullvpn_resolve_status
    if [ "$FULLVPN_WARP_RESOLVE" = "y" ]; then
        if check_vpn_warp; then
            fullvpn_resolve_status="enabled (CONFLICT: VPN_WARP=y)"
        else
            fullvpn_resolve_status="enabled"
        fi
    else
        fullvpn_resolve_status="disabled"
    fi
    echo "FullVPN WARP resolve: $fullvpn_resolve_status"
    echo "domains: $dom_stat"
    echo "subnet in AntiZapret: $az_stat"
    echo "autopatch: $ap_stat"
    echo "subnet conflict: $subnet_conflict"
    echo "warp keys source: $([ -f "$WARP_SYSTEM_CONF" ] && echo "$WARP_SYSTEM_CONF" || echo "local")"

    local ip_count route_count ip_sync_stat
    ip_count=$(count_ip_ranges)
    route_count=$(count_tun_routes)
    if ip_ranges_in_sync; then ip_sync_stat="synced"
    else ip_sync_stat="not synced"; fi

    echo "ip ranges in file: $ip_count"
    echo "ip routes active: $route_count"
    echo "ip routes sync: $ip_sync_stat"
    echo "ip route mode: $IP_ROUTE_MODE"
    echo "ip export to AntiZapret: $IP_EXPORT_TO_ANTIZAPRET"

    # Трафик за сегодня
    local traffic_summary
    traffic_summary=$(traffic_today_summary 2>/dev/null || echo "нет данных")
    echo "traffic: $traffic_summary"
}

# Выполняет полную диагностику всех компонентов WARPER.
# Выводит ✔ / ✘ / ! для каждой проверки.
doctor() {
    load_config
    load_slave_config

    echo -e "${CYAN}==========================================${NC}"
    echo -e "        🩺 ${YELLOW}WARPER DOCTOR${NC}"
    echo -e "${CYAN}==========================================${NC}"

    local failed=0

    # Вспомогательная функция для проверки одного условия
    check_item() {
        local label="$1" cmd="$2"
        if eval "$cmd" >/dev/null 2>&1; then
            echo -e " ${GREEN}✔${NC} $label"
        else
            echo -e " ${RED}✘${NC} $label"
            failed=1
        fi
    }

    if update_incomplete; then
        echo -e " ${RED}✘${NC} Обновление до $LOCAL_VER не завершено — выполните: warper update"
        failed=1
    fi

    # WARP AntiZapret: режимы 2/3/4 совместимы, нужен лишь маршрут fake-подсети
    local az_mode vpn_mode
    az_mode=$(az_warp_mode ANTIZAPRET_WARP)
    vpn_mode=$(az_warp_mode VPN_WARP)
    echo -e " ${GREEN}✔${NC} ANTIZAPRET_WARP: ${az_mode}, VPN_WARP: ${vpn_mode}"

    # В режиме all AntiZapret отправляет в WARP и трафик к fake-подсети.
    # Маршрут в его таблице возвращает этот трафик в singbox-tun.
    # Пустая таблица (warp-* не поднят) ничего не перехватывает — трафик идёт
    # мимо неё, и маршрут там не нужен.
    local table iface mode label routes az_table
    az_table=${AZ_WARP_TABLES%% *}
    for table in $AZ_WARP_TABLES; do
        if [ "$table" = "$az_table" ]; then
            mode="$az_mode"; iface="warp-antizapret"; label="домены"
        else
            mode="$vpn_mode"; iface="warp-vpn"; label="домены FullVPN"
        fi
        [ "$mode" = "all" ] || continue
        # Без singbox-tun маршрут не нужен — это видно по проверке интерфейса
        ip link show singbox-tun >/dev/null 2>&1 || continue
        routes=$(ip route show table "$table" 2>/dev/null || true)
        if ! grep -q "dev" <<< "$routes"; then
            echo -e " ${YELLOW}!${NC} table $table пуста: $iface не поднят — встроенный WARP AntiZapret не работает, WARPER это не затрагивает"
        elif ! grep -qF "$SUBNET" <<< "$routes"; then
            echo -e " ${RED}✘${NC} Нет маршрута $SUBNET в table $table — $label уйдут в $iface. Исправить: warper resync"
            failed=1
        fi
    done

    if ! systemctl is-enabled --quiet warper-resync.timer 2>/dev/null; then
        echo -e " ${YELLOW}!${NC} Таймер warper-resync выключен — после пересборки правил AntiZapret маршруты не восстановятся. Включить: systemctl enable --now warper-resync.timer"
    fi

    if fakeip_cache_stale; then
        echo -e " ${YELLOW}!${NC} Кэш fake-IP sing-box собран не для $SUBNET — домены могут получать адреса старой подсети. Исправить: warper resync"
    fi

    # Правила от up.sh
    if needs_down_sh; then
        echo -e " ${RED}✘${NC} Правила от up.sh неактивны (сейчас: активны — выполните down.sh!)"
        failed=1
    else
        echo -e " ${GREEN}✔${NC} Правила от up.sh неактивны"
    fi
    
    # Режим маршрутизации
    load_wg_config
    case "$CURRENT_OUTBOUND_MODE" in
        warp) echo -e " ${GREEN}✔${NC} Режим: $(outbound_mode_label)" ;;
        vless|hy2|openvpn)
            if [ -s "$OUTBOUND_JSON" ]; then
                echo -e " ${CYAN}!${NC} Режим: $(outbound_mode_label)"
            else
                echo -e " ${RED}✘${NC} Режим $CURRENT_OUTBOUND_MODE, но нет $OUTBOUND_JSON"
                failed=1
            fi
            ;;
        *) echo -e " ${CYAN}!${NC} Режим: $(outbound_mode_label)" ;;
    esac

    if declare -F exits_doctor_checks >/dev/null 2>&1; then
        exits_doctor_checks || failed=1
    fi

    check_item "AntiZapret установлен" "[ -x /root/antizapret/doall.sh ]"
    check_item "Файл конфигурации warper существует" "[ -f '$CONF_FILE' ]"
    check_item "Файл списка доменов существует" "[ -f '$MASTER_FILE' ]"
    check_item "Активный список доменов существует" "[ -f '$ACTIVE_FILE' ]"
    check_item "Конфиг sing-box существует" "[ -f '$SINGBOX_CONF' ]"
    check_item "Конфиг sing-box валиден" "validate_singbox_config"
    check_item "Служба sing-box активна" "systemctl is-active --quiet sing-box"
    check_item "Автозагрузка sing-box включена" "systemctl is-enabled --quiet sing-box"
    check_item "Службы kresd активны" \
        "systemctl is-active --quiet kresd@1 && systemctl is-active --quiet kresd@2"
    if ! systemctl is-active --quiet kresd@1; then
        local kresd_err
        kresd_err=$(journalctl -u kresd@1 -n 30 --no-pager -o cat 2>/dev/null \
            | grep -i 'error' | tail -n1 || true)
        [ -n "$kresd_err" ] && echo -e "   ${YELLOW}kresd@1: ${kresd_err}${NC}"
    fi
    check_item "Автопатч warper включен" "systemctl is-enabled --quiet warper-autopatch"
    check_item "DNS-патч WARPER применён (kresd@1)" "kresd_patched"
    check_item "WARP-блок для kresd@1 ровно один" "kresd_patch_unique"
    check_item "Права config.json ограничены" "file_mode_is_600 '$SINGBOX_CONF'"
    check_item "Права warper.conf ограничены" "file_mode_is_600 '$CONF_FILE'"
    kresd_uses_custom \
        || check_item "Резервная копия kresd.conf существует" "[ -f '$KRESD_BACKUP' ]"
    check_item "Домены синхронизированы" "domains_in_sync"
    check_item "Подсеть $SUBNET в include-ips.txt" "grep -qF '$SUBNET' '$AZ_INC'"
    check_item "Интерфейс singbox-tun существует" "ip link show singbox-tun"
    check_item "iptables FORWARD -o singbox-tun" \
        "iptables -C FORWARD -o singbox-tun -j ACCEPT"
    check_item "iptables FORWARD -i singbox-tun" \
        "iptables -C FORWARD -i singbox-tun -j ACCEPT"

    if [ "$(az_setup_value RESTRICT_FORWARD 2>/dev/null || true)" = "y" ] && \
       ip link show singbox-tun >/dev/null 2>&1 && \
       command -v ipset >/dev/null 2>&1 && \
       ipset list -n antizapret-forward >/dev/null 2>&1; then
        if ipset test antizapret-forward "$SUBNET" >/dev/null 2>&1; then
            echo -e " ${GREEN}✔${NC} Подсеть $SUBNET разрешена в ipset antizapret-forward"
        else
            echo -e " ${RED}✘${NC} Подсеть $SUBNET отсутствует в antizapret-forward (RESTRICT_FORWARD=y). Исправить: warper resync"
            failed=1
        fi
    fi

    if [ -f "$WGCF_DIR/wgcf-profile.conf" ]; then
        check_item "Права wgcf-profile.conf ограничены" \
            "file_mode_is_600 '$WGCF_DIR/wgcf-profile.conf'"
    fi

    # WARP-ключи: реальный источник текущего ключа, а не наличие файла
    if [ "$CURRENT_OUTBOUND_MODE" = "warp" ]; then
        local key_src
        key_src=$(get_current_warp_key_source 2>/dev/null || true)
        echo -e " ${GREEN}✔${NC} WARP-ключ: ${key_src:-конфиг sing-box} (WARP_KEY_SOURCE=$WARP_KEY_SOURCE)"
    else
        echo -e " ${CYAN}!${NC} WARP-ключи не используются в этом режиме"
    fi

    # IP-маршруты
    local ip_cnt route_cnt
    ip_cnt=$(count_ip_ranges)
    route_cnt=$(count_tun_routes)
    if [ "$ip_cnt" -gt 0 ] || [ "$route_cnt" -gt 0 ]; then
        echo -e " ${CYAN}!${NC} IP-подсетей в файле: $ip_cnt, маршрутов активно: $route_cnt"
        if ip_ranges_in_sync; then
            echo -e " ${GREEN}✔${NC} IP-маршруты синхронизированы"
        else
            echo -e " ${YELLOW}!${NC} IP-маршруты не синхронизированы (выполните warper ipsync)"
            failed=1
        fi
    fi

    # ip rule
    if [ "$ip_cnt" -gt 0 ]; then
        detect_client_subnets
        local rule_net
        rule_net=$(get_rule_source_net)
        if [ -n "$rule_net" ]; then
            if ip_rule_present "$rule_net" "$IP_ROUTE_PRIO"; then
                echo -e " ${GREEN}✔${NC} ip rule для ${rule_net} → table ${IP_ROUTE_TABLE}, priority ${IP_ROUTE_PRIO} активно"
            else
                echo -e " ${RED}✘${NC} ip rule для ${rule_net} → table ${IP_ROUTE_TABLE}, priority ${IP_ROUTE_PRIO} отсутствует"
                failed=1
            fi
        else
            echo -e " ${CYAN}!${NC} Режим IP-маршрутов: Весь трафик сервера (без ip rule)"
        fi
    fi

    # Экспорт в AntiZapret
    if [ "$IP_EXPORT_TO_ANTIZAPRET" = "y" ]; then
        if [ -f "$AZ_WARPER_INCLUDE_IPS" ]; then
            echo -e " ${GREEN}✔${NC} Экспорт WARPER CIDR в AntiZapret включён"
        else
            echo -e " ${YELLOW}!${NC} Экспорт в AntiZapret включён, но файл $AZ_WARPER_INCLUDE_IPS отсутствует"
            echo -e " Это нормально если не пользуетесь модулем IP подсети в Warper"
            failed=1
        fi
    else
        echo -e " ${CYAN}!${NC} Экспорт WARPER CIDR в AntiZapret выключен"
    fi

    # sing-box не должен прописывать свой DNS в систему: иначе резолв
    # на сервере уходит в туннель и ломается всё, что качается локально.
    # За это отвечает dns_mode=disabled в tun-inbound.
    if command -v resolvectl >/dev/null 2>&1 && ip link show singbox-tun >/dev/null 2>&1; then
        if output_has '^[[:space:]]*DNS Servers:' resolvectl status singbox-tun; then
            echo -e " ${RED}✘${NC} sing-box прописал DNS на singbox-tun — проверьте dns_mode в конфиге"
            failed=1
        else
            echo -e " ${GREEN}✔${NC} Системный DNS не перехвачен sing-box"
        fi
    fi

    # Авто-резолв доменов в IP-маршруты
    if systemctl is-enabled --quiet warper-resolve.timer 2>/dev/null; then
        local resolved_count
        resolved_count=$(extract_resolved_block 2>/dev/null | grep -cE '^[0-9]' || echo 0)
        echo -e " ${GREEN}✔${NC} Авто-резолв включён (адресов в блоке: ${resolved_count})"
    else
        echo -e " ${CYAN}!${NC} Авто-резолв выключен (включить: warper resolve on)"
    fi

    # Ёмкость пула fake-IP. kresd выдаёт адрес каждому ПОДдомену,
    # поэтому /24 (254 адреса) исчерпывается за сутки-двое.
    local pool_mask pool_size
    pool_mask="${SUBNET##*/}"
    if [[ "$pool_mask" =~ ^[0-9]+$ ]] && (( pool_mask >= 8 && pool_mask <= 32 )); then
        pool_size=$(( 2 ** (32 - pool_mask) - 2 ))
        if (( pool_size < 1024 )); then
            echo -e " ${YELLOW}!${NC} Пул fake-IP $SUBNET мал ($pool_size адресов) — смените: warper subnet $DEFAULT_SUBNET"
        else
            echo -e " ${GREEN}✔${NC} Пул fake-IP $SUBNET ($pool_size адресов)"
        fi

        # 198.18/198.20 — не bogon: 198.18.0.0/15 занят AntiZapret,
        # 198.20.0.0/16 публичное пространство ARIN
        case "$SUBNET" in
            198.18.*|198.19.*|198.20.*)
                echo -e " ${YELLOW}!${NC} $SUBNET не является приватным диапазоном — смените: warper subnet $DEFAULT_SUBNET"
                ;;
        esac
    fi

    # Конфликт fake-подсети
    if subnet_conflicts "$SUBNET"; then
        echo -e " ${YELLOW}!${NC} Возможный конфликт fake-подсети $SUBNET"
        failed=1
    else
        echo -e " ${GREEN}✔${NC} Конфликт fake-подсети не обнаружен"
    fi

    # Трафик
    local traffic_info
    traffic_info=$(traffic_today_summary 2>/dev/null || echo "нет данных")
    echo -e " ${CYAN}!${NC} Трафик: $traffic_info"

    echo -e "${CYAN}------------------------------------------${NC}"
    if [ "$failed" -eq 0 ]; then
        echo -e "${GREEN}Диагностика завершена: проблем не обнаружено.${NC}"
        return 0
    else
        echo -e "${YELLOW}Диагностика завершена: обнаружены проблемы.${NC}"
        return 1
    fi
}
