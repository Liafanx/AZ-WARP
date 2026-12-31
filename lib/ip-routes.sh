#!/bin/bash
# warper lib: ip-routes.sh
# Маршрутизация по IP-подсетям (CIDR):
# управление ip-ranges.txt, синхронизация с kernel routes,
# policy routing (ip rule + table 100), ipset antizapret-forward,
# экспорт в AntiZapret через warper-include-ips.txt.
# Подключается через source из warper.sh

# ===== Чтение и запись =====

# Читает валидные CIDR из ip-ranges.txt (без комментариев и пустых строк).
# Хвостовой комментарий отбрасывается: авторезолв пишет источник адреса
# в виде "1.2.3.4/32 #gemini.google.com".
# Проверка — те же правила, что в validate_cidr, но одним awk: цикл с
# вызовом функции на каждую строку заметно тормозил меню на сотнях CIDR.
extract_ip_ranges() {
    if [ $# -eq 0 ] && [ -f "${CONFIG_BUILDER:-}" ] && command -v python3 >/dev/null 2>&1 &&        declare -F exits_has_enabled >/dev/null 2>&1 && exits_has_enabled; then
        python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" ip-ranges --subnet "$SUBNET"
        return $?
    fi
    local file="${1:-$IP_RANGES_FILE}"
    [ -f "$file" ] || return 0
    awk '
    {
        sub(/#.*/, ""); gsub(/[[:space:]]/, "")
        if ($0 !~ /^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\/[0-9]{1,2}$/) next
        split($0, p, /[.\/]/)
        o1 = p[1] + 0; o2 = p[2] + 0; m = p[5] + 0
        if (o1 > 255 || o2 > 255 || p[3] + 0 > 255 || p[4] + 0 > 255) next
        if (m < 1 || m > 32) next
        if (o1 == 127 || o1 == 0 || o1 >= 224 || (o1 == 169 && o2 == 254)) next
        print
    }' "$file"
}

# Читает последнее применённое состояние маршрутов из ip-ranges.applied.
# Используется для вычисления diff при синхронизации.
get_applied_ip_routes() {
    local applied_file="$WARPER_DIR/ip-ranges.applied"
    [ -f "$applied_file" ] || return 0
    cat "$applied_file"
}

# Сохраняет текущее желаемое состояние в ip-ranges.applied.
# Вызывается после успешной синхронизации.
save_applied_ip_routes() {
    local applied_file="$WARPER_DIR/ip-ranges.applied"
    local _raw_tmp
    _raw_tmp=$(mktemp)
    extract_ip_ranges > "$_raw_tmp"
    LC_ALL=C sort -u "$_raw_tmp" > "$applied_file"
    rm -f "$_raw_tmp"
}

# ===== Чтение реальных маршрутов ядра =====

# Читает реально применённые WARPER-маршруты из ядра Linux.
# В режиме policy routing — из table 100.
# В режиме "all" — из main table, исключая fake-подсеть WARPER.
get_current_kernel_ip_routes() {
    local source_net
    source_net=$(get_rule_source_net)

    local raw_routes
    if [ -z "$source_net" ]; then
        raw_routes=$(ip route show dev singbox-tun 2>/dev/null | awk '{print $1}')
    else
        raw_routes=$(ip route show table "$IP_ROUTE_TABLE" dev singbox-tun 2>/dev/null | awk '{print $1}')
    fi

    echo "$raw_routes" | while IFS= read -r cidr; do
        [ -z "$cidr" ] && continue
        [ "$cidr" = "$SUBNET" ] && continue
        # Ядро Linux отбрасывает /32 при отображении — добавляем обратно
        [[ "$cidr" =~ / ]] || cidr="${cidr}/32"
        echo "$cidr"
    done
}

# Алиас для get_current_kernel_ip_routes.
# Используется в меню для отображения активных маршрутов.
get_current_tun_routes() {
    get_current_kernel_ip_routes
}

# ===== Счётчики =====

# Возвращает количество подсетей в ip-ranges.txt
count_ip_ranges() {
    local _raw_tmp _count
    _raw_tmp=$(mktemp)
    extract_ip_ranges > "$_raw_tmp"
    _count=$(LC_ALL=C sort -u "$_raw_tmp" | wc -l | tr -d ' ')
    rm -f "$_raw_tmp"
    echo "$_count"
}

# Возвращает количество подсетей в ip-ranges.applied
count_applied_routes() {
    local _raw_tmp _count
    _raw_tmp=$(mktemp)
    get_applied_ip_routes > "$_raw_tmp"
    _count=$(LC_ALL=C sort -u "$_raw_tmp" | wc -l | tr -d ' ')
    rm -f "$_raw_tmp"
    echo "$_count"
}

# Алиас для count_applied_routes.
# Используется в меню для отображения "маршрутов активно".
count_tun_routes() {
    count_applied_routes
}

# ===== Статус синхронизации =====

# Проверяет: совпадает ли желаемое состояние (ip-ranges.txt)
# с реальными kernel routes. Возвращает 0 если синхронизировано.
ip_ranges_in_sync() {
    local desired_tmp kernel_tmp _raw_tmp
    desired_tmp=$(mktemp)
    kernel_tmp=$(mktemp)
    _raw_tmp=$(mktemp)

    extract_ip_ranges > "$_raw_tmp"
    LC_ALL=C sort -u "$_raw_tmp" > "$desired_tmp"

    get_current_kernel_ip_routes > "$_raw_tmp"
    LC_ALL=C sort -u "$_raw_tmp" > "$kernel_tmp"

    rm -f "$_raw_tmp"

    cmp -s "$desired_tmp" "$kernel_tmp"
    local result=$?

    rm -f "$desired_tmp" "$kernel_tmp"
    return $result
}

# ===== Добавление / удаление из файла =====

# Добавляет CIDR в ip-ranges.txt с валидацией.
# Не добавляет дубликаты и fake-подсеть WARPER.
add_ip_range() {
    local raw="$1"
    local cidr
    cidr=$(validate_cidr "$raw") || {
        echo -e "${RED}Некорректный формат CIDR: $raw${NC}"
        echo -e "${YELLOW}Ожидается: A.B.C.D/M (например 91.108.4.0/22 или 5.255.255.242/32)${NC}"
        return 1
    }

    if [ "$cidr" = "$SUBNET" ]; then
        echo -e "${RED}Нельзя добавить fake-подсеть WARPER ($SUBNET)!${NC}"
        return 1
    fi

    # Проверка дубликата — строка может нести аннотацию авторезолва
    local cidr_re
    cidr_re=$(escape_regex "$cidr")
    if grep -qE "^[[:space:]]*${cidr_re}[[:space:]]*(#.*)?$" "$IP_RANGES_FILE" 2>/dev/null; then
        echo -e "${YELLOW}Подсеть $cidr уже есть в списке.${NC}"
        return 0
    fi

    # Пишем перед блоком авторезолва, чтобы он оставался в конце файла
    if grep -qxF "$RESOLVED_MARKER" "$IP_RANGES_FILE" 2>/dev/null; then
        local tmp
        tmp=$(mktemp)
        awk -v cidr="$cidr" -v marker="$RESOLVED_MARKER" '
        $0 == marker && !done { print cidr; print ""; done=1 }
        { print }
        END { if (!done) print cidr }
        ' "$IP_RANGES_FILE" > "$tmp"
        mv "$tmp" "$IP_RANGES_FILE"
    else
        echo "$cidr" >> "$IP_RANGES_FILE"
    fi
    echo -e "${GREEN}Подсеть $cidr добавлена.${NC}"
    return 0
}

# Удаляет CIDR из ip-ranges.txt с валидацией.
remove_ip_range() {
    local raw="$1"
    local cidr
    cidr=$(validate_cidr "$raw") || {
        echo -e "${RED}Некорректный формат CIDR: $raw${NC}"
        return 1
    }

    local cidr_re
    cidr_re=$(escape_regex "$cidr")
    if ! grep -qE "^[[:space:]]*${cidr_re}[[:space:]]*(#.*)?$" "$IP_RANGES_FILE" 2>/dev/null; then
        echo -e "${YELLOW}Подсеть $cidr не найдена в списке.${NC}"
        return 0
    fi

    # Удаляем только строку с этим CIDR (вместе с аннотацией), остальное не трогаем
    local escaped
    escaped=$(echo "$cidr" | sed 's/[][\\/.^$*+?(){}|]/\\&/g')
    sed -i "/^[[:space:]]*${escaped}[[:space:]]*\(#.*\)\?$/d" "$IP_RANGES_FILE"
    echo -e "${GREEN}Подсеть $cidr удалена из списка.${NC}"
    return 0
}

# ===== Policy routing =====

# Возвращает source-подсеть для ip rule на основе текущего IP_ROUTE_MODE.
# antizapret → AZ_CLIENT_NET
# all_vpn    → ALL_CLIENT_NET
# all        → "" (пустая строка = без ip rule, main table)
get_rule_source_net() {
    detect_client_subnets
    case "$IP_ROUTE_MODE" in
        antizapret) echo "$AZ_CLIENT_NET" ;;
        all_vpn)    echo "$ALL_CLIENT_NET" ;;
        all)        echo "" ;;
        *)          echo "$AZ_CLIENT_NET" ;;
    esac
}

