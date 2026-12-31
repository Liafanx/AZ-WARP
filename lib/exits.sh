#!/bin/bash
# warper lib: exits.sh
# Ядро мульти-выходов (multi-outbound): управление exits.json и exits/<id>/,
# единая атомарная сборка /etc/sing-box/config.json + /var/lib/sing-box/rules/,
# синхронизация и диагностика пересечений.
# Подключается через source из warper.sh

EXITS_FILE="${EXITS_FILE:-$WARPER_DIR/exits.json}"
EXITS_DIR="${EXITS_DIR:-$WARPER_DIR/exits}"
RULES_DIR="${RULES_DIR:-/var/lib/sing-box/rules}"
CONFIG_BUILDER="${CONFIG_BUILDER:-$WARPER_DIR/lib/config-build.py}"

# ===== Запросы состояния =====

exits_count() {
    [ -s "$EXITS_FILE" ] || { echo 0; return 0; }
    jq -r '(.exits // []) | length' "$EXITS_FILE" 2>/dev/null || echo 0
}

exits_enabled_count() {
    [ -s "$EXITS_FILE" ] || { echo 0; return 0; }
    jq -r '[(.exits // [])[] | select(.enabled != false)] | length' "$EXITS_FILE" 2>/dev/null || echo 0
}

exits_has_enabled() {
    [ "$(exits_enabled_count)" -gt 0 ]
}

exits_summary_json() {
    if [ ! -s "$EXITS_FILE" ] || [ ! -f "$CONFIG_BUILDER" ]; then
        echo '[]'
        return 0
    fi
    python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" summary --subnet "$SUBNET" 2>/dev/null || echo '[]'
}

exits_conflicts_json() {
    if [ ! -s "$EXITS_FILE" ] || [ ! -f "$CONFIG_BUILDER" ]; then
        echo '[]'
        return 0
    fi
    python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" conflicts --subnet "$SUBNET" 2>/dev/null || echo '[]'
}

