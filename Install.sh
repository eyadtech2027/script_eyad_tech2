#!/usr/bin/env bash
# ==============================================================================
# EYAD TECH - VPS Management System V1.0 (Single-File Install.sh)
# Supported OS: Ubuntu 20.04 / 22.04 / 24.04 | Debian 11 / 12
# ==============================================================================

set -o pipefail

readonly APP_NAME="EYAD TECH"
readonly APP_VERSION="1.0.0"
readonly BASE_DIR="/etc/eyad-tech"
readonly DATA_DIR="${BASE_DIR}/data"
readonly BACKUP_DIR="${BASE_DIR}/backups"
readonly LOG_DIR="/var/log/eyad-tech"
readonly STATE_FILE="${DATA_DIR}/state.env"
readonly ACCOUNTS_FILE="${DATA_DIR}/ssh_accounts.db"
readonly MSG_CONF_FILE="${DATA_DIR}/server_message.conf"
readonly MSG_TEXT_FILE="${DATA_DIR}/server_message.txt"
readonly MOTD_SCRIPT="/etc/update-motd.d/99-eyad-tech-message"
readonly XRAY_BIN="/usr/local/bin/xray"
readonly XRAY_CONF="/usr/local/etc/xray/config.json"
readonly DNSTT_SRC="/opt/eyad-tech/dnstt"
readonly DNSTT_SERVER_BIN="/usr/local/bin/dnstt-server"
readonly DNSTT_KEY_DIR="${BASE_DIR}/dnstt-keys"
readonly DNSTT_USER="dnstt"
readonly UPDATE_URL_DEFAULT="https://raw.githubusercontent.com/eyad-tech/vps-manager/main/Install.sh"

# Colors: Red & White primary, Black & Dark Gray secondary
readonly C_RESET=$'\033[0m'
readonly C_BOLD=$'\033[1m'
readonly C_RED=$'\033[38;5;196m'
readonly C_BRED=$'\033[38;5;203m'
readonly C_WHITE=$'\033[38;5;255m'
readonly C_GRAY=$'\033[38;5;242m'
readonly C_DGRAY=$'\033[38;5;236m'
readonly C_BG_RED=$'\033[48;5;160m'

TERM_COLS=80
OS_ID=""
OS_VERSION_ID=""
OS_PRETTY=""
SERVER_IP=""

log_msg() {
    local level="$1"
    shift
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    printf '[%s] [%s] %s\n' "$ts" "$level" "$*" >> "${LOG_DIR}/manager.log" 2>/dev/null || true
}

pause_key() {
    echo ""
    printf "%s%sاضغط Enter للمتابعة...%s" "$C_GRAY" "$C_BOLD" "$C_RESET"
    read -r _
}

refresh_term_size() {
    if command -v tput >/dev/null 2>&1; then
        TERM_COLS="$(tput cols 2>/dev/null || echo 80)"
    else
        TERM_COLS="${COLUMNS:-80}"
    fi
    if ! [[ "$TERM_COLS" =~ ^[0-9]+$ ]] || (( TERM_COLS < 64 )); then
        TERM_COLS=80
    elif (( TERM_COLS > 110 )); then
        TERM_COLS=110
    fi
}

repeat_char() {
    local ch="$1"
    local count="$2"
    (( count > 0 )) || return 0
    printf '%*s' "$count" '' | tr ' ' "$ch"
}

draw_line() {
    local inner=$(( TERM_COLS - 2 ))
    printf "%s+%s+%s\n" "$C_RED" "$(repeat_char '-' "$inner")" "$C_RESET"
}

draw_title_box() {
    local title="$1"
    local subtitle="$2"
    local inner=$(( TERM_COLS - 2 ))
    printf "%s+%s+%s\n" "$C_RED" "$(repeat_char '=' "$inner")" "$C_RESET"
    printf "%s|%s%s%s%s|%s\n" "$C_RED" "$C_BG_RED$C_WHITE$C_BOLD" " ${title} " "$C_RESET$C_DGRAY" "$(repeat_char ' ' $(( inner - ${#title} - 2 )))" "$C_RED$C_RESET"
    if [[ -n "$subtitle" ]]; then
        printf "%s|%s %-${inner}s %s|%s\n" "$C_RED" "$C_DGRAY$C_WHITE" "$subtitle" "$C_RESET$C_RED" "$C_RESET"
    fi
    printf "%s+%s+%s\n" "$C_RED" "$(repeat_char '=' "$inner")" "$C_RESET"
}

