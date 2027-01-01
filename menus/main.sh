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
    _tui_size
    load_slave_config
    load_wg_config
    get_remote_version >/dev/null || :
    MENU_REMOTE_VER=${REMOTE_VER_CACHE:-}
    MENU_UPDATE_AVAILABLE=false
    local version_note="" update_label="Обновить списки доменов"
    if [ -z "$MENU_REMOTE_VER" ]; then
        version_note="  ·  версия не проверена"
    elif version_gt "$MENU_REMOTE_VER" "$LOCAL_VER"; then
        MENU_UPDATE_AVAILABLE=true
        version_note="  ·  доступна $MENU_REMOTE_VER"
        update_label="Обновить WARPER до $MENU_REMOTE_VER"
    fi

    local sb=0 dns=0 state action color extra="" ip_note="" warning=""
    systemctl is-active --quiet sing-box && sb=1
    kresd_patched && dns=1
    case "$sb$dns" in
        11) state="Работает"; color=$GREEN; action="Отключить WARPER" ;;
        00) state="Выключен"; color=$YELLOW; action="Включить WARPER" ;;
        10) state="Частично · DNS не подключён"; color=$YELLOW; action="Восстановить / отключить WARPER" ;;
        01) state="Частично · sing-box остановлен"; color=$YELLOW; action="Восстановить / отключить WARPER" ;;
    esac
    local total=0 active=0
    if declare -F exits_count >/dev/null 2>&1; then
        total=$(exits_count)
        if [ "$total" -gt 0 ]; then
            active=$(exits_enabled_count)
            extra=" ($active/$total)"
            if ! exits_rules_in_sync; then extra+=" !"; fi
        fi
    fi
    if ! domains_in_sync_cached; then warning="Списки не применены · 5"; fi
    if ! ip_ranges_in_sync; then ip_note=" · нужна синхронизация"; fi
    if needs_down_sh; then warning="Проверьте правила AntiZapret · D"; fi

    printf ' %bWARPER %s%b%s\n' "$CYAN" "$LOCAL_VER" "$NC" "$version_note"
    printf ' %b%s%b\n' "$color" "$state" "$NC"
    printf ' Выход: %s\n' "$(_tui_label "$(outbound_mode_label)" "$((TUI_COLS-9))")"
    if [ -n "$warning" ]; then echo -e " ${YELLOW}! $warning${NC}"; fi
    if (( TUI_COLS >= 65 && TUI_ROWS >= 26 )); then
        echo -e " ${CYAN}───────────────── Правила маршрутизации ─────────────────${NC}"
    fi
    echo -e "  ${GREEN}1${NC}  Добавить домен в WARPER"
    echo -e "  ${RED}2${NC}  Удалить домен из WARPER"
    echo -e "  ${CYAN}3${NC}  Посмотреть домены"
    echo -e "  ${CYAN}4${NC}  Редактировать домены (nano)"
    echo -e "  ${CYAN}5${NC}  Применить правила и обновить DNS"
    echo -e "  ${CYAN}I${NC}  IP-подсети$ip_note"
    echo -e "  ${CYAN}C${NC}  Каталог доменов"
    echo -e "  ${CYAN}E${NC}  Дополнительные выходы$extra"
    if (( TUI_COLS >= 65 && TUI_ROWS >= 26 )); then
        echo -e " ${CYAN}────────────────────── Управление ───────────────────────${NC}"
    fi
    echo -e "  ${CYAN}6${NC}  Управление sing-box"
    echo -e "  ${CYAN}7${NC}  Журнал sing-box"
    echo -e "  ${YELLOW}8${NC}  $action"
    echo -e "  ${CYAN}9${NC}  Настройки и основной выход"
    echo -e " ${CYAN}10${NC}  $update_label"
    if declare -F web_menu >/dev/null; then
        local web_state="установить"
        if web_is_installed; then
            if web_is_running; then web_state="работает"; else web_state="остановлена"; fi
        fi
        echo -e "  ${CYAN}W${NC}  Веб-панель · $web_state"
    fi
    if [ "$CURRENT_OUTBOUND_MODE" = slave ]; then
        echo -e "  ${YELLOW}K${NC}  Показать ключ Shadowsocks"
    fi
    echo -e "  ${CYAN}S${NC}  Статус        ${CYAN}D${NC}  Диагностика"
    echo -e "  ${CYAN}0${NC}  Выход         ${RED}U${NC}  Удалить WARPER"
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
