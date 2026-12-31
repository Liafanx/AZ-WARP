#!/bin/bash
# warper menus: exits-menu.sh
# Интерактивное TUI-меню управления дополнительными выходами (multi-outbound):
# мастер добавления выхода, управление доменами/CIDR/списками/каталогами,
# приоритет правил, диагностика пересечений и тест связности.
# Подключается через source из warper.sh

# ===== Вспомогательные функции ввода =====

# Извлекает share-ссылку даже если пользователь вставил всю команду warper mode ...
_exits_extract_link() {
    local raw="$1"
    local url_re="((ss|vless|hy2|hysteria2)://[^\"'[:space:]]+)"
    if [[ "$raw" =~ $url_re ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    else
        raw="${raw#"${raw%%[![:space:]]*}"}"
        raw="${raw%"${raw##*[![:space:]]}"}"
        printf '%s\n' "$raw"
    fi
}

# Выбор протокола выхода -> записывает в _EX_PROTO (или возвращает 1 при отмене).
_exits_choose_protocol() {
    _EX_PROTO=""
    echo -e "\n${CYAN}Выберите протокол выхода:${NC}"
    echo -e " ${GREEN}1.${NC} VLESS       — VLESS / VLESS+Reality по ссылке vless://"
    echo -e " ${CYAN}2.${NC} Hysteria2   — по ссылке hy2://"
    echo -e " ${CYAN}3.${NC} Shadowsocks — донор-сервер (ss:// или IP + порт + ключ)"
    echo -e " ${CYAN}4.${NC} WireGuard   — по файлу .conf"
    echo -e " ${CYAN}5.${NC} OpenVPN     — по файлу .ovpn (ProtonVPN и др.)"
    echo -e " ${CYAN}6.${NC} WARP        — Cloudflare WARP по wgcf/warp .conf"
    echo -e " ${CYAN}0.${NC} Отмена"
    local pick
    read -r -e -p "Выбор [0-6]: " pick
    case "${pick:-}" in
        1) _EX_PROTO="vless" ;;
        2) _EX_PROTO="hy2" ;;
        3) _EX_PROTO="ss" ;;
        4) _EX_PROTO="wg" ;;
        5) _EX_PROTO="openvpn" ;;
        6) _EX_PROTO="warp" ;;
        *) return 1 ;;
    esac
    return 0
}

