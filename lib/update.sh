#!/bin/bash
# warper lib: update.sh
# Безопасное обновление WARPER:
# скачивание во временную директорию → проверки → backup → установка → откат при ошибке.
# Подключается через source из warper.sh

# Откатывает обновление: восстанавливает все файлы из backup-директории.
# Systemd-юниты, которыми управляет WARPER
WARPER_UNITS="sing-box.service warper-autopatch.service \
warper-traffic-snapshot.service warper-traffic-snapshot.timer \
warper-resync.service warper-resync.timer \
warper-resolve.service warper-resolve.timer"

# Обновлятор прошлой версии ставит новые файлы своими средствами и может
# пропустить то, о чём не знает: sing-box, новые модули, юниты. Проверяем
# само состояние, а не метку — метку старый обновлятор тоже не пишет.
update_incomplete() {
    local ver
    ver=$(get_singbox_version) || return 0
    [ "$(printf '%s\n%s\n' "$SB_VERSION" "$ver" | sort -V | head -n1)" = "$SB_VERSION" ] || return 0
    [ -f "$WARPER_DIR/lib/outbound-parse.py" ] || return 0
    [ -f "$WARPER_DIR/lib/config-build.py" ] || return 0
    [ -f "$WARPER_DIR/menus/exits-menu.sh" ] || return 0
    [ -f "$WARPER_DIR/py/warper_api/exits.py" ] || return 0
    [ -f "$WARPER_DIR/py/warper_api/web.py" ] || return 0
    [ -f /etc/systemd/system/warper-resync.timer ] || return 0
    return 1
}

rollback_warper_update() {
    local backupdir="$1"

    restore_if_exists "$backupdir/warper.sh" "$WARPER_DIR/warper.sh"
    restore_if_exists "$backupdir/uninstaller.sh" "$WARPER_DIR/uninstaller.sh"
    restore_if_exists "$backupdir/version" "$WARPER_DIR/version"

    restore_if_exists "$backupdir/config.json.template" "$SINGBOX_TEMPLATE"
    restore_if_exists "$backupdir/config-slave-master.json.template" "$SLAVE_TEMPLATE"
    restore_if_exists "$backupdir/config-wg.json.template" "$WG_TEMPLATE"
    restore_if_exists "$backupdir/config-proxy.json.template" "$PROXY_TEMPLATE"

    restore_if_exists "$backupdir/gemini.txt" "$DOWNLOAD_DIR/gemini.txt"
    restore_if_exists "$backupdir/chatgpt.txt" "$DOWNLOAD_DIR/chatgpt.txt"

    local _unit
    for _unit in $WARPER_UNITS; do
        restore_if_exists "$backupdir/$_unit" "/etc/systemd/system/$_unit"
    done

    restore_if_exists "$backupdir/config.json" "$SINGBOX_CONF"
    restore_if_exists "$backupdir/domains.txt" "$MASTER_FILE"

    # Бинарник sing-box, если обновление успело его заменить
    if [ -f "$backupdir/sing-box.bin" ] && [ -f "$backupdir/sing-box.path" ]; then
        install -m 755 "$backupdir/sing-box.bin" "$(cat "$backupdir/sing-box.path")" || true
        systemctl is-active --quiet sing-box-slave 2>/dev/null \
            && systemctl restart sing-box-slave >/dev/null 2>&1
    fi

    # Откатываем модули
    if [ -d "$backupdir/lib" ]; then
        rm -rf "${WARPER_DIR:?}/lib"
        cp -a "$backupdir/lib" "$WARPER_DIR/lib"
    fi
    if [ -d "$backupdir/py" ]; then
        rm -rf "$WARPER_DIR/py"
        cp -a "$backupdir/py" "$WARPER_DIR/py"
    fi
    if [ -d "$backupdir/menus" ]; then
        rm -rf "$WARPER_DIR/menus"
        cp -a "$backupdir/menus" "$WARPER_DIR/menus"
    fi

    chmod +x "$WARPER_DIR/warper.sh" "$WARPER_DIR/uninstaller.sh" 2>/dev/null || true
    ln -sf "$WARPER_DIR/warper.sh" /usr/local/bin/warper
    systemctl daemon-reload >/dev/null 2>&1 || true
}

