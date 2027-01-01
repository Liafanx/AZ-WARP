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
    local explicit_user="${1:-}"
    local user="${1:-}" pass="${2:-}"
    local parser="${OUTBOUND_PARSER:-$WARPER_DIR/lib/outbound-parse.py}"
    local -a args=()

    case "$proto" in
        vless)
            source="${source#"${source%%[![:space:]]*}"}"
            source="${source%"${source##*[![:space:]]}"}"
            args=(vless "$source")
            ;;
        hy2)
            source="${source#"${source%%[![:space:]]*}"}"
            source="${source%"${source##*[![:space:]]}"}"
            args=(hy2 "$source")
            ;;
        ss|slave)
            source="${source#"${source%%[![:space:]]*}"}"
            source="${source%"${source##*[![:space:]]}"}"
            if [[ "$source" != ss://* ]] && [ -n "$user" ] && [ -n "$pass" ]; then
                if ! validate_port_simple "$user"; then
                    echo "ERROR: некорректный порт Shadowsocks: $user" >&2
                    return 1
                fi
                source=$(python3 -c 'import sys, urllib.parse
q = urllib.parse.quote(sys.argv[3], safe="")
print(f"ss://2022-blake3-aes-128-gcm:{q}@{sys.argv[1]}:{sys.argv[2]}")' \
                    "$source" "$user" "$pass") || return 1
            fi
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

    if [ "$proto" = "openvpn" ] && [ -n "$explicit_user" ]; then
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

    # Не перезаписываем in-memory значения SUBNET/TUN_IP/DNS_TRANSPORT/режима,
    # которые вызывающая команда (cli_subnet, set_dns_transport, apply_outbound_mode)
    # только что подготовила до save_main_config / save_slave_config.
    [ -z "${SUBNET:-}" ] && load_config
    [ -z "${TUN_IP:-}" ] && TUN_IP=$(calculate_tun_ip "${SUBNET:-$DEFAULT_SUBNET}")
    [ -z "${CURRENT_OUTBOUND_MODE:-}" ] && load_slave_config
    if [ "$CURRENT_OUTBOUND_MODE" = "wg" ] && [ -z "${WG_PRIVATE_KEY:-}" ]; then
        load_wg_config
    fi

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
    local sb_ver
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

    # Если операция ничего не изменила (например, дубликат домена/CIDR)
    # и правила уже синхронизированы — лишняя пересборка/рестарт не нужны.
    if jq -e '.changed == false' <<< "$out" >/dev/null 2>&1 && exits_rules_in_sync; then
        rm -rf "$snap"
        printf '%s\n' "$out"
        return 0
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

# ===== CLI-команды `warper exit ...` и `--exit ID` =====

# Разбирает аргументы вида: VALUE [--exit ID] или [--exit ID] VALUE
# Устанавливает глобальные _EXIT_ARG_VAL и _EXIT_ARG_ID.
_parse_exit_target_args() {
    _EXIT_ARG_VAL=""
    _EXIT_ARG_ID=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --exit)
                [ $# -ge 2 ] || { echo "ERROR: флаг --exit требует ID выхода" >&2; return 1; }
                _EXIT_ARG_ID="$2"
                shift 2
                ;;
            --exit=*)
                _EXIT_ARG_ID="${1#--exit=}"
                [ -n "$_EXIT_ARG_ID" ] || { echo "ERROR: флаг --exit требует ID выхода" >&2; return 1; }
                shift
                ;;
            -*)
                echo "ERROR: неизвестный флаг: $1" >&2
                return 1
                ;;
            *)
                if [ -z "$_EXIT_ARG_VAL" ]; then
                    _EXIT_ARG_VAL="$1"
                else
                    echo "ERROR: лишний аргумент: $1" >&2
                    return 1
                fi
                shift
                ;;
        esac
    done
    [ -n "$_EXIT_ARG_VAL" ] || return 2
    return 0
}

cli_exit_help() {
    cat <<'EOF'
Управление дополнительными выходами WARPER (multi-outbound)

Использование: warper exit <КОМАНДА> [АРГУМЕНТЫ]

Основные команды:
  exit list [--json]                  список всех выходов (порядок = приоритет)
  exit show ID [--json]               подробная информация о выходе (без секретов)
  exit add ID ПРОТОКОЛ ИСТОЧНИК [ОПЦИИ]
                                      добавить выход
      Протоколы и источники:
        vless   'vless://...'
        hy2     'hy2://...'
        ss      'ss://...'  (или: slave СЕРВЕР ПОРТ ПАРОЛЬ)
        wg      /путь/к.conf
        openvpn /путь/к.ovpn [ЛОГИН ПАРОЛЬ]
        warp    wgcf | system | root | /путь/к.conf
      Опции:
        --name ИМЯ                    отображаемое имя
        --dns IP                      DNS-сервер для L3-выхода (wg/openvpn/warp)
        --dns-transport tcp|udp       транспорт DNS для L3-выхода
        --mtu 1280-1500               MTU для L3-выхода
        --user ЛОГИН --pass ПАРОЛЬ    учётные данные OpenVPN
        --disabled                    добавить выключенным
        --json                        вывод в формате JSON
  exit update ID [ОПЦИИ]              обновить имя, DNS, MTU или источник выхода
        --source ПРОТОКОЛ ИСТОЧНИК    заменить подключение, сохранив списки
        --name ИМЯ | --dns IP | --dns-transport tcp|udp|"" | --mtu N|""
  exit remove ID [--keep-files] [--json]
                                      удалить выход (и его файлы без --keep-files)
  exit enable ID [--json]             включить выход
  exit disable ID [--json]            выключить выход (файлы и настройки сохраняются)
  exit move ID ПОЗИЦИЯ [--json]       переместить выход в порядке приоритета (1..N)

Маршруты конкретного выхода:
  exit domains ID [list [--all|--raw] | raw]
  exit domains ID add|remove ДОМЕН [--json]
  exit domains ID save [--json]       заменить domains.txt текстом из stdin
  exit domains ID edit                открыть domains.txt в редакторе
  exit ips ID [list [--raw] | raw]
  exit ips ID add|remove CIDR [--json]
  exit ips ID save [--json]           заменить ip-ranges.txt текстом из stdin
  exit ips ID edit                    открыть ip-ranges.txt в редакторе
  exit bind-list ID gemini|chatgpt [--json]
  exit unbind-list ID gemini|chatgpt [--json]
  exit bind-catalog ID ИМЯ [--json]
  exit unbind-catalog ID ИМЯ [--json]

Диагностика и тестирование:
  exit conflicts [--json]             пересечения доменов и CIDR между выходами
  exit test ID [--url URL] [--timeout СЕК] [--json]
                                      проверить связность через временный sing-box

Быстрые опции в обычных командах:
  warper add ДОМЕН --exit ID          warper remove ДОМЕН --exit ID
  warper ipadd CIDR --exit ID         warper ipremove CIDR --exit ID
  warper enable gemini --exit ID      warper disable gemini --exit ID
EOF
}

_cli_exit_list() {
    local as_json=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) as_json=1; shift ;;
            *) echo "ERROR: неизвестный аргумент: $1" >&2; return 1 ;;
        esac
    done

    local summary
    summary=$(exits_summary_json)
    if [ "$as_json" = "1" ]; then
        printf '%s\n' "$summary"
        return 0
    fi

    echo -e "${CYAN}По умолчанию (default):${NC} $(outbound_mode_label)"
    local count
    count=$(jq 'length' <<< "$summary" 2>/dev/null || echo 0)
    if [ "$count" -eq 0 ]; then
        echo -e "${YELLOW}Дополнительных выходов нет.${NC}"
        echo -e "Добавить: ${CYAN}warper exit add ID vless|hy2|ss|wg|openvpn|warp ИСТОЧНИК${NC}"
        return 0
    fi

    echo -e "\n${CYAN}Дополнительные выходы (порядок = приоритет правил):${NC}"
    local line
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        echo -e "$line"
    done < <(jq -r '.[] |
        "  " + (.position | tostring) + ". " +
        (if .enabled then "[ВКЛ]  " else "[ВЫКЛ] " end) +
        .id +
        (if (.name != null and .name != "" and .name != .id) then " («" + .name + "»)" else "" end) +
        " — " + .protocol_label +
        " (" + (.server // "?") + ":" + ((.port // (.ports[0] // "?")) | tostring) + ")" +
        " | " + (.domains_count | tostring) + " дом., " + (.ip_ranges_count | tostring) + " CIDR" +
        (if (.lists | length) > 0 then ", списки: " + (.lists | join(",")) else "" end) +
        (if (.catalogs | length) > 0 then ", каталоги: " + (.catalogs | join(",")) else "" end)
    ' <<< "$summary" 2>/dev/null)

    local warn_cnt
    warn_cnt=$(exits_conflicts_json | jq '[.[] | select(.severity == "warning")] | length' 2>/dev/null || echo 0)
    if [ "$warn_cnt" -gt 0 ]; then
        echo -e "\n${YELLOW}⚠ Обнаружено пересечений: ${warn_cnt} (подробнее: warper exit conflicts)${NC}"
    fi
    if ! exits_rules_in_sync; then
        echo -e "${YELLOW}⚠ Правила sing-box не синхронизированы (выполните: warper sync)${NC}"
    fi
    return 0
}

_cli_exit_show() {
    local id="" as_json=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) as_json=1; shift ;;
            -*) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
            *)
                if [ -z "$id" ]; then id="$1"
                else echo "ERROR: лишний аргумент: $1" >&2; return 1
                fi
                shift
                ;;
        esac
    done
    if [ -z "$id" ]; then
        echo "Использование: warper exit show ID [--json]" >&2
        return 1
    fi

    local info
    info=$(python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" show --id "$id" --subnet "$SUBNET") || return 1
    if [ "$as_json" = "1" ]; then
        printf '%s\n' "$info"
        return 0
    fi

    local name enabled proto kind server port pos total dns_srv dns_tr mtu
    local dom_file ip_file cust_cnt eff_cnt ip_cnt lists cats
    name=$(jq -r '.name' <<< "$info")
    enabled=$(jq -r '.enabled' <<< "$info")
    proto=$(jq -r '.protocol_label' <<< "$info")
    kind=$(jq -r '.kind' <<< "$info")
    server=$(jq -r '.server // "?"' <<< "$info")
    port=$(jq -r '.port // (.ports[0] // "?")' <<< "$info")
    pos=$(jq -r '.position' <<< "$info")
    total=$(jq -r '.total_exits' <<< "$info")
    dns_srv=$(jq -r '.dns_server // empty' <<< "$info")
    dns_tr=$(jq -r '.dns_transport // empty' <<< "$info")
    mtu=$(jq -r '.mtu // empty' <<< "$info")
    dom_file=$(jq -r '.domains_file' <<< "$info")
    ip_file=$(jq -r '.ip_ranges_file' <<< "$info")
    cust_cnt=$(jq -r '.custom_domains_count' <<< "$info")
    eff_cnt=$(jq -r '.domains_count' <<< "$info")
    ip_cnt=$(jq -r '.ip_ranges_count' <<< "$info")
    lists=$(jq -r '(.lists // []) | join(", ")' <<< "$info")
    cats=$(jq -r '(.catalogs // []) | join(", ")' <<< "$info")

    local status_str
    if [ "$enabled" = "true" ]; then status_str="${GREEN}ВКЛ${NC}"
    else status_str="${RED}ВЫКЛ${NC}"; fi

    echo -e "${CYAN}Выход:${NC}        ${YELLOW}${id}${NC} (${name})"
    echo -e "${CYAN}Статус:${NC}       ${status_str} | Приоритет: ${pos} из ${total}"
    echo -e "${CYAN}Протокол:${NC}     ${proto} (${kind})"
    echo -e "${CYAN}Сервер:${NC}       ${server}:${port}"
    if [ "$kind" = "endpoint" ]; then
        echo -e "${CYAN}DNS выхода:${NC}   ${dns_srv:-1.1.1.1} (${dns_tr:-${DNS_TRANSPORT:-tcp}})"
        [ -n "$mtu" ] && echo -e "${CYAN}MTU:${NC}          ${mtu}"
    fi
    echo -e "${CYAN}Домены:${NC}       ${eff_cnt} всего (своих: ${cust_cnt}) — ${dom_file}"
    echo -e "${CYAN}IP-подсети:${NC}   ${ip_cnt} CIDR — ${ip_file}"
    [ -n "$lists" ] && echo -e "${CYAN}Списки:${NC}       ${lists}"
    [ -n "$cats" ] && echo -e "${CYAN}Каталоги:${NC}     ${cats}"

    local cmsg
    while IFS= read -r cmsg; do
        [ -z "$cmsg" ] && continue
        echo -e "${YELLOW}⚠ ${cmsg}${NC}"
    done < <(jq -r '.conflicts[]?.message' <<< "$info" 2>/dev/null || true)
    return 0
}