# Проверяем точное правило, включая приоритет и отсутствие иных селекторов.
ip_rule_present() {
    local source_net="$1" priority="$2"
    ip -4 rule show 2>/dev/null | awk -v net="$source_net" -v table="$IP_ROUTE_TABLE" -v prio="$priority:" '
        NF == 5 && $1 == prio && $2 == "from" && $3 == net && $4 == "lookup" && $5 == table { found = 1 }
        END { exit !found }
    '
}

ensure_ip_rule() {
    local source_net="$1"
    if ! ip_rule_present "$source_net" "$IP_ROUTE_PRIO"; then
        ip -4 rule add from "$source_net" lookup "$IP_ROUTE_TABLE" \
            priority "$IP_ROUTE_PRIO" || return 1
    fi
    # Старое правило снимаем только после установки нового.
    remove_ip_rule "$source_net" "$IP_ROUTE_LEGACY_PRIO"
}

remove_ip_rule() {
    local source_net="$1" priority="$2"
    while ip_rule_present "$source_net" "$priority"; do
        ip -4 rule del from "$source_net" lookup "$IP_ROUTE_TABLE" \
            priority "$priority" 2>/dev/null || return 1
    done
}

# Удаляет ip rule WARPER для всех source-подсетей, кроме указанной.
# Снимать и тут же возвращать своё правило нельзя: ресинк идёт каждые
# 10 минут, и каждый раз возникало бы окно без маршрутизации.
remove_stale_ip_rules() {
    local keep="${1:-}" net failed=0
    detect_client_subnets
    for net in "$AZ_CLIENT_NET" "$ALL_CLIENT_NET" \
               10.29.0.0/16 10.28.0.0/15 172.29.0.0/16 172.28.0.0/15; do
        [ -z "$net" ] && continue
        [ "$net" = "$keep" ] && continue
        remove_ip_rule "$net" "$IP_ROUTE_PRIO" || failed=1
        remove_ip_rule "$net" "$IP_ROUTE_LEGACY_PRIO" || failed=1
    done
    return "$failed"
}