# ------------------------------------------------------------------------------
# System Compatibility & Environment Checks
# ------------------------------------------------------------------------------
require_root() {
    if (( EUID != 0 )); then
        printf "%s[خطأ]%s يجب تشغيل السكريبت بصلاحيات root (استخدم sudo أو دخول root).\n" "$C_BRED" "$C_RESET" >&2
        exit 1
    fi
}

check_os_compatibility() {
    if [[ ! -r /etc/os-release ]]; then
        printf "%s[فشل]%s تعذر قراءة /etc/os-release للتحقق من توافق النظام.\n" "$C_BRED" "$C_RESET" >&2
        return 1
    fi
    # shellcheck disable=SC1091
    source /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_VERSION_ID="${VERSION_ID:-unknown}"
    OS_PRETTY="${PRETTY_NAME:-${OS_ID} ${OS_VERSION_ID}}"

    case "$OS_ID" in
        ubuntu)
            case "$OS_VERSION_ID" in
                20.04|22.04|24.04) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        debian)
            case "$OS_VERSION_ID" in
                11|12) return 0 ;;
                *) return 1 ;;
            esac
            ;;
        *)
            return 1
            ;;
    esac
}

detect_server_ip() {
    local ip=""
    ip="$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')"
    if [[ -z "$ip" ]]; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    fi
    SERVER_IP="${ip:-127.0.0.1}"
}

ensure_dirs_and_files() {
    mkdir -p "$BASE_DIR" "$DATA_DIR" "$BACKUP_DIR" "$LOG_DIR" "$DNSTT_KEY_DIR" /usr/local/etc/xray
    chmod 700 "$BASE_DIR" "$DATA_DIR" "$BACKUP_DIR" "$DNSTT_KEY_DIR"
    touch "$ACCOUNTS_FILE" "$MSG_TEXT_FILE"
    chmod 600 "$ACCOUNTS_FILE" "$MSG_TEXT_FILE"

    if [[ ! -f "$STATE_FILE" ]]; then
        cat > "$STATE_FILE" <<EOF
INSTALLED=1
VERSION=${APP_VERSION}
DOMAIN=${SERVER_IP}
XRAY_ENABLED=0
SSH_WS_ENABLED=0
SSL_STUNNEL_ENABLED=0
WIREGUARD_ENABLED=0
DNSTT_ENABLED=0
DNSTT_DOMAIN=
DNSTT_NS=
DNSTT_DNS=8.8.8.8
EOF
        chmod 600 "$STATE_FILE"
    fi

    if [[ ! -f "$MSG_CONF_FILE" ]]; then
        cat > "$MSG_CONF_FILE" <<EOF
ENABLED=0
COLOR_CODE=196
EOF
        chmod 600 "$MSG_CONF_FILE"
    fi
}

load_state() {
    detect_server_ip
    ensure_dirs_and_files
    # shellcheck disable=SC1090
    source "$STATE_FILE"
    # shellcheck disable=SC1090
    source "$MSG_CONF_FILE"
}

save_state() {
    cat > "$STATE_FILE" <<EOF
INSTALLED=1
VERSION=${APP_VERSION}
DOMAIN=${DOMAIN:-$SERVER_IP}
XRAY_ENABLED=${XRAY_ENABLED:-0}
SSH_WS_ENABLED=${SSH_WS_ENABLED:-0}
SSL_STUNNEL_ENABLED=${SSL_STUNNEL_ENABLED:-0}
WIREGUARD_ENABLED=${WIREGUARD_ENABLED:-0}
DNSTT_ENABLED=${DNSTT_ENABLED:-0}
DNSTT_DOMAIN=${DNSTT_DOMAIN:-}
DNSTT_NS=${DNSTT_NS:-}
DNSTT_DNS=${DNSTT_DNS:-8.8.8.8}
EOF
    chmod 600 "$STATE_FILE"
}

# ------------------------------------------------------------------------------
# Firewall & Input Validation Helpers
# ------------------------------------------------------------------------------
is_valid_username() {
    local u="$1"
    [[ "$u" =~ ^[a-z_][a-z0-9_-]{2,31}$ ]] || return 1
    case "$u" in
        root|daemon|bin|sys|sync|games|man|lp|mail|news|uucp|proxy|www-data|backup|list|irc|gnats|nobody|systemd+*|_apt|sshd|messagebus|dnstt)
            return 1
            ;;
    esac
    return 0
}