_cli_exit_add() {
    local id="" proto="" source="" ov_user="" ov_pass=""
    local opt_name="" opt_dns="" opt_dns_tr="" opt_mtu="" opt_disabled=0 as_json=0
    local -a pos_args=()

    while [ $# -gt 0 ]; do
        case "$1" in
            --name)
                [ $# -ge 2 ] || { echo "ERROR: --name требует значение" >&2; return 1; }
                opt_name="$2"; shift 2 ;;
            --name=*) opt_name="${1#--name=}"; shift ;;
            --dns|--dns-server)
                [ $# -ge 2 ] || { echo "ERROR: $1 требует IPv4" >&2; return 1; }
                opt_dns="$2"; shift 2 ;;
            --dns=*) opt_dns="${1#--dns=}"; shift ;;
            --dns-server=*) opt_dns="${1#--dns-server=}"; shift ;;
            --dns-transport)
                [ $# -ge 2 ] || { echo "ERROR: --dns-transport требует tcp|udp" >&2; return 1; }
                opt_dns_tr="$2"; shift 2 ;;
            --dns-transport=*) opt_dns_tr="${1#--dns-transport=}"; shift ;;
            --mtu)
                [ $# -ge 2 ] || { echo "ERROR: --mtu требует число 1280-1500" >&2; return 1; }
                opt_mtu="$2"; shift 2 ;;
            --mtu=*) opt_mtu="${1#--mtu=}"; shift ;;
            --user)
                [ $# -ge 2 ] || { echo "ERROR: --user требует значение" >&2; return 1; }
                ov_user="$2"; shift 2 ;;
            --user=*) ov_user="${1#--user=}"; shift ;;
            --pass)
                [ $# -ge 2 ] || { echo "ERROR: --pass требует значение" >&2; return 1; }
                ov_pass="$2"; shift 2 ;;
            --pass=*) ov_pass="${1#--pass=}"; shift ;;
            --disabled) opt_disabled=1; shift ;;
            --json) as_json=1; shift ;;
            --) shift; while [ $# -gt 0 ]; do pos_args+=("$1"); shift; done ;;
            -*)
                echo "ERROR: неизвестный флаг: $1" >&2
                return 1
                ;;
            *)
                pos_args+=("$1"); shift ;;
        esac
    done

    if [ ${#pos_args[@]} -lt 3 ]; then
        echo "Использование: warper exit add ID vless|hy2|ss|wg|openvpn|warp ИСТОЧНИК [USER PASS] [--name ...] [--dns IP] [--dns-transport tcp|udp] [--mtu N] [--disabled] [--json]" >&2
        return 1
    fi

    id="${pos_args[0]}"
    proto="${pos_args[1]}"
    source="${pos_args[2]}"
    if [ -z "$ov_user" ] && [ ${#pos_args[@]} -ge 4 ]; then
        ov_user="${pos_args[3]}"
    fi
    if [ -z "$ov_pass" ] && [ ${#pos_args[@]} -ge 5 ]; then
        ov_pass="${pos_args[4]}"
    fi

    local out
    if [ -n "$ov_user" ] || [ -n "$ov_pass" ]; then
        out=$(
            EXIT_NAME="$opt_name" \
            EXIT_DNS="$opt_dns" \
            EXIT_DNS_TRANSPORT="$opt_dns_tr" \
            EXIT_MTU="$opt_mtu" \
            EXIT_DISABLED="$opt_disabled" \
            exit_add "$id" "$proto" "$source" "$ov_user" "$ov_pass"
        ) || return 1
    else
        out=$(
            EXIT_NAME="$opt_name" \
            EXIT_DNS="$opt_dns" \
            EXIT_DNS_TRANSPORT="$opt_dns_tr" \
            EXIT_MTU="$opt_mtu" \
            EXIT_DISABLED="$opt_disabled" \
            exit_add "$id" "$proto" "$source"
        ) || return 1
    fi

    if [ "$as_json" = "1" ]; then
        printf '%s\n' "$out"
        return 0
    fi

    local lbl srv port_s
    lbl=$(jq -r '.protocol_label' <<< "$out")
    srv=$(jq -r '.server // "?"' <<< "$out")
    port_s=$(jq -r '.port // (.ports[0] // "?")' <<< "$out")
    if [ "$opt_disabled" = "1" ]; then
        echo -e "${GREEN}Выход '${id}' добавлен (выключен): ${lbl} (${srv}:${port_s})${NC}"
    else
        echo -e "${GREEN}Выход '${id}' добавлен и активирован: ${lbl} (${srv}:${port_s})${NC}"
    fi
    return 0
}

_cli_exit_update() {
    local id="" proto="" source="" ov_user="" ov_pass=""
    local has_name=0 opt_name="" has_dns=0 opt_dns=""
    local has_dns_tr=0 opt_dns_tr="" has_mtu=0 opt_mtu=""
    local has_source=0 as_json=0

    while [ $# -gt 0 ]; do
        case "$1" in
            --name)
                [ $# -ge 2 ] || { echo "ERROR: --name требует значение" >&2; return 1; }
                has_name=1; opt_name="$2"; shift 2 ;;
            --name=*) has_name=1; opt_name="${1#--name=}"; shift ;;
            --dns|--dns-server)
                [ $# -ge 2 ] || { echo "ERROR: $1 требует значение" >&2; return 1; }
                has_dns=1; opt_dns="$2"; shift 2 ;;
            --dns=*) has_dns=1; opt_dns="${1#--dns=}"; shift ;;
            --dns-server=*) has_dns=1; opt_dns="${1#--dns-server=}"; shift ;;
            --dns-transport)
                [ $# -ge 2 ] || { echo "ERROR: --dns-transport требует tcp|udp|\"\"" >&2; return 1; }
                has_dns_tr=1; opt_dns_tr="$2"; shift 2 ;;
            --dns-transport=*) has_dns_tr=1; opt_dns_tr="${1#--dns-transport=}"; shift ;;
            --mtu)
                [ $# -ge 2 ] || { echo "ERROR: --mtu требует 1280-1500 или \"\"" >&2; return 1; }
                has_mtu=1; opt_mtu="$2"; shift 2 ;;
            --mtu=*) has_mtu=1; opt_mtu="${1#--mtu=}"; shift ;;
            --proto)
                [ $# -ge 2 ] || { echo "ERROR: --proto требует протокол" >&2; return 1; }
                proto="$2"; shift 2 ;;
            --proto=*) proto="${1#--proto=}"; shift ;;
            --source)
                if [ -n "$proto" ]; then
                    [ $# -ge 2 ] || { echo "ERROR: --source требует источник" >&2; return 1; }
                    has_source=1; source="$2"; shift 2
                else
                    [ $# -ge 3 ] || { echo "ERROR: --source требует ПРОТОКОЛ ИСТОЧНИК" >&2; return 1; }
                    has_source=1; proto="$2"; source="$3"; shift 3
                fi
                ;;
            --user)
                [ $# -ge 2 ] || { echo "ERROR: --user требует значение" >&2; return 1; }
                ov_user="$2"; shift 2 ;;
            --user=*) ov_user="${1#--user=}"; shift ;;
            --pass)
                [ $# -ge 2 ] || { echo "ERROR: --pass требует значение" >&2; return 1; }
                ov_pass="$2"; shift 2 ;;
            --pass=*) ov_pass="${1#--pass=}"; shift ;;
            --json) as_json=1; shift ;;
            -*)
                echo "ERROR: неизвестный флаг: $1" >&2
                return 1
                ;;
            *)
                if [ -z "$id" ]; then id="$1"
                else echo "ERROR: лишний аргумент: $1" >&2; return 1
                fi
                shift
                ;;
        esac
    done

    if [ -z "$id" ]; then
        echo "Использование: warper exit update ID [--name ...] [--dns IP] [--dns-transport tcp|udp|\"\"] [--mtu N|\"\"] [--source PROTO SOURCE] [--json]" >&2
        return 1
    fi

    if [ "$has_name" = "0" ] && [ "$has_dns" = "0" ] && [ "$has_dns_tr" = "0" ] && \
       [ "$has_mtu" = "0" ] && [ "$has_source" = "0" ]; then
        echo "ERROR: укажите хотя бы один параметр для обновления (--name, --dns, --dns-transport, --mtu, --source)" >&2
        return 1
    fi

    local -a margs=(update --id "$id")
    local parsed_tmp=""
    if [ "$has_source" = "1" ]; then
        parsed_tmp=$(mktemp /tmp/warper-exit-parsed.XXXXXX)
        local parse_rc=0
        if [ -n "$ov_user" ] || [ -n "$ov_pass" ]; then
            _exits_parse_source "$proto" "$source" "$ov_user" "$ov_pass" > "$parsed_tmp" || parse_rc=$?
        else
            _exits_parse_source "$proto" "$source" > "$parsed_tmp" || parse_rc=$?
        fi
        if [ "$parse_rc" -ne 0 ]; then
            rm -f "$parsed_tmp"
            return 1
        fi
        margs+=(--parsed-json "$parsed_tmp")
    fi
    [ "$has_name" = "1" ] && margs+=(--name "$opt_name")
    [ "$has_dns" = "1" ] && margs+=(--dns-server "$opt_dns")
    [ "$has_dns_tr" = "1" ] && margs+=(--dns-transport "$opt_dns_tr")
    [ "$has_mtu" = "1" ] && margs+=(--mtu "$opt_mtu")

    local out rc=0
    out=$(exits_apply_mutation full "${margs[@]}") || rc=$?
    [ -n "$parsed_tmp" ] && rm -f "$parsed_tmp"
    [ "$rc" -eq 0 ] || return "$rc"

    if [ "$as_json" = "1" ]; then
        printf '%s\n' "$out"
        return 0
    fi
    echo -e "${GREEN}Выход '${id}' обновлён.${NC}"
    return 0
}