# Удаляет все ip rule созданные WARPER для всех возможных source-подсетей.
# Вызывается при смене режима, выключении WARPER и деинсталляции.
remove_all_ip_rules() {
    remove_stale_ip_rules ""
}

# ===== Таблицы WARP AntiZapret =====
#
# Новые AntiZapret направляют маркированный трафик в таблицы 1/2.
# Таблица 3 предназначена для DNS_WARP и не участвует в маршрутизации WARPER.
# Старые пары таблиц нужны для совместимости и очистки после обновления.
AZ_WARP_CLEANUP_TABLES="1 2 1000 2000 13335 13336"

az_warp_tables() {
    local up_script="${1:-/root/antizapret/up.sh}"
    if grep -qE '^Table = 2([[:space:]]|$)' "$up_script" 2>/dev/null; then
        echo "1 2"
    elif grep -qE '^Table = 2000([[:space:]]|$)|lookup 2000([[:space:]]|$)' "$up_script" 2>/dev/null; then
        echo "1000 2000"
    else
        echo "13335 13336"
    fi
}

AZ_WARP_TABLES=$(az_warp_tables)

# Таблица существует и непуста?
az_table_active() {
    local routes
    routes=$(ip route show table "$1" 2>/dev/null || true)
    grep -q "dev" <<< "$routes"
}

