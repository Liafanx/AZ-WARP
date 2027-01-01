#!/bin/bash
# warper menus: main.sh
# Главное меню WARPER и главный цикл обработки выбора.
# Подключается через source из warper.sh вместе с остальными меню.

# Учитываем изменение размера окна между действиями. При перенаправленном
# выводе stty недоступен, поэтому остаётся консервативный размер 80×24.
_tui_size() {
    local rows cols
    read -r rows cols < <(stty size 2>/dev/null) || :
    TUI_COLS=${cols:-${COLUMNS:-80}}
    TUI_ROWS=${rows:-${LINES:-24}}
    [[ $TUI_COLS =~ ^[1-9][0-9]*$ ]] || TUI_COLS=80
    [[ $TUI_ROWS =~ ^[1-9][0-9]*$ ]] || TUI_ROWS=24
}

# Ограничиваем длину подписей, не передаём имена профилей в echo -e.
_tui_label() {
    local value=${1//[[:cntrl:]]/ } limit=$2
    (( limit > 0 )) || return 0
    if (( ${#value} > limit )); then
        printf '%s…' "${value:0:limit-1}"
    else
        printf '%s' "$value"
    fi
}

# 0 = да, 1 = нет, 2 = ввод прерван. При EOF не выбираем ответ по умолчанию.
_tui_answer() {
    local value
    while true; do
        read -r -e -p "$1 " value || return 2
        value=${value:-$2}
        case "${value,,}" in
            да|д|yes|y) return 0 ;;
            нет|н|no|n) return 1 ;;
            *) echo -e "${YELLOW}Введите да или нет (y/n).${NC}" ;;
        esac
    done
}

# Редактируем копию рядом с оригиналом, чтобы замена была атомарной.
_tui_edit_file() {
    local file="$1" validate="$2" draft
    draft=$(mktemp "$file.edit.XXXXXX") || return 1
    if ! cp -p -- "$file" "$draft"; then
        rm -f -- "$draft"
        return 1
    fi
    while true; do
        if ! nano "$draft"; then
            echo -e "${RED}Редактор завершился с ошибкой. Исходный файл сохранён.${NC}"
            break
        fi
        if cmp -s -- "$file" "$draft"; then
            echo -e "${YELLOW}Изменений нет.${NC}"
            break
        fi
        if "$validate" "$draft"; then
            if ! grep -qE '^[[:space:]]*[^#[:space:]]' "$draft"; then
                _tui_answer "Очистить список полностью? [y/N]" n || break
            fi
            if mv -f -- "$draft" "$file"; then
                return 0
            fi
            echo -e "${RED}Не удалось сохранить файл.${NC}"
            break
        fi
        _tui_answer "Вернуться к исправлению? [Y/n]" y || break
    done
    rm -f -- "$draft"
    return 1
}

# Честная покомпонентная синхронизация: домены, DNS (kresd), sing-box, IP-подсети.
# Никогда не печатает зелёный успех при сбое любого компонента.
_tui_sync_rules() {
    local failed=0
    echo -e "\n${YELLOW}Синхронизация правил WARPER...${NC}"

    if rebuild_master_file && sync_domains; then
        echo -e " ${GREEN}✔${NC} Домены синхронизированы"
    else
        echo -e " ${RED}✘${NC} Ошибка синхронизации доменов"
        failed=1
    fi

    if is_warper_active; then
        if declare -F exits_sync_runtime >/dev/null 2>&1; then
            if exits_sync_runtime; then
                echo -e " ${GREEN}✔${NC} Правила sing-box применены"
            else
                echo -e " ${RED}✘${NC} Ошибка применения правил sing-box"
                failed=1
            fi
        fi

        if patch_kresd; then
            echo -e " ${GREEN}✔${NC} DNS (kresd) обновлён"
        else
            echo -e " ${RED}✘${NC} Ошибка обновления DNS (kresd)"
            failed=1
        fi

        if declare -F count_ip_ranges >/dev/null 2>&1 && { [ "$(count_ip_ranges)" -gt 0 ] || ! ip_ranges_in_sync; }; then
            if sync_ip_ranges; then
                echo -e " ${GREEN}✔${NC} IP-маршруты применены"
            else
                echo -e " ${RED}✘${NC} Ошибка применения IP-маршрутов"
                failed=1
            fi
        fi
    else
        if [ -f "$SINGBOX_CONF" ] && declare -F build_singbox_config_unified >/dev/null 2>&1; then
            if build_singbox_config_unified; then
                echo -e " ${GREEN}✔${NC} Конфигурация sing-box обновлена"
            else
                echo -e " ${RED}✘${NC} Ошибка сборки конфигурации sing-box"
                failed=1
            fi
        fi
        if kresd_patched; then
            if patch_kresd; then
                echo -e " ${GREEN}✔${NC} DNS (kresd) обновлён"
            else
                echo -e " ${RED}✘${NC} Ошибка обновления DNS (kresd)"
                failed=1
            fi
        fi
    fi

    if [ "$failed" -eq 0 ]; then
        echo -e "${GREEN}Синхронизация завершена.${NC}"
        return 0
    fi
    echo -e "${RED}Синхронизация завершилась с ошибками. Повторите шаг или откройте диагностику (D).${NC}"
    return 1
}

show_main_menu() {
    clear
    load_slave_config

    get_remote_version >/dev/null || :
    MENU_REMOTE_VER=${REMOTE_VER_CACHE:-}
    MENU_UPDATE_AVAILABLE=false

    local VER_STR SB_RUN SB_EN KR_STAT DOM_STAT AZ_STAT AP_STAT
    local LOG_LEVEL MTU AZ_WARP_STAT WARP_KEYS_SRC MODE_DISPLAY
    LOG_LEVEL=$(get_log_level)
    MTU=$(get_mtu)

    # Версия
    if [ -z "$MENU_REMOTE_VER" ]; then
        VER_STR="${GREEN}$LOCAL_VER${NC} (${YELLOW}версия не проверена${NC})"
    elif version_gt "$MENU_REMOTE_VER" "$LOCAL_VER"; then
        VER_STR="${YELLOW}$LOCAL_VER${NC} (📦 Доступно обновление: ${GREEN}$MENU_REMOTE_VER${NC})"
        MENU_UPDATE_AVAILABLE=true
    else
        VER_STR="${GREEN}$LOCAL_VER${NC} (✅ актуальная)"
    fi

    # WARP AntiZapret
    case "$(az_warp_mode ANTIZAPRET_WARP)" in
        all)       AZ_WARP_STAT="${YELLOW}вся подсеть через WARP${NC}" ;;
        selective) AZ_WARP_STAT="${GREEN}выборочно${NC}" ;;
        *)         AZ_WARP_STAT="${GREEN}✅ OK${NC}" ;;
    esac

    # Sing-box
    local sb_active=0 kr_active=0
    if systemctl is-active --quiet sing-box; then
        sb_active=1
        SB_RUN="${GREEN}🟢 запущен${NC}"
    else
        SB_RUN="${RED}🔴 остановлен${NC}"
    fi

    if systemctl is-enabled --quiet sing-box 2>/dev/null; then
        SB_EN="${GREEN}включена${NC}"
    else
        SB_EN="${RED}выключена${NC}"
    fi

    # DNS
    if kresd_patched; then
        kr_active=1
        KR_STAT="${GREEN}✅ пропатчен${NC}"
    else
        KR_STAT="${RED}❌ не пропатчен${NC}"
    fi

    # Домены
    if domains_in_sync_cached; then
        DOM_STAT="${GREEN}✅ синхронизированы${NC}"
    else
        DOM_STAT="${YELLOW}⚠️  требуется синхронизация${NC}"
    fi

    # AntiZapret include-ips
    if grep -qF "$SUBNET" "$AZ_INC" 2>/dev/null; then
        AZ_STAT="${GREEN}✅ добавлена${NC}"
    else
        AZ_STAT="${RED}❌ отсутствует${NC}"
    fi

    # Автопатч
    if systemctl is-enabled --quiet warper-autopatch 2>/dev/null; then
        AP_STAT="${GREEN}✅ включён${NC}"
    else
        AP_STAT="${RED}❌ выключен${NC}"
    fi

    # Режим маршрутизации
    load_wg_config
    if [ "$CURRENT_OUTBOUND_MODE" = "warp" ]; then
        MODE_DISPLAY="${GREEN}$(outbound_mode_label)${NC}"
    else
        MODE_DISPLAY="${CYAN}$(outbound_mode_label)${NC}"
    fi

    # Источник WARP-ключей
    if [ "$CURRENT_OUTBOUND_MODE" = "slave" ]; then
        WARP_KEYS_SRC="${CYAN}не используются (Slave)${NC}"
    elif [[ "$CURRENT_OUTBOUND_MODE" =~ ^(vless|hy2|openvpn)$ ]]; then
        WARP_KEYS_SRC="${CYAN}не используются ($(outbound_protocol_label))${NC}"
    elif [ "$CURRENT_OUTBOUND_MODE" = "wg" ]; then
        if [ "$WG_CONF_FILE" = "manual" ] || [ -z "$WG_CONF_FILE" ]; then
            WARP_KEYS_SRC="${CYAN}WG: ручной ввод${NC}"
        else
            WARP_KEYS_SRC="${CYAN}WG: ${WG_CONF_FILE}${NC}"
        fi
    elif [ "$CURRENT_OUTBOUND_MODE" = "warp" ]; then
        local cur_pk=""
        if command -v jq >/dev/null 2>&1 && [ -f "$SINGBOX_CONF" ]; then
            cur_pk=$(jq -r \
                '.endpoints[] | select(.tag=="warp") | .private_key // empty' \
                "$SINGBOX_CONF" 2>/dev/null || true)
        fi
        WARP_KEYS_SRC="${YELLOW}конфиг sing-box${NC}"
        if [ -n "$cur_pk" ]; then
            if [ -f "$WARP_SYSTEM_CONF" ]; then
                local sys_pk=""
                sys_pk=$(grep -m 1 '^PrivateKey' "$WARP_SYSTEM_CONF" 2>/dev/null \
                    | awk -F'= ' '{print $2}' | tr -d ' \r\n')
                if [ -n "$sys_pk" ] && [ "$sys_pk" = "$cur_pk" ]; then
                    WARP_KEYS_SRC="${GREEN}$WARP_SYSTEM_CONF${NC}"
                fi
            fi
            if [ "$WARP_KEYS_SRC" = "${YELLOW}конфиг sing-box${NC}" ] && \
               [ -f "$WGCF_DIR/wgcf-profile.conf" ] && \
               grep -q 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=' \
               "$WGCF_DIR/wgcf-profile.conf" 2>/dev/null; then
                local wgcf_pk=""
                wgcf_pk=$(grep -m 1 '^PrivateKey = ' "$WGCF_DIR/wgcf-profile.conf" \
                    | awk '{print $3}' | tr -d '\r\n')
                if [ -n "$wgcf_pk" ] && [ "$wgcf_pk" = "$cur_pk" ]; then
                    WARP_KEYS_SRC="${GREEN}$WGCF_DIR/wgcf-profile.conf${NC}"
                fi
            fi
            if [ "$WARP_KEYS_SRC" = "${YELLOW}конфиг sing-box${NC}" ] && \
               [ -f "/root/wgcf-profile.conf" ] && \
               grep -q 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=' \
               "/root/wgcf-profile.conf" 2>/dev/null; then
                local root_pk=""
                root_pk=$(grep -m 1 '^PrivateKey = ' "/root/wgcf-profile.conf" \
                    | awk '{print $3}' | tr -d '\r\n')
                if [ -n "$root_pk" ] && [ "$root_pk" = "$cur_pk" ]; then
                    WARP_KEYS_SRC="${GREEN}/root/wgcf-profile.conf${NC}"
                fi
            fi
        fi
    else
        WARP_KEYS_SRC="${YELLOW}локальные ключи${NC}"
    fi

    # ── Вывод заголовка ──────────────────────────────────────────────────

    echo -e "${CYAN}================================================${NC}"
    echo -e "       🚀 ${YELLOW}Панель управления WARPER${NC} 🚀"
    echo -e "${CYAN}================================================${NC}"
    echo -e ""
    echo -e " 📌 ${CYAN}Версия:${NC}        $VER_STR"
    echo -e " 🔗 ${CYAN}AntiZapret:${NC}    $AZ_WARP_STAT"
    echo -e ""
    echo -e " 📡 ${CYAN}Sing-box:${NC}      $SB_RUN | Автозагрузка: $SB_EN"
    echo -e " ⚙️  ${CYAN}Параметры:${NC}    Log: ${CYAN}$LOG_LEVEL${NC} | MTU: ${CYAN}$MTU${NC}"
    echo -e " 🔀 ${CYAN}Режим:${NC}         $MODE_DISPLAY"
    if declare -F exits_count >/dev/null 2>&1; then
        local _ex_total _ex_en
        _ex_total=$(exits_count)
        if [ "$_ex_total" -gt 0 ]; then
            _ex_en=$(exits_enabled_count)
            echo -e " 🧭 ${CYAN}Доп. выходы:${NC}   ${YELLOW}${_ex_total}${NC} (вкл: ${GREEN}${_ex_en}${NC})"
        fi
    fi
    echo -e ""
    echo -e " 🌐 ${CYAN}DNS (kresd):${NC}   $KR_STAT"
    echo -e " 📁 ${CYAN}Домены:${NC}        $DOM_STAT"
    echo -e "    ${CYAN}Файл:${NC}          ${YELLOW}$MASTER_FILE${NC}"
    echo -e ""
    echo -e " 🔀 ${CYAN}Fake-подсеть:${NC}  ${YELLOW}$SUBNET${NC} — $AZ_STAT"
    echo -e " 🔄 ${CYAN}Автопатч DNS:${NC}  $AP_STAT"
    echo -e " 🔑 ${CYAN}WARP-ключи:${NC}    $WARP_KEYS_SRC"

    if [ "$CURRENT_OUTBOUND_MODE" = "slave" ] && [ -n "$SLAVE_PASSWORD" ]; then
        echo -e " 🔐 ${CYAN}SS-ключ:${NC}       ${YELLOW}${SLAVE_PASSWORD:0:4}…${NC}"
    fi

    local fullvpn_resolve_display
    if [ "$FULLVPN_WARP_RESOLVE" = "y" ]; then
        fullvpn_resolve_display="${GREEN}ВКЛ${NC}"
    else
        fullvpn_resolve_display="${RED}ВЫКЛ${NC}"
    fi
    echo -e " 🌐 ${CYAN}Домены WARPER в FullVPN:${NC}  $fullvpn_resolve_display"
    if [ "$(cli_resolve status)" = "enabled" ]; then
        echo -e " 🔁 ${CYAN}Авто-резолв в IP:${NC}  ${GREEN}ВКЛ${NC}"
    else
        echo -e " 🔁 ${CYAN}Авто-резолв в IP:${NC}  ${RED}ВЫКЛ${NC}"
    fi

    # Предупреждение о правилах up.sh
    if needs_down_sh; then
        echo -e ""
        echo -e " ${RED}⚠️  ВНИМАНИЕ:${NC}     ${RED}Требуется перезапуск правил AntiZapret!${NC}"
        echo -e "                  ${YELLOW}Выполните: down.sh && up.sh${NC}"
    fi

    # ── Меню ─────────────────────────────────────────────────────────────

    echo -e ""
    echo -e "${CYAN}------------------------------------------------${NC}"
    echo -e " ${GREEN}1.${NC} ➕ Добавить домен в WARPER"
    echo -e " ${RED}2.${NC} ➖ Удалить домен из WARPER"
    echo -e " ${YELLOW}3.${NC} 📋 Посмотреть список доменов"
    echo -e " ${CYAN}4.${NC} ✏️  Редактировать список (nano)"
    echo -e " ${CYAN}5.${NC} 🔧 Применить изменения / Синхронизация / Перезапуск Kresd"
    echo -e " ${CYAN}6.${NC} ⚙️  Управление sing-box"
    echo -e " ${CYAN}7.${NC} 📄 Показать логи sing-box"
    echo -e " ${CYAN}D.${NC} 🩺 Диагностика (doctor)"
    echo -e " ${CYAN}S.${NC} 📊 Краткий статус"
    if [ "$CURRENT_OUTBOUND_MODE" = "slave" ]; then
        echo -e " ${CYAN}K.${NC} 🔐 Показать полный SS-ключ"
    fi
    echo -e "${CYAN}------------------------------------------------${NC}"

    # Кнопка включения / выключения / восстановления WARPER
    case "${sb_active}${kr_active}" in
        11) echo -e " ${RED}8.${NC} ⏹️  Отключить WARPER" ;;
        00) echo -e " ${GREEN}8.${NC} ▶️  Включить WARPER" ;;
        *)  echo -e " ${YELLOW}8.${NC} ⚠️  Восстановить / отключить WARPER (частично)" ;;
    esac

    # IP-подсети
    local ip_cnt_menu route_cnt_menu
    ip_cnt_menu=$(count_ip_ranges)
    route_cnt_menu=$(count_tun_routes)
    if [ "$ip_cnt_menu" -gt 0 ] || [ "$route_cnt_menu" -gt 0 ]; then
        local ip_sync_menu
        if ip_ranges_in_sync; then
            ip_sync_menu="${GREEN}✅${NC}"
        else
            ip_sync_menu="${YELLOW}⚠️${NC}"
        fi
        echo -e " ${CYAN}I.${NC} 🌐 IP-подсети ($ip_sync_menu ${CYAN}файл:${NC}${ip_cnt_menu} ${CYAN}маршруты:${NC}${route_cnt_menu})"
    else
        echo -e " ${CYAN}I.${NC} 🌐 Управление IP-подсетями"
    fi

    echo -e " ${CYAN}C.${NC} 📚 Каталог доменов"
    if declare -F exits_count >/dev/null 2>&1; then
        local _ex_menu_tot _ex_menu_en _ex_sync_icon
        _ex_menu_tot=$(exits_count)
        if [ "$_ex_menu_tot" -gt 0 ]; then
            _ex_menu_en=$(exits_enabled_count)
            if exits_rules_in_sync; then _ex_sync_icon="${GREEN}✅${NC}"
            else _ex_sync_icon="${YELLOW}⚠️${NC}"; fi
            echo -e " ${CYAN}E.${NC} 🔀 Дополнительные выходы ($_ex_sync_icon ${CYAN}всего:${NC}${_ex_menu_tot} ${CYAN}вкл:${NC}${_ex_menu_en})"
        else
            echo -e " ${CYAN}E.${NC} 🔀 Дополнительные выходы (multi-outbound)"
        fi
    fi
    echo -e " ${CYAN}9.${NC} 🛠️  Настройки (Автопатч, Подсеть, Списки, Loglevel, MTU, Режим и т.д...)"

    if [ "$MENU_UPDATE_AVAILABLE" = true ]; then
        echo -e " ${YELLOW}10.${NC} ⚡ Обновить WARPER до ${GREEN}$MENU_REMOTE_VER${NC}"
    else
        echo -e " ${CYAN}10.${NC} 🔄 Проверить обновления списков доменов"
    fi

    # Веб-панель (только если модуль web-menu.sh загружен)
    if declare -f web_menu >/dev/null 2>&1; then
        if [ -d "/root/warper/web" ] && [ -f "/root/warper/web/app.py" ]; then
            local web_stat
            if systemctl is-active --quiet warper-web 2>/dev/null; then
                local web_port
                if declare -f web_get_external_port >/dev/null 2>&1; then
                    web_port=$(web_get_external_port)
                else
                    web_port=$(grep -oE 'listen\s+[0-9]+\s+ssl' /etc/nginx/sites-available/warper-web 2>/dev/null | head -1 | awk '{print $2}')
                    if [ -z "$web_port" ]; then
                        web_port=$(grep -oE 'listen\s+[0-9]+' /etc/nginx/sites-available/warper-web 2>/dev/null | awk '{print $2}' | grep -v '^80$' | head -1)
                    fi
                fi
                web_stat="${GREEN}запущена${NC} ${CYAN}(порт ${web_port:-?})${NC}"
            else
                web_stat="${RED}остановлена${NC}"
            fi
            echo -e " ${CYAN}W.${NC} 🌐 Веб-панель: $web_stat"
        else
            echo -e " ${CYAN}W.${NC} 🌐 Веб-панель: ${YELLOW}не установлена${NC}"
        fi
    fi

    echo -e "${CYAN}------------------------------------------------${NC}"
    echo -e " ${RED}U.${NC} 🗑️  Удалить WARPER полностью (или с сохранением настроек)"
    echo -e " ${CYAN}0.${NC} 🚪 Выход"
    echo -e "${CYAN}================================================${NC}"
}