_cli_exit_remove() {
    local id="" keep_files=0 as_json=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --keep-files) keep_files=1; shift ;;
            --json) as_json=1; shift ;;
            -*) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
            *)
                if [ -z "$id" ]; then id="$1"
                else echo "ERROR: лишний аргумент: $1" >&2; return 1
                fi
                shift
                ;;
        esac
    done
    if [ -z "$id" ]; then
        echo "Использование: warper exit remove ID [--keep-files] [--json]" >&2
        return 1
    fi

    local -a margs=(remove --id "$id")
    [ "$keep_files" = "1" ] && margs+=(--keep-files)

    local out
    out=$(exits_apply_mutation full "${margs[@]}") || return 1
    if [ "$as_json" = "1" ]; then
        printf '%s\n' "$out"
        return 0
    fi
    echo -e "${GREEN}Выход '${id}' удалён.${NC}"
    return 0
}

_cli_exit_toggle() {
    local action="$1"; shift
    local id="" as_json=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) as_json=1; shift ;;
            -*) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
            *)
                if [ -z "$id" ]; then id="$1"
                else echo "ERROR: лишний аргумент: $1" >&2; return 1
                fi
                shift
                ;;
        esac
    done
    if [ -z "$id" ]; then
        echo "Использование: warper exit ${action} ID [--json]" >&2
        return 1
    fi

    local out
    out=$(exits_apply_mutation full "$action" --id "$id") || return 1
    if [ "$as_json" = "1" ]; then
        printf '%s\n' "$out"
        return 0
    fi
    if [ "$action" = "enable" ]; then
        echo -e "${GREEN}Выход '${id}' включён.${NC}"
    else
        echo -e "${YELLOW}Выход '${id}' выключен.${NC}"
    fi
    return 0
}