# Прописывает fake-подсеть и, если передан файл, все желаемые CIDR
# в активные таблицы AntiZapret.
sync_az_table_routes() {
    local desired_file="${1:-}" table cidr
    ip link show singbox-tun >/dev/null 2>&1 || return 0

    # При RESTRICT_FORWARD=y AntiZapret дропает всё, чего нет в
    # antizapret-forward, а fake-подсеть под его маркировку попадает
    # (up.sh исключает только собственный fake-диапазон).
    if command -v ipset >/dev/null 2>&1 && \
       ipset list antizapret-forward >/dev/null 2>&1; then
        ipset add antizapret-forward "$SUBNET" -exist 2>/dev/null || true
    fi

    for table in $AZ_WARP_TABLES; do
        az_table_active "$table" || continue
        ip route replace "$SUBNET" dev singbox-tun table "$table" 2>/dev/null || true
        [ -n "$desired_file" ] && [ -f "$desired_file" ] || continue
        _ip_batch "route replace %s dev singbox-tun table $table" < "$desired_file"
    done
}

# Одна команда ip на весь список вместо вызова на каждый CIDR.
# -force: ошибка в строке не прерывает остальные.
#   _ip_batch ШАБЛОН < список   (%s в шаблоне — CIDR)
_ip_batch() {
    awk -v f="$1" 'NF { printf f "\n", $1 }' | ip -force -batch - >/dev/null 2>&1 || true
}

# Удаляет один CIDR из всех таблиц AntiZapret.
remove_from_az_tables() {
    local cidr="$1" table
    for table in $AZ_WARP_CLEANUP_TABLES; do
        ip route del "$cidr" dev singbox-tun table "$table" 2>/dev/null || true
    done
}

# ===== Основная синхронизация =====