# Выполняет полное безопасное обновление WARPER с GitHub.
# Этапы:
#   1. Скачать все файлы во временную директорию
#   2. Проверить синтаксис bash-скриптов
#   3. Проверить маркеры в шаблонах
#   4. Проверить unit-файлы через systemd-analyze
#   5. Сделать backup текущих файлов
#   6. Установить новые файлы
#   7. Пересобрать config.json
#   8. Перезапустить sing-box и проверить
#   9. Обновить домены и IP-маршруты
#  При любой ошибке — откат к backup.
# Миграция fake-подсети на актуальный дефолт.
# Две причины: старый /24 (254 адреса) исчерпывался за сутки-двое, так как
# kresd раздаёт fake-IP каждому ПОДдомену; и 198.18/198.20 — не bogon,
# а реальное публичное пространство (198.18.0.0/15 к тому же занят
# AntiZapret). Новый дефолт — приватный диапазон RFC1918, свободный
# и от Docker, и от подсетей клиентов AntiZapret.
migrate_fakeip_pool() {
    local new_subnet="$DEFAULT_SUBNET"
    [ "$SUBNET" = "$new_subnet" ] && return 0

    local reason="" mask="${SUBNET##*/}"
    case "$SUBNET" in
        198.18.*|198.19.*|198.20.*)
            reason="подсеть $SUBNET занимает публичное адресное пространство" ;;
    esac
    if [ -z "$reason" ] && [ "$mask" -ge 20 ] 2>/dev/null; then
        reason="пул $SUBNET вмещает мало адресов"
    fi
    [ -n "$reason" ] || return 0

    echo ""
    echo -e "${YELLOW}Фейковая подсеть: ${reason}.${NC}"
    echo -e "${YELLOW}kresd выдаёт fake-IP каждому поддомену, поэтому мелкий${NC}"
    echo -e "${YELLOW}пул исчерпывается и домены перестают открываться.${NC}"
    echo -e "${CYAN}Рекомендуется перейти на $new_subnet.${NC}"
    echo -e "${YELLOW}Клиентам после этого потребуется переподключение —${NC}"
    echo -e "${YELLOW}AntiZapret пушит им маршрут фейковой подсети.${NC}"

    if [ -t 0 ] && [ -t 1 ]; then
        read -r -e -p "Перейти сейчас? [Y/n] (по умолчанию Y): " answer
        [[ -n "$answer" && ! "$answer" =~ ^[Yy]$ ]] && {
            echo -e "${CYAN}Пропущено. Позже: warper subnet $new_subnet${NC}"
            return 0
        }
    else
        echo -e "${CYAN}Неинтерактивный режим. Выполните: warper subnet $new_subnet${NC}"
        return 0
    fi

    if cli_subnet "$new_subnet"; then
        echo -e "${GREEN}Фейковая подсеть переведена на $new_subnet.${NC}"
    else
        echo -e "${RED}Не удалось сменить подсеть, оставлена $SUBNET.${NC}"
    fi
}

