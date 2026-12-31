#!/bin/bash

set -uo pipefail

REPO_URL="https://raw.githubusercontent.com/Liafanx/AZ-WARP/main"
SB_VERSION="1.14.12"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

echo -e "${CYAN}================================================${NC}"
echo -e " 🚀 Установка интеграции AntiZapret + WARP"
echo -e "${CYAN}================================================${NC}"

if [ "$EUID" -ne 0 ]; then
  echo -e "${RED}Пожалуйста, запустите скрипт от имени root.${NC}"
  exit 1
fi

download_file() {
    local url="$1" dest="$2" desc="$3"
    echo -e " - ${CYAN}Загрузка ${desc}...${NC}"
    if ! curl -sfSL --retry 4 --retry-delay 3 --connect-timeout 15 \
        -o "$dest" "${url}?t=$(date +%s)"; then
        echo -e " - ${RED}Ошибка загрузки: ${desc}${NC}"
        echo -e " - ${RED}URL: ${url}${NC}"
        return 1
    fi
    if [ ! -s "$dest" ]; then
        echo -e " - ${RED}Загруженный файл пуст: ${desc}${NC}"
        return 1
    fi
    return 0
}

validate_subnet() {
    local subnet="$1"
    if [[ ! "$subnet" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.0/([0-9]{1,2})$ ]]; then
        return 1
    fi
    local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" mask="${BASH_REMATCH[4]}"
    if (( o1 > 255 || o2 > 255 || o3 > 255 || mask < 1 || mask > 32 )); then
        return 1
    fi
    return 0
}

calculate_tun_ip() {
    local subnet="$1"
    local base="${subnet%.*}"
    local mask="${subnet##*/}"
    echo "${base}.1/${mask}"
}

detect_arch() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64)  echo "amd64" ;;
        aarch64) echo "arm64" ;;
        armv7l)  echo "armv7" ;;
        *)
            echo -e "${RED}Неподдерживаемая архитектура процессора: $arch${NC}" >&2
            echo -e "${YELLOW}Поддерживаются: x86_64, aarch64, armv7l${NC}" >&2
            exit 1
            ;;
    esac
}

check_os() {
    if [ ! -f /etc/os-release ]; then
        echo -e "${RED}Не удалось определить операционную систему.${NC}"
        exit 1
    fi
    # shellcheck disable=SC1091
    source /etc/os-release
    local supported=false
    case "$ID" in
        ubuntu)
            if [[ "$VERSION_ID" == "22.04" || "$VERSION_ID" == "24.04" || "$VERSION_ID" == "26.04" ]]; then
                supported=true
            fi
            ;;
        debian)
            if [[ "$VERSION_ID" == "12" || "$VERSION_ID" == "13" ]]; then
                supported=true
            fi
            ;;
    esac
    if [ "$supported" = false ]; then
        echo -e "${RED}Неподдерживаемая ОС: $PRETTY_NAME${NC}"
        echo -e "${YELLOW}Поддерживаются: Ubuntu 22.04/24.04/26.04, Debian 12/13${NC}"
        exit 1
    fi
    echo -e " - ${GREEN}ОС: $PRETTY_NAME — поддерживается.${NC}"
}