# Проверяет, совпадают ли rule_set на диске с текущими выходами и списками.
exits_rules_in_sync() {
    [ -f "$CONFIG_BUILDER" ] || return 0
    local info in_sync rs_count
    info=$(python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" \
        rules-hash --rules-dir "$RULES_DIR" --subnet "$SUBNET" 2>/dev/null) || return 1
    in_sync=$(jq -r '.in_sync' <<< "$info" 2>/dev/null)
    rs_count=$(jq -r '.rulesets_count // 0' <<< "$info" 2>/dev/null)
    [ "$in_sync" = "true" ] || return 1
    # Если есть активные rule-sets, конфиг sing-box должен ссылаться ровно на них
    if [ -f "$SINGBOX_CONF" ]; then
        local cfg_rs expected_rs
        cfg_rs=$(jq -r '[.route.rule_set[]?.path // empty] | sort | join("\n")' "$SINGBOX_CONF" 2>/dev/null || true)
        if [ "$rs_count" -eq 0 ]; then
            [ -z "$cfg_rs" ] || return 1
        else
            expected_rs=$(find "$RULES_DIR" -maxdepth 1 -type f -name 'exit-*.json' 2>/dev/null | sort)
            [ "$cfg_rs" = "$expected_rs" ] || return 1
        fi
    fi
    return 0
}

# Метки времени всех файлов, влияющих на объединённый список доменов.
exits_domains_mtime_sig() {
    local sig="v1:" f
    if [ -f "$EXITS_FILE" ]; then
        sig+="$(stat -c %Y "$EXITS_FILE" 2>/dev/null || echo 0):"
    fi
    if [ -f "$WARPER_DIR/catalog.json" ]; then
        sig+="$(stat -c %Y "$WARPER_DIR/catalog.json" 2>/dev/null || echo 0):"
    fi
    if [ -d "$EXITS_DIR" ]; then
        while IFS= read -r f; do
            [ -f "$f" ] || continue
            sig+="$(stat -c %Y "$f" 2>/dev/null || echo 0):"
        done < <(find "$EXITS_DIR" -maxdepth 2 -type f -name 'domains.txt' 2>/dev/null | sort)
    fi
    echo "$sig"
}

# ===== Разбор источника выхода =====

# Разбирает протокол и источник в JSON (stdout).
#   _exits_parse_source PROTO SOURCE [USER PASS]
_exits_parse_source() {
    local proto="$1" source="$2"
    shift 2 || true
    local user="${1:-}" pass="${2:-}"
    local parser="${OUTBOUND_PARSER:-$WARPER_DIR/lib/outbound-parse.py}"
    local -a args=()

    case "$proto" in
        vless)
            args=(vless "$source")
            ;;
        hy2)
            args=(hy2 "$source")
            ;;
        ss|slave)
            args=(ss "$source" --any-method)
            ;;
        wg)
            args=(wg "$source")
            ;;
        openvpn)
            if [ -z "$user" ] && [ -f "$source" ] && ovpn_needs_auth "$source"; then
                user=$(ovpn_saved_auth "$source" username)
                pass=$(ovpn_saved_auth "$source" password)
            fi
            args=(ovpn "$source")
            [ -n "$user" ] && args+=(--user "$user")
            [ -n "$pass" ] && args+=(--pass "$pass")
            ;;
        warp)
            local warp_file="$source"
            case "$source" in
                ""|local|wgcf)
                    if [ -f "$WGCF_DIR/wgcf-profile.conf" ]; then
                        warp_file="$WGCF_DIR/wgcf-profile.conf"
                    elif [ -f "/root/wgcf-profile.conf" ]; then
                        warp_file="/root/wgcf-profile.conf"
                    fi
                    ;;
                system)
                    warp_file="$WARP_SYSTEM_CONF"
                    ;;
                root)
                    warp_file="/root/wgcf-profile.conf"
                    ;;
            esac
            if [ -z "$warp_file" ] || [ ! -f "$warp_file" ]; then
                echo "ERROR: WARP-конфиг не найден: ${warp_file:-$source}" >&2
                return 1
            fi
            args=(warp "$warp_file")
            ;;
        *)
            echo "ERROR: неизвестный протокол выхода: $proto (допустимо: vless|hy2|ss|wg|openvpn|warp)" >&2
            return 1
            ;;
    esac

    local parsed
    parsed=$(python3 "$parser" "${args[@]}") || return 1

    if [ "$proto" = "openvpn" ] && [ -n "${1:-}" ]; then
        ovpn_save_auth "$source" "$user" "$pass"
    fi

    local warning
    while IFS= read -r warning; do
        [ -n "$warning" ] && echo -e "${YELLOW}Предупреждение: ${warning}${NC}" >&2
    done < <(jq -r '.warnings[]?' <<< "$parsed")

    printf '%s\n' "$parsed"
}

# ===== Единая атомарная сборка config.json + rule_set =====

# Читает текущий MTU именно default-выхода (не задевая доп. выходы).
_default_exit_mtu() {
    local mtu=""
    if [ -f "$SINGBOX_CONF" ] && command -v jq >/dev/null 2>&1; then
        case "$CURRENT_OUTBOUND_MODE" in
            warp|wg)
                mtu=$(jq -r --arg tag "$CURRENT_OUTBOUND_MODE" \
                    '.endpoints[]? | select(.tag == $tag) | .mtu // empty' \
                    "$SINGBOX_CONF" 2>/dev/null | head -n1)
                ;;
            *)
                mtu=$(jq -r '.inbounds[]? | select(.type == "tun") | .mtu // empty' \
                    "$SINGBOX_CONF" 2>/dev/null | head -n1)
                ;;
        esac
    fi
    if [[ "$mtu" =~ ^[0-9]+$ ]] && (( mtu >= 1280 && mtu <= 1500 )); then
        echo "$mtu"
    else
        echo "1420"
    fi
}

# Синхронизирует каталог $1 (stage) в $2 ($RULES_DIR), удаляя устаревшие exit-*.json.
_sync_rules_dir() {
    local src="$1" dst="$2"
    mkdir -p "$dst"
    local f base
    for f in "$dst"/exit-*.json; do
        [ -e "$f" ] || continue
        base=$(basename "$f")
        if [ ! -f "$src/$base" ]; then
            rm -f "$f"
        fi
    done
    for f in "$src"/exit-*.json; do
        [ -f "$f" ] || continue
        install -m 644 "$f" "$dst/$(basename "$f")"
    done
}