# Запрашивает источник подключения для заданного протокола.
# Устанавливает _EX_SRC, _EX_USER, _EX_PASS (возвращает 1 при отмене/ошибке).
_exits_pick_source_interactive() {
    local proto="$1"
    _EX_SRC=""
    _EX_USER=""
    _EX_PASS=""

    case "$proto" in
        vless)
            echo -e "\n${CYAN}Подключение по ссылке vless://${NC}"
            echo -e "${YELLOW}Ссылку донора выдаёт команда: warperslave link${NC}"
            local raw
            read -r -e -p "Ссылка vless:// (Enter — отмена): " raw
            [ -n "${raw:-}" ] || return 1
            _EX_SRC=$(_exits_extract_link "$raw")
            return 0
            ;;

        hy2)
            echo -e "\n${CYAN}Подключение по ссылке hy2://${NC}"
            echo -e "${YELLOW}Ссылку донора выдаёт команда: warperslave link${NC}"
            local raw
            read -r -e -p "Ссылка hy2:// (Enter — отмена): " raw
            [ -n "${raw:-}" ] || return 1
            _EX_SRC=$(_exits_extract_link "$raw")
            return 0
            ;;

        ss|slave)
            echo -e "\n${CYAN}Подключение Shadowsocks (донор-сервер)${NC}"
            local raw
            read -r -e -p "Ссылка ss:// или IP/домен сервера (Enter — отмена): " raw
            [ -n "${raw:-}" ] || return 1
            raw=$(_exits_extract_link "$raw")
            if [[ "$raw" == ss://* ]]; then
                _EX_SRC="$raw"
                return 0
            fi
            if [[ ! "$raw" =~ ^[0-9a-zA-Z._:-]+$ ]]; then
                echo -e "${RED}Некорректный адрес сервера!${NC}"
                return 1
            fi
            local ss_port ss_pass=""
            read -r -e -p "Порт [8444]: " ss_port
            ss_port="${ss_port:-8444}"
            if ! validate_port_simple "$ss_port"; then
                echo -e "${RED}Некорректный порт!${NC}"
                return 1
            fi
            read -r -e -p "Ключ Shadowsocks: " ss_pass
            if [ -z "$ss_pass" ]; then
                echo -e "${RED}Ключ не может быть пустым!${NC}"
                return 1
            fi
            _EX_SRC="$raw"
            _EX_USER="$ss_port"
            _EX_PASS="$ss_pass"
            return 0
            ;;

        wg)
            echo -e "\n${CYAN}Выбор WireGuard-конфига (.conf)${NC}"
            echo -e "${YELLOW}Положите .conf в /root или /root/warper — он появится в списке.${NC}"
            local -a wg_files=()
            local line wf wep idx=1
            while IFS='|' read -r wf wep; do
                [ -z "$wf" ] && continue
                wg_files+=("$wf")
                echo -e " ${GREEN}${idx}.${NC} ${YELLOW}${wf}${NC} (${CYAN}${wep}${NC})"
                idx=$((idx + 1))
            done < <(cli_wg_list)
            [ ${#wg_files[@]} -eq 0 ] && echo -e " ${YELLOW}Конфиги WG не найдены.${NC}"
            echo -e " ${CYAN}P.${NC} Указать путь вручную"
            echo -e " ${CYAN}0.${NC} Отмена"

            local pick path=""
            read -r -e -p "Выбор: " pick
            case "${pick:-}" in
                p|P) read -r -e -p "Путь к .conf: " path ;;
                0|"") return 1 ;;
                *)
                    if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#wg_files[@]} )); then
                        path="${wg_files[$((pick - 1))]}"
                    fi
                    ;;
            esac
            if [ -z "$path" ] || [ ! -f "$path" ]; then
                echo -e "${RED}Файл не найден: ${path:-пусто}${NC}"
                return 1
            fi
            _EX_SRC="$path"
            return 0
            ;;

        openvpn)
            echo -e "\n${CYAN}Выбор файла OpenVPN (.ovpn)${NC}"
            echo -e "${YELLOW}Положите .ovpn в /root или /root/warper — он появится в списке.${NC}"
            local -a ov_files=()
            local f idx=1
            while IFS= read -r f; do
                [ -z "$f" ] && continue
                ov_files+=("$f")
                echo -e " ${GREEN}${idx}.${NC} ${YELLOW}${f}${NC}"
                idx=$((idx + 1))
            done < <(scan_ovpn_configs)
            [ ${#ov_files[@]} -eq 0 ] && echo -e " ${YELLOW}Файлы .ovpn не найдены.${NC}"
            echo -e " ${CYAN}P.${NC} Указать путь вручную"
            echo -e " ${CYAN}0.${NC} Отмена"

            local pick path=""
            read -r -e -p "Выбор: " pick
            case "${pick:-}" in
                p|P) read -r -e -p "Путь к .ovpn: " path ;;
                0|"") return 1 ;;
                *)
                    if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#ov_files[@]} )); then
                        path="${ov_files[$((pick - 1))]}"
                    fi
                    ;;
            esac
            if [ -z "$path" ] || [ ! -f "$path" ]; then
                echo -e "${RED}Файл не найден: ${path:-пусто}${NC}"
                return 1
            fi
            _EX_SRC="$path"

            if ovpn_needs_auth "$path"; then
                echo -e "${YELLOW}Конфиг требует логин и пароль (auth-user-pass).${NC}"
                local saved_u=""
                saved_u=$(ovpn_saved_auth "$path" username)
                if [ -n "$saved_u" ]; then
                    echo -e "Сохранён логин: ${GREEN}${saved_u}${NC}"
                    read -r -e -p "Логин (Enter — сохранённый): " _EX_USER
                else
                    read -r -e -p "Логин: " _EX_USER
                fi
                if [ -n "$_EX_USER" ]; then
                    read -r -s -p "Пароль: " _EX_PASS
                    echo ""
                fi
            fi
            return 0
            ;;

        warp)
            echo -e "\n${CYAN}Выбор WARP-конфига${NC}"
            local -a wp_paths=()
            local src pth addr cur idx=1
            while IFS='|' read -r src pth addr cur; do
                [ -z "$pth" ] && continue
                wp_paths+=("$pth")
                echo -e " ${GREEN}${idx}.${NC} ${src}: ${YELLOW}${pth}${NC} (${CYAN}${addr}${NC})"
                idx=$((idx + 1))
            done < <(cli_warpkey_list)
            [ ${#wp_paths[@]} -eq 0 ] && echo -e " ${YELLOW}Готовые WARP-ключи не найдены.${NC}"
            echo -e " ${CYAN}G.${NC} Сгенерировать новый ключ (wgcf)"
            echo -e " ${CYAN}P.${NC} Указать путь к .conf вручную"
            echo -e " ${CYAN}0.${NC} Отмена"

            local pick path=""
            read -r -e -p "Выбор: " pick
            case "${pick:-}" in
                g|G)
                    if ! cli_generate_warp_key; then
                        return 1
                    fi
                    path="$WGCF_DIR/wgcf-profile.conf"
                    ;;
                p|P) read -r -e -p "Путь к WARP .conf: " path ;;
                0|"") return 1 ;;
                *)
                    if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#wp_paths[@]} )); then
                        path="${wp_paths[$((pick - 1))]}"
                    fi
                    ;;
            esac
            if [ -z "$path" ] || [ ! -f "$path" ]; then
                echo -e "${RED}Файл не найден: ${path:-пусто}${NC}"
                return 1
            fi
            _EX_SRC="$path"
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# Подбирает свободный ID по умолчанию на основе протокола.
_exits_suggest_id() {
    local base="$1" n=1 cand
    while true; do
        cand="${base}${n}"
        if ! jq -e --arg id "$cand" '.[] | select(.id == $id)' <<< "$(exits_summary_json)" >/dev/null 2>&1; then
            echo "$cand"
            return 0
        fi
        n=$((n + 1))
    done
}