check_dependencies() {
    local deps=("curl" "wget" "awk" "iptables" "nano" "grep" "sed" "jq" "python3")
    local missing=()
    for cmd in "${deps[@]}"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done
    if [ ${#missing[@]} -gt 0 ]; then
        echo -e " - ${CYAN}Установка недостающих пакетов: ${missing[*]}...${NC}"
        apt-get update -qq >/dev/null 2>&1
        apt-get install -y -qq "${missing[@]}" >/dev/null 2>&1
    fi
    echo -e " - ${GREEN}Все зависимости установлены.${NC}"
}

check_antizapret() {
    if [ ! -x /root/antizapret/doall.sh ] || [ ! -f /root/antizapret/config/include-ips.txt ]; then
        echo -e "${RED}AntiZapret не найден или установлен не по ожидаемому пути /root/antizapret.${NC}"
        echo -e "${YELLOW}Убедитесь, что основной проект AntiZapret VPN уже установлен перед запуском этого скрипта.${NC}"
        exit 1
    fi
    echo -e " - ${GREEN}AntiZapret найден.${NC}"
}

has_list_block() {
    local list_name="$1"
    local file="$2"
    [ -f "$file" ] && grep -qxF "# --- ${list_name^^} ---" "$file" 2>/dev/null
}

normalize_include_ips() {
    local file="$1"
    local tmp
    [ -f "$file" ] || return 0
    tmp=$(mktemp)
    awk 'NF && !seen[$0]++' "$file" > "$tmp" && mv "$tmp" "$file"
}

_ipv4_to_int() {
    local IFS=.
    local -a o
    read -r -a o <<< "$1"
    [ "${#o[@]}" -eq 4 ] || return 1
    local p
    for p in "${o[@]}"; do
        [[ "$p" =~ ^[0-9]{1,3}$ ]] || return 1
        (( 10#$p <= 255 )) || return 1
    done
    echo $(( (10#${o[0]} << 24) + (10#${o[1]} << 16) + (10#${o[2]} << 8) + 10#${o[3]} ))
}

cidr_overlaps() {
    local a="$1" b="$2"
    [[ "$a" == */* && "$b" == */* ]] || return 1
    local ip1="${a%/*}" m1="${a#*/}" ip2="${b%/*}" m2="${b#*/}"
    [[ "$m1" =~ ^[0-9]+$ && "$m2" =~ ^[0-9]+$ ]] || return 1
    (( m1 >= 0 && m1 <= 32 && m2 >= 0 && m2 <= 32 )) || return 1
    local n1 n2 min_m shift
    n1=$(_ipv4_to_int "$ip1") || return 1
    n2=$(_ipv4_to_int "$ip2") || return 1
    min_m=$(( m1 < m2 ? m1 : m2 ))
    if (( min_m == 0 )); then return 0; fi
    shift=$(( 32 - min_m ))
    (( (n1 >> shift) == (n2 >> shift) ))
}

subnet_conflicts() {
    local subnet="$1"
    local line iface route_net

    local az_setup="/root/antizapret/setup"
    if [ -f "$az_setup" ]; then
        local alt_c cust_c c_pref alt_f cust_f f_pref
        alt_c=$(grep -E '^ALTERNATIVE_CLIENT_IP=' "$az_setup" 2>/dev/null | tail -n1 | cut -d'=' -f2 | tr -d '"'\''[:space:]')
        cust_c=$(grep -E '^CLIENT_IP=' "$az_setup" 2>/dev/null | tail -n1 | cut -d'=' -f2 | tr -d '"'\''[:space:]')
        if [ "$alt_c" = "y" ]; then
            c_pref="${cust_c:-172}"
        else
            c_pref="10"
        fi
        alt_f=$(grep -E '^ALTERNATIVE_FAKE_IP=' "$az_setup" 2>/dev/null | tail -n1 | cut -d'=' -f2 | tr -d '"'\''[:space:]')
        cust_f=$(grep -E '^FAKE_IP=' "$az_setup" 2>/dev/null | tail -n1 | cut -d'=' -f2 | tr -d '"'\''[:space:]')
        if [ "$alt_f" = "n" ]; then
            f_pref="${c_pref}.30"
        else
            f_pref="${cust_f:-198.18}"
        fi
        cidr_overlaps "$subnet" "${c_pref}.28.0.0/15" && return 0
        cidr_overlaps "$subnet" "${f_pref}.0.0/15" && return 0
    fi

    while IFS= read -r line; do
        iface=$(echo "$line" | awk '{print $2}')
        route_net=$(echo "$line" | awk '{print $4}')
        [ "$route_net" = "$subnet" ] || continue
        [ "$iface" = "singbox-tun" ] && continue
        return 0
    done < <(ip -o -4 addr show 2>/dev/null)

    while IFS= read -r line; do
        route_net=$(echo "$line" | awk '{print $1}')
        [ "$route_net" = "$subnet" ] || continue
        grep -q "dev singbox-tun" <<< "$line" && continue
        return 0
    done < <(ip route 2>/dev/null)

    if command -v docker >/dev/null 2>&1; then
        local -a ids
        local nets
        mapfile -t ids < <(docker network ls -q 2>/dev/null)
        if [ ${#ids[@]} -gt 0 ]; then
            nets=$(docker network inspect "${ids[@]}" 2>/dev/null || true)
            grep -qF "\"Subnet\": \"$subnet\"" <<< "$nets" && return 0
        fi
    fi

    return 1
}

validate_singbox_config() {
    if ! command -v sing-box >/dev/null 2>&1; then
        echo -e "${RED}sing-box не найден для проверки конфигурации.${NC}"
        return 1
    fi
    if ! sing-box check -c "$SINGBOX_CONF" >/dev/null 2>&1; then
        echo -e "${RED}Ошибка: сгенерирован некорректный config.json для sing-box.${NC}"
        return 1
    fi
    return 0
}

ensure_singbox_running() {
    if ! systemctl is-active --quiet sing-box; then
        echo -e "${RED}Ошибка: служба sing-box не запустилась.${NC}"
        echo -e "${YELLOW}Последние логи:${NC}"
        journalctl -u sing-box -n 30 --no-pager 2>/dev/null || true
        return 1
    fi
    return 0
}

ensure_iptables_rule() {
    local chain="$1" iface_flag="$2" iface_name="$3"
    iptables -C "$chain" "$iface_flag" "$iface_name" -j ACCEPT 2>/dev/null || \
        iptables -I "$chain" "$iface_flag" "$iface_name" -j ACCEPT
}

# Системный WARP-конфиг AntiZapret. Актуальные версии поднимают
# warp-vpn/warp-antizapret, старые — единый warp. Порядок = приоритет.
WARP_SYSTEM_CANDIDATES="/etc/wireguard/warp-vpn.conf /etc/wireguard/warp-antizapret.conf /etc/wireguard/warp.conf"
CF_WARP_PUBKEY='bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo='

# Печатает первый существующий системный WARP-конфиг Cloudflare.
resolve_warp_system_conf() {
    local candidate
    for candidate in $WARP_SYSTEM_CANDIDATES; do
        if [ -f "$candidate" ] && grep -q "$CF_WARP_PUBKEY" "$candidate" 2>/dev/null; then
            echo "$candidate"
            return 0
        fi
    done
    return 1
}

# Функция поиска существующих WARP-ключей
find_existing_warp_keys() {
    local address="" private_key=""

    local sys_conf=""
    if sys_conf=$(resolve_warp_system_conf); then
        private_key=$(grep -m 1 '^PrivateKey' "$sys_conf" | awk -F'= ' '{print $2}' | tr -d ' \r\n')
        address=$(grep -m 1 '^Address' "$sys_conf" | awk -F'= ' '{print $2}' | tr -d ' \r\n')
        if [ -n "$private_key" ]; then
            [ -z "$address" ] && address="172.16.0.2/32"
            [[ ! "$address" =~ / ]] && address="${address}/32"
            echo "$address"
            echo "$private_key"
            echo "$sys_conf"
            return 0
        fi
    fi

    if [ -f "$WGCF_DIR/wgcf-profile.conf" ] && grep -q 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=' "$WGCF_DIR/wgcf-profile.conf" 2>/dev/null; then
        address=$(grep -m 1 '^Address = ' "$WGCF_DIR/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
        private_key=$(grep -m 1 '^PrivateKey = ' "$WGCF_DIR/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
        if [ -n "$private_key" ] && [ -n "$address" ]; then
            echo "$address"
            echo "$private_key"
            echo "$WGCF_DIR/wgcf-profile.conf"
            return 0
        fi
    fi

    if [ -f "/root/wgcf-profile.conf" ] && grep -q 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=' "/root/wgcf-profile.conf" 2>/dev/null; then
        address=$(grep -m 1 '^Address = ' "/root/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
        private_key=$(grep -m 1 '^PrivateKey = ' "/root/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
        if [ -n "$private_key" ] && [ -n "$address" ]; then
            echo "$address"
            echo "$private_key"
            echo "/root/wgcf-profile.conf"
            return 0
        fi
    fi

    return 1
}

echo -e "\n${YELLOW}[0/8] Предварительные проверки...${NC}"
check_os
SYSTEM_ARCH=$(detect_arch)
echo -e " - ${GREEN}Архитектура: ${SYSTEM_ARCH}${NC}"
check_dependencies
check_antizapret

WARPER_DIR="/root/warper"
DOWNLOAD_DIR="$WARPER_DIR/download"
WGCF_DIR="$WARPER_DIR/wgcf"
MASTER_FILE="$WARPER_DIR/domains.txt"
CONF_FILE="$WARPER_DIR/warper.conf"
SINGBOX_CONF="/etc/sing-box/config.json"
SINGBOX_TEMPLATE="$WARPER_DIR/config.json.template"

mkdir -p "$WARPER_DIR" "$DOWNLOAD_DIR" "$WGCF_DIR"

# Создаём файл domains.txt только если его нет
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

ADD_GEMINI="n"
ADD_CHATGPT="n"
SUBNET="10.224.0.0/16"
TUN_IP="10.224.0.1/16"

echo -e "\n${YELLOW}⚙️  Настройка маршрутизации доменов${NC}"

if has_list_block "gemini" "$MASTER_FILE"; then
    echo -e "${GREEN}✔ Домены Gemini уже присутствуют в списке. Пропускаем.${NC}"
else
    while true; do
        read -r -p "Добавить Gemini в список доменов для WARPER? (Y/n): " prompt_gemini < /dev/tty
        if [[ -z "$prompt_gemini" || "$prompt_gemini" =~ ^[Yy]$ ]]; then
            ADD_GEMINI="y"
            break
        elif [[ "$prompt_gemini" =~ ^[Nn]$ ]]; then
            ADD_GEMINI="n"
            break
        else
            echo -e "${RED}Ошибка: Пожалуйста, введите Y (да) или n (нет).${NC}"
        fi
    done
fi

if has_list_block "chatgpt" "$MASTER_FILE"; then
    echo -e "${GREEN}✔ Домены ChatGPT уже присутствуют в списке. Пропускаем.${NC}"
else
    while true; do
        read -r -p "Добавить ChatGPT в список доменов для WARPER? (Y/n): " prompt_chatgpt < /dev/tty
        if [[ -z "$prompt_chatgpt" || "$prompt_chatgpt" =~ ^[Yy]$ ]]; then
            ADD_CHATGPT="y"
            break
        elif [[ "$prompt_chatgpt" =~ ^[Nn]$ ]]; then
            ADD_CHATGPT="n"
            break
        else
            echo -e "${RED}Ошибка: Пожалуйста, введите Y (да) или n (нет).${NC}"
        fi
    done
fi

echo -e "\n${YELLOW}⚙️  Настройка сети${NC}"
while true; do
    read -r -p "Использовать фейковую подсеть $SUBNET (рекомендуется)? [Y/n]: " prompt_subnet < /dev/tty
    if [[ -z "$prompt_subnet" || "$prompt_subnet" =~ ^[Yy]$ ]]; then
        break
    elif [[ "$prompt_subnet" =~ ^[Nn]$ ]]; then
        while true; do
            read -r -p "Введите новую подсеть (например 10.10.0.0/16): " custom_subnet < /dev/tty
            if validate_subnet "$custom_subnet"; then
                if subnet_conflicts "$custom_subnet"; then
                    echo -e "${YELLOW}Предупреждение: подсеть $custom_subnet уже может использоваться локально или Docker.${NC}"
                    read -r -p "Использовать её всё равно? [y/N]: " force_subnet < /dev/tty
                    if [[ ! "$force_subnet" =~ ^[Yy]$ ]]; then
                        continue
                    fi
                fi
                SUBNET="$custom_subnet"
                TUN_IP=$(calculate_tun_ip "$SUBNET")
                break 2
            else
                echo -e "${RED}Некорректная подсеть! Ожидается формат X.X.X.0/XX с валидными октетами (0-255) и маской (1-32).${NC}"
            fi
        done
    else
        echo -e "${RED}Ошибка: Пожалуйста, введите Y (да) или n (нет).${NC}"
    fi
done

# ===== Проверка и расчет MTU =====
detect_physical_mtu() {
    local iface
    iface=$(ip route show 2>/dev/null | grep '^default' | awk '{print $5}' | head -n1)
    if [ -z "$iface" ]; then
        iface=$(ip -o link show | awk -F': ' '{print $2}' | grep -Ev 'lo|tun|tap|wg|singbox|docker|veth|br-' | head -n1)
    fi
    if [ -n "$iface" ] && [ -f "/sys/class/net/$iface/mtu" ]; then
        cat "/sys/class/net/$iface/mtu"
    else
        echo "1500"
    fi
}

PHYS_MTU=$(detect_physical_mtu)
REC_MTU=$((PHYS_MTU - 80))
if (( REC_MTU < 1280 )); then
    REC_MTU=1280
fi

echo -e "\n${YELLOW}⚙️  Настройка MTU для туннеля sing-box${NC}"
echo -e " - Обнаружен MTU физического интерфейса: ${GREEN}$PHYS_MTU${NC}"
echo -e " - Рекомендуемый MTU для туннеля: ${GREEN}$REC_MTU${NC} (с учетом WireGuard оверхеда)"

CHOSEN_MTU="$REC_MTU"
while true; do
    read -r -p "Использовать рекомендуемый MTU $REC_MTU? [Y/n] (или введите вручную от 1280 до 1500): " prompt_mtu < /dev/tty
    if [[ -z "$prompt_mtu" || "$prompt_mtu" =~ ^[Yy]$ ]]; then
        CHOSEN_MTU="$REC_MTU"
        break
    elif [[ "$prompt_mtu" =~ ^[0-9]+$ ]]; then
        if (( prompt_mtu >= 1280 && prompt_mtu <= 1500 )); then
            CHOSEN_MTU="$prompt_mtu"
            break
        else
            echo -e "${RED}Ошибка: MTU должен быть в диапазоне от 1280 до 1500.${NC}"
        fi
    elif [[ "$prompt_mtu" =~ ^[Nn]$ ]]; then
        while true; do
            read -r -p "Введите MTU (1280-1500): " custom_mtu < /dev/tty
            if [[ "$custom_mtu" =~ ^[0-9]+$ ]] && (( custom_mtu >= 1280 && custom_mtu <= 1500 )); then
                CHOSEN_MTU="$custom_mtu"
                break 2
            else
                echo -e "${RED}Некорректный MTU! Введите число от 1280 до 1500.${NC}"
            fi
        done
    else
        echo -e "${RED}Ошибка: Пожалуйста, выберите Y, n или введите число.${NC}"
    fi
done

{
    echo "SUBNET=$SUBNET"
    echo "TUN_IP=$TUN_IP"
    echo "IP_ROUTE_MODE=antizapret"
    echo "IP_EXPORT_TO_ANTIZAPRET=y"
    echo "FULLVPN_WARP_RESOLVE=n"
} > "$CONF_FILE"
chmod 600 "$CONF_FILE"
echo -e "${GREEN}✔ Подсеть $SUBNET установлена.${NC}"
echo -e "${GREEN}✔ Выбран MTU $CHOSEN_MTU.${NC}"

# ===== Выбор режима работы =====

# Разборщик ссылок и .ovpn нужен режимам Slave (ссылка), VLESS, Hysteria2, OpenVPN
mkdir -p "$WARPER_DIR/lib"
download_file "$REPO_URL/lib/outbound-parse.py" "$WARPER_DIR/lib/outbound-parse.py" \
    "разборщик ссылок" || exit 1
chmod 755 "$WARPER_DIR/lib/outbound-parse.py"

# Разбирает ссылку или .ovpn; предупреждения печатает, JSON — в stdout
parse_outbound() {
    local out
    out=$(python3 "$WARPER_DIR/lib/outbound-parse.py" "$@") || return 1
    jq -r '.warnings[]?' <<< "$out" | while IFS= read -r w; do
        [ -n "$w" ] && echo -e "${YELLOW}Предупреждение: $w${NC}" >&2
    done
    printf '%s\n' "$out"
}

MODE_CONFIGURED=false
while [ "$MODE_CONFIGURED" = false ]; do

INSTALL_MODE=""
SLAVE_SERVER_INSTALL=""
SLAVE_PORT_INSTALL="8444"
SLAVE_PASSWORD_INSTALL=""

WG_INSTALL_ADDRESS=""
WG_INSTALL_PRIVATE_KEY=""
WG_INSTALL_PUBLIC_KEY=""
WG_INSTALL_PRESHARED_KEY=""
WG_INSTALL_ENDPOINT_HOST=""
WG_INSTALL_ENDPOINT_PORT=""
WG_INSTALL_KEEPALIVE="15"
WG_INSTALL_MTU=""
WG_INSTALL_DNS=""
WG_INSTALL_CONF_FILE=""

echo -e "\n${YELLOW}⚙️  Выбор режима маршрутизации${NC}"
echo -e ""
echo -e " ${GREEN}1.${NC} WARP  — трафик доменов через Cloudflare WARP"
echo -e "    ${CYAN}(стандартный режим, требуются WARP-ключи)${NC}"
echo -e ""
echo -e " ${GREEN}2.${NC} Slave — трафик через свой донор-сервер (warperslave)"
echo -e "    ${CYAN}(ссылка ss:// / vless:// / hy2:// из команды warperslave link)${NC}"
echo -e ""
echo -e " ${GREEN}3.${NC} WG    — трафик через WireGuard-соединение"
echo -e "    ${CYAN}(нужен .conf файл от WireGuard-сервера, в папке /root/)${NC}"
echo -e ""
echo -e " ${GREEN}4.${NC} VLESS — VLESS / VLESS+Reality по ссылке vless://"
echo -e " ${GREEN}5.${NC} Hysteria2 — по ссылке hy2://"
echo -e "    ${CYAN}(сторонний сервер; для своего донора выберите 2)${NC}"
echo -e ""
echo -e " ${GREEN}6.${NC} OpenVPN — по файлу .ovpn"

while true; do
    read -r -p "Выбор [1-6] (по умолчанию 1): " install_mode_choice < /dev/tty
    if [[ -z "$install_mode_choice" || "$install_mode_choice" == "1" ]]; then
        INSTALL_MODE="warp"
        break
    elif [[ "$install_mode_choice" == "2" ]]; then
        INSTALL_MODE="slave"
        break
    elif [[ "$install_mode_choice" == "3" ]]; then
        INSTALL_MODE="wg"
        break
    elif [[ "$install_mode_choice" == "4" ]]; then
        INSTALL_MODE="vless"
        break
    elif [[ "$install_mode_choice" == "5" ]]; then
        INSTALL_MODE="hy2"
        break
    elif [[ "$install_mode_choice" == "6" ]]; then
        INSTALL_MODE="openvpn"
        break
    else
        echo -e "${RED}Введите число от 1 до 6.${NC}"
    fi
done

# Донор отдаёт ссылку командой warperslave link. VLESS и Hysteria2 дальше
# настраиваются как режимы 4/5, Shadowsocks — как Slave.
proxy_link=""
slave_input=""
if [ "$INSTALL_MODE" = "slave" ]; then
    echo -e "\n${CYAN}Подключение к донор-серверу${NC}"
    echo -e "На доноре выполните ${GREEN}warperslave link${NC} и вставьте ссылку."
    echo -e "${CYAN}Для старого донора без ссылки введите его IP или домен.${NC}"
    read -r -p "Ссылка или адрес донора (Enter — назад): " slave_input < /dev/tty
    # Можно вставить и всю строку «warper mode … '<ссылка>'»
    url_re="((ss|vless|hy2|hysteria2)://[^\"' ]+)"
    if [[ "$slave_input" =~ $url_re ]]; then
        slave_input="${BASH_REMATCH[1]}"
    else
        slave_input="${slave_input//[$'\t\r\n ']/}"
    fi
    case "$slave_input" in
        "")                    continue ;;
        vless://*)             INSTALL_MODE="vless"; proxy_link="$slave_input" ;;
        hy2://*|hysteria2://*) INSTALL_MODE="hy2";   proxy_link="$slave_input" ;;
    esac
fi

if [ "$INSTALL_MODE" = "slave" ]; then
    if [[ "$slave_input" == ss://* ]]; then
        if ! parsed=$(parse_outbound ss "$slave_input"); then
            echo -e "${RED}Не удалось разобрать ссылку, попробуйте ещё раз.${NC}"
            continue
        fi
        SLAVE_SERVER_INSTALL=$(jq -r '.server' <<< "$parsed")
        SLAVE_PORT_INSTALL=$(jq -r '.port' <<< "$parsed")
        SLAVE_PASSWORD_INSTALL=$(jq -r '.password' <<< "$parsed")
    else
        if [[ ! "$slave_input" =~ ^[0-9a-zA-Z._:-]+$ ]]; then
            echo -e "${RED}Ожидается ссылка ss:// / vless:// / hy2:// или IP/домен донора.${NC}"
            continue
        fi
        SLAVE_SERVER_INSTALL="$slave_input"
        read -r -p "Порт [по умолчанию 8444]: " SLAVE_PORT_INSTALL < /dev/tty
        [ -z "$SLAVE_PORT_INSTALL" ] && SLAVE_PORT_INSTALL="8444"
        while true; do
            read -r -p "Ключ Shadowsocks (на доноре: warperslave showkey): " SLAVE_PASSWORD_INSTALL < /dev/tty
            [ -n "$SLAVE_PASSWORD_INSTALL" ] && break
            echo -e "${RED}Ключ не может быть пустым!${NC}"
        done
    fi

    echo -e " - ${GREEN}Режим: Slave, Shadowsocks ($SLAVE_SERVER_INSTALL:$SLAVE_PORT_INSTALL)${NC}"
    MODE_CONFIGURED=true

elif [ "$INSTALL_MODE" = "wg" ]; then
    echo -e "\n${CYAN}Настройка WireGuard-соединения${NC}"

    _is_valid_wg_conf() {
        local file="$1"
        [ -f "$file" ] || return 1
        grep -q '^\[Peer\]' "$file" || return 1
        grep -q '^Endpoint' "$file" || return 1
        grep -q '^PublicKey' "$file" || return 1
        grep -q 'engage.cloudflareclient.com' "$file" 2>/dev/null && return 1
        grep -q '162.159.192.1' "$file" 2>/dev/null && return 1
        grep -q '162.159.193.1' "$file" 2>/dev/null && return 1
        grep -q 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=' "$file" 2>/dev/null && return 1
        return 0
    }

    # Устойчиво к отсутствию пробелов вокруг "=" и к inline-комментариям
    _wg_conf_value_install() {
        local file="$1" key="$2"
        grep -m 1 -E "^[[:space:]]*${key}[[:space:]]*=" "$file" 2>/dev/null \
            | sed -E "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//; s/[[:space:]]+#.*$//; s/[[:space:]]+$//" \
            | tr -d '\r'
    }

    _parse_wg_conf_install() {
        local file="$1"
        WG_INSTALL_CONF_FILE="$file"
        WG_INSTALL_PRIVATE_KEY=$(_wg_conf_value_install "$file" "PrivateKey")
        WG_INSTALL_ADDRESS=$(_wg_conf_value_install "$file" "Address")
        WG_INSTALL_ADDRESS=$(echo "${WG_INSTALL_ADDRESS%%,*}" | tr -d '[:space:]')
        WG_INSTALL_PUBLIC_KEY=$(_wg_conf_value_install "$file" "PublicKey")
        WG_INSTALL_PRESHARED_KEY=$(_wg_conf_value_install "$file" "PresharedKey")
        WG_INSTALL_MTU=$(_wg_conf_value_install "$file" "MTU")
        WG_INSTALL_DNS=$(_wg_conf_value_install "$file" "DNS")
        WG_INSTALL_DNS=$(echo "${WG_INSTALL_DNS%%,*}" | tr -d '[:space:]')
        local ep
        ep=$(_wg_conf_value_install "$file" "Endpoint" | tr -d '[:space:]')
        if [[ "$ep" =~ ^\[(.+)\]:([0-9]+)$ ]]; then
            WG_INSTALL_ENDPOINT_HOST="${BASH_REMATCH[1]}"
            WG_INSTALL_ENDPOINT_PORT="${BASH_REMATCH[2]}"
        else
            WG_INSTALL_ENDPOINT_HOST="${ep%:*}"
            WG_INSTALL_ENDPOINT_PORT="${ep##*:}"
        fi
        local ka
        ka=$(_wg_conf_value_install "$file" "PersistentKeepalive")
        WG_INSTALL_KEEPALIVE="${ka:-15}"

        local missing=()
        [ -z "$WG_INSTALL_ADDRESS" ]       && missing+=("Address")
        [ -z "$WG_INSTALL_PRIVATE_KEY" ]   && missing+=("PrivateKey")
        [ -z "$WG_INSTALL_PUBLIC_KEY" ]    && missing+=("PublicKey")
        [ -z "$WG_INSTALL_ENDPOINT_HOST" ] && missing+=("Endpoint")

        if [ ${#missing[@]} -gt 0 ]; then
            echo -e "${RED}В файле отсутствуют обязательные параметры: ${missing[*]}${NC}"
            return 1
        fi
        return 0
    }

    WG_SELECTED=false
    while [ "$WG_SELECTED" = false ]; do
        echo -e "\n${CYAN}Поиск WireGuard-конфигов в /root/ и /root/warper/...${NC}"
        wg_files=()
        wg_f=""
        for wg_dir in /root /root/warper; do
            if [ -d "$wg_dir" ]; then
                while IFS= read -r -d '' wg_f; do
                    if _is_valid_wg_conf "$wg_f"; then
                        wg_files+=("$wg_f")
                    fi
                done < <(find "$wg_dir" -maxdepth 1 -name '*.conf' -print0 2>/dev/null)
            fi
        done

        if [ ${#wg_files[@]} -gt 0 ]; then
            echo -e "${GREEN}Найдено конфигов: ${#wg_files[@]}${NC}"
            wi=1
            for wf in "${wg_files[@]}"; do
                wep=""
                wep=$(grep -m 1 '^Endpoint' "$wf" 2>/dev/null | awk -F'= ' '{print $2}' | tr -d ' \r\n')
                echo -e " ${GREEN}${wi}.${NC} ${YELLOW}${wf}${NC} (${CYAN}${wep}${NC})"
                ((wi++))
            done
            echo -e ""
            echo -e " ${CYAN}M.${NC} Ввести данные вручную"
            echo -e " ${CYAN}R.${NC} Обновить список"
            echo -e " ${CYAN}B.${NC} Вернуться к выбору режима"

            read -r -p "Выбор: " wg_choice < /dev/tty
            case "$wg_choice" in
                [0-9]*)
                    if (( wg_choice >= 1 && wg_choice <= ${#wg_files[@]} )); then
                        if _parse_wg_conf_install "${wg_files[$((wg_choice-1))]}"; then
                            WG_SELECTED=true
                            echo -e "${GREEN}Выбран: ${wg_files[$((wg_choice-1))]}${NC}"
                        else
                            echo -e "${YELLOW}Выберите другой файл или введите данные вручную.${NC}"
                        fi
                    else
                        echo -e "${RED}Неверный номер.${NC}"
                    fi
                    ;;
                m|M)
                    echo -e "\n${CYAN}Ввод данных WG вручную${NC}"
                    while true; do
                        read -r -p "Endpoint (IP:порт): " ep_in < /dev/tty
                        if [[ "$ep_in" =~ ^[0-9a-zA-Z._-]+:[0-9]+$ ]]; then
                            WG_INSTALL_ENDPOINT_HOST="${ep_in%:*}"
                            WG_INSTALL_ENDPOINT_PORT="${ep_in##*:}"
                            break
                        fi
                        echo -e "${RED}Формат: IP:порт${NC}"
                    done
                    while true; do
                        read -r -p "Address (например 172.28.8.3/32): " WG_INSTALL_ADDRESS < /dev/tty
                        [ -n "$WG_INSTALL_ADDRESS" ] && break
                        echo -e "${RED}Address обязателен!${NC}"
                    done
                    while true; do
                        read -r -p "PrivateKey: " WG_INSTALL_PRIVATE_KEY < /dev/tty
                        [ -n "$WG_INSTALL_PRIVATE_KEY" ] && break
                        echo -e "${RED}PrivateKey обязателен!${NC}"
                    done
                    while true; do
                        read -r -p "PublicKey: " WG_INSTALL_PUBLIC_KEY < /dev/tty
                        [ -n "$WG_INSTALL_PUBLIC_KEY" ] && break
                        echo -e "${RED}PublicKey обязателен!${NC}"
                    done
                    read -r -p "PresharedKey (Enter — нет): " WG_INSTALL_PRESHARED_KEY < /dev/tty
                    read -r -p "PersistentKeepalive [15]: " WG_INSTALL_KEEPALIVE < /dev/tty
                    WG_INSTALL_KEEPALIVE="${WG_INSTALL_KEEPALIVE:-15}"
                    WG_INSTALL_CONF_FILE="manual"
                    WG_SELECTED=true
                    ;;
                r|R)
                    continue
                    ;;
                b|B)
                    echo -e "${YELLOW}Возврат к выбору режима.${NC}"
                    break
                    ;;
                *)
                    echo -e "${RED}Неверный выбор.${NC}"
                    ;;
            esac

        else
            echo -e "${YELLOW}WireGuard-конфиги не найдены.${NC}"
            echo -e ""
            echo -e " ${GREEN}1.${NC} Ввести данные вручную"
            echo -e " ${CYAN}2.${NC} Положите .conf в /root/ и нажмите 2 для обновления"
            echo -e " ${CYAN}0.${NC} Выбрать другой режим"

            read -r -p "Выбор: " wg_choice < /dev/tty
            case "$wg_choice" in
                1)
                    echo -e "\n${CYAN}Ввод данных WG вручную${NC}"
                    while true; do
                        read -r -p "Endpoint (IP:порт): " ep_in < /dev/tty
                        if [[ "$ep_in" =~ ^[0-9a-zA-Z._-]+:[0-9]+$ ]]; then
                            WG_INSTALL_ENDPOINT_HOST="${ep_in%:*}"
                            WG_INSTALL_ENDPOINT_PORT="${ep_in##*:}"
                            break
                        fi
                        echo -e "${RED}Формат: IP:порт${NC}"
                    done
                    while true; do
                        read -r -p "Address (например 172.28.8.3/32): " WG_INSTALL_ADDRESS < /dev/tty
                        [ -n "$WG_INSTALL_ADDRESS" ] && break
                        echo -e "${RED}Address обязателен!${NC}"
                    done
                    while true; do
                        read -r -p "PrivateKey: " WG_INSTALL_PRIVATE_KEY < /dev/tty
                        [ -n "$WG_INSTALL_PRIVATE_KEY" ] && break
                        echo -e "${RED}PrivateKey обязателен!${NC}"
                    done
                    while true; do
                        read -r -p "PublicKey: " WG_INSTALL_PUBLIC_KEY < /dev/tty
                        [ -n "$WG_INSTALL_PUBLIC_KEY" ] && break
                        echo -e "${RED}PublicKey обязателен!${NC}"
                    done
                    read -r -p "PresharedKey (Enter — нет): " WG_INSTALL_PRESHARED_KEY < /dev/tty
                    read -r -p "PersistentKeepalive [15]: " WG_INSTALL_KEEPALIVE < /dev/tty
                    WG_INSTALL_KEEPALIVE="${WG_INSTALL_KEEPALIVE:-15}"
                    WG_INSTALL_CONF_FILE="manual"
                    WG_SELECTED=true
                    ;;
                2)
                    echo -e "${YELLOW}Положите .conf файл и нажмите Enter...${NC}"
                    read -r -p "" < /dev/tty
                    ;;
                0)
                    echo -e "${YELLOW}Возврат к выбору режима.${NC}"
                    break
                    ;;
                *)
                    echo -e "${RED}Неверный выбор.${NC}"
                    ;;
            esac
        fi
    done

    if [ "$WG_SELECTED" = false ]; then
        continue
    fi

    echo -e " - ${GREEN}Режим: WG ($WG_INSTALL_ENDPOINT_HOST:$WG_INSTALL_ENDPOINT_PORT)${NC}"
    MODE_CONFIGURED=true

elif [[ "$INSTALL_MODE" =~ ^(vless|hy2|openvpn)$ ]]; then
    parse_args=()
    ovpn_user=""
    ovpn_pass=""
    if [ "$INSTALL_MODE" = "openvpn" ]; then
        ovpn_files=()
        while IFS= read -r f; do
            grep -qiE '^[[:space:]]*remote[[:space:]]' "$f" 2>/dev/null && ovpn_files+=("$f")
        done < <(find /root /root/warper -maxdepth 1 -type f -name '*.ovpn' 2>/dev/null | sort)
        if [ ${#ovpn_files[@]} -gt 0 ]; then
            echo -e "\n${CYAN}Найденные .ovpn:${NC}"
            for i in "${!ovpn_files[@]}"; do
                echo -e " ${GREEN}$((i + 1)).${NC} ${ovpn_files[$i]}"
            done
        else
            echo -e "${YELLOW}Файлы .ovpn в /root и /root/warper не найдены.${NC}"
        fi
        read -r -p "Номер или путь к .ovpn (Enter — назад): " ovpn_path < /dev/tty
        [ -z "$ovpn_path" ] && continue
        if [[ "$ovpn_path" =~ ^[0-9]+$ ]] && (( ovpn_path >= 1 && ovpn_path <= ${#ovpn_files[@]} )); then
            ovpn_path="${ovpn_files[$((ovpn_path - 1))]}"
        fi
        if [ ! -f "$ovpn_path" ]; then
            echo -e "${RED}Файл не найден: $ovpn_path${NC}"
            continue
        fi
        parse_args=(ovpn "$ovpn_path")
        if grep -qiE '^[[:space:]]*auth-user-pass' "$ovpn_path" 2>/dev/null; then
            echo -e "${YELLOW}Конфиг требует логин и пароль (auth-user-pass).${NC}"
            read -r -p "Логин: " ovpn_user < /dev/tty
            read -r -s -p "Пароль: " ovpn_pass < /dev/tty; echo ""
            parse_args+=(--user "$ovpn_user" --pass "$ovpn_pass")
        fi
    else
        [ -z "$proxy_link" ] && read -r -p "Ссылка (Enter — назад): " proxy_link < /dev/tty
        [ -z "$proxy_link" ] && continue
        parse_args=("$([ "$INSTALL_MODE" = "vless" ] && echo vless || echo hy2)" "$proxy_link")
    fi

    if parsed=$(parse_outbound "${parse_args[@]}"); then
        printf '%s\n' "$parsed" > "$WARPER_DIR/outbound.json"
        chmod 600 "$WARPER_DIR/outbound.json"
        if [ -n "$ovpn_user" ]; then
            jq -n --arg f "$(realpath -m "$ovpn_path")" --arg u "$ovpn_user" --arg p "$ovpn_pass" \
                '{($f): {username: $u, password: $p}}' > "$WARPER_DIR/ovpn-auth.json"
            chmod 600 "$WARPER_DIR/ovpn-auth.json"
        fi
        echo -e " - ${GREEN}Режим: $INSTALL_MODE ($(jq -r '"\(.server):\(.port // "")"' <<< "$parsed"))${NC}"
        MODE_CONFIGURED=true
    else
        echo -e "${RED}Не удалось разобрать, попробуйте ещё раз.${NC}"
    fi

else
    MODE_CONFIGURED=true
fi

done

echo -e "\n${CYAN}Начинаем процесс установки...${NC}"

echo -e "\n${YELLOW}[1/8] Установка ядра sing-box...${NC}"
if command -v sing-box >/dev/null 2>&1; then
    CURRENT_SB=$(sing-box version 2>/dev/null | head -n 1 | awk '{print $3}')
    if [ "$CURRENT_SB" == "$SB_VERSION" ]; then
        echo -e " - ${GREEN}sing-box актуальной версии ($CURRENT_SB) уже установлен.${NC}"
    else
        echo -e " - ${YELLOW}Обновляем до версии $SB_VERSION...${NC}"
        curl -fsSL https://sing-box.app/install.sh | bash -s -- --version "$SB_VERSION" >/dev/null 2>&1
    fi
else
    echo -e " - ${CYAN}Скачивание и установка пакета sing-box $SB_VERSION...${NC}"
    curl -fsSL https://sing-box.app/install.sh | bash -s -- --version "$SB_VERSION" >/dev/null 2>&1
fi
CURRENT_SB=$(sing-box version 2>/dev/null | head -n 1 | awk '{print $3}')
if [ "$CURRENT_SB" != "$SB_VERSION" ]; then
    echo -e "${RED}Не удалось установить sing-box $SB_VERSION (сейчас: ${CURRENT_SB:-не установлен}).${NC}"
    echo -e "${YELLOW}Проверьте доступ к sing-box.app и github.com и запустите установку снова.${NC}"
    exit 1
fi

echo -e "\n${YELLOW}[2/8] Получение ключей Cloudflare WARP...${NC}"

WARP_ADDRESS=""
WARP_PRIVATE_KEY=""
WARP_SOURCE=""

if [ "$INSTALL_MODE" = "slave" ]; then
    echo -e " - ${CYAN}Режим Slave — ключи WARP не требуются для установки.${NC}"
    echo -e " - ${CYAN}Они будут запрошены позже при переключении на режим WARP.${NC}"

elif [ "$INSTALL_MODE" = "wg" ]; then
    echo -e " - ${CYAN}Режим WG — ключи WARP не требуются.${NC}"
    echo -e " - ${CYAN}Данные WireGuard уже получены на предыдущем шаге.${NC}"

elif [[ "$INSTALL_MODE" =~ ^(vless|hy2|openvpn)$ ]]; then
    echo -e " - ${CYAN}Режим $INSTALL_MODE — ключи WARP не требуются.${NC}"

else
    # === Режим WARP ===
    echo -e "\n${YELLOW}Выбор источника WARP-ключей:${NC}"

    warp_sources=()
    warp_labels=()
    widx=1

    WARP_SYS_CONF=""
    if WARP_SYS_CONF=$(resolve_warp_system_conf); then
        sys_pk=$(grep -m 1 '^PrivateKey' "$WARP_SYS_CONF" | awk -F'= ' '{print $2}' | tr -d ' \r\n')
        sys_addr=$(grep -m 1 '^Address' "$WARP_SYS_CONF" | awk -F'= ' '{print $2}' | tr -d ' \r\n')
        if [ -n "$sys_pk" ]; then
            warp_sources+=("system")
            warp_labels+=("$WARP_SYS_CONF (${sys_addr:-без адреса}) — ключи AntiZapret, рекомендуется")
            echo -e " ${GREEN}${widx}.${NC} ${warp_labels[$((widx-1))]}"
            ((widx++))
        fi
    fi

    if [ -f "$WGCF_DIR/wgcf-profile.conf" ] && grep -q 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=' "$WGCF_DIR/wgcf-profile.conf" 2>/dev/null; then
        wgcf_pk=$(grep -m 1 '^PrivateKey = ' "$WGCF_DIR/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
        wgcf_addr=$(grep -m 1 '^Address = ' "$WGCF_DIR/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
        if [ -n "$wgcf_pk" ]; then
            warp_sources+=("wgcf")
            warp_labels+=("$WGCF_DIR/wgcf-profile.conf ($wgcf_addr)")
            echo -e " ${CYAN}${widx}.${NC} ${warp_labels[$((widx-1))]}"
            ((widx++))
        fi
    fi

    if [ -f "/root/wgcf-profile.conf" ] && grep -q 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=' "/root/wgcf-profile.conf" 2>/dev/null; then
        root_pk=$(grep -m 1 '^PrivateKey = ' "/root/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
        root_addr=$(grep -m 1 '^Address = ' "/root/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
        if [ -n "$root_pk" ]; then
            warp_sources+=("root")
            warp_labels+=("/root/wgcf-profile.conf ($root_addr)")
            echo -e " ${CYAN}${widx}.${NC} ${warp_labels[$((widx-1))]}"
            ((widx++))
        fi
    fi

    warp_sources+=("generate")
    warp_labels+=("Сгенерировать новый ключ WARP")
    echo -e " ${YELLOW}${widx}.${NC} ${warp_labels[$((widx-1))]}"

    echo -e ""
    read -r -p "Выбор [по умолчанию 1]: " warp_key_choice < /dev/tty
    [ -z "$warp_key_choice" ] && warp_key_choice="1"

    if ! [[ "$warp_key_choice" =~ ^[0-9]+$ ]] || (( warp_key_choice < 1 || warp_key_choice > ${#warp_sources[@]} )); then
        echo -e "${YELLOW}Выбран вариант по умолчанию (1).${NC}"
        warp_key_choice="1"
    fi

    warp_selected="${warp_sources[$((warp_key_choice-1))]}"

    case "$warp_selected" in
        system)
            WARP_PRIVATE_KEY=$(grep -m 1 '^PrivateKey' "$WARP_SYS_CONF" | awk -F'= ' '{print $2}' | tr -d ' \r\n')
            WARP_ADDRESS=$(grep -m 1 '^Address' "$WARP_SYS_CONF" | awk -F'= ' '{print $2}' | tr -d ' \r\n')
            [ -z "$WARP_ADDRESS" ] && WARP_ADDRESS="172.16.0.2/32"
            [[ ! "$WARP_ADDRESS" =~ / ]] && WARP_ADDRESS="${WARP_ADDRESS}/32"
            WARP_SOURCE="$WARP_SYS_CONF"
            WARP_KEY_SOURCE_SEL="system"
            echo -e " - ${GREEN}Используем ключи из $WARP_SYS_CONF${NC}"
            ;;
        wgcf)
            WARP_PRIVATE_KEY=$(grep -m 1 '^PrivateKey = ' "$WGCF_DIR/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
            WARP_ADDRESS=$(grep -m 1 '^Address = ' "$WGCF_DIR/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
            WARP_SOURCE="$WGCF_DIR/wgcf-profile.conf"
            echo -e " - ${GREEN}Используем ключи из $WGCF_DIR/wgcf-profile.conf${NC}"
            ;;
        root)
            WARP_PRIVATE_KEY=$(grep -m 1 '^PrivateKey = ' "/root/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
            WARP_ADDRESS=$(grep -m 1 '^Address = ' "/root/wgcf-profile.conf" | awk '{print $3}' | tr -d '\r\n')
            WARP_SOURCE="/root/wgcf-profile.conf"
            echo -e " - ${GREEN}Используем ключи из /root/wgcf-profile.conf${NC}"
            ;;
        generate)
            echo -e " - ${CYAN}Попытка генерации нового ключа WARP...${NC}"
            mkdir -p "$WGCF_DIR"
            cd "$WGCF_DIR" || { echo -e "${RED}Не удалось перейти в $WGCF_DIR${NC}"; exit 1; }

            if [ ! -f "/usr/local/bin/wgcf" ]; then
                echo -e " - ${CYAN}Скачивание wgcf (${SYSTEM_ARCH})...${NC}"
                WGCF_URL="https://github.com/ViRb3/wgcf/releases/download/v2.2.22/wgcf_2.2.22_linux_${SYSTEM_ARCH}"
                if ! wget -qO wgcf "$WGCF_URL"; then
                    echo -e "${RED}Ошибка загрузки wgcf!${NC}"
                    exit 1
                fi
                chmod +x wgcf
                mv wgcf /usr/local/bin/wgcf
            fi

            echo -e " - ${CYAN}Регистрация нового WARP-аккаунта...${NC}"
            /usr/local/bin/wgcf register --accept-tos > /dev/null 2>&1 || true

            echo -e " - ${CYAN}Генерация конфигурации...${NC}"
            /usr/local/bin/wgcf generate > /dev/null 2>&1 || true

            if [ ! -f "wgcf-profile.conf" ]; then
                echo -e "${RED}================================================${NC}"
                echo -e "${RED}Файл wgcf-profile.conf не создан!${NC}"
                echo -e "${YELLOW}Cloudflare заблокировал регистрацию с этого IP.${NC}"
                echo -e "${CYAN}Решение:${NC}"
                echo -e "1. Сгенерируйте wgcf-profile.conf на домашнем ПК"
                echo -e "2. Положите его в: ${YELLOW}${WGCF_DIR}/${NC}"
                echo -e "3. Запустите установку заново"
                echo -e "${RED}================================================${NC}"
                exit 1
            fi

            chmod 600 wgcf-profile.conf wgcf-account.toml 2>/dev/null || true

            WARP_PRIVATE_KEY=$(grep -m 1 '^PrivateKey = ' wgcf-profile.conf | awk '{print $3}' | tr -d '\r\n')
            WARP_ADDRESS=$(grep -m 1 '^Address = ' wgcf-profile.conf | awk '{print $3}' | tr -d '\r\n')
            WARP_SOURCE="$WGCF_DIR/wgcf-profile.conf"

            if [ -z "$WARP_PRIVATE_KEY" ] || [ -z "$WARP_ADDRESS" ]; then
                echo -e "${RED}Не удалось извлечь ключи из сгенерированного файла.${NC}"
                echo -e "${YELLOW}Содержимое файла:${NC}"
                cat wgcf-profile.conf 2>/dev/null || true
                exit 1
            fi

            echo -e " - ${GREEN}Новый ключ WARP успешно сгенерирован!${NC}"
            ;;
    esac

    if [ -z "$WARP_ADDRESS" ] || [ -z "$WARP_PRIVATE_KEY" ]; then
        echo -e " - ${RED}Ошибка: Не удалось извлечь ключи WARP.${NC}"
        exit 1
    fi
    echo -e " - ${GREEN}Ключи получены! Источник: $WARP_SOURCE${NC}"

    # Только при явном выборе system warper следует за ключами AntiZapret
    # и пересобирает конфиг, когда up.sh их перегенерирует
    echo "WARP_KEY_SOURCE=${WARP_KEY_SOURCE_SEL:-local}" >> "$CONF_FILE"
fi

echo -e "\n${YELLOW}[3/8] Создание конфигурации sing-box (IPv4 only)...${NC}"
echo -e " - ${CYAN}Загрузка шаблона и генерация $SINGBOX_CONF...${NC}"
mkdir -p /etc/sing-box

if [ "$INSTALL_MODE" = "slave" ]; then
    download_file "$REPO_URL/templates/config-slave-master.json.template" "$WARPER_DIR/config-slave-master.json.template" "шаблон slave-master" || exit 1

    sed \
        -e "s|__SUBNET__|$SUBNET|g" \
        -e "s|__TUN_IP__|$TUN_IP|g" \
        -e "s|__SLAVE_SERVER__|$SLAVE_SERVER_INSTALL|g" \
        -e "s|__SLAVE_PORT__|$SLAVE_PORT_INSTALL|g" \
        -e "s|__SLAVE_PASSWORD__|$SLAVE_PASSWORD_INSTALL|g" \
    "$WARPER_DIR/config-slave-master.json.template" > "$SINGBOX_CONF"
    if [ -n "${CHOSEN_MTU:-}" ]; then
        sed -i "s/\"mtu\": 1420/\"mtu\": $CHOSEN_MTU/g" "$SINGBOX_CONF"
    fi


    # Сохраняем slave-настройки
    {
        echo "OUTBOUND_MODE=slave"
        echo "SLAVE_SERVER=$SLAVE_SERVER_INSTALL"
        echo "SLAVE_PORT=$SLAVE_PORT_INSTALL"
        echo "SLAVE_PASSWORD=$SLAVE_PASSWORD_INSTALL"
    } > "$WARPER_DIR/slave_mode.conf"
    chmod 600 "$WARPER_DIR/slave_mode.conf"
    
elif [ "$INSTALL_MODE" = "wg" ]; then
    download_file "$REPO_URL/templates/config-wg.json.template" "$WARPER_DIR/config-wg.json.template" "шаблон WG" || exit 1
    
    tmp_wg=$(mktemp)
    wg_mtu_value="${WG_INSTALL_MTU:-${CHOSEN_MTU:-1420}}"
    wg_dns_value="${WG_INSTALL_DNS:-1.1.1.1}"
    sed \
        -e "s|__SUBNET__|$SUBNET|g" \
        -e "s|__TUN_IP__|$TUN_IP|g" \
        -e "s|__WG_ADDRESS__|$WG_INSTALL_ADDRESS|g" \
        -e "s|__WG_PRIVATE_KEY__|$WG_INSTALL_PRIVATE_KEY|g" \
        -e "s|__WG_PUBLIC_KEY__|$WG_INSTALL_PUBLIC_KEY|g" \
        -e "s|__WG_ENDPOINT_HOST__|$WG_INSTALL_ENDPOINT_HOST|g" \
        -e "s|__WG_ENDPOINT_PORT__|$WG_INSTALL_ENDPOINT_PORT|g" \
        -e "s|__WG_KEEPALIVE__|$WG_INSTALL_KEEPALIVE|g" \
        "$WARPER_DIR/config-wg.json.template" > "$tmp_wg"

    if [ -z "$WG_INSTALL_PRESHARED_KEY" ]; then
        sed -i '/"pre_shared_key"/d' "$tmp_wg"
    else
        sed -i "s|__WG_PRESHARED_KEY__|$WG_INSTALL_PRESHARED_KEY|g" "$tmp_wg"
    fi

    jq --argjson mtu "$wg_mtu_value" --arg dns "$wg_dns_value" '
        .endpoints[0].mtu = $mtu
        | .dns.servers |= map(if .tag == "real-dns" then .server = $dns else . end)' \
        "$tmp_wg" > "$SINGBOX_CONF" || exit 1
    rm -f "$tmp_wg"

    # Сохраняем WG-настройки
    {
        echo "OUTBOUND_MODE=wg"
        echo "SLAVE_SERVER="
        echo "SLAVE_PORT=8444"
        echo "SLAVE_PASSWORD="
    } > "$WARPER_DIR/slave_mode.conf"
    chmod 600 "$WARPER_DIR/slave_mode.conf"

    {
        echo "WG_CONF_FILE=$WG_INSTALL_CONF_FILE"
        echo "WG_ADDRESS=$WG_INSTALL_ADDRESS"
        echo "WG_PRIVATE_KEY=$WG_INSTALL_PRIVATE_KEY"
        echo "WG_PUBLIC_KEY=$WG_INSTALL_PUBLIC_KEY"
        echo "WG_PRESHARED_KEY=$WG_INSTALL_PRESHARED_KEY"
        echo "WG_ENDPOINT_HOST=$WG_INSTALL_ENDPOINT_HOST"
        echo "WG_ENDPOINT_PORT=$WG_INSTALL_ENDPOINT_PORT"
        echo "WG_KEEPALIVE=$WG_INSTALL_KEEPALIVE"
        echo "WG_MTU=$wg_mtu_value"
        echo "WG_DNS=$wg_dns_value"
    } > "$WARPER_DIR/wg_mode.conf"
    chmod 600 "$WARPER_DIR/wg_mode.conf"
elif [[ "$INSTALL_MODE" =~ ^(vless|hy2|openvpn)$ ]]; then
    PROXY_TEMPLATE="$WARPER_DIR/config-proxy.json.template"
    OUTBOUND_JSON="$WARPER_DIR/outbound.json"
    download_file "$REPO_URL/templates/config-proxy.json.template" "$PROXY_TEMPLATE" "шаблон proxy" || exit 1
    for _libfile in singbox outbound; do
        download_file "$REPO_URL/lib/${_libfile}.sh" "$WARPER_DIR/lib/${_libfile}.sh" "lib/${_libfile}.sh" || exit 1
        # shellcheck disable=SC1090
        source "$WARPER_DIR/lib/${_libfile}.sh"
    done
    CURRENT_OUTBOUND_MODE="$INSTALL_MODE"
    rebuild_config_proxy || exit 1
    if [ -n "${CHOSEN_MTU:-}" ]; then
        sed -i "s/\"mtu\": 1420/\"mtu\": $CHOSEN_MTU/g" "$SINGBOX_CONF"
    fi

    {
        echo "OUTBOUND_MODE=$INSTALL_MODE"
        echo "SLAVE_SERVER="
        echo "SLAVE_PORT=8444"
        echo "SLAVE_PASSWORD="
    } > "$WARPER_DIR/slave_mode.conf"
    chmod 600 "$WARPER_DIR/slave_mode.conf"
else
    download_file "$REPO_URL/templates/config.json.template" "$SINGBOX_TEMPLATE" "шаблон config.json" || exit 1

    sed \
        -e "s|__WARP_ADDRESS__|$WARP_ADDRESS|g" \
        -e "s|__WARP_PRIVATE_KEY__|$WARP_PRIVATE_KEY|g" \
        -e "s|__SUBNET__|$SUBNET|g" \
        -e "s|__TUN_IP__|$TUN_IP|g" \
        "$SINGBOX_TEMPLATE" > "$SINGBOX_CONF"
    if [ -n "${CHOSEN_MTU:-}" ]; then
        sed -i "s/\"mtu\": 1420/\"mtu\": $CHOSEN_MTU/g" "$SINGBOX_CONF"
    fi

    # Сохраняем warp-режим
    {
        echo "OUTBOUND_MODE=warp"
        echo "SLAVE_SERVER="
        echo "SLAVE_PORT=8444"
        echo "SLAVE_PASSWORD="
    } > "$WARPER_DIR/slave_mode.conf"
    chmod 600 "$WARPER_DIR/slave_mode.conf"
fi

# sing-box 1.14 иначе перехватывает DNS в tun (в шаблонах поля нет —
# их собирает и обновлятор 1.4.x на sing-box 1.13)
tmp_conf=$(mktemp)
jq '.inbounds |= map(if .type == "tun" then .dns_mode = "disabled" else . end)' \
    "$SINGBOX_CONF" > "$tmp_conf" && mv -f "$tmp_conf" "$SINGBOX_CONF"
chmod 600 "$SINGBOX_CONF"

if ! validate_singbox_config; then
    exit 1
fi

echo -e " - ${GREEN}Конфигурация sing-box создана с подсетью $SUBNET.${NC}"

echo -e "\n${YELLOW}[4/8] Загрузка и настройка служб systemd...${NC}"
download_file "$REPO_URL/templates/sing-box.service" "/etc/systemd/system/sing-box.service" "служба sing-box.service" || exit 1
download_file "$REPO_URL/templates/warper-autopatch.service" "/etc/systemd/system/warper-autopatch.service" "служба warper-autopatch.service" || exit 1
download_file "$REPO_URL/templates/warper-traffic-snapshot.service" "/etc/systemd/system/warper-traffic-snapshot.service" "служба warper-traffic-snapshot.service" || exit 1
download_file "$REPO_URL/templates/warper-traffic-snapshot.timer" "/etc/systemd/system/warper-traffic-snapshot.timer" "таймер warper-traffic-snapshot.timer" || exit 1
download_file "$REPO_URL/templates/warper-resync.service" "/etc/systemd/system/warper-resync.service" "служба warper-resync.service" || exit 1
download_file "$REPO_URL/templates/warper-resync.timer" "/etc/systemd/system/warper-resync.timer" "таймер warper-resync.timer" || exit 1
# Авто-резолв опционален: таймер ставим, но не включаем
download_file "$REPO_URL/templates/warper-resolve.service" "/etc/systemd/system/warper-resolve.service" "служба warper-resolve.service" || exit 1
download_file "$REPO_URL/templates/warper-resolve.timer" "/etc/systemd/system/warper-resolve.timer" "таймер warper-resolve.timer" || exit 1
systemctl daemon-reload

echo -e " - ${CYAN}Добавление служб в автозагрузку и запуск...${NC}"
systemctl enable sing-box > /dev/null 2>&1
systemctl stop sing-box > /dev/null 2>&1
# fake-IP кэш прошлой установки может быть от другой подсети
rm -f /var/lib/sing-box/cache.db
mkdir -p /var/lib/sing-box && echo "$SUBNET" > /var/lib/sing-box/warper-subnet
systemctl start sing-box
sleep 2
if ! ensure_singbox_running; then
    exit 1
fi

systemctl enable warper-autopatch > /dev/null 2>&1

# Таймер периодических snapshot'ов трафика
systemctl enable warper-traffic-snapshot.timer > /dev/null 2>&1
systemctl start warper-traffic-snapshot.timer > /dev/null 2>&1 || true
systemctl enable warper-resync.timer > /dev/null 2>&1
systemctl start warper-resync.timer > /dev/null 2>&1 || true

echo -e "\n${YELLOW}[5/8] Интеграция с маршрутами AntiZapret...${NC}"
AZ_INC="/root/antizapret/config/include-ips.txt"
if [ -f "$AZ_INC" ]; then
    # Удаляем старую подсеть если была
    sed -i '\|198.18.0.0/24|d' "$AZ_INC" 2>/dev/null
    if ! grep -qxF "$SUBNET" "$AZ_INC"; then
        echo -e " - ${CYAN}Добавление подсети $SUBNET в include-ips.txt...${NC}"
        echo "$SUBNET" >> "$AZ_INC"
        normalize_include_ips "$AZ_INC"
        echo -e " - ${YELLOW}⏳ Запуск doall.sh ip (обновление конфигурации AntiZapret, добавление Fake подсети)...${NC}"
        export DEBIAN_FRONTEND=noninteractive
        export SYSTEMD_PAGER=""
        bash /root/antizapret/doall.sh ip </dev/null >/dev/null 2>&1
        echo -e " - ${GREEN}Конфигурация маршрутов успешно обновлена!${NC}"
    else
        normalize_include_ips "$AZ_INC"
        echo -e " - ${GREEN}Подсеть $SUBNET уже присутствует в include-ips.txt.${NC}"
    fi
fi

# Ночной doall.sh и перезапуск up.sh пересобирают ipset и таблицы WARP,
# затирая состояние WARPER. custom-doall.sh и custom-up.sh — официальные
# точки расширения AntiZapret.
AZ_CUSTOM_DOALL="/root/antizapret/custom-doall.sh"
if [ -f "$AZ_CUSTOM_DOALL" ] && ! grep -q "# --- WARPER ---" "$AZ_CUSTOM_DOALL" 2>/dev/null; then
    echo -e " - ${CYAN}Регистрация в custom-doall.sh...${NC}"
    cat >> "$AZ_CUSTOM_DOALL" <<'HOOKEOF'

# --- WARPER ---
# Восстанавливает состояние WARPER после пересборки правил AntiZapret
if [ -x /usr/local/bin/warper ]; then
    WARPER_FROM_DOALL=1 /usr/local/bin/warper resync >/dev/null 2>&1 || true
fi
# --- END WARPER ---
HOOKEOF
    chmod +x "$AZ_CUSTOM_DOALL" 2>/dev/null || true
fi

AZ_CUSTOM_UP="/root/antizapret/custom-up.sh"
if [ -f "$AZ_CUSTOM_UP" ] && ! grep -q "# --- WARPER ---" "$AZ_CUSTOM_UP" 2>/dev/null; then
    echo -e " - ${CYAN}Регистрация в custom-up.sh...${NC}"
    cat >> "$AZ_CUSTOM_UP" <<'HOOKEOF'

# --- WARPER ---
# Восстанавливает маршруты и ipset WARPER после запуска up.sh
if [ -x /usr/local/bin/warper ] && systemctl is-active --quiet sing-box 2>/dev/null; then
    WARPER_FROM_DOALL=1 /usr/local/bin/warper resync >/dev/null 2>&1 || true
fi
# --- END WARPER ---
HOOKEOF
    chmod +x "$AZ_CUSTOM_UP" 2>/dev/null || true
fi

echo -e "\n${YELLOW}[6/8] Скачивание базовых списков с GitHub...${NC}"
download_file "$REPO_URL/download/gemini.txt" "$DOWNLOAD_DIR/gemini.txt" "список доменов Gemini" || exit 1
download_file "$REPO_URL/download/chatgpt.txt" "$DOWNLOAD_DIR/chatgpt.txt" "список доменов ChatGPT" || exit 1

echo -e "\n${YELLOW}[7/8] Настройка списка доменов и утилиты WARPER...${NC}"

if [ "$ADD_GEMINI" == "y" ]; then
    echo -e " - ${CYAN}Интеграция доменов Gemini в мастер-файл...${NC}"
    if ! has_list_block "gemini" "$MASTER_FILE"; then
        echo "# --- GEMINI ---" >> "$MASTER_FILE"
        cat "$DOWNLOAD_DIR/gemini.txt" >> "$MASTER_FILE"
        echo "# --- END GEMINI ---" >> "$MASTER_FILE"
    fi
fi

if [ "$ADD_CHATGPT" == "y" ]; then
    echo -e " - ${CYAN}Интеграция доменов ChatGPT в мастер-файл...${NC}"
    if ! has_list_block "chatgpt" "$MASTER_FILE"; then
        echo "# --- CHATGPT ---" >> "$MASTER_FILE"
        cat "$DOWNLOAD_DIR/chatgpt.txt" >> "$MASTER_FILE"
        echo "# --- END CHATGPT ---" >> "$MASTER_FILE"
    fi
fi

echo -e " - ${CYAN}Скачивание исполняемых файлов утилиты...${NC}"
download_file "$REPO_URL/warper.sh" "$WARPER_DIR/warper.sh" "утилита warper.sh" || exit 1
download_file "$REPO_URL/uninstaller.sh" "$WARPER_DIR/uninstaller.sh" "деинсталлятор uninstaller.sh" || exit 1
download_file "$REPO_URL/version" "$WARPER_DIR/version" "файл версии" || exit 1
cat "$WARPER_DIR/version" > "$WARPER_DIR/.update-complete"
download_file "$REPO_URL/templates/config-slave-master.json.template" "$WARPER_DIR/config-slave-master.json.template" "шаблон slave-master" || exit 1
download_file "$REPO_URL/templates/config.json.template" "$SINGBOX_TEMPLATE" "шаблон config.json (WARP)" || exit 1
download_file "$REPO_URL/templates/config-wg.json.template" "$WARPER_DIR/config-wg.json.template" "шаблон WG" || exit 1
download_file "$REPO_URL/templates/config-proxy.json.template" "$WARPER_DIR/config-proxy.json.template" "шаблон VLESS/Hysteria2/OpenVPN" || exit 1

# Скачиваем модули lib/
echo -e " - ${CYAN}Скачивание модулей lib/...${NC}"
mkdir -p "$WARPER_DIR/lib"
for _libfile in utils config domains domains-resolve singbox outbound exits kresd warp-keys wg ip-routes diagnostics update cli traffic catalog; do
    download_file "$REPO_URL/lib/${_libfile}.sh" "$WARPER_DIR/lib/${_libfile}.sh" "lib/${_libfile}.sh" || exit 1
done
download_file "$REPO_URL/lib/outbound-parse.py" "$WARPER_DIR/lib/outbound-parse.py" "lib/outbound-parse.py" || exit 1
chmod 755 "$WARPER_DIR/lib/outbound-parse.py"
download_file "$REPO_URL/lib/config-build.py" "$WARPER_DIR/lib/config-build.py" "lib/config-build.py" || exit 1
chmod 755 "$WARPER_DIR/lib/config-build.py"

# Скачиваем Python API
echo -e " - ${CYAN}Скачивание Python API...${NC}"
mkdir -p "$WARPER_DIR/py/warper_api"
for _pyfile in __init__ _result _runner domains ip_ranges catalog exits singbox settings traffic status updates web; do
    download_file "$REPO_URL/py/warper_api/${_pyfile}.py" \
        "$WARPER_DIR/py/warper_api/${_pyfile}.py" \
        "py/warper_api/${_pyfile}.py" || exit 1
done
download_file "$REPO_URL/py/setup.py" "$WARPER_DIR/py/setup.py" "py/setup.py" || exit 1

# Скачиваем модули menus/
echo -e " - ${CYAN}Скачивание модулей menus/...${NC}"
mkdir -p "$WARPER_DIR/menus"
for _menufile in main settings singbox-menu ip-menu catalog-menu exits-menu web-menu; do
    download_file "$REPO_URL/menus/${_menufile}.sh" "$WARPER_DIR/menus/${_menufile}.sh" "menus/${_menufile}.sh" || exit 1
done

# Создаём ip-ranges.txt если не существует
if [ ! -f "$WARPER_DIR/ip-ranges.txt" ]; then
cat << 'IPEOF' > "$WARPER_DIR/ip-ranges.txt"
# Добавление IPv4-адресов для маршрутизации через Warper (Sing-box tun)
#
# Формат записи: A.B.C.D/M
# Где:
#   A.B.C.D - IPv4-адрес
#   M       - размер маски подсети (1-32)
#
# Примеры записи:
#   5.255.255.242/32  - один IPv4-адрес
#   66.22.192.0/18    - подсеть с маской 18 (16382 адреса)
#   104.24.0.0/14     - подсеть с маской 14 (262142 адреса)
#   34.3.3.0/24       - подсеть с маской 24 (254 адреса)
#
# Строки начинающиеся с # - комментарии, не обрабатываются.
# Пустые строки игнорируются.
#
# После изменения файла выполните: warper ipsync
# Или в меню: Управление IP-подсетями → Синхронизировать
IPEOF
fi

if [ ! -f "$WARPER_DIR/traffic.json" ]; then
    echo '{"sessions":[],"hourly":{},"last_snapshot":null}' > "$WARPER_DIR/traffic.json"
    chmod 600 "$WARPER_DIR/traffic.json"
fi

chmod +x "$WARPER_DIR/warper.sh" "$WARPER_DIR/uninstaller.sh"
ln -sf "$WARPER_DIR/warper.sh" /usr/local/bin/warper

echo -e "\n${YELLOW}[8/8] Применение правил DNS и Firewall...${NC}"

echo -e " - ${CYAN}Патчинг конфигурации DNS-сервера (kresd)...${NC}"
if ! /usr/local/bin/warper patch --force >/dev/null 2>&1; then
    echo -e " - ${RED}Ошибка применения патча WARPER к kresd.${NC}"
    exit 1
fi

echo -e " - ${CYAN}Применение разрешающих правил iptables для туннеля...${NC}"
ensure_iptables_rule FORWARD -o singbox-tun
ensure_iptables_rule FORWARD -i singbox-tun

if ! /usr/local/bin/warper ipsync >/dev/null 2>&1; then
    echo -e "${YELLOW}Не удалось применить маршруты WARPER. Проверьте warper doctor.${NC}"
fi

echo -e "\n${GREEN}================================================${NC}"
echo -e " 🎉 УСТАНОВКА УСПЕШНО ЗАВЕРШЕНА!"
echo -e "${GREEN}================================================${NC}"

echo -e "${YELLOW}После установки клиентам нужно переподключиться по OpenVPN.${NC}" 
echo -e "${YELLOW}Если вы используете AWG/WG — обновите конфиг с учётом новой fake-подсети.${NC}"
echo -e "${YELLOW}Аналогично для роутеров, где маршруты прописываются вручную.${NC}"

echo -e "Для управления доменами введите команду: ${CYAN}warper${NC}"

echo -e "Для диагностики используйте: ${CYAN}warper doctor${NC}"
echo -e "Для краткого статуса используйте: ${CYAN}warper status${NC}"

# ============================================================
# Установка веб-панели (опционально)
# ============================================================
echo ""
echo -e "${CYAN}================================================${NC}"
echo -e "    🌐 ${YELLOW}Веб-панель управления WARPER${NC}"
echo -e "${CYAN}================================================${NC}"
echo -e "Доступна веб-панель для управления WARPER через браузер."
echo -e "Возможности: управление доменами, IP-подсетями, sing-box,"
echo -e "просмотр логов, диагностика, изменение настроек."
echo ""

INSTALL_WEB="n"
while true; do
    read -r -p "Установить веб-панель? (y/N): " prompt_web < /dev/tty
    if [[ -z "$prompt_web" || "$prompt_web" =~ ^[Nn]$ ]]; then
        INSTALL_WEB="n"
        break
    elif [[ "$prompt_web" =~ ^[Yy]$ ]]; then
        INSTALL_WEB="y"
        break
    else
        echo -e "${RED}Введите y или n.${NC}"
    fi
done

if [ "$INSTALL_WEB" = "y" ]; then
    echo ""
    echo -e "${CYAN}Запуск установщика веб-панели...${NC}"
    if [ -f "/tmp/warper-install-web.sh" ]; then
        rm -f /tmp/warper-install-web.sh
    fi
    if curl -sfSL "$REPO_URL/web/install-web.sh?t=$(date +%s)" -o /tmp/warper-install-web.sh; then
        chmod +x /tmp/warper-install-web.sh
        WARPER_WEB_BRANCH="$(basename "$REPO_URL")" bash /tmp/warper-install-web.sh
        rm -f /tmp/warper-install-web.sh
    else
        echo -e "${RED}Не удалось скачать установщик веб-панели.${NC}"
        echo -e "${YELLOW}Установите позже вручную:${NC}"
        echo -e "  bash <(curl -fsSL $REPO_URL/web/install-web.sh)"
    fi
else
    echo ""
    echo -e "${YELLOW}Веб-панель не установлена.${NC}"
    echo -e "${CYAN}Установить позже:${NC}"
    echo -e "  ${GREEN}bash <(curl -fsSL $REPO_URL/web/install-web.sh)${NC}"
    echo -e "  ${CYAN}или через меню:${NC} ${GREEN}warper${NC} → ${GREEN}W${NC}"
fi