# Атомарно собирает /etc/sing-box/config.json и /var/lib/sing-box/rules/
# для текущего default-режима и всех включённых дополнительных выходов.
# При ошибке проверки sing-box текущий config.json и rules/ не затрагиваются.
build_singbox_config_unified() {
    if [ ! -f "$CONFIG_BUILDER" ]; then
        return 1
    fi

    load_config
    load_slave_config
    load_wg_config

    local log_level default_mtu
    log_level=$(get_log_level)
    default_mtu=$(_default_exit_mtu)

    local -a env_vars=()
    case "$CURRENT_OUTBOUND_MODE" in
        warp)
            local creds warp_address warp_private_key
            creds=$(get_warp_credentials) || {
                echo -e "${RED}Ошибка: Не удалось извлечь WARP-ключи!${NC}" >&2
                return 1
            }
            warp_address=$(sed -n '1p' <<< "$creds")
            warp_private_key=$(sed -n '2p' <<< "$creds")
            env_vars+=(
                "WARPER_BUILD_WARP_ADDRESS=$warp_address"
                "WARPER_BUILD_WARP_PRIVATE_KEY=$warp_private_key"
            )
            ;;
        slave)
            if [ -z "$SLAVE_SERVER" ] || [ -z "$SLAVE_PASSWORD" ]; then
                echo -e "${RED}Не настроены параметры slave-сервера!${NC}" >&2
                return 1
            fi
            env_vars+=(
                "WARPER_BUILD_SLAVE_SERVER=$SLAVE_SERVER"
                "WARPER_BUILD_SLAVE_PORT=${SLAVE_PORT:-8444}"
                "WARPER_BUILD_SLAVE_PASSWORD=$SLAVE_PASSWORD"
            )
            ;;
        wg)
            if [ -z "$WG_PRIVATE_KEY" ] || [ -z "$WG_PUBLIC_KEY" ] || [ -z "$WG_ENDPOINT_HOST" ]; then
                echo -e "${RED}Не настроены параметры WG-соединения!${NC}" >&2
                return 1
            fi
            env_vars+=(
                "WARPER_BUILD_WG_ADDRESS=$WG_ADDRESS"
                "WARPER_BUILD_WG_PRIVATE_KEY=$WG_PRIVATE_KEY"
                "WARPER_BUILD_WG_PUBLIC_KEY=$WG_PUBLIC_KEY"
                "WARPER_BUILD_WG_PRESHARED_KEY=$WG_PRESHARED_KEY"
                "WARPER_BUILD_WG_ENDPOINT_HOST=$WG_ENDPOINT_HOST"
                "WARPER_BUILD_WG_ENDPOINT_PORT=$WG_ENDPOINT_PORT"
                "WARPER_BUILD_WG_KEEPALIVE=${WG_KEEPALIVE:-15}"
                "WARPER_BUILD_WG_MTU=$WG_MTU"
                "WARPER_BUILD_WG_DNS=$WG_DNS"
            )
            ;;
        vless|hy2|openvpn)
            if [ ! -s "$OUTBOUND_JSON" ]; then
                echo -e "${RED}Нет параметров подключения ($OUTBOUND_JSON)${NC}" >&2
                return 1
            fi
            ;;
        *)
            echo -e "${RED}Неизвестный режим: $CURRENT_OUTBOUND_MODE${NC}" >&2
            return 1
            ;;
    esac

    local -a compat_flags=()
    local sb_ve
    sb_ver=$(get_singbox_version 2>/dev/null || true)
    if [ -n "$sb_ver" ] && [ "$(printf '1.14.0\n%s\n' "$sb_ver" | sort -V | head -n1)" = "1.14.0" ]; then
        compat_flags+=(--dns-mode-disabled)
    fi

    local stage_dir stage_rules stage_check stage_final
    stage_dir=$(mktemp -d /tmp/warper-build.XXXXXX) || return 1
    stage_rules="$stage_dir/rules"
    stage_check="$stage_dir/config.check.json"
    stage_final="$stage_dir/config.final.json"
    mkdir -p "$stage_rules"

    local report
    # 1. Собираем и проверяем полностью в stage (боевой rules/ и config.json не трогаем)
    if ! report=$(env "${env_vars[@]}" python3 "$CONFIG_BUILDER" \
            --warper-dir "$WARPER_DIR" build \
            --mode "$CURRENT_OUTBOUND_MODE" \
            --subnet "$SUBNET" \
            --tun-ip "$TUN_IP" \
            --dns-transport "${DNS_TRANSPORT:-tcp}" \
            --log-level "$log_level" \
            --default-mtu "$default_mtu" \
            "${compat_flags[@]}" \
            --rules-dir "$RULES_DIR" \
            --stage-rules-dir "$stage_rules" \
            --use-stage-paths \
            --out "$stage_check"); then
        rm -rf "$stage_dir"
        return 1
    fi

    if command -v sing-box >/dev/null 2>&1; then
        if ! sing-box check -c "$stage_check" >/dev/null 2>&1; then
            echo -e "${RED}Собранный конфиг не прошёл проверку sing-box:${NC}" >&2
            sing-box check -c "$stage_check" 2>&1 | tail -n 5 >&2 || true
            rm -rf "$stage_dir"
            return 1
        fi
    fi

    # 2. Собираем финальный конфиг с боевыми путями $RULES_DIR
    if ! env "${env_vars[@]}" python3 "$CONFIG_BUILDER" \
            --warper-dir "$WARPER_DIR" build \
            --mode "$CURRENT_OUTBOUND_MODE" \
            --subnet "$SUBNET" \
            --tun-ip "$TUN_IP" \
            --dns-transport "${DNS_TRANSPORT:-tcp}" \
            --log-level "$log_level" \
            --default-mtu "$default_mtu" \
            "${compat_flags[@]}" \
            --rules-dir "$RULES_DIR" \
            --stage-rules-dir "$stage_rules" \
            --out "$stage_final" >/dev/null; then
        rm -rf "$stage_dir"
        return 1
    fi

    # 3. Резервная копия текущих rules/ и config.json, затем атомарная установка
    local rules_bak="$stage_dir/rules.bak"
    if [ -d "$RULES_DIR" ]; then
        cp -a "$RULES_DIR" "$rules_bak"
    fi

    local had_rulesets
    had_rulesets=$(jq -r '(.rulesets // []) | length' <<< "$report" 2>/dev/null || echo 0)
    if [ "$had_rulesets" -gt 0 ] || [ -d "$RULES_DIR" ]; then
        _sync_rules_dir "$stage_rules" "$RULES_DIR"
    fi

    if command -v sing-box >/dev/null 2>&1; then
        if ! sing-box check -c "$stage_final" >/dev/null 2>&1; then
            echo -e "${RED}Финальный конфиг не прошёл проверку sing-box, откат.${NC}" >&2
            sing-box check -c "$stage_final" 2>&1 | tail -n 5 >&2 || true
            if [ -d "$rules_bak" ]; then
                rm -rf "$RULES_DIR"
                cp -a "$rules_bak" "$RULES_DIR"
            fi
            rm -rf "$stage_dir"
            return 1
        fi
    fi

    mkdir -p "$(dirname "$SINGBOX_CONF")"
    [ -f "$SINGBOX_CONF" ] && cp -a "$SINGBOX_CONF" "${SINGBOX_CONF}.bak"
    mv -f "$stage_final" "$SINGBOX_CONF"
    chmod 600 "$SINGBOX_CONF"

    # Показываем предупреждения о пересечениях доменов/CIDR между выходами
    local cmsg
    while IFS= read -r cmsg; do
        [ -n "$cmsg" ] && echo -e "${YELLOW}Предупреждение: ${cmsg}${NC}" >&2
    done < <(jq -r '.conflicts[]? | select(.severity == "warning") | .message' <<< "$report" 2>/dev/null || true)

    rm -rf "$stage_dir"
    return 0
}