# ===== Мастер добавления нового выхода =====

exits_add_wizard() {
    clear
    echo -e "${CYAN}================================================${NC}"
    echo -e "      ➕ ${YELLOW}ДОБАВЛЕНИЕ НОВОГО ВЫХОДА${NC}"
    echo -e "${CYAN}================================================${NC}"

    if ! _exits_choose_protocol; then
        return 0
    fi
    local proto="$_EX_PROTO"

    if ! _exits_pick_source_interactive "$proto"; then
        sleep 1
        return 0
    fi

    local suggested id=""
    suggested=$(_exits_suggest_id "$proto")
    echo -e ""
    echo -e "${CYAN}Идентификатор выхода (латиница, цифры, _ или -, например: slave1, proton):${NC}"
    read -r -e -p "ID [${suggested}]: " id
    id="${id:-$suggested}"

    local display_name=""
    read -r -e -p "Отображаемое имя (Enter — автоматически): " display_name

    local -a add_args=(add "$id" "$proto" "$_EX_SRC")
    [ -n "$_EX_USER" ] && add_args+=(--user "$_EX_USER")
    [ -n "$_EX_PASS" ] && add_args+=(--pass "$_EX_PASS")
    [ -n "$display_name" ] && add_args+=(--name "$display_name")

    if [[ "$proto" =~ ^(wg|openvpn|warp)$ ]]; then
        local dns_ip="" dns_tr="" mtu_val=""
        read -r -e -p "DNS-сервер для этого туннеля (Enter — по умолчанию): " dns_ip
        [ -n "$dns_ip" ] && add_args+=(--dns "$dns_ip")
        read -r -e -p "Транспорт DNS [tcp/udp, Enter — общий (${DNS_TRANSPORT:-tcp})]: " dns_tr
        [ -n "$dns_tr" ] && add_args+=(--dns-transport "$dns_tr")
        read -r -e -p "MTU 1280-1500 (Enter — по умолчанию): " mtu_val
        [ -n "$mtu_val" ] && add_args+=(--mtu "$mtu_val")
    fi

    local en_ans
    read -r -e -p "Включить выход сразу? [Y/n]: " en_ans
    if [[ "$en_ans" =~ ^[Nn]$ ]]; then
        add_args+=(--disabled)
    fi

    echo -e "\n${YELLOW}Проверка и применение конфигурации...${NC}"
    if cli_exit "${add_args[@]}"; then
        echo -e ""
        local do_test
        read -r -e -p "Проверить связность выхода сейчас? [y/N]: " do_test
        if [[ "$do_test" =~ ^[Yy]$ ]]; then
            echo -e "${CYAN}Тестирование выхода '${id}'...${NC}"
            cli_exit test "$id" || true
            read -r -p "Нажмите Enter..."
        fi
        local do_open
        read -r -e -p "Открыть настройки маршрутов этого выхода? [Y/n]: " do_open
        if [[ -z "$do_open" || "$do_open" =~ ^[Yy]$ ]]; then
            exits_manage_one "$id"
        fi
    else
        echo -e "${RED}Не удалось добавить выход.${NC}"
        read -r -p "Нажмите Enter..."
    fi
}

# ===== Подменю IP-подсетей выхода =====