# Главный интерактивный цикл WARPER.
# Отображает меню и обрабатывает выбор пользователя.
run_main_menu() {
    while true; do
        show_main_menu
        read -r -e -p "Выбор: " choice || return 0
        choice=$(echo "${choice:-}" | tr -d ' ')

        case "$choice" in

            # ── Добавить домен ────────────────────────────────────────────
            1)
                echo -e "\n${CYAN}Введите домен (например, openai.com):${NC}"
                read -r -e -p "> " raw_domain || return 0
                [ -n "$raw_domain" ] || continue
                local new_domain
                new_domain=$(validate_domain "${raw_domain:-}") || {
                    echo -e "${RED}Некорректный формат домена!${NC}"
                    sleep 2; continue
                }
                if grep -qxF "$new_domain" "$MASTER_FILE"; then
                    echo -e "${YELLOW}Домен уже есть в списке!${NC}"; sleep 1
                else
                    insert_user_domain "$new_domain"
                    echo -e "${GREEN}Домен '$new_domain' добавлен!${NC}"
                    prompt_apply
                fi
                ;;

            # ── Удалить домен ─────────────────────────────────────────────
            2)
                echo -e "\n${CYAN}Введите домен для удаления:${NC}"
                read -r -e -p "> " raw_del_domain || return 0
                [ -n "$raw_del_domain" ] || continue
                local del_domain
                del_domain=$(validate_domain "${raw_del_domain:-}") || {
                    echo -e "${RED}Некорректный формат домена!${NC}"
                    sleep 2; continue
                }
                if remove_user_domain "$del_domain"; then
                    echo -e "${GREEN}Домен '$del_domain' удалён!${NC}"
                    prompt_apply
                else
                    echo -e "${RED}Нет в ручном списке. Проверьте списки и каталоги.${NC}"; sleep 1
                fi
                ;;

            # ── Показать список доменов ───────────────────────────────────
            3)
                echo -e "\n${CYAN}--- Домены в WARPER ---${NC}"
                if [ -s "$MASTER_FILE" ]; then
                    cat "$MASTER_FILE"
                else
                    echo -e "${YELLOW}Список пуст.${NC}"
                fi
                echo -e "${CYAN}---------------------${NC}"
                read -r -p "Нажмите Enter..."
                ;;

            # ── Редактировать в nano ──────────────────────────────────────
            4)
                if _tui_edit_file "$MASTER_FILE" validate_master_edit; then
                    prompt_apply
                else
                    read -r -p "Нажмите Enter..."
                fi
                ;;

            # ── Синхронизация / патч DNS ──────────────────────────────────
            5)
                _tui_sync_rules
                read -r -p "Нажмите Enter..."
                ;;

            # ── Управление sing-box ───────────────────────────────────────
            6) singbox_menu ;;

            # ── Логи ──────────────────────────────────────────────────────
            7) show_logs ;;

            # ── Включить / выключить WARPER ───────────────────────────────
            8) toggle_warper ;;

            # ── Настройки ─────────────────────────────────────────────────
            9) settings_menu ;;

            # ── Обновление / проверка списков ─────────────────────────────
            10)
                if [ "$MENU_UPDATE_AVAILABLE" = true ]; then
                    update_warper
                else
                    echo -e "\n${CYAN}Проверка обновлений списков...${NC}"
                    mkdir -p "$DOWNLOAD_DIR"

                    download_file_safe "$REPO_URL/download/gemini.txt" \
                        "/tmp/gemini.txt" "gemini.txt" || { sleep 2; continue; }
                    download_file_safe "$REPO_URL/download/chatgpt.txt" \
                        "/tmp/chatgpt.txt" "chatgpt.txt" || {
                        rm -f /tmp/gemini.txt; sleep 2; continue
                    }

                    local lists_changed=false
                    if ! cmp -s /tmp/gemini.txt "$DOWNLOAD_DIR/gemini.txt" 2>/dev/null; then
                        mv /tmp/gemini.txt "$DOWNLOAD_DIR/gemini.txt"
                        lists_changed=true
                    else
                        rm -f /tmp/gemini.txt
                    fi
                    if ! cmp -s /tmp/chatgpt.txt "$DOWNLOAD_DIR/chatgpt.txt" 2>/dev/null; then
                        mv /tmp/chatgpt.txt "$DOWNLOAD_DIR/chatgpt.txt"
                        lists_changed=true
                    else
                        rm -f /tmp/chatgpt.txt
                    fi

                    if [ "$lists_changed" = true ]; then
                        update_list_blocks
                        echo -e "${GREEN}Найдены новые домены! Списки обновлены.${NC}"
                        prompt_apply
                    else
                        echo -e "${GREEN}Списки доменов актуальны.${NC}"
                        sleep 2
                    fi
                fi
                ;;

            # ── IP-подсети ────────────────────────────────────────────────
            i|I) ip_ranges_menu ;;
            c|C) catalog_menu ;;
            e|E) exits_menu ;;

            # ── Doctor ────────────────────────────────────────────────────
            d|D)
                doctor
                read -r -p "Нажмите Enter..."
                ;;

            # ── Status ────────────────────────────────────────────────────
            s|S)
                status_cmd
                read -r -p "Нажмите Enter..."
                ;;

            # ── Показать полный SS-ключ ───────────────────────────────────
            k|K)
                load_slave_config
                if [ "$CURRENT_OUTBOUND_MODE" = "slave" ] && [ -n "$SLAVE_PASSWORD" ]; then
                    echo -e "\n${CYAN}Полный ключ Shadowsocks:${NC} ${YELLOW}${SLAVE_PASSWORD}${NC}"
                    echo -e "${CYAN}Сервер:${NC} ${YELLOW}${SLAVE_SERVER}:${SLAVE_PORT}${NC}"
                else
                    echo -e "${YELLOW}Режим Slave не активен.${NC}"
                fi
                read -r -p "Нажмите Enter..."
                ;;

            # ── Веб-панель ────────────────────────────────────────────────
            w|W)
                if declare -f web_menu >/dev/null 2>&1; then
                    web_menu
                else
                    echo -e "${YELLOW}Модуль веб-панели не загружен.${NC}"
                    sleep 1
                fi
                ;;

            # ── Удаление WARPER ───────────────────────────────────────────
            u|U)
                if [ -f "$WARPER_DIR/uninstaller.sh" ]; then
                    exec bash "$WARPER_DIR/uninstaller.sh"
                else
                    exec curl -fsSL "$REPO_URL/uninstaller.sh?t=$(date +%s)" | bash
                fi
                ;;

            # ── Выход ─────────────────────────────────────────────────────
            0)
                clear
                exit 0
                ;;

            *)
                echo -e "${RED}Неверный выбор.${NC}"
                sleep 1
                ;;
        esac
    done
}