_cli_exit_move() {
    local id="" pos="" as_json=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) as_json=1; shift ;;
            -*) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
            *)
                if [ -z "$id" ]; then id="$1"
                elif [ -z "$pos" ]; then pos="$1"
                else echo "ERROR: лишний аргумент: $1" >&2; return 1
                fi
                shift
                ;;
        esac
    done
    if [ -z "$id" ] || [ -z "$pos" ] || [[ ! "$pos" =~ ^[0-9]+$ ]]; then
        echo "Использование: warper exit move ID ПОЗИЦИЯ [--json]" >&2
        return 1
    fi

    local out
    out=$(exits_apply_mutation full move --id "$id" --position "$pos") || return 1
    if [ "$as_json" = "1" ]; then
        printf '%s\n' "$out"
        return 0
    fi
    local order
    order=$(jq -r '.order | join(" → ")' <<< "$out")
    echo -e "${GREEN}Приоритет выхода '${id}' изменён (#${pos}): ${order}${NC}"
    return 0
}

_cli_exit_domains() {
    local id="${1:-}"
    if [ -z "$id" ]; then
        echo "Использование: warper exit domains ID [list [--all|--raw] | raw | add DOMAIN | remove DOMAIN | save | edit]" >&2
        return 1
    fi
    shift

    local sub="${1:-list}"
    [ $# -gt 0 ] && shift

    case "$sub" in
        list)
            local mode_flag="--custom-only"
            while [ $# -gt 0 ]; do
                case "$1" in
                    --all) mode_flag=""; shift ;;
                    --raw) mode_flag="--raw"; shift ;;
                    *) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
                esac
            done
            if [ -n "$mode_flag" ]; then
                python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" domains --exit "$id" "$mode_flag"
            else
                python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" domains --exit "$id"
            fi
            ;;
        raw)
            python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" domains --exit "$id" --raw
            ;;
        add|remove|rm)
            local dom="" as_json=0
            while [ $# -gt 0 ]; do
                case "$1" in
                    --json) as_json=1; shift ;;
                    -*) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
                    *)
                        if [ -z "$dom" ]; then dom="$1"
                        else echo "ERROR: лишний аргумент: $1" >&2; return 1
                        fi
                        shift
                        ;;
                esac
            done
            if [ -z "$dom" ]; then
                echo "Использование: warper exit domains $id $sub ДОМЕН [--json]" >&2
                return 1
            fi
            local mact="add-domain"
            [ "$sub" != "add" ] && mact="remove-domain"
            local out
            out=$(exits_apply_mutation domains "$mact" --id "$id" --domain "$dom") || return 1
            if [ "$as_json" = "1" ]; then
                printf '%s\n' "$out"
                return 0
            fi
            local norm changed
            norm=$(jq -r '.domain' <<< "$out")
            changed=$(jq -r '.changed' <<< "$out")
            if [ "$sub" = "add" ]; then
                if [ "$changed" = "true" ]; then
                    echo -e "${GREEN}Домен добавлен в выход '${id}': ${norm}${NC}"
                else
                    echo -e "${YELLOW}Домен уже есть в выходе '${id}': ${norm}${NC}"
                fi
            else
                if [ "$changed" = "true" ]; then
                    echo -e "${GREEN}Домен удалён из выхода '${id}': ${norm}${NC}"
                else
                    echo -e "${YELLOW}Домен не найден в выходе '${id}': ${norm}${NC}"
                fi
            fi
            ;;
        save)
            local as_json=0
            while [ $# -gt 0 ]; do
                case "$1" in
                    --json) as_json=1; shift ;;
                    *) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
                esac
            done
            local in_tmp out rc=0
            in_tmp=$(mktemp /tmp/warper-exit-doms.XXXXXX)
            cat > "$in_tmp"
            out=$(exits_apply_mutation domains save-domains --id "$id" --input "$in_tmp") || rc=$?
            rm -f "$in_tmp"
            [ "$rc" -eq 0 ] || return "$rc"
            if [ "$as_json" = "1" ]; then
                printf '%s\n' "$out"
                return 0
            fi
            local cnt
            cnt=$(jq -r '.custom_domains_count' <<< "$out")
            echo -e "${GREEN}Сохранено доменов для выхода '${id}': ${cnt}${NC}"
            ;;
        edit)
            is_interactive || { echo "ERROR: edit requires a terminal" >&2; return 1; }
            local info dom_file before_hash after_hash
            info=$(python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" manage get --id "$id") || return 1
            dom_file=$(jq -r '.domains_file' <<< "$info")
            before_hash=$(sha256sum "$dom_file" 2>/dev/null | awk '{print $1}')
            "${EDITOR:-nano}" "$dom_file"
            after_hash=$(sha256sum "$dom_file" 2>/dev/null | awk '{print $1}')
            if [ "$before_hash" != "$after_hash" ]; then
                if is_warper_active; then
                    exits_sync_runtime || return 1
                    patch_kresd >/dev/null 2>&1 || true
                else
                    sync_domains
                    if [ -f "$SINGBOX_CONF" ]; then
                        build_singbox_config_unified >/dev/null 2>&1 || true
                    fi
                fi
                echo -e "${GREEN}Домены выхода '${id}' обновлены.${NC}"
            else
                echo -e "${YELLOW}Изменений нет.${NC}"
            fi
            ;;
        *)
            echo "Использование: warper exit domains ID [list [--all|--raw] | raw | add DOMAIN | remove DOMAIN | save | edit]" >&2
            return 1
            ;;
    esac
}