exits_ips_submenu() {
    local id="$1"
    while true; do
        clear
        local info ip_cnt ip_file
        info=$(python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" show --id "$id" --subnet "$SUBNET" 2>/dev/null) || return 0
        ip_cnt=$(jq -r '.ip_ranges_count' <<< "$info")
        ip_file=$(jq -r '.ip_ranges_file' <<< "$info")

        echo -e "${CYAN}================================================${NC}"
        echo -e "   🌐 ${YELLOW}IP-ПОДСЕТИ ВЫХОДА: ${id}${NC}"
        echo -e "${CYAN}================================================${NC}"
        echo -e " 📁 ${CYAN}Файл:${NC}     ${YELLOW}${ip_file}${NC}"
        echo -e " 🔀 ${CYAN}Подсетей:${NC} ${YELLOW}${ip_cnt}${NC}"
        echo -e "${CYAN}------------------------------------------------${NC}"
        echo -e " ${GREEN}1.${NC} ➕ Добавить подсеть (CIDR)"
        echo -e " ${RED}2.${NC} ➖ Удалить подсеть"
        echo -e " ${CYAN}3.${NC} 📋 Показать список подсетей"
        echo -e " ${CYAN}4.${NC} ✏️  Редактировать файл (nano)"
        echo -e " ${CYAN}0.${NC} ↩️  Назад"
        echo -e "${CYAN}================================================${NC}"

        local ch
        read -r -e -p "Выбор [0-4]: " ch
        case "${ch:-}" in
            1)
                echo -e "\n${CYAN}Введите подсеть A.B.C.D/M (пример: 91.108.4.0/22):${NC}"
                local cidr
                read -r -e -p "> " cidr
                [ -n "${cidr:-}" ] || continue
                cli_exit ips "$id" add "$cidr" || true
                read -r -p "Нажмите Enter..."
                ;;
            2)
                local list
                list=$(cli_exit ips "$id" list 2>/dev/null || true)
                if [ -z "$list" ]; then
                    echo -e "${YELLOW}Список подсетей пуст.${NC}"
                    read -r -p "Нажмите Enter..."
                    continue
                fi
                echo -e "\n${CYAN}Подсети выхода '${id}':${NC}"
                local -a arr=()
                mapfile -t arr <<< "$list"
                local i=1 r
                for r in "${arr[@]}"; do
                    echo -e " ${GREEN}${i}.${NC} $r"
                    i=$((i + 1))
                done
                local pick target=""
                read -r -e -p "Номер или CIDR для удаления (0 — отмена): " pick
                [ -z "${pick:-}" ] || [ "$pick" = "0" ] && continue
                if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#arr[@]} )); then
                    target="${arr[$((pick - 1))]}"
                else
                    target="$pick"
                fi
                cli_exit ips "$id" remove "$target" || true
                read -r -p "Нажмите Enter..."
                ;;
            3)
                echo -e "\n${CYAN}--- Подсети выхода '${id}' ---${NC}"
                local list
                list=$(cli_exit ips "$id" list 2>/dev/null || true)
                if [ -n "$list" ]; then
                    echo "$list" | nl -ba
                else
                    echo -e "${YELLOW}Список пуст.${NC}"
                fi
                read -r -p "Нажмите Enter..."
                ;;
            4)
                cli_exit ips "$id" edit || true
                sleep 1
                ;;
            0) return 0 ;;
            *) ;;
        esac
    done
}

# ===== Подменю параметров выхода =====