# ===== Синхронизация rule-sets и sing-box при изменении списков =====

# Пересобирает config.json + rule_set и перезапускает sing-box только если
# правила доп. выходов изменились (или отсутствуют на диске).
# Аргумент --no-ip-resync запрещает повторный вызов sync_ip_ranges после рестарта
# (используется при вызове изнутри sync_ip_ranges).
exits_sync_runtime() {
    local no_ip_resync="${1:-}"
    [ -f "$CONFIG_BUILDER" ] || return 0

    if exits_rules_in_sync; then
        return 0
    fi

    local prev_hash="" new_hash=""
    [ -f "$SINGBOX_CONF" ] && prev_hash=$(sha256sum "$SINGBOX_CONF" | awk '{print $1}')

    local snap
    snap=$(mktemp -d /tmp/warper-exits-sync.XXXXXX)
    [ -f "$SINGBOX_CONF" ] && cp -a "$SINGBOX_CONF" "$snap/config.json"
    [ -d "$RULES_DIR" ] && cp -a "$RULES_DIR" "$snap/rules"

    if ! build_singbox_config_unified; then
        rm -rf "$snap"
        return 1
    fi

    [ -f "$SINGBOX_CONF" ] && new_hash=$(sha256sum "$SINGBOX_CONF" | awk '{print $1}')

    if systemctl is-active --quiet sing-box; then
        # Перезапускаем sing-box, чтобы перечитать обновлённые rule_set и config.json
        systemctl stop sing-box >/dev/null 2>&1 || true
        sleep 1
        systemctl start sing-box
        if ! ensure_singbox_running >/dev/null 2>&1; then
            echo -e "${RED}sing-box не запустился после обновления правил выходов, откат.${NC}" >&2
            [ -f "$snap/config.json" ] && cp -a "$snap/config.json" "$SINGBOX_CONF"
            if [ -d "$snap/rules" ]; then
                rm -rf "$RULES_DIR"
                cp -a "$snap/rules" "$RULES_DIR"
            fi
            systemctl restart sing-box >/dev/null 2>&1 || true
            rm -rf "$snap"
            return 1
        fi
        ensure_iptables_rule FORWARD -o singbox-tun
        ensure_iptables_rule FORWARD -i singbox-tun
        if [ "$no_ip_resync" != "--no-ip-resync" ]; then
            resync_ip_routes_if_needed
        fi
    fi

    rm -rf "$snap"
    return 0
}