_cli_exit_ips() {
    local id="${1:-}"
    if [ -z "$id" ]; then
        echo "Использование: warper exit ips ID [list [--raw] | raw | add CIDR | remove CIDR | save | edit]" >&2
        return 1
    fi
    shift

    local sub="${1:-list}"
    [ $# -gt 0 ] && shift

    case "$sub" in
        list)
            local raw_flag=0
            while [ $# -gt 0 ]; do
                case "$1" in
                    --raw) raw_flag=1; shift ;;
                    *) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
                esac
            done
            if [ "$raw_flag" = "1" ]; then
                python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" ip-ranges --exit "$id" --raw
            else
                python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" ip-ranges --exit "$id" --subnet "$SUBNET"
            fi
            ;;
        raw)
            python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" ip-ranges --exit "$id" --raw
            ;;
        add|remove|rm)
            local cidr="" as_json=0
            while [ $# -gt 0 ]; do
                case "$1" in
                    --json) as_json=1; shift ;;
                    -*) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
                    *)
                        if [ -z "$cidr" ]; then cidr="$1"
                        else echo "ERROR: лишний аргумент: $1" >&2; return 1
                        fi
                        shift
                        ;;
                esac
            done
            if [ -z "$cidr" ]; then
                echo "Использование: warper exit ips $id $sub A.B.C.D/M [--json]" >&2
                return 1
            fi
            local mact="add-ip"
            [ "$sub" != "add" ] && mact="remove-ip"
            local out
            out=$(exits_apply_mutation ips "$mact" --id "$id" --cidr "$cidr" --subnet "$SUBNET") || return 1
            if [ "$as_json" = "1" ]; then
                printf '%s\n' "$out"
                return 0
            fi
            local norm changed
            norm=$(jq -r '.cidr' <<< "$out")
            changed=$(jq -r '.changed' <<< "$out")
            if [ "$sub" = "add" ]; then
                if [ "$changed" = "true" ]; then
                    echo -e "${GREEN}Подсеть добавлена в выход '${id}': ${norm}${NC}"
                else
                    echo -e "${YELLOW}Подсеть уже есть в выходе '${id}': ${norm}${NC}"
                fi
            else
                if [ "$changed" = "true" ]; then
                    echo -e "${GREEN}Подсеть удалена из выхода '${id}': ${norm}${NC}"
                else
                    echo -e "${YELLOW}Подсеть не найдена в выходе '${id}': ${norm}${NC}"
                fi
            fi
            ;;
        save)
            local as_json=0
            while [ $# -gt 0 ]; do
                case "$1" in
                    --json) as_json=1; shift ;;
                    *) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
                esac
            done
            local in_tmp out rc=0
            in_tmp=$(mktemp /tmp/warper-exit-ips.XXXXXX)
            cat > "$in_tmp"
            out=$(exits_apply_mutation ips save-ips --id "$id" --input "$in_tmp" --subnet "$SUBNET") || rc=$?
            rm -f "$in_tmp"
            [ "$rc" -eq 0 ] || return "$rc"
            if [ "$as_json" = "1" ]; then
                printf '%s\n' "$out"
                return 0
            fi
            local cnt
            cnt=$(jq -r '.ip_ranges_count' <<< "$out")
            echo -e "${GREEN}Сохранено подсетей для выхода '${id}': ${cnt}${NC}"
            ;;
        edit)
            is_interactive || { echo "ERROR: edit requires a terminal" >&2; return 1; }
            local info ip_file before_hash after_hash
            info=$(python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" manage get --id "$id") || return 1
            ip_file=$(jq -r '.ip_ranges_file' <<< "$info")
            before_hash=$(sha256sum "$ip_file" 2>/dev/null | awk '{print $1}')
            "${EDITOR:-nano}" "$ip_file"
            after_hash=$(sha256sum "$ip_file" 2>/dev/null | awk '{print $1}')
            if [ "$before_hash" != "$after_hash" ]; then
                if is_warper_active; then
                    sync_ip_ranges || return 1
                else
                    if [ -f "$SINGBOX_CONF" ]; then
                        build_singbox_config_unified >/dev/null 2>&1 || true
                    fi
                fi
                echo -e "${GREEN}IP-подсети выхода '${id}' обновлены.${NC}"
            else
                echo -e "${YELLOW}Изменений нет.${NC}"
            fi
            ;;
        *)
            echo "Использование: warper exit ips ID [list [--raw] | raw | add CIDR | remove CIDR | save | edit]" >&2
            return 1
            ;;
    esac
}