# Синхронизирует ip-ranges.txt с реальными kernel routes.
# Алгоритм:
#   desired = extract_ip_ranges()
#   kernel  = get_current_kernel_ip_routes()
#   applied = get_applied_ip_routes()
#   add_tmp = desired - kernel  (добавить в ядро)
#   del_tmp = applied - desired (удалить из ядра как WARPER-owned)
# Также синхронизирует ipset antizapret-forward и экспорт в AntiZapret.
sync_ip_ranges() {
    # Если правила доп. выходов изменились — пересобираем и перезапускаем
    # sing-box ДО применения маршрутов к singbox-tun (рестарт пересоздаёт tun).
    if declare -F exits_sync_runtime >/dev/null 2>&1; then
        exits_sync_runtime --no-ip-resync || true
    fi

    if ! ip link show singbox-tun >/dev/null 2>&1; then
        echo -e "${RED}Интерфейс singbox-tun не найден. Sing-box запущен?${NC}"
        return 1
    fi

    detect_client_subnets

    local desired_tmp applied_tmp kernel_tmp add_tmp del_tmp
    desired_tmp=$(mktemp)
    applied_tmp=$(mktemp)
    kernel_tmp=$(mktemp)
    add_tmp=$(mktemp)
    del_tmp=$(mktemp)

    # Принудительная сортировка всех трёх источников одним методом
    local _raw_tmp
    _raw_tmp=$(mktemp)

    extract_ip_ranges > "$_raw_tmp"
    LC_ALL=C sort -u "$_raw_tmp" > "$desired_tmp"

    get_applied_ip_routes > "$_raw_tmp"
    LC_ALL=C sort -u "$_raw_tmp" > "$applied_tmp"

    get_current_kernel_ip_routes > "$_raw_tmp"
    LC_ALL=C sort -u "$_raw_tmp" > "$kernel_tmp"

    rm -f "$_raw_tmp"

    # Что добавить: есть в файле, нет в kernel
    LC_ALL=C comm -23 "$desired_tmp" "$kernel_tmp" > "$add_tmp"

    # Что удалить: было применено WARPER, но уже удалено из файла
    LC_ALL=C comm -23 "$applied_tmp" "$desired_tmp" > "$del_tmp"

    local added=0 removed=0 errors=0
    local source_net
    source_net=$(get_rule_source_net)

    local use_ipset=false
    if command -v ipset >/dev/null 2>&1 && \
       ipset list antizapret-forward >/dev/null 2>&1; then
        use_ipset=true
    fi

    # Чистим stale routes из предыдущего режима
    if [ -z "$source_net" ]; then
        # Сейчас main table — удаляем старые из table 100
        _ip_batch "route del %s dev singbox-tun table $IP_ROUTE_TABLE" < "$applied_tmp"
    else
        # Сейчас table 100 — удаляем старые из main
        _ip_batch "route del %s dev singbox-tun" < "$applied_tmp"
    fi

    # Удаляем лишние маршруты (были в applied, удалены из файла)
    while IFS= read -r cidr; do
        [ -z "$cidr" ] && continue
        ip route del "$cidr" dev singbox-tun table "$IP_ROUTE_TABLE" 2>/dev/null || true
        ip route del "$cidr" dev singbox-tun 2>/dev/null || true
        remove_from_az_tables "$cidr"
        ((removed+=1))

        if [ "$use_ipset" = true ]; then
            ipset del antizapret-forward "$cidr" 2>/dev/null || true
        fi
    done < "$del_tmp"

    # Добавляем недостающие маршруты
    while IFS= read -r cidr; do
        [ -z "$cidr" ] && continue

        if [ -z "$source_net" ]; then
            # Режим "all/server" — main table
            if ip route replace "$cidr" dev singbox-tun 2>/dev/null; then
                ((added+=1))
            else
                echo -e "${YELLOW}Не удалось добавить маршрут: $cidr${NC}"
                ((errors+=1))
            fi
        else
            # Режим policy routing — отдельная таблица
            if ip route replace "$cidr" dev singbox-tun table "$IP_ROUTE_TABLE" 2>/dev/null; then
                ((added+=1))
            else
                echo -e "${YELLOW}Не удалось добавить маршрут: $cidr${NC}"
                ((errors+=1))
            fi
        fi
    done < "$add_tmp"

    # Управляем ip rule
    local total
    total=$(wc -l < "$desired_tmp" | tr -d ' ')

    if [ "$total" -gt 0 ] && [ -n "$source_net" ]; then
        if ensure_ip_rule "$source_net"; then
            remove_stale_ip_rules "$source_net" || ((errors+=1))
        else
            ((errors+=1))
        fi
    else
        remove_all_ip_rules || ((errors+=1))
    fi

    if [ -z "$source_net" ]; then
        sync_az_table_routes "$desired_tmp"
    else
        # CIDR в чужих WARP-таблицах обходят ограничение по source.
        # Убираем зеркала, оставленные предыдущими версиями и режимом all.
        local table
        for table in $AZ_WARP_CLEANUP_TABLES; do
            _ip_batch "route del %s dev singbox-tun table $table" < "$desired_tmp"
        done
        sync_az_table_routes
    fi

    # ipset: добавляем ВСЕ желаемые CIDR (не только новые).
    # Важно при перезагрузке ipset через doall.sh / up.sh.
    if [ "$use_ipset" = true ] && ! awk 'NF { print "add antizapret-forward " $1 }' "$desired_tmp" \
            | ipset restore -exist 2>/dev/null; then
        while IFS= read -r cidr; do
            [ -z "$cidr" ] && continue
            ipset add antizapret-forward "$cidr" -exist 2>/dev/null || true
        done < "$desired_tmp"
    fi

    # Сохраняем applied-state
    save_applied_ip_routes

    # Экспорт в AntiZapret если включён
    sync_ip_ranges_to_antizapret || true

    rm -f "$desired_tmp" "$applied_tmp" "$kernel_tmp" "$add_tmp" "$del_tmp"

    if (( added == 0 && removed == 0 )); then
        echo -e "${GREEN}IP-маршруты синхронизированы (${total} подсетей, изменений нет).${NC}"
    else
        echo -e "${GREEN}IP-маршруты синхронизированы: +${added} -${removed} (всего ${total}).${NC}"
    fi

    if [ "$use_ipset" = true ]; then
        echo -e "${CYAN}antizapret-forward синхронизирован.${NC}"
    fi

    if [ -n "$source_net" ]; then
        echo -e "${CYAN}Режим: ${IP_ROUTE_MODE} (source: ${source_net})${NC}"
    else
        echo -e "${CYAN}Режим: Весь трафик сервера (Beta)${NC}"
    fi

    if (( errors > 0 )); then
        echo -e "${YELLOW}Ошибок: ${errors}${NC}"
        return 1
    fi
    return 0
}