exits_edit_params_menu() {
    local id="$1"
    while true; do
        clear
        local info name proto kind pos total dns_srv dns_tr mtu
        info=$(python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" show --id "$id" --subnet "$SUBNET" 2>/dev/null) || return 0
        name=$(jq -r '.name' <<< "$info")
        proto=$(jq -r '.protocol_label' <<< "$info")
        kind=$(jq -r '.kind' <<< "$info")
        pos=$(jq -r '.position' <<< "$info")
        total=$(jq -r '.total_exits' <<< "$info")
        dns_srv=$(jq -r '.dns_server // empty' <<< "$info")
        dns_tr=$(jq -r '.dns_transport // empty' <<< "$info")
        mtu=$(jq -r '.mtu // empty' <<< "$info")

        echo -e "${CYAN}================================================${NC}"
        echo -e "   🔧 ${YELLOW}ПАРАМЕТРЫ ВЫХОДА: ${id}${NC}"
        echo -e "${CYAN}================================================${NC}"
        echo -e " ${CYAN}1.${NC} Имя:                [${YELLOW}${name}${NC}]"
        echo -e " ${CYAN}2.${NC} Заменить источник:  [${CYAN}${proto}${NC}]"
        echo -e " ${CYAN}3.${NC} Приоритет правил:   [${YELLOW}${pos} из ${total}${NC}]"
        if [ "$kind" = "endpoint" ]; then
            echo -e " ${CYAN}4.${NC} DNS-сервер выхода:  [${YELLOW}${dns_srv:-1.1.1.1 (по умолч.)}${NC}]"
            echo -e " ${CYAN}5.${NC} Транспорт DNS:      [${YELLOW}${dns_tr:-общий (${DNS_TRANSPORT:-tcp})}${NC}]"
            echo -e " ${CYAN}6.${NC} MTU выхода:         [${YELLOW}${mtu:-по умолч.}${NC}]"
        fi
        echo -e " ${CYAN}0.${NC} ↩️  Назад"
        echo -e "${CYAN}================================================${NC}"

        local ch
        read -r -e -p "Выбор: " ch
        case "${ch:-}" in
            1)
                local new_name
                read -r -e -p "Новое имя (Enter — отмена): " new_name
                [ -n "${new_name:-}" ] || continue
                cli_exit update "$id" --name "$new_name" || true
                sleep 1
                ;;
            2)
                if ! _exits_choose_protocol; then continue; fi
                if ! _exits_pick_source_interactive "$_EX_PROTO"; then sleep 1; continue; fi
                local -a uargs=(update "$id" --source "$_EX_PROTO" "$_EX_SRC")
                [ -n "$_EX_USER" ] && uargs+=(--user "$_EX_USER")
                [ -n "$_EX_PASS" ] && uargs+=(--pass "$_EX_PASS")
                echo -e "${YELLOW}Обновление подключения...${NC}"
                cli_exit "${uargs[@]}" || true
                read -r -p "Нажмите Enter..."
                ;;
            3)
                local new_pos
                read -r -e -p "Новая позиция приоритета (1-${total}, 1 = высший): " new_pos
                [ -n "${new_pos:-}" ] || continue
                cli_exit move "$id" "$new_pos" || true
                sleep 1
                ;;
            4)
                [ "$kind" = "endpoint" ] || continue
                local new_dns
                read -r -e -p "IPv4 DNS-сервера (пусто или '-' — сбросить): " new_dns
                [ "$new_dns" = "-" ] && new_dns=""
                cli_exit update "$id" --dns "$new_dns" || true
                sleep 1
                ;;
            5)
                [ "$kind" = "endpoint" ] || continue
                echo -e " ${CYAN}1.${NC} tcp   ${CYAN}2.${NC} udp   ${CYAN}3.${NC} Общий (${DNS_TRANSPORT:-tcp})"
                local tr_pick
                read -r -e -p "Выбор [1-3]: " tr_pick
                case "${tr_pick:-}" in
                    1) cli_exit update "$id" --dns-transport tcp || true ;;
                    2) cli_exit update "$id" --dns-transport udp || true ;;
                    3) cli_exit update "$id" --dns-transport "" || true ;;
                esac
                sleep 1
                ;;
            6)
                [ "$kind" = "endpoint" ] || continue
                local new_mtu
                read -r -e -p "MTU 1280-1500 (пусто или '-' — по умолчанию): " new_mtu
                [ "$new_mtu" = "-" ] && new_mtu=""
                cli_exit update "$id" --mtu "$new_mtu" || true
                sleep 1
                ;;
            0) return 0 ;;
            *) ;;
        esac
    done
}

# ===== Карточка управления конкретным выходом =====