_cli_exit_bind_list() {
    local action="$1"; shift
    local id="" lname="" as_json=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) as_json=1; shift ;;
            -*) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
            *)
                if [ -z "$id" ]; then id="$1"
                elif [ -z "$lname" ]; then lname="$1"
                else echo "ERROR: лишний аргумент: $1" >&2; return 1
                fi
                shift
                ;;
        esac
    done
    if [ -z "$id" ] || [ -z "$lname" ]; then
        echo "Использование: warper exit ${action} ID gemini|chatgpt [--json]" >&2
        return 1
    fi

    if [ "$action" = "bind-list" ] && [ ! -f "$DOWNLOAD_DIR/${lname}.txt" ]; then
        echo -e "${YELLOW}Предупреждение: файл $DOWNLOAD_DIR/${lname}.txt не найден (выполните: warper listupdate)${NC}" >&2
    fi

    local out
    out=$(exits_apply_mutation domains "$action" --id "$id" --list "$lname") || return 1
    if [ "$as_json" = "1" ]; then
        printf '%s\n' "$out"
        return 0
    fi
    if [ "$action" = "bind-list" ]; then
        echo -e "${GREEN}Список '${lname}' привязан к выходу '${id}'.${NC}"
    else
        echo -e "${YELLOW}Список '${lname}' отвязан от выхода '${id}'.${NC}"
    fi
    return 0
}