# ===== Атомарные операции над выходами =====

_exits_snapshot() {
    local snap="$1"
    if [ -f "$EXITS_FILE" ]; then
        cp -a "$EXITS_FILE" "$snap/exits.json"
    else
        : > "$snap/exits.json.absent"
    fi
    if [ -d "$EXITS_DIR" ]; then
        cp -a "$EXITS_DIR" "$snap/exits"
    else
        : > "$snap/exits.absent"
    fi
    if [ -f "$SINGBOX_CONF" ]; then
        cp -a "$SINGBOX_CONF" "$snap/config.json"
    fi
    if [ -d "$RULES_DIR" ]; then
        cp -a "$RULES_DIR" "$snap/rules"
    else
        : > "$snap/rules.absent"
    fi
}

_exits_restore() {
    local snap="$1"
    if [ -f "$snap/exits.json" ]; then
        cp -a "$snap/exits.json" "$EXITS_FILE"
        chmod 600 "$EXITS_FILE"
    elif [ -f "$snap/exits.json.absent" ]; then
        rm -f "$EXITS_FILE"
    fi
    if [ -d "$snap/exits" ]; then
        rm -rf "$EXITS_DIR"
        cp -a "$snap/exits" "$EXITS_DIR"
    elif [ -f "$snap/exits.absent" ]; then
        rm -rf "$EXITS_DIR"
    fi
    if [ -f "$snap/config.json" ]; then
        cp -a "$snap/config.json" "$SINGBOX_CONF"
        chmod 600 "$SINGBOX_CONF"
    fi
    if [ -d "$snap/rules" ]; then
        rm -rf "$RULES_DIR"
        cp -a "$snap/rules" "$RULES_DIR"
    elif [ -f "$snap/rules.absent" ]; then
        rm -rf "$RULES_DIR"
    fi
}

# Выполняет изменение через config-build.py manage, затем пересобирает конфиг
# и при активном WARPER применяет его к sing-box, kresd и маршрутам.
# При любой ошибке откатывает exits.json, exits/, config.json и rules/.
#   exits_apply_mutation SYNC_KIND MANAGE_ARGS...
#   SYNC_KIND: full | domains | ips | none
exits_apply_mutation() {
    local sync_kind="$1"
    shift

    local snap out
    snap=$(mktemp -d /tmp/warper-exit-tx.XXXXXX)
    _exits_snapshot "$snap"

    if ! out=$(python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" manage "$@"); then
        _exits_restore "$snap"
        rm -rf "$snap"
        return 1
    fi

    if [ -f "$SINGBOX_CONF" ] || systemctl is-active --quiet sing-box; then
        if ! build_singbox_config_unified; then
            _exits_restore "$snap"
            rm -rf "$snap"
            echo -e "${RED}Изменение выхода отменено из-за ошибки конфигурации sing-box.${NC}" >&2
            return 1
        fi

        if systemctl is-active --quiet sing-box; then
            if ! restart_singbox_full >/dev/null 2>&1; then
                _exits_restore "$snap"
                restart_singbox_full >/dev/null 2>&1 || true
                rm -rf "$snap"
                echo -e "${RED}sing-box не запустился с новым выходом — выполнен откат.${NC}" >&2
                return 1
            fi
        fi
    fi

    case "$sync_kind" in
        full|domains)
            if is_warper_active; then
                patch_kresd >/dev/null 2>&1 || true
            else
                sync_domains
            fi
            ;;
    esac

    case "$sync_kind" in
        full|ips)
            if is_warper_active; then
                sync_ip_ranges >/dev/null 2>&1 || true
            fi
            ;;
    esac

    rm -rf "$snap"
    printf '%s\n' "$out"
    return 0
}