update_warper() {
    echo -e "\n${CYAN}Скачивание обновления с GitHub...${NC}"
    mkdir -p "$DOWNLOAD_DIR"

    local tmpdir backupdir
    local had_singbox=false

    tmpdir=$(mktemp -d /tmp/warper-update.XXXXXX) || {
        echo -e "${RED}Не удалось создать временную директорию.${NC}"
        return 1
    }

    backupdir=$(mktemp -d /tmp/warper-backup.XXXXXX) || {
        rm -rf "$tmpdir"
        echo -e "${RED}Не удалось создать директорию для backup.${NC}"
        return 1
    }

    # ===== Скачиваем файлы =====

    # Основные скрипты
    download_file_safe "$REPO_URL/warper.sh" \
        "$tmpdir/warper.sh" "warper.sh" || { rm -rf "$tmpdir" "$backupdir"; return 1; }
    download_file_safe "$REPO_URL/uninstaller.sh" \
        "$tmpdir/uninstaller.sh" "uninstaller.sh" || { rm -rf "$tmpdir" "$backupdir"; return 1; }
    download_file_safe "$REPO_URL/version" \
        "$tmpdir/version" "version" || { rm -rf "$tmpdir" "$backupdir"; return 1; }

    # Systemd unit-файлы
    local _unit
    for _unit in $WARPER_UNITS; do
        download_file_safe "$REPO_URL/templates/$_unit" \
            "$tmpdir/$_unit" "$_unit" || { rm -rf "$tmpdir" "$backupdir"; return 1; }
    done

    # Шаблоны конфигурации
    download_file_safe "$REPO_URL/templates/config.json.template" \
        "$tmpdir/config.json.template" "config.json.template" || { rm -rf "$tmpdir" "$backupdir"; return 1; }
    download_file_safe "$REPO_URL/templates/config-proxy.json.template" \
        "$tmpdir/config-proxy.json.template" "config-proxy.json.template" || \
        { rm -rf "$tmpdir" "$backupdir"; return 1; }
    download_file_safe "$REPO_URL/templates/config-slave-master.json.template" \
        "$tmpdir/config-slave-master.json.template" "config-slave-master.json.template" || \
        { rm -rf "$tmpdir" "$backupdir"; return 1; }
    download_file_safe "$REPO_URL/templates/config-wg.json.template" \
        "$tmpdir/config-wg.json.template" "config-wg.json.template" || { rm -rf "$tmpdir" "$backupdir"; return 1; }

    # Списки доменов
    download_file_safe "$REPO_URL/download/gemini.txt" \
        "$tmpdir/gemini.txt" "gemini.txt" || { rm -rf "$tmpdir" "$backupdir"; return 1; }
    download_file_safe "$REPO_URL/download/chatgpt.txt" \
        "$tmpdir/chatgpt.txt" "chatgpt.txt" || { rm -rf "$tmpdir" "$backupdir"; return 1; }

    # Модули lib/ (cli добавлен в 1.3.3)
    mkdir -p "$tmpdir/lib"
    for _libfile in utils config domains domains-resolve singbox outbound exits kresd warp-keys wg ip-routes diagnostics update cli traffic catalog; do
        download_file_safe "$REPO_URL/lib/${_libfile}.sh" \
            "$tmpdir/lib/${_libfile}.sh" "lib/${_libfile}.sh" || \
            { rm -rf "$tmpdir" "$backupdir"; return 1; }
    done
    download_file_safe "$REPO_URL/lib/outbound-parse.py" \
        "$tmpdir/lib/outbound-parse.py" "lib/outbound-parse.py" || \
        { rm -rf "$tmpdir" "$backupdir"; return 1; }
    download_file_safe "$REPO_URL/lib/config-build.py" \
        "$tmpdir/lib/config-build.py" "lib/config-build.py" || \
        { rm -rf "$tmpdir" "$backupdir"; return 1; }

    # Python API (добавлено в 1.4.0)
    mkdir -p "$tmpdir/py/warper_api"
    for _pyfile in __init__ _result _runner domains ip_ranges catalog exits singbox settings traffic status updates web; do
        download_file_safe "$REPO_URL/py/warper_api/${_pyfile}.py" \
            "$tmpdir/py/warper_api/${_pyfile}.py" \
            "py/warper_api/${_pyfile}.py" || { rm -rf "$tmpdir" "$backupdir"; return 1; }
    done
    download_file_safe "$REPO_URL/py/setup.py" \
        "$tmpdir/py/setup.py" "py/setup.py" || { rm -rf "$tmpdir" "$backupdir"; return 1; }

    # Модули menus/ (web-menu добавлен в 1.3.3, exits-menu — multi-outbound)
    mkdir -p "$tmpdir/menus"
    for _menufile in main settings singbox-menu ip-menu catalog-menu exits-menu web-menu; do
        download_file_safe "$REPO_URL/menus/${_menufile}.sh" \
            "$tmpdir/menus/${_menufile}.sh" "menus/${_menufile}.sh" || \
            { rm -rf "$tmpdir" "$backupdir"; return 1; }
    done

    # ===== Проверка синтаксиса bash =====
    syntax_check_bash_file "$tmpdir/warper.sh" "warper.sh" || \
        { rm -rf "$tmpdir" "$backupdir"; return 1; }
    syntax_check_bash_file "$tmpdir/uninstaller.sh" "uninstaller.sh" || \
        { rm -rf "$tmpdir" "$backupdir"; return 1; }

    # Проверяем синтаксис модулей
    for _libfile in "$tmpdir"/lib/*.sh "$tmpdir"/menus/*.sh; do
        syntax_check_bash_file "$_libfile" "$(basename "$_libfile")" || \
            { rm -rf "$tmpdir" "$backupdir"; return 1; }
    done
    local _pycheck
    for _pycheck in outbound-parse.py config-build.py; do
        if ! python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' \
             "$tmpdir/lib/$_pycheck" 2>/dev/null; then
            echo -e "${RED}Синтаксическая ошибка в ${_pycheck}, обновление отменено.${NC}"
            rm -rf "$tmpdir" "$backupdir"; return 1
        fi
    done

    # ===== Проверка шаблонов =====
    validate_template_marker "$tmpdir/config.json.template" \
        "__WARP_ADDRESS__" "config.json.template" || { rm -rf "$tmpdir" "$backupdir"; return 1; }
    validate_template_marker "$tmpdir/config.json.template" \
        "__SUBNET__" "config.json.template" || { rm -rf "$tmpdir" "$backupdir"; return 1; }
    validate_template_marker "$tmpdir/config-proxy.json.template" \
        "__SUBNET__" "config-proxy.json.template" || { rm -rf "$tmpdir" "$backupdir"; return 1; }
    validate_template_marker "$tmpdir/config-slave-master.json.template" \
        "__SLAVE_SERVER__" "config-slave-master.json.template" || { rm -rf "$tmpdir" "$backupdir"; return 1; }
    validate_template_marker "$tmpdir/config-wg.json.template" \
        "__WG_ENDPOINT_HOST__" "config-wg.json.template" || { rm -rf "$tmpdir" "$backupdir"; return 1; }

    # ===== Проверка unit-файлов =====
    if command -v systemd-analyze >/dev/null 2>&1; then
        systemd-analyze verify "$tmpdir/sing-box.service" >/dev/null 2>&1 || {
            echo -e "${RED}Некорректный unit-файл sing-box.service${NC}"
            rm -rf "$tmpdir" "$backupdir"; return 1
        }
        systemd-analyze verify "$tmpdir/warper-autopatch.service" >/dev/null 2>&1 || {
            echo -e "${RED}Некорректный unit-файл warper-autopatch.service${NC}"
            rm -rf "$tmpdir" "$backupdir"; return 1
        }
    fi

    # ===== Backup текущих файлов =====
    backup_if_exists "$WARPER_DIR/warper.sh"         "$backupdir/warper.sh"
    backup_if_exists "$WARPER_DIR/uninstaller.sh"    "$backupdir/uninstaller.sh"
    backup_if_exists "$WARPER_DIR/version"           "$backupdir/version"
    backup_if_exists "$SINGBOX_TEMPLATE"             "$backupdir/config.json.template"
    backup_if_exists "$SLAVE_TEMPLATE"               "$backupdir/config-slave-master.json.template"
    backup_if_exists "$WG_TEMPLATE"                  "$backupdir/config-wg.json.template"
    backup_if_exists "$PROXY_TEMPLATE"               "$backupdir/config-proxy.json.template"
    backup_if_exists "$DOWNLOAD_DIR/gemini.txt"      "$backupdir/gemini.txt"
    backup_if_exists "$DOWNLOAD_DIR/chatgpt.txt"     "$backupdir/chatgpt.txt"
    for _unit in $WARPER_UNITS; do
        backup_if_exists "/etc/systemd/system/$_unit" "$backupdir/$_unit"
    done
    backup_if_exists "$SINGBOX_CONF"  "$backupdir/config.json"
    backup_if_exists "$MASTER_FILE"   "$backupdir/domains.txt"
    # Backup модулей
    if [ -d "$WARPER_DIR/lib" ]; then
        cp -a "$WARPER_DIR/lib" "$backupdir/lib"
    fi
    if [ -d "$WARPER_DIR/py" ]; then
        cp -a "$WARPER_DIR/py" "$backupdir/py"
    fi
    if [ -d "$WARPER_DIR/menus" ]; then
        cp -a "$WARPER_DIR/menus" "$backupdir/menus"
    fi

    if systemctl is-active --quiet sing-box; then
        had_singbox=true
    fi

    # ===== Установка новых файлов =====

    install -m 755 "$tmpdir/warper.sh" "$WARPER_DIR/warper.sh" || {
        echo -e "${RED}Ошибка установки warper.sh, откат.${NC}"
        rollback_warper_update "$backupdir"; rm -rf "$tmpdir" "$backupdir"; return 1
    }
    install -m 755 "$tmpdir/uninstaller.sh" "$WARPER_DIR/uninstaller.sh" || {
        echo -e "${RED}Ошибка установки uninstaller.sh, откат.${NC}"
        rollback_warper_update "$backupdir"; rm -rf "$tmpdir" "$backupdir"; return 1
    }
    install -m 644 "$tmpdir/version" "$WARPER_DIR/version" || {
        echo -e "${RED}Ошибка установки version, откат.${NC}"
        rollback_warper_update "$backupdir"; rm -rf "$tmpdir" "$backupdir"; return 1
    }
    install -m 644 "$tmpdir/config.json.template" "$SINGBOX_TEMPLATE" || {
        echo -e "${RED}Ошибка установки config.json.template, откат.${NC}"
        rollback_warper_update "$backupdir"; rm -rf "$tmpdir" "$backupdir"; return 1
    }
    install -m 644 "$tmpdir/config-slave-master.json.template" "$SLAVE_TEMPLATE" || {
        echo -e "${RED}Ошибка установки config-slave-master.json.template, откат.${NC}"
        rollback_warper_update "$backupdir"; rm -rf "$tmpdir" "$backupdir"; return 1
    }
    install -m 644 "$tmpdir/config-proxy.json.template" "$PROXY_TEMPLATE" || {
        echo -e "${RED}Ошибка установки config-proxy.json.template, откат.${NC}"
        rollback_warper_update "$backupdir"; rm -rf "$tmpdir" "$backupdir"; return 1
    }
    install -m 644 "$tmpdir/config-wg.json.template" "$WG_TEMPLATE" || {
        echo -e "${RED}Ошибка установки config-wg.json.template, откат.${NC}"
        rollback_warper_update "$backupdir"; rm -rf "$tmpdir" "$backupdir"; return 1
    }
    install -m 644 "$tmpdir/gemini.txt" "$DOWNLOAD_DIR/gemini.txt" || {
        echo -e "${RED}Ошибка установки gemini.txt, откат.${NC}"
        rollback_warper_update "$backupdir"; rm -rf "$tmpdir" "$backupdir"; return 1
    }
    install -m 644 "$tmpdir/chatgpt.txt" "$DOWNLOAD_DIR/chatgpt.txt" || {
        echo -e "${RED}Ошибка установки chatgpt.txt, откат.${NC}"
        rollback_warper_update "$backupdir"; rm -rf "$tmpdir" "$backupdir"; return 1
    }
    for _unit in $WARPER_UNITS; do
        install -m 644 "$tmpdir/$_unit" "/etc/systemd/system/$_unit" || {
            echo -e "${RED}Ошибка установки $_unit, откат.${NC}"
            rollback_warper_update "$backupdir"; rm -rf "$tmpdir" "$backupdir"; return 1
        }
    done

    # Устанавливаем модули lib/ и menus/
    mkdir -p "$WARPER_DIR/lib" "$WARPER_DIR/menus"
    for _libfile in "$tmpdir"/lib/*.sh; do
        install -m 644 "$_libfile" "$WARPER_DIR/lib/$(basename "$_libfile")" || {
            echo -e "${RED}Ошибка установки $(basename "$_libfile"), откат.${NC}"
            rollback_warper_update "$backupdir"
            rm -rf "$tmpdir" "$backupdir"
            return 1
        }
    done
    install -m 755 "$tmpdir/lib/outbound-parse.py" "$WARPER_DIR/lib/outbound-parse.py" || {
        echo -e "${RED}Ошибка установки outbound-parse.py, откат.${NC}"
        rollback_warper_update "$backupdir"; rm -rf "$tmpdir" "$backupdir"; return 1
    }
    install -m 755 "$tmpdir/lib/config-build.py" "$WARPER_DIR/lib/config-build.py" || {
        echo -e "${RED}Ошибка установки config-build.py, откат.${NC}"
        rollback_warper_update "$backupdir"; rm -rf "$tmpdir" "$backupdir"; return 1
    }
    # Python API
    mkdir -p "$WARPER_DIR/py/warper_api"
    for _pyfile in "$tmpdir"/py/warper_api/*.py; do
        install -m 644 "$_pyfile" "$WARPER_DIR/py/warper_api/$(basename "$_pyfile")" || {
            echo -e "${RED}Ошибка установки $(basename "$_pyfile"), откат.${NC}"
            rollback_warper_update "$backupdir"
            rm -rf "$tmpdir" "$backupdir"
            return 1
        }
    done
    install -m 644 "$tmpdir/py/setup.py" "$WARPER_DIR/py/setup.py" || {
        echo -e "${RED}Ошибка установки setup.py, откат.${NC}"
        rollback_warper_update "$backupdir"
        rm -rf "$tmpdir" "$backupdir"
        return 1
    }

    for _menufile in "$tmpdir"/menus/*.sh; do
        install -m 644 "$_menufile" "$WARPER_DIR/menus/$(basename "$_menufile")" || {
            echo -e "${RED}Ошибка установки $(basename "$_menufile"), откат.${NC}"
            rollback_warper_update "$backupdir"
            rm -rf "$tmpdir" "$backupdir"
            return 1
        }
    done

    ln -sf "$WARPER_DIR/warper.sh" /usr/local/bin/warper

    if ! systemctl daemon-reload; then
        echo -e "${RED}Ошибка systemctl daemon-reload, откат.${NC}"
        rollback_warper_update "$backupdir"; rm -rf "$tmpdir" "$backupdir"; return 1
    fi

    systemctl enable warper-autopatch >/dev/null 2>&1 || true
    systemctl enable warper-traffic-snapshot.timer >/dev/null 2>&1 || true
    systemctl start warper-traffic-snapshot.timer >/dev/null 2>&1 || true    

    # ===== Умная пересборка конфига sing-box =====
    # Проверяем, изменились ли шаблоны после обновления.
    # Пересобираем config.json и перезапускаем sing-box ТОЛЬКО если шаблон
    # активного режима реально изменился.

    # Backup-копии шаблонов уже сохранены в $backupdir
    # ($backupdir/config.json.template, ...config-slave-master..., ...config-wg...)

    load_slave_config  # чтобы узнать CURRENT_OUTBOUND_MODE

    local template_for_current_mode=""
    local backup_for_current_mode=""

    case "$CURRENT_OUTBOUND_MODE" in
        warp)
            template_for_current_mode="$SINGBOX_TEMPLATE"
            backup_for_current_mode="$backupdir/config.json.template"
            ;;
        slave)
            template_for_current_mode="$SLAVE_TEMPLATE"
            backup_for_current_mode="$backupdir/config-slave-master.json.template"
            ;;
        wg)
            template_for_current_mode="$WG_TEMPLATE"
            backup_for_current_mode="$backupdir/config-wg.json.template"
            ;;
        vless|hy2|openvpn)
            template_for_current_mode="$PROXY_TEMPLATE"
            backup_for_current_mode="$backupdir/config-proxy.json.template"
            ;;
    esac

    local template_changed="no"
    if [ -n "$template_for_current_mode" ] && [ -f "$template_for_current_mode" ] && \
       [ -f "$backup_for_current_mode" ]; then
        local new_hash old_hash
        new_hash=$(sha256sum "$template_for_current_mode" | awk '{print $1}')
        old_hash=$(sha256sum "$backup_for_current_mode" | awk '{print $1}')
        if [ "$new_hash" != "$old_hash" ]; then
            template_changed="yes"
            echo -e "${CYAN}Шаблон конфига sing-box ($CURRENT_OUTBOUND_MODE) изменился — будет пересборка.${NC}"
        fi
    fi

    # ===== sing-box до версии нового warper.sh =====
    # Обновлятор 1.4.x бинарник не трогал: берём версию из скачанного
    # warper.sh, а не из памяти — иначе новая версия не доедет.
    local new_sb cur_sb sb_bin
    new_sb=$(grep -m1 '^SB_VERSION=' "$WARPER_DIR/warper.sh" | cut -d'"' -f2)
    cur_sb=$(get_singbox_version || echo "")
    if [ -n "$new_sb" ] && [ "$cur_sb" != "$new_sb" ]; then
        echo -e "${CYAN}Обновление sing-box ${cur_sb:-—} → ${new_sb}...${NC}"
        sb_bin=$(command -v sing-box || true)
        if [ -n "$sb_bin" ]; then
            cp -a "$sb_bin" "$backupdir/sing-box.bin"
            echo "$sb_bin" > "$backupdir/sing-box.path"
        fi
        if ! curl -fsSL https://sing-box.app/install.sh | bash -s -- --version "$new_sb" >/dev/null 2>&1 \
            || [ "$(get_singbox_version)" != "$new_sb" ]; then
            echo -e "${RED}Не удалось установить sing-box $new_sb, откат.${NC}"
            rollback_warper_update "$backupdir"
            [ "$had_singbox" = true ] && systemctl restart sing-box >/dev/null 2>&1
            rm -rf "$tmpdir" "$backupdir"; return 1
        fi
        template_changed="yes"
    fi

    # Конфиг, собранный обновлятором 1.4.x на sing-box 1.13, — без dns_mode
    if [ "$template_changed" = "no" ] && jq -e \
        '[.inbounds[] | select(.type == "tun" and .dns_mode == null)] | length > 0' \
        "$SINGBOX_CONF" >/dev/null 2>&1; then
        local probe
        probe=$(mktemp)
        cp "$SINGBOX_CONF" "$probe"
        singbox_tun_compat "$probe"
        cmp -s "$probe" "$SINGBOX_CONF" || template_changed="yes"
        rm -f "$probe"
    fi

    if [ "$template_changed" = "yes" ]; then
        echo -e "${CYAN}Пересборка config.json для режима $CURRENT_OUTBOUND_MODE...${NC}"
        if ! rebuild_config "$SINGBOX_TEMPLATE"; then
            echo -e "${RED}Ошибка пересборки config.json, откат.${NC}"
            rollback_warper_update "$backupdir"
            if [ "$had_singbox" = true ]; then
                systemctl restart sing-box >/dev/null 2>&1 || true
            fi
            rm -rf "$tmpdir" "$backupdir"; return 1
        fi

        if [ "$had_singbox" = true ]; then
            echo -e "${CYAN}Перезапуск sing-box (применение нового конфига)...${NC}"
            systemctl restart sing-box
            if ! ensure_singbox_running; then
                echo -e "${RED}Новая версия sing-box не запустилась, откат.${NC}"
                rollback_warper_update "$backupdir"
                systemctl restart sing-box >/dev/null 2>&1 || true
                rm -rf "$tmpdir" "$backupdir"; return 1
            fi
            echo -e "${GREEN}✓ sing-box перезапущен с новым конфигом${NC}"
        fi
        # Бинарник общий с донором на том же сервере
        if [ -f "$backupdir/sing-box.bin" ] && systemctl is-active --quiet sing-box-slave 2>/dev/null; then
            systemctl restart sing-box-slave >/dev/null 2>&1 || true
        fi
    else
        echo -e "${GREEN}✓ Шаблоны конфига не изменились — пересборка не требуется${NC}"
    fi

    systemctl restart kresd@1 >/dev/null 2>&1 || true

    # ===== Обновление доменов и маршрутов =====
    rebuild_master_file
    update_list_blocks

    if is_warper_active; then
        patch_kresd >/dev/null 2>&1 || {
            echo -e "${YELLOW}Предупреждение: патч DNS не удалось переприменить.${NC}"
        }
    else
        sync_domains >/dev/null 2>&1 || true
    fi

    migrate_fakeip_pool
    if fakeip_cache_stale && is_warper_active; then
        reset_fakeip_cache
        ensure_singbox_running >/dev/null 2>&1 || true
    fi

    # Пересинхронизируем IP-маршруты уже новым экземпляром warper
    if is_warper_active; then
        echo -e "${CYAN}Синхронизация IP-маршрутов...${NC}"
        /usr/local/bin/warper ipsync >/dev/null 2>&1 || \
            echo -e "${YELLOW}Предупреждение: синхронизация маршрутов не завершилась.${NC}"
    fi

    # Таймер resync и хук в custom-doall.sh появились в 1.5.0
    systemctl enable --now warper-resync.timer >/dev/null 2>&1 || true
    ensure_az_doall_hook

    rm -rf "$tmpdir" "$backupdir"

    update_incomplete || cat "$WARPER_DIR/version" > "$WARPER_DIR/.update-complete" 2>/dev/null
    echo -e "${GREEN}Утилита и списки успешно обновлены!${NC}"

    # ===== Обновление веб-панели если она установлена =====
    if [ -d "/root/warper/web" ] && [ -f "/root/warper/web/app.py" ]; then
        echo ""
        echo -e "${CYAN}=== Обновление веб-панели ===${NC}"
        if cli_web_update; then
            echo -e "${GREEN}Веб-панель обновлена.${NC}"
        else
            echo -e "${YELLOW}⚠ Обновление веб-панели завершилось с ошибкой.${NC}"
            echo -e "${YELLOW}  Веб-панель может работать некорректно — проверьте логи.${NC}"
        fi
    fi

    echo ""

    # Если запущено из CLI (warper update) или из веб-панели - просто выходим.
    # Если запущено из интерактивного TUI меню - перезапускаем warper чтобы
    # подхватить обновлённые модули.
    if [ -t 0 ] && [ -t 1 ]; then
        # Интерактивный режим (TTY доступен) - спрашиваем и перезапускаем
        echo ""
        read -r -e -p "Нажмите Enter для перезапуска WARPER..."
        exec /usr/local/bin/warper
    else
        # Не-интерактивный режим (CLI, веб-панель, скрипт) - просто выходим
        return 0
    fi
}