is_valid_password() {
    local p="$1"
    [[ -n "$p" && ${#p} -ge 6 && ${#p} -le 64 ]] || return 1
    [[ "$p" =~ [[:space:]\'\"\\] ]] && return 1
    return 0
}

is_valid_date() {
    local d="$1"
    [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
    date -d "$d" '+%Y-%m-%d' >/dev/null 2>&1
}

is_valid_domain() {
    local dom="$1"
    [[ "$dom" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]]
}

open_port_safe() {
    local port="$1"
    local proto="${2:-tcp}"
    [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( port >= 1 && port <= 65535 )) || return 1

    if command -v ufw >/dev/null 2>&1; then
        if ufw status 2>/dev/null | grep -qi "Status: active"; then
            if ! ufw status 2>/dev/null | grep -Eq "^${port}(/${proto})?[[:space:]]+ALLOW"; then
                ufw allow "${port}/${proto}" >/dev/null 2>&1 || true
            fi
        fi
    fi

    if command -v iptables >/dev/null 2>&1; then
        if ! iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; then
            iptables -I INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
        fi
    fi
}

# ------------------------------------------------------------------------------
# Core Installation
# ------------------------------------------------------------------------------
install_base_packages() {
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y --no-install-recommends \
        curl wget jq unzip socat iptables ufw ca-certificates \
        openssh-server openssl iproute2 procps net-tools golang-go git
}

install_xray_core() {
    if [[ -x "$XRAY_BIN" ]]; then
        return 0
    fi
    local arch machine url tmp_zip
    machine="$(uname -m)"
    case "$machine" in
        x86_64|amd64) arch="64" ;;
        aarch64|arm64) arch="arm64-v8a" ;;
        *)
            printf "%s[تنبيه]%s معمارية المعالج %s غير مدعومة تلقائياً لتثبيت Xray.\n" "$C_BRED" "$C_RESET" "$machine"
            return 1
            ;;
    esac

    tmp_zip="$(mktemp /tmp/xray.XXXXXX.zip)"
    url="https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${arch}.zip"
    if curl -fsSL "$url" -o "$tmp_zip" && unzip -qo "$tmp_zip" xray -d /usr/local/bin/ && chmod 755 "$XRAY_BIN"; then
        rm -f "$tmp_zip"
        cat > /etc/systemd/system/xray.service <<EOF
[Unit]
Description=Xray Core Service (EYAD TECH)
After=network.target

[Service]
Type=simple
ExecStart=${XRAY_BIN} run -c ${XRAY_CONF}
Restart=on-failure
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        return 0
    fi
    rm -f "$tmp_zip"
    return 1
}

write_default_xray_config() {
    local uuid="$1"
    local domain="${2:-$SERVER_IP}"
    cat > "$XRAY_CONF" <<EOF
{
  "log": {
    "loglevel": "warning",
    "error": "${LOG_DIR}/xray-error.log"
  },
  "inbounds": [
    {
      "tag": "vless-ws",
      "listen": "0.0.0.0",
      "port": 8443,
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${uuid}",
            "flow": ""
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "path": "/vless"
        }
      }
    },
    {
      "tag": "vmess-ws",
      "listen": "0.0.0.0",
      "port": 8444,
      "protocol": "vmess",
      "settings": {
        "clients": [
          {
            "id": "${uuid}",
            "alterId": 0
          }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "path": "/vmess"
        }
      }
    },
    {
      "tag": "socks5-in",
      "listen": "127.0.0.1",
      "port": 10808,
      "protocol": "socks",
      "settings": {
        "auth": "noauth",
        "udp": true
      }
    },
    {
      "tag": "http-in",
      "listen": "127.0.0.1",
      "port": 10809,
      "protocol": "http",
      "settings": {}
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom"
    },
    {
      "tag": "blocked",
      "protocol": "blackhole"
    }
  ]
}
EOF
    chmod 600 "$XRAY_CONF"
}

run_initial_install() {
    refresh_term_size
    draw_title_box "تثبيت نظام EYAD TECH VPS V1.0" "التحقق من النظام وتجهيز البيئة الأساسية"

    if ! check_os_compatibility; then
        printf "%s[مرفوض]%s النظام الحالي (%s) غير مدعوم.\n" "$C_BRED" "$C_RESET" "${OS_PRETTY:-غير معروف}"
        printf "الأنظمة المدعومة فقط: Ubuntu 20.04 / 22.04 / 24.04 و Debian 11 / 12.\n"
        return 1
    fi

    printf "%s[1/4]%s فحص النظام: متوافق (%s)\n" "$C_WHITE" "$C_RESET" "$OS_PRETTY"
    printf "%s[2/4]%s تثبيت الحزم الأساسية والأدوات...\n" "$C_WHITE" "$C_RESET"
    if ! install_base_packages; then
        printf "%s[خطأ]%s فشل تثبيت الحزم الأساسية.\n" "$C_BRED" "$C_RESET"
        return 1
    fi

    printf "%s[3/4]%s تهيئة ملفات الإعدادات والدلائل...\n" "$C_WHITE" "$C_RESET"
    load_state
    apply_server_message_hooks

    printf "%s[4/4]%s محاولة تجهيز نواة Xray Core...\n" "$C_WHITE" "$C_RESET"
    if install_xray_core; then
        local def_uuid
        def_uuid="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || echo '11111111-1111-4111-8111-111111111111')"
        write_default_xray_config "$def_uuid" "$SERVER_IP"
        XRAY_ENABLED=1
        save_state
        printf "%s[نجاح]%s تم تجهيز Xray Core (VLESS/VMess/SOCKS5/HTTP).\n" "$C_WHITE" "$C_RESET"
    else
        printf "%s[ملاحظة]%s تم إكمال التثبيت الأساسي بدون تشغيل Xray Core؛ يمكن إعداده لاحقاً.\n" "$C_GRAY" "$C_RESET"
    fi

    log_msg "INFO" "Initial install completed on ${OS_PRETTY}"
    return 0
}

# ------------------------------------------------------------------------------
# 1. SSH Account Management
# ------------------------------------------------------------------------------
is_account_expired() {
    local exp_date="$1"
    [[ -z "$exp_date" || "$exp_date" == "never" ]] && return 1
    local today_epoch exp_epoch
    today_epoch="$(date -d "$(date '+%Y-%m-%d')" '+%s')"
    exp_epoch="$(date -d "$exp_date" '+%s' 2>/dev/null || echo 0)"
    (( exp_epoch > 0 && today_epoch > exp_epoch ))
}

enforce_ssh_limits_script() {
    local hook_file="/usr/local/bin/eyad-ssh-guard.sh"
    cat > "$hook_file" <<'EOF'
#!/usr/bin/env bash
USER_NAME="${PAM_USER:-}"
DB_FILE="/etc/eyad-tech/data/ssh_accounts.db"
[[ -z "$USER_NAME" || ! -f "$DB_FILE" ]] && exit 0

line="$(awk -F'|' -v u="$USER_NAME" '$1==u {print $0; exit}' "$DB_FILE")"
[[ -z "$line" ]] && exit 0

exp_date="$(printf '%s' "$line" | cut -d'|' -f2)"
max_conn="$(printf '%s' "$line" | cut -d'|' -f3)"

if [[ -n "$exp_date" && "$exp_date" != "never" ]]; then
    now_s="$(date -d "$(date '+%Y-%m-%d')" '+%s')"
    exp_s="$(date -d "$exp_date" '+%s' 2>/dev/null || echo 0)"
    if (( exp_s > 0 && now_s > exp_s )); then
        exit 1
    fi
fi

if [[ "$max_conn" =~ ^[0-9]+$ ]] && (( max_conn > 0 )); then
    active_sessions="$(pgrep -u "$USER_NAME" -f "sshd: ${USER_NAME}" 2>/dev/null | wc -l)"
    if (( active_sessions >= max_conn )); then
        exit 1
    fi
fi
exit 0
EOF
    chmod 755 "$hook_file"
    if [[ -f /etc/pam.d/sshd ]] && ! grep -q "eyad-ssh-guard.sh" /etc/pam.d/sshd; then
        printf "account required pam_exec.so seteuid /usr/local/bin/eyad-ssh-guard.sh\n" >> /etc/pam.d/sshd
    fi
}

print_account_copy_formats() {
    local user="$1"
    local pass="$2"
    load_state
    local dom="${DOMAIN:-$SERVER_IP}"
    echo ""
    printf "%s--- صيغ النسخ المتاحة حسب الخدمات المفعلة ---%s\n" "$C_BOLD$C_WHITE" "$C_RESET"
    if [[ "${SSH_WS_ENABLED:-0}" == "1" ]]; then
        printf "SSH WS : %s:80@%s:%s\n" "$dom" "$user" "$pass"
    fi
    if [[ "${SSL_STUNNEL_ENABLED:-0}" == "1" ]]; then
        printf "SSL    : %s:443@%s:%s\n" "$dom" "$user" "$pass"
    fi
    if [[ "${DNSTT_ENABLED:-0}" == "1" ]]; then
        printf "UDP    : %s:1-65535@%s:%s\n" "$dom" "$user" "$pass"
    fi
    if [[ "${SSH_WS_ENABLED:-0}" != "1" && "${SSL_STUNNEL_ENABLED:-0}" != "1" && "${DNSTT_ENABLED:-0}" != "1" ]]; then
        printf "%sلا توجد خدمات نفق إضافية مفعلة حالياً لعرض صيغ النسخ الخاصة بها.%s\n" "$C_GRAY" "$C_RESET"
    fi
}

create_ssh_account() {
    enforce_ssh_limits_script
    local username password days max_conn exp_date
    read -r -p "اسم المستخدم الجديد (أحرف صغيرة وأرقام _ -): " username
    if ! is_valid_username "$username"; then
        printf "%s[خطأ]%s اسم المستخدم غير صالح أو محجوز للنظام.\n" "$C_BRED" "$C_RESET"
        return 1
    fi
    if id "$username" >/dev/null 2>&1 || grep -q "^${username}|" "$ACCOUNTS_FILE"; then
        printf "%s[خطأ]%s الحساب موجود مسبقاً.\n" "$C_BRED" "$C_RESET"
        return 1
    fi

    read -r -s -p "كلمة المرور (6 أحرف فأكثر بدون مسافات أو علامات اقتباس): " password
    echo ""
    if ! is_valid_password "$password"; then
        printf "%s[خطأ]%s كلمة المرور لا تستوفي شروط الأمان.\n" "$C_BRED" "$C_RESET"
        return 1
    fi

    read -r -p "مدة الصلاحية بالأيام (مثال 30، أو 0 لعدم الانتهاء): " days
    [[ "$days" =~ ^[0-9]+$ ]] || { printf "%s[خطأ]%s أدخل رقماً صحيحاً للأيام.\n" "$C_BRED" "$C_RESET"; return 1; }

    read -r -p "الحد الأقصى للاتصالات المتزامنة (مثال 2، أو 0 بلا حد): " max_conn
    [[ "$max_conn" =~ ^[0-9]+$ ]] || { printf "%s[خطأ]%s أدخل رقماً صحيحاً للاتصالات.\n" "$C_BRED" "$C_RESET"; return 1; }

    if (( days > 0 )); then
        exp_date="$(date -d "+${days} days" '+%Y-%m-%d')"
        useradd -m -s /bin/bash -e "$exp_date" "$username"
    else
        exp_date="never"
        useradd -m -s /bin/bash "$username"
    fi

    printf '%s:%s\n' "$username" "$password" | chpasswd
    sed -i "/^${username}|/d" "$ACCOUNTS_FILE"
    printf "%s|%s|%s\n" "$username" "$exp_date" "$max_conn" >> "$ACCOUNTS_FILE"
    chmod 600 "$ACCOUNTS_FILE"

    printf "%s[نجاح]%s تم إنشاء الحساب %s (الانتهاء: %s | الحد: %s).\n" "$C_WHITE" "$C_RESET" "$username" "$exp_date" "$max_conn"
    print_account_copy_formats "$username" "$password"
    log_msg "INFO" "Created SSH account ${username}"
}

delete_ssh_account() {
    local username
    read -r -p "اسم المستخدم المراد حذفه: " username
    if ! is_valid_username "$username"; then
        printf "%s[خطأ]%s لا يمكن حذف هذا الحساب أو الاسم غير صالح.\n" "$C_BRED" "$C_RESET"
        return 1
    fi
    if ! grep -q "^${username}|" "$ACCOUNTS_FILE" && ! id "$username" >/dev/null 2>&1; then
        printf "%s[خطأ]%s الحساب غير موجود.\n" "$C_BRED" "$C_RESET"
        return 1
    fi

    pkill -u "$username" 2>/dev/null || true
    userdel -r "$username" 2>/dev/null || userdel "$username" 2>/dev/null || true
    sed -i "/^${username}|/d" "$ACCOUNTS_FILE"
    printf "%s[نجاح]%s تم حذف الحساب %s.\n" "$C_WHITE" "$C_RESET" "$username"
    log_msg "INFO" "Deleted SSH account ${username}"
}

change_ssh_password() {
    local username password
    read -r -p "اسم المستخدم لتغيير كلمة مروره: " username
    if ! is_valid_username "$username" || ! id "$username" >/dev/null 2>&1; then
        printf "%s[خطأ]%s الحساب غير صالح أو غير موجود.\n" "$C_BRED" "$C_RESET"
        return 1
    fi
    read -r -s -p "كلمة المرور الجديدة: " password
    echo ""
    if ! is_valid_password "$password"; then
        printf "%s[خطأ]%s كلمة المرور غير صالحة.\n" "$C_BRED" "$C_RESET"
        return 1
    fi
    printf '%s:%s\n' "$username" "$password" | chpasswd
    printf "%s[نجاح]%s تم تحديث كلمة مرور %s.\n" "$C_WHITE" "$C_RESET" "$username"
    log_msg "INFO" "Changed password for ${username}"
}

renew_ssh_account() {
    local username days new_exp line max_conn
    read -r -p "اسم المستخدم للتجديد أو تعديل الانتهاء: " username
    if ! is_valid_username "$username" || ! grep -q "^${username}|" "$ACCOUNTS_FILE"; then
        printf "%s[خطأ]%s الحساب غير مسجل في قاعدة إدارة الحسابات.\n" "$C_BRED" "$C_RESET"
        return 1
    fi
    read -r -p "عدد الأيام الإضافية للتجديد (أو 0 لعدم الانتهاء): " days
    [[ "$days" =~ ^[0-9]+$ ]] || { printf "%s[خطأ]%s قيمة غير صحيحة.\n" "$C_BRED" "$C_RESET"; return 1; }

    line="$(awk -F'|' -v u="$username" '$1==u {print $0; exit}' "$ACCOUNTS_FILE")"
    max_conn="$(printf '%s' "$line" | cut -d'|' -f3)"

    if (( days > 0 )); then
        new_exp="$(date -d "+${days} days" '+%Y-%m-%d')"
        chage -E "$new_exp" "$username" 2>/dev/null || true
    else
        new_exp="never"
        chage -E -1 "$username" 2>/dev/null || true
    fi

    sed -i "/^${username}|/d" "$ACCOUNTS_FILE"
    printf "%s|%s|%s\n" "$username" "$new_exp" "${max_conn:-0}" >> "$ACCOUNTS_FILE"
    printf "%s[نجاح]%s تم تحديث تاريخ انتهاء %s إلى %s.\n" "$C_WHITE" "$C_RESET" "$username" "$new_exp"
}

list_ssh_accounts_status() {
    echo ""
    printf "%s%-18s %-14s %-10s %-10s%s\n" "$C_BOLD$C_WHITE" "المستخدم" "الانتهاء" "حد الاتصال" "الحالة" "$C_RESET"
    draw_line
    if [[ ! -s "$ACCOUNTS_FILE" ]]; then
        printf "%sلا توجد حسابات SSH مسجلة حالياً.%s\n" "$C_GRAY" "$C_RESET"
        return 0
    fi
    while IFS='|' read -r u exp maxc; do
        [[ -z "$u" ]] && continue
        local st="نشط"
        if is_account_expired "$exp"; then
            st="منتهي"
        fi
        printf "%-18s %-14s %-10s %-10s\n" "$u" "$exp" "${maxc:-0}" "$st"
    done < "$ACCOUNTS_FILE"
}

show_connected_users() {
    echo ""
    printf "%sالمستخدمون المتصلون حالياً عبر SSH / الجلسات:%s\n" "$C_BOLD$C_WHITE" "$C_RESET"
    draw_line
    if command -v who >/dev/null 2>&1 && who | grep -q .; then
        who
    else
        ps -eo user,tty,cmd | grep -E "sshd: .*@" | grep -v "sshd: root@notty" || printf "%sلا توجد جلسات SSH نشطة حالياً.%s\n" "$C