# Высокоуровневое добавление выхода:
#   exit_add ID PROTO SOURCE [USER PASS]  (доп. опции через env: EXIT_NAME, EXIT_DNS, EXIT_DNS_TRANSPORT, EXIT_MTU, EXIT_DISABLED)
exit_add() {
    local id="$1" proto="$2" source="$3"
    shift 3 || true

    local parsed_tmp
    parsed_tmp=$(mktemp /tmp/warper-exit-parsed.XXXXXX)
    if ! _exits_parse_source "$proto" "$source" "$@" > "$parsed_tmp"; then
        rm -f "$parsed_tmp"
        return 1
    fi

    local -a margs=(add --id "$id" --parsed-json "$parsed_tmp")
    [ -n "${EXIT_NAME:-}" ] && margs+=(--name "$EXIT_NAME")
    [ -n "${EXIT_DNS:-}" ] && margs+=(--dns-server "$EXIT_DNS")
    [ -n "${EXIT_DNS_TRANSPORT:-}" ] && margs+=(--dns-transport "$EXIT_DNS_TRANSPORT")
    [ -n "${EXIT_MTU:-}" ] && margs+=(--mtu "$EXIT_MTU")
    [ "${EXIT_DISABLED:-0}" = "1" ] && margs+=(--disabled)

    local rc=0
    exits_apply_mutation full "${margs[@]}" || rc=$?
    rm -f "$parsed_tmp"
    return "$rc"
}

# ===== Проверки для doctor =====

exits_doctor_checks() {
    local count enabled_cnt
    count=$(exits_count)
    [ "$count" -gt 0 ] || return 0

    enabled_cnt=$(exits_enabled_count)
    echo -e " ${CYAN}!${NC} Доп. выходов: ${count} (включено: ${enabled_cnt})"

    if ! file_mode_is_600 "$EXITS_FILE"; then
        echo -e " ${RED}✘${NC} Права exits.json не ограничены (нужно 600)"
        return 1
    fi

    local doc_failed=0 summary line
    summary=$(exits_summary_json)
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        echo -e "$line"
    done < <(jq -r '.[] |
        (if .enabled then "   ✓ " else "   ○ " end) +
        .id + " (" + .protocol_label + ", " + (.server // "?") + ":" + ((.port // (.ports[0] // "?")) | tostring) + ") — " +
        (.domains_count | tostring) + " дом., " + (.ip_ranges_count | tostring) + " CIDR" +
        (if (.lists | length) > 0 then ", списки: " + (.lists | join(",")) else "" end) +
        (if (.catalogs | length) > 0 then ", каталоги: " + (.catalogs | join(",")) else "" end)
    ' <<< "$summary" 2>/dev/null || true)

    if exits_rules_in_sync; then
        echo -e " ${GREEN}✔${NC} Правила выходов sing-box синхронизированы"
    else
        echo -e " ${RED}✘${NC} Правила выходов sing-box не синхронизированы (выполните: warper resync)"
        doc_failed=1
    fi

    local conflicts cmsg
    conflicts=$(exits_conflicts_json)
    while IFS= read -r cmsg; do
        [ -z "$cmsg" ] && continue
        echo -e " ${YELLOW}!${NC} Пересечение выходов: ${cmsg}"
    done < <(jq -r '.[] | select(.severity == "warning") | .message' <<< "$conflicts" 2>/dev/null || true)

    return "$doc_failed"
}