# Удаляет все WARPER-маршруты из ядра и очищает ip-ranges.applied.
# Вызывается при выключении WARPER и деинсталляции.
remove_all_ip_routes() {
    local applied_file="$WARPER_DIR/ip-ranges.applied"
    local removed=0

    local use_ipset=false
    if command -v ipset >/dev/null 2>&1 && \
       ipset list antizapret-forward >/dev/null 2>&1; then
        use_ipset=true
    fi

    if [ -f "$applied_file" ]; then
        while IFS= read -r cidr; do
            [ -z "$cidr" ] && continue
            ip route del "$cidr" dev singbox-tun table "$IP_ROUTE_TABLE" 2>/dev/null && ((removed+=1))
            ip route del "$cidr" dev singbox-tun 2>/dev/null && ((removed+=1))
            remove_from_az_tables "$cidr"
            if [ "$use_ipset" = true ]; then
                ipset del antizapret-forward "$cidr" 2>/dev/null || true
            fi
        done < "$applied_file"
        : > "$applied_file"
    fi

    remove_from_az_tables "$SUBNET"
    remove_all_ip_rules
    echo -e "${GREEN}Удалено маршрутов: ${removed}${NC}"
}

# ===== Интеграция с AntiZapret =====

# Создаёт файл warper-include-ips.txt с текущими CIDR из ip-ranges.txt.
# Файл автоматически подхватывается AntiZapret через config/*include-ips.txt.
render_antizapret_include_ips_file() {
    local output_file="$1"
    {
        cat << 'EOF'
# Добавлено WARPER
# Этот файл автоматически создаётся WARPER.
# Не редактируйте его вручную — изменения будут перезаписаны.
#
# CIDR из этого файла попадают в AntiZapret route-ips через parse.sh,
# потому что AntiZapret читает config/*include-ips.txt.
EOF
        extract_ip_ranges
    } > "$output_file"
}

# Синхронизирует экспорт CIDR в AntiZapret.
# Если IP_EXPORT_TO_ANTIZAPRET=y:
#   - создаёт warper-include-ips.txt
#   - запускает doall.sh ip (только если файл изменился)
# Если IP_EXPORT_TO_ANTIZAPRET=n:
#   - удаляет warper-include-ips.txt и запускает doall.sh ip
sync_ip_ranges_to_antizapret() {
    local changed=0
    local tmp
    tmp=$(mktemp)

    if [ "$IP_EXPORT_TO_ANTIZAPRET" = "y" ]; then
        render_antizapret_include_ips_file "$tmp"
        if [ ! -f "$AZ_WARPER_INCLUDE_IPS" ] || \
           ! cmp -s "$tmp" "$AZ_WARPER_INCLUDE_IPS"; then
            mv "$tmp" "$AZ_WARPER_INCLUDE_IPS"
            changed=1
        else
            rm -f "$tmp"
        fi
    else
        rm -f "$tmp"
        if [ -f "$AZ_WARPER_INCLUDE_IPS" ]; then
            rm -f "$AZ_WARPER_INCLUDE_IPS"
            changed=1
        fi
    fi

    # Сами вызваны из doall.sh — рекурсивный запуск не нужен
    if [ "$changed" -eq 1 ] && [ "${WARPER_FROM_DOALL:-}" = "1" ]; then
        return 0
    fi

    if [ "$changed" -eq 1 ]; then
        echo -e "${CYAN}Обновление маршрутов AntiZapret (doall.sh ip)...${NC}"
        export DEBIAN_FRONTEND=noninteractive
        export SYSTEMD_PAGER=""
        if bash /root/antizapret/doall.sh ip </dev/null >/dev/null 2>&1; then
            echo -e "${GREEN}AntiZapret маршруты обновлены.${NC}"
            echo -e "${YELLOW}Для части клиентов может потребоваться переподключение.${NC}"
        else
            echo -e "${RED}Не удалось обновить маршруты AntiZapret через doall.sh ip${NC}"
            return 1
        fi
    fi

    return 0
}