exits_manage_one() {
    local id="$1"
    while true; do
        clear
        local info
        info=$(python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" show --id "$id" --subnet "$SUBNET" 2>/dev/null) || return 0

        local name enabled proto kind server port pos total
        local cust_cnt eff_cnt ip_cnt lists cats conf_cnt
        name=$(jq -r '.name' <<< "$info")
        enabled=$(jq -r '.enabled' <<< "$info")
        proto=$(jq -r '.protocol_label' <<< "$info")
        kind=$(jq -r '.kind' <<< "$info")
        server=$(jq -r '.server // "?"' <<< "$info")
        port=$(jq -r '.port // (.ports[0] // "?")' <<< "$info")
        pos=$(jq -r '.position' <<< "$info")
        total=$(jq -r '.total_exits' <<< "$info")
        cust_cnt=$(jq -r '.custom_domains_count' <<< "$info")
        eff_cnt=$(jq -r '.domains_count' <<< "$info")
        ip_cnt=$(jq -r '.ip_ranges_count' <<< "$info")
        lists=$(jq -r '(.lists // []) | join(", ")' <<< "$info")
        cats=$(jq -r '(.catalogs // []) | join(", ")' <<< "$info")
        conf_cnt=$(jq '[.conflicts[]? | select(.severity == "warning")] | length' <<< "$info" 2>/dev/null || echo 0)

        local st_str toggle_lbl
        if [ "$enabled" = "true" ]; then
            st_str="${GREEN}🟢 ВКЛ${NC}"
            toggle_lbl="⏹️  Выключить выход"
        else
            st_str="${RED}🔴 ВЫКЛ${NC}"
            toggle_lbl="▶️  Включить выход"
        fi

        echo -e "${CYAN}================================================${NC}"
        echo -e "   🔀 ${YELLOW}ВЫХОД: ${id}${NC} (${name})"
        echo -e "${CYAN}================================================${NC}"
        echo -e " 📊 ${CYAN}Статус:${NC}     ${st_str} | Приоритет: ${YELLOW}#${pos}/${total}${NC}"
        echo -e " 🌐 ${CYAN}Протокол:${NC}   ${proto} (${server}:${port})"
        echo -e " 📁 ${CYAN}Домены:${NC}     ${YELLOW}${eff_cnt}${NC} всего (своих: ${cust_cnt})"
        echo -e " 🔀 ${CYAN}IP-подсети:${NC} ${YELLOW}${ip_cnt}${NC} CIDR"
        echo -e " 📦 ${CYAN}Списки:${NC}     ${lists:-нет}"
        echo -e " 📚 ${CYAN}Каталоги:${NC}   ${cats:-нет}"
        if [ "$conf_cnt" -gt 0 ]; then
            echo -e " ${YELLOW}⚠️  Пересечений с другими выходами: ${conf_cnt}${NC}"
        fi
        echo -e "${CYAN}------------------------------------------------${NC}"
        echo -e " ${GREEN}1.${NC} ➕ Добавить домен в выход"
        echo -e " ${RED}2.${NC} ➖ Удалить домен из выхода"
        echo -e " ${CYAN}3.${NC} 📋 Показать домены выхода"
        echo -e " ${CYAN}4.${NC} ✏️  Редактировать домены (nano)"
        echo -e " ${CYAN}5.${NC} 🌐 Управление IP-подсетями выхода (${ip_cnt})"
        echo -e " ${CYAN}6.${NC} 📦 Встроенные списки (Gemini / ChatGPT)"
        echo -e " ${CYAN}7.${NC} 📚 Каталоги доменов (v2fly)"
        echo -e " ${CYAN}8.${NC} ${toggle_lbl}"
        echo -e " ${CYAN}9.${NC} 🔧 Параметры (имя, источник, приоритет, DNS/MTU)"
        echo -e " ${GREEN}T.${NC} 🧪 Проверить связность выхода (test)"
        echo -e " ${RED}D.${NC} 🗑️  Удалить выход"
        echo -e " ${CYAN}0.${NC} ↩️  Назад к списку выходов"
        echo -e "${CYAN}================================================${NC}"

        local ch
        read -r -e -p "Выбор: " ch
        ch=$(echo "${ch:-}" | tr -d ' ')
        case "$ch" in
            1)
                local dom
                read -r -e -p "Домен для выхода '${id}' (например, openai.com): " dom
                [ -n "${dom:-}" ] || continue
                cli_exit domains "$id" add "$dom" || true
                read -r -p "Нажмите Enter..."
                ;;
            2)
                local dom
                read -r -e -p "Домен для удаления из '${id}': " dom
                [ -n "${dom:-}" ] || continue
                cli_exit domains "$id" remove "$dom" || true
                read -r -p "Нажмите Enter..."
                ;;
            3)
                echo -e "\n${CYAN}--- Свои домены выхода '${id}' (${cust_cnt}) ---${NC}"
                local cust_list
                cust_list=$(cli_exit domains "$id" list 2>/dev/null || true)
                if [ -n "$cust_list" ]; then
                    echo "$cust_list" | nl -ba
                else
                    echo -e "${YELLOW}Своих доменов нет.${NC}"
                fi
                if [ "$eff_cnt" -gt "$cust_cnt" ]; then
                    echo -e "\n${CYAN}Всего активных доменов (включая списки/каталоги): ${eff_cnt}${NC}"
                    local show_all
                    read -r -e -p "Показать все ${eff_cnt} доменов? [y/N]: " show_all
                    if [[ "$show_all" =~ ^[Yy]$ ]]; then
                        cli_exit domains "$id" list --all 2>/dev/null | nl -ba
                    fi
                fi
                read -r -p "Нажмите Enter..."
                ;;
            4)
                cli_exit domains "$id" edit || true
                sleep 1
                ;;
            5)
                exits_ips_submenu "$id"
                ;;
            6)
                local has_gem="ВЫКЛ" has_gpt="ВЫКЛ"
                jq -e '.lists | index("gemini") != null' <<< "$info" >/dev/null 2>&1 && has_gem="ВКЛ"
                jq -e '.lists | index("chatgpt") != null' <<< "$info" >/dev/null 2>&1 && has_gpt="ВКЛ"
                echo -e "\n${CYAN}Привязка встроенных списков к выходу '${id}':${NC}"
                echo -e " ${CYAN}1.${NC} Gemini:  [${has_gem}]"
                echo -e " ${CYAN}2.${NC} ChatGPT: [${has_gpt}]"
                echo -e " ${CYAN}0.${NC} Отмена"
                local lp
                read -r -e -p "Выбор [0-2]: " lp
                case "${lp:-}" in
                    1)
                        if [ "$has_gem" = "ВКЛ" ]; then cli_exit unbind-list "$id" gemini || true
                        else cli_exit bind-list "$id" gemini || true; fi
                        sleep 1
                        ;;
                    2)
                        if [ "$has_gpt" = "ВКЛ" ]; then cli_exit unbind-list "$id" chatgpt || true
                        else cli_exit bind-list "$id" chatgpt || true; fi
                        sleep 1
                        ;;
                esac
                ;;
            7)
                echo -e "\n${CYAN}Привязанные каталоги:${NC} ${cats:-нет}"
                local inst_cats=""
                if declare -F catalog_list_installed >/dev/null 2>&1; then
                    inst_cats=$(catalog_list_installed 2>/dev/null || true)
                fi
                if [ -n "$inst_cats" ]; then
                    echo -e "${CYAN}Установленные каталоги:${NC}"
                    echo "$inst_cats" | sed 's/^/  • /'
                else
                    echo -e "${YELLOW}Установленных каталогов нет (установите через меню C или: warper catalog add ИМЯ).${NC}"
                fi
                echo -e ""
                echo -e " ${GREEN}1.${NC} Привязать каталог"
                echo -e " ${RED}2.${NC} Отвязать каталог"
                echo -e " ${CYAN}0.${NC} Отмена"
                local cp cname
                read -r -e -p "Выбор [0-2]: " cp
                case "${cp:-}" in
                    1)
                        read -r -e -p "Имя каталога: " cname
                        [ -n "${cname:-}" ] && { cli_exit bind-catalog "$id" "$cname" || true; read -r -p "Нажмите Enter..."; }
                        ;;
                    2)
                        read -r -e -p "Имя каталога для отвязки: " cname
                        [ -n "${cname:-}" ] && { cli_exit unbind-catalog "$id" "$cname" || true; read -r -p "Нажмите Enter..."; }
                        ;;
                esac
                ;;
            8)
                if [ "$enabled" = "true" ]; then
                    cli_exit disable "$id" || true
                else
                    cli_exit enable "$id" || true
                fi
                sleep 1
                ;;
            9)
                exits_edit_params_menu "$id"
                ;;
            t|T)
                echo -e "\n${CYAN}Проверка связности выхода '${id}'...${NC}"
                cli_exit test "$id" || true
                read -r -p "Нажмите Enter..."
                ;;
            d|D)
                echo -e "\n${RED}Удалить выход '${id}'?${NC}"
                if prompt_confirm; then
                    local keep_ans
                    read -r -e -p "Сохранить файлы списков exits/${id}/*.txt? [y/N]: " keep_ans
                    if [[ "$keep_ans" =~ ^[Yy]$ ]]; then
                        cli_exit remove "$id" --keep-files || true
                    else
                        cli_exit remove "$id" || true
                    fi
                    sleep 1
                    return 0
                fi
                ;;
            0) return 0 ;;
            *) ;;
        esac
    done
}