_cli_exit_bind_catalog() {
    local action="$1"; shift
    local id="" cname="" as_json=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) as_json=1; shift ;;
            -*) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
            *)
                if [ -z "$id" ]; then id="$1"
                elif [ -z "$cname" ]; then cname="$1"
                else echo "ERROR: лишний аргумент: $1" >&2; return 1
                fi
                shift
                ;;
        esac
    done
    if [ -z "$id" ] || [ -z "$cname" ]; then
        echo "Использование: warper exit ${action} ID КАТАЛОГ [--json]" >&2
        return 1
    fi

    if [ "$action" = "bind-catalog" ] && declare -F catalog_is_installed >/dev/null 2>&1; then
        if ! catalog_is_installed "$cname"; then
            echo -e "${YELLOW}Предупреждение: каталог '${cname}' ещё не установлен (warper catalog add ${cname})${NC}" >&2
        fi
    fi

    local out
    out=$(exits_apply_mutation domains "$action" --id "$id" --catalog "$cname") || return 1
    if [ "$as_json" = "1" ]; then
        printf '%s\n' "$out"
        return 0
    fi
    if [ "$action" = "bind-catalog" ]; then
        echo -e "${GREEN}Каталог '${cname}' привязан к выходу '${id}'.${NC}"
    else
        echo -e "${YELLOW}Каталог '${cname}' отвязан от выхода '${id}'.${NC}"
    fi
    return 0
}

_cli_exit_conflicts() {
    local as_json=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) as_json=1; shift ;;
            *) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
        esac
    done

    local conflicts
    conflicts=$(exits_conflicts_json)
    if [ "$as_json" = "1" ]; then
        printf '%s\n' "$conflicts"
        return 0
    fi

    local total
    total=$(jq 'length' <<< "$conflicts" 2>/dev/null || echo 0)
    if [ "$total" -eq 0 ]; then
        echo -e "${GREEN}Пересечений между активными выходами не обнаружено.${NC}"
        return 0
    fi

    local sev msg
    while IFS=$'\t' read -r sev msg; do
        [ -z "$msg" ] && continue
        if [ "$sev" = "warning" ]; then
            echo -e " ${YELLOW}⚠${NC} ${msg}"
        else
            echo -e " ${CYAN}ℹ${NC} ${msg}"
        fi
    done < <(jq -r '.[] | [.severity, .message] | @tsv' <<< "$conflicts" 2>/dev/null)
    return 0
}

_cli_exit_test() {
    local id="" url="https://api.ipify.org" timeout="15" as_json=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --url)
                [ $# -ge 2 ] || { echo "ERROR: --url требует адрес" >&2; return 1; }
                url="$2"; shift 2 ;;
            --url=*) url="${1#--url=}"; shift ;;
            --timeout)
                [ $# -ge 2 ] || { echo "ERROR: --timeout требует число (1-60)" >&2; return 1; }
                timeout="$2"; shift 2 ;;
            --timeout=*) timeout="${1#--timeout=}"; shift ;;
            --json) as_json=1; shift ;;
            -*) echo "ERROR: неизвестный флаг: $1" >&2; return 1 ;;
            *)
                if [ -z "$id" ]; then id="$1"
                else echo "ERROR: лишний аргумент: $1" >&2; return 1
                fi
                shift
                ;;
        esac
    done

    if [ -z "$id" ]; then
        echo "Использование: warper exit test ID [--url URL] [--timeout СЕК] [--json]" >&2
        return 1
    fi
    if [[ ! "$timeout" =~ ^[0-9]+$ ]] || (( timeout < 1 || timeout > 60 )); then
        echo "ERROR: --timeout должен быть целым числом от 1 до 60" >&2
        return 1
    fi

    local out rc=0
    out=$(python3 "$CONFIG_BUILDER" --warper-dir "$WARPER_DIR" test \
        --id "$id" --url "$url" --timeout "$timeout" \
        --dns-transport "${DNS_TRANSPORT:-tcp}") || rc=$?

    if [ -z "$out" ]; then
        return "$rc"
    fi

    if [ "$as_json" = "1" ]; then
        printf '%s\n' "$out"
        return "$rc"
    fi

    local ok ip http_code lat err proto srv port_s
    ok=$(jq -r '.ok' <<< "$out" 2>/dev/null || echo "false")
    ip=$(jq -r '.ip // empty' <<< "$out" 2>/dev/null || true)
    http_code=$(jq -r '.http_code // empty' <<< "$out" 2>/dev/null || true)
    lat=$(jq -r '.latency_ms // empty' <<< "$out" 2>/dev/null || true)
    err=$(jq -r '.error // empty' <<< "$out" 2>/dev/null || true)
    proto=$(jq -r '.protocol_label // empty' <<< "$out" 2>/dev/null || true)
    srv=$(jq -r '.server // "?"' <<< "$out" 2>/dev/null || true)
    port_s=$(jq -r '.port // "?"' <<< "$out" 2>/dev/null || true)

    if [ "$ok" = "true" ]; then
        local details="HTTP ${http_code:-200}"
        [ -n "$ip" ] && details="IP: ${ip}, ${details}"
        [ -n "$lat" ] && details="${details}, ${lat} мс"
        echo -e "${GREEN}✔ Выход '${id}' (${proto}, ${srv}:${port_s}) доступен — ${details}${NC}"
        return 0
    else
        echo -e "${RED}✘ Выход '${id}' (${proto}, ${srv}:${port_s}) недоступен${NC}"
        [ -n "$err" ] && echo -e "  ${YELLOW}${err}${NC}" >&2
        return 1
    fi
}

cli_exit() {
    local sub="${1:-help}"
    [ $# -gt 0 ] && shift

    case "$sub" in
        list|ls)        _cli_exit_list "$@" ;;
        show|info)      _cli_exit_show "$@" ;;
        add)            _cli_exit_add "$@" ;;
        update)         _cli_exit_update "$@" ;;
        remove|rm)      _cli_exit_remove "$@" ;;
        enable)         _cli_exit_toggle enable "$@" ;;
        disable)        _cli_exit_toggle disable "$@" ;;
        move)           _cli_exit_move "$@" ;;
        domains)        _cli_exit_domains "$@" ;;
        ips)            _cli_exit_ips "$@" ;;
        bind-list)      _cli_exit_bind_list bind-list "$@" ;;
        unbind-list)    _cli_exit_bind_list unbind-list "$@" ;;
        bind-catalog)   _cli_exit_bind_catalog bind-catalog "$@" ;;
        unbind-catalog) _cli_exit_bind_catalog unbind-catalog "$@" ;;
        conflicts)      _cli_exit_conflicts "$@" ;;
        test)           _cli_exit_test "$@" ;;
        help|--help|-h|"") cli_exit_help ;;
        *)
            echo "Неизвестная подкоманда exit: $sub" >&2
            echo "Справка: warper exit help" >&2
            return 1
            ;;
    esac
}