# ===== Главное меню дополнительных выходов =====

exits_menu() {
    while true; do
        clear
        local summary count enabled_cnt warn_cnt sync_str
        summary=$(exits_summary_json)
        count=$(jq 'length' <<< "$summary" 2>/dev/null || echo 0)
        enabled_cnt=$(jq '[.[] | select(.enabled == true)] | length' <<< "$summary" 2>/dev/null || echo 0)
        warn_cnt=$(exits_conflicts_json | jq '[.[] | select(.severity == "warning")] | length' 2>/dev/null || echo 0)

        if exits_rules_in_sync; then
            sync_str="${GREEN}✅ синхронизированы${NC}"
        else
            sync_str="${YELLOW}⚠️  требуется синхронизация${NC}"
        fi

        echo -e "${CYAN}================================================${NC}"
        echo -e "   🔀 ${YELLOW}ДОПОЛНИТЕЛЬНЫЕ ВЫХОДЫ (MULTI-OUTBOUND)${NC}"
        echo -e "${CYAN}================================================${NC}"
        echo -e " 🎯 ${CYAN}По умолчанию (default):${NC} $(outbound_mode_label)"
        echo -e " 📊 ${CYAN}Доп. выходов:${NC}           ${YELLOW}${count}${NC} (включено: ${GREEN}${enabled_cnt}${NC})"
        echo -e " ⚙️  ${CYAN}Правила sing-box:${NC}       ${sync_str}"
        if [ "$warn_cnt" -gt 0 ]; then
            echo -e " ${YELLOW}⚠️  Пересечений правил: ${warn_cnt} (нажмите C для деталей)${NC}"
        fi
        echo -e "${CYAN}------------------------------------------------${NC}"

        local -a exit_ids=()
        if [ "$count" -eq 0 ]; then
            echo -e " ${YELLOW}Дополнительных выходов пока нет.${NC}"
        else
            echo -e " ${CYAN}Приоритет правил (1 = высший; выберите номер для настройки):${NC}"
            local eid line
            while IFS= read -r eid; do
                [ -z "$eid" ] && continue
                exit_ids+=("$eid")
            done < <(jq -r '.[].id' <<< "$summary" 2>/dev/null)

            while IFS= read -r line; do
                [ -z "$line" ] && continue
                echo -e "$line"
            done < <(jq -r '.[] |
                " " + (.position | tostring) + ". " +
                (if .enabled then "🟢 " else "🔴 " end) +
                .id + " — " + .protocol_label +
                " (" + (.server // "?") + ":" + ((.port // (.ports[0] // "?")) | tostring) + ")" +
                " [" + (.domains_count | tostring) + " дом., " + (.ip_ranges_count | tostring) + " CIDR]"
            ' <<< "$summary" 2>/dev/null)
        fi

        echo -e "${CYAN}------------------------------------------------${NC}"
        echo -e " ${GREEN}A.${NC} ➕ Добавить новый выход"
        if [ "$count" -gt 1 ]; then
            echo -e " ${CYAN}P.${NC} ↕️  Изменить приоритет (порядок)"
        fi
        if [ "$count" -gt 0 ]; then
            echo -e " ${GREEN}T.${NC} 🧪 Проверить связность выхода"
            echo -e " ${CYAN}C.${NC} ⚠️  Проверить пересечения доменов и CIDR"
            echo -e " ${CYAN}R.${NC} 🔄 Синхронизировать правила (sing-box + DNS + IP)"
        fi
        echo -e " ${CYAN}0.${NC} ↩️  Назад в главное меню"
        echo -e "${CYAN}================================================${NC}"

        local ch
        read -r -e -p "Выбор: " ch
        ch=$(echo "${ch:-}" | tr -d ' ')
        case "$ch" in
            a|A)
                exits_add_wizard
                ;;
            p|P)
                [ "$count" -gt 1 ] || continue
                local pid ppos
                read -r -e -p "ID выхода (или номер 1-${count}): " pid
                [ -n "${pid:-}" ] || continue
                if [[ "$pid" =~ ^[0-9]+$ ]] && (( pid >= 1 && pid <= ${#exit_ids[@]} )); then
                    pid="${exit_ids[$((pid - 1))]}"
                fi
                read -r -e -p "Новая позиция (1-${count}): " ppos
                [ -n "${ppos:-}" ] || continue
                cli_exit move "$pid" "$ppos" || true
                sleep 1
                ;;
            t|T)
                [ "$count" -gt 0 ] || continue
                local tid
                read -r -e -p "ID выхода или номер (1-${count}): " tid
                [ -n "${tid:-}" ] || continue
                if [[ "$tid" =~ ^[0-9]+$ ]] && (( tid >= 1 && tid <= ${#exit_ids[@]} )); then
                    tid="${exit_ids[$((tid - 1))]}"
                fi
                echo -e "\n${CYAN}Проверка связности выхода '${tid}'...${NC}"
                cli_exit test "$tid" || true
                read -r -p "Нажмите Enter..."
                ;;
            c|C)
                echo ""
                cli_exit conflicts
                read -r -p "Нажмите Enter..."
                ;;
            r|R)
                echo -e "\n${YELLOW}Синхронизация правил выходов...${NC}"
                rebuild_master_file
                if is_warper_active; then
                    exits_sync_runtime || true
                    patch_kresd >/dev/null 2>&1 || true
                    if [ "$(count_ip_ranges)" -gt 0 ]; then
                        sync_ip_ranges >/dev/null 2>&1 || true
                    fi
                else
                    sync_domains
                    if [ -f "$SINGBOX_CONF" ]; then
                        build_singbox_config_unified >/dev/null 2>&1 || true
                    fi
                fi
                echo -e "${GREEN}Синхронизация завершена.${NC}"
                sleep 1
                ;;
            0)
                return 0
                ;;
            *)
                if [[ "$ch" =~ ^[0-9]+$ ]] && (( ch >= 1 && ch <= ${#exit_ids[@]} )); then
                    exits_manage_one "${exit_ids[$((ch - 1))]}"
                else
                    echo -e "${RED}Неверный выбор.${NC}"
                    sleep 1
                fi
                ;;
        esac
    done
}
