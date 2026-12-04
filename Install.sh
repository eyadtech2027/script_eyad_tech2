#!/usr/bin/env bash
# EYAD TECH - VPS Management System
# Installer and management console for Ubuntu and Debian-based servers.
#
# Usage:  sudo bash Install.sh          first run: install and open the console
#         sudo eyad                     open the console afterwards
#         eyad --help                   command line options

set -Eeuo pipefail
umask 027

# ---------------------------------------------------------------------------
# Project settings
# ---------------------------------------------------------------------------
VERSION="1.0"
# GitHub repository that hosts this script, as "owner/repository".
GITHUB_REPO="YOUR_GITHUB_USERNAME/eyad-tech"
GITHUB_BRANCH="main"

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
ETC_DIR="/etc/eyad-tech"
LIB_DIR="/usr/local/lib/eyad-tech"
BIN_PATH="/usr/local/bin/eyad"
UNIT_DIR="/etc/systemd/system"
SSHD_DROPIN="/etc/ssh/sshd_config.d/10-eyad-tech.conf"
SYSCTL_DIR="/etc/sysctl.d"
WG_DIR="/etc/wireguard"
OVPN_DIR="/etc/openvpn/server"
CLIENT_DIR="/root/eyad-tech-clients"
BACKUP_DIR="/root/eyad-tech-backups"
LOG_FILE="/var/log/eyad-tech.log"
LOCK_FILE="/run/eyad-tech.lock"

SVC_USER="eyad-svc"
SSH_GROUP="eyadtunnel"
WG_IF="wg-eyad"
WG_NET="10.66.66"
OVPN_NET="10.77.77.0"

# ---------------------------------------------------------------------------
# Output and input helpers
# ---------------------------------------------------------------------------
if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
    C_RED=$'\e[31m' C_GRN=$'\e[32m' C_YLW=$'\e[33m' C_CYN=$'\e[36m' C_BLD=$'\e[1m' C_OFF=$'\e[0m'
else
    C_RED="" C_GRN="" C_YLW="" C_CYN="" C_BLD="" C_OFF=""
fi

log()  { { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG_FILE"; } 2>/dev/null || true; }
info() { printf '%s[*]%s %s\n' "$C_CYN" "$C_OFF" "$*"; log "INFO $*"; }
ok()   { printf '%s[+]%s %s\n' "$C_GRN" "$C_OFF" "$*"; log "OK   $*"; }
warn() { printf '%s[!]%s %s\n' "$C_YLW" "$C_OFF" "$*" >&2; log "WARN $*"; }
die()  { printf '%s[x]%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; log "FAIL $*"; exit 1; }

# ask VARIABLE "Prompt" [default]
ask() {
    local -n _out=$1
    local _reply
    read -rp "$2${3:+ [$3]}: " _reply || die "Input closed."
    _out=${_reply:-${3:-}}
}

confirm() {
    local reply
    read -rp "$1 [y/N]: " reply || return 1
    [[ $reply =~ ^[Yy]([Ee][Ss])?$ ]]
}

pause() { read -rp "Press Enter to continue..." _ || true; }

header() {
    clear 2>/dev/null || true
    printf '%s%s EYAD TECH %s VPS Management v%s%s\n' "$C_BLD" "$C_CYN" "$C_OFF$C_BLD" "$VERSION" "$C_OFF"
    printf '%s\n %s\n%s\n' "------------------------------------------------" "$1" "------------------------------------------------"
}

# Runs a menu action in a subshell so that a failure returns to the menu
# while errexit stays effective inside the action.
run_action() {
    local rc
    set +e
    ( set -Eeuo pipefail; "$@" )
    rc=$?
    set -e
    (( rc == 0 )) || warn "The operation did not complete. Details: $LOG_FILE"
    pause
}

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------
valid_name()   { [[ $1 =~ ^[a-z][a-z0-9_-]{1,29}$ ]]; }
valid_port()   { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }
valid_domain() { [[ $1 =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]; }
valid_host()   { valid_domain "$1" || [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }

ask_name() {
    local -n _name=$1
    local _value
    ask _value "$2"
    valid_name "$_value" || die "Use 2-30 characters: lowercase letters, digits, '-' or '_', starting with a letter."
    _name=$_value
}

# ---------------------------------------------------------------------------
# State storage (key=value files, never sourced)
# ---------------------------------------------------------------------------
kv_get() {
    local file=$1 key=$2 line
    if [[ -f $file ]]; then
        while IFS= read -r line; do
            if [[ $line == "$key="* ]]; then printf '%s\n' "${line#*=}"; return 0; fi
        done <"$file"
    fi
    printf '%s\n' "${3:-}"
}

kv_set() {
    local file=$1 key=$2 value=$3 tmp
    mkdir -p "$(dirname "$file")"
    touch "$file"
    tmp=$(mktemp "$file.XXXXXX")
    grep -v "^$key=" "$file" >"$tmp" || true
    printf '%s=%s\n' "$key" "$value" >>"$tmp"
    chmod 600 "$tmp"
    mv "$tmp" "$file"
}

# Records are whitespace separated lines whose first field is a unique name.
rec_exists() { [[ -f $1 ]] && awk -v n="$2" '$1==n{f=1} END{exit !f}' "$1"; }
rec_get()    { awk -v n="$2" '$1==n' "$1"; }
rec_del() {
    local tmp
    tmp=$(mktemp "$1.XXXXXX")
    awk -v n="$2" '$1!=n' "$1" >"$tmp"
    mv "$tmp" "$1"
}
rec_list() {
    if [[ -s $1 ]]; then awk '{print "  - "$1}' "$1"; else echo "  (none)"; fi
}

# ---------------------------------------------------------------------------
# System checks and package management
# ---------------------------------------------------------------------------
require_root() { (( EUID == 0 )) || die "Run as root: sudo bash $0"; }

require_supported_os() {
    [[ -r /etc/os-release ]] || die "Cannot identify the operating system."
    local ids
    ids=$(. /etc/os-release && echo "${ID:-} ${ID_LIKE:-}")
    [[ " $ids " == *" ubuntu "* || " $ids " == *" debian "* ]] \
        || die "Only Ubuntu and Debian-based distributions are supported."
    [[ -d /run/systemd/system ]] || die "systemd is required (containers without systemd are not supported)."
}

APT_UPDATED=0
pkg_installed() { [[ $(dpkg-query -W -f='${Status}' "$1" 2>/dev/null) == *"ok installed"* ]]; }
pkg_install() {
    local missing=() pkg
    for pkg in "$@"; do pkg_installed "$pkg" || missing+=("$pkg"); done
    (( ${#missing[@]} )) || return 0
    export DEBIAN_FRONTEND=noninteractive
    if (( ! APT_UPDATED )); then
        info "Refreshing package lists"
        apt-get -o DPkg::Lock::Timeout=180 update -qq
        APT_UPDATED=1
    fi
    info "Installing: ${missing[*]}"
    apt-get -o DPkg::Lock::Timeout=180 install -y -qq --no-install-recommends "${missing[@]}" >>"$LOG_FILE"
}

ensure_base() {
    pkg_install ca-certificates curl jq openssl unzip iproute2 iptables
    install -d -m 751 "$ETC_DIR"
    install -d -m 755 "$LIB_DIR"
    install -d -m 700 "$CLIENT_DIR" "$BACKUP_DIR"
    id "$SVC_USER" &>/dev/null || useradd --system --no-create-home --shell /usr/sbin/nologin "$SVC_USER"
}

# ---------------------------------------------------------------------------
# Network helpers
# ---------------------------------------------------------------------------
default_iface() { ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}'; }

detect_ip() {
    local ip url
    for url in https://api.ipify.org https://ifconfig.me/ip; do
        ip=$(curl -4 -fsS --max-time 6 "$url" 2>/dev/null) || continue
        if [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then echo "$ip"; return 0; fi
    done
    ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}'
}

# Public address written into client configurations.
server_host() {
    local host
    host=$(kv_get "$ETC_DIR/server.conf" host)
    if [[ -z $host ]]; then
        ask host "Public IP or domain of this server" "$(detect_ip)" >&2
        valid_host "$host" || die "Invalid address: $host"
        kv_set "$ETC_DIR/server.conf" host "$host"
    fi
    echo "$host"
}

# Port registry: "<owner> <tcp|udp> <port>"
port_owner() {
    [[ -f $ETC_DIR/ports ]] || return 0
    awk -v p="$1" -v n="$2" '$2==p && $3==n {print $1; exit}' "$ETC_DIR/ports"
}

port_listening() {
    local flag=-lnt
    [[ $1 == udp ]] && flag=-lnu
    [[ -n $(ss -H "$flag" "sport = :$2" 2>/dev/null) ]]
}

# ask_port VARIABLE "Prompt" default tcp|udp owner
ask_port() {
    local -n _port=$1
    local _value _owner _proto=$4 _me=$5
    while true; do
        ask _value "$2" "$3"
        if ! valid_port "$_value"; then warn "Enter a number from 1 to 65535."; continue; fi
        _owner=$(port_owner "$_proto" "$_value")
        if [[ -n $_owner && $_owner != "$_me" ]]; then warn "Port $_value/$_proto is assigned to $_owner."; continue; fi
        if [[ -z $_owner ]] && port_listening "$_proto" "$_value"; then
            warn "Port $_value/$_proto is already in use by another program."; continue
        fi
        _port=$_value
        return 0
    done
}

ufw_active() { command -v ufw >/dev/null && [[ $(ufw status 2>/dev/null) == "Status: active"* ]]; }

port_open() {
    local owner=$1 proto=$2 port=$3
    touch "$ETC_DIR/ports"
    [[ $(port_owner "$proto" "$port") == "$owner" ]] || echo "$owner $proto $port" >>"$ETC_DIR/ports"
    if ufw_active; then ufw allow "$port/$proto" >/dev/null; fi
}

port_release() {
    local owner=$1 name proto port
    [[ -f $ETC_DIR/ports ]] || return 0
    while read -r name proto port; do
        [[ $name == "$owner" ]] || continue
        if ufw_active; then ufw delete allow "$port/$proto" >/dev/null 2>&1 || true; fi
    done <"$ETC_DIR/ports"
    rec_del "$ETC_DIR/ports" "$owner"
}

enable_forwarding() {
    echo "net.ipv4.ip_forward = 1" >"$SYSCTL_DIR/60-eyad-forward.conf"
    chmod 644 "$SYSCTL_DIR/60-eyad-forward.conf"
    sysctl -q -w net.ipv4.ip_forward=1
}

# ---------------------------------------------------------------------------
# Service helpers
# ---------------------------------------------------------------------------
unit_exists() { [[ -f $UNIT_DIR/$1.service ]]; }

# write_unit name description "exec command" [extra [Service] lines]
write_unit() {
    cat >"$UNIT_DIR/$1.service" <<EOF
[Unit]
Description=EYAD TECH - $2
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$3
Restart=on-failure
RestartSec=3
LimitNOFILE=65535
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true
PrivateTmp=true
${4:-}

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$UNIT_DIR/$1.service"
    systemctl daemon-reload
}

service_start() {
    systemctl enable -q "$1"
    systemctl restart "$1"
    sleep 1
    if ! systemctl is-active -q "$1"; then
        journalctl -u "$1" -n 15 --no-pager >&2 || true
        warn "$1 failed to start."
        return 1
    fi
}

remove_unit() {
    systemctl disable -q --now "$1" 2>/dev/null || true
    rm -f "$UNIT_DIR/$1.service"
    systemctl daemon-reload
}

low_port_caps() {
    printf 'User=%s\nGroup=%s\nAmbientCapabilities=CAP_NET_BIND_SERVICE\nCapabilityBoundingSet=CAP_NET_BIND_SERVICE' "$SVC_USER" "$SVC_USER"
}

# ---------------------------------------------------------------------------
# TLS certificates
# ---------------------------------------------------------------------------
TLS_DIR_NAME="tls"
tls_dir() { echo "$ETC_DIR/$TLS_DIR_NAME"; }

secure_tls_files() {
    chown -R "root:$SVC_USER" "$(tls_dir)"
    chmod 750 "$(tls_dir)"
    find "$(tls_dir)" -type f -exec chmod 640 {} +
}

ensure_selfsigned_cert() {
    local dir
    dir=$(tls_dir)
    install -d -m 750 "$dir"
    if [[ ! -s $dir/self.crt || ! -s $dir/self.key ]]; then
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
            -subj "/CN=eyadtech.local" -addext "subjectAltName=DNS:eyadtech.local" \
            -keyout "$dir/self.key" -out "$dir/self.crt" 2>/dev/null
    fi
    secure_tls_files
}

domain_cert_present() { [[ -s $(tls_dir)/domain.crt && -s $(tls_dir)/domain.key ]]; }

issue_domain_cert() {
    ensure_base
    local domain email args hook
    ask domain "Domain name pointing to this server" "$(kv_get "$ETC_DIR/server.conf" domain)"
    valid_domain "$domain" || die "Invalid domain name."
    ask email "E-mail for expiry notices (blank to skip)"
    pkg_install certbot
    if port_listening tcp 80; then die "Port 80 must be free for domain validation. Stop the service using it and retry."; fi
    if ufw_active; then ufw allow 80/tcp >/dev/null; fi

    args=(certonly --standalone --non-interactive --agree-tos --keep-until-expiring --cert-name eyad-tech --expand -d "$domain")
    if [[ -n $email ]]; then args+=(-m "$email"); else args+=(--register-unsafely-without-email); fi
    certbot "${args[@]}"

    kv_set "$ETC_DIR/server.conf" domain "$domain"
    install -d -m 750 "$(tls_dir)"

    hook=/etc/letsencrypt/renewal-hooks/deploy/eyad-tech.sh
    install -d -m 755 "$(dirname "$hook")"
    cat >"$hook" <<EOF
#!/bin/sh
# Publishes the renewed certificate to EYAD TECH services.
[ "\$(basename "\$RENEWED_LINEAGE")" = "eyad-tech" ] || exit 0
install -m 640 -o root -g $SVC_USER "\$RENEWED_LINEAGE/fullchain.pem" "$(tls_dir)/domain.crt"
install -m 640 -o root -g $SVC_USER "\$RENEWED_LINEAGE/privkey.pem" "$(tls_dir)/domain.key"
for unit in eyad-xray eyad-hysteria eyad-stunnel; do
    systemctl try-restart "\$unit.service" 2>/dev/null || true
done
EOF
    chmod 755 "$hook"
    RENEWED_LINEAGE=/etc/letsencrypt/live/eyad-tech sh "$hook"
    secure_tls_files
    ok "Certificate installed for $domain. Renewal is automatic (port 80 must stay reachable)."
    warn "Re-run the setup of Xray, Hysteria2 or SSH tunneling to switch them to this certificate."
}

# ---------------------------------------------------------------------------
# Verified binary downloads
# ---------------------------------------------------------------------------
arch_id() {
    case $(uname -m) in
        x86_64)  echo amd64 ;;
        aarch64) echo arm64 ;;
        *) die "Unsupported CPU architecture: $(uname -m)" ;;
    esac
}

fetch() { curl -fL --retry 3 --connect-timeout 15 --proto '=https' -sS -o "$2" "$1"; }

verify_sha256() {
    local actual
    actual=$(sha256sum "$1" | awk '{print $1}')
    [[ -n $2 && ${actual,,} == "${2,,}" ]] || die "Checksum verification failed for $(basename "$1")."
}

download_xray() {
    local dest=$1 asset base tmp
    case $(arch_id) in
        amd64) asset=Xray-linux-64.zip ;;
        arm64) asset=Xray-linux-arm64-v8a.zip ;;
    esac
    base="https://github.com/XTLS/Xray-core/releases/latest/download"
    tmp=$(mktemp -d)
    info "Downloading Xray-core"
    fetch "$base/$asset" "$tmp/$asset"
    fetch "$base/$asset.dgst" "$tmp/$asset.dgst"
    verify_sha256 "$tmp/$asset" "$(awk -F'= *' 'toupper($1) ~ /^(SHA2-256|SHA256|256)$/ {print $2; exit}' "$tmp/$asset.dgst")"
    unzip -q -o "$tmp/$asset" xray -d "$tmp"
    install -m 755 "$tmp/xray" "$dest"
    rm -rf "$tmp"
}

download_hysteria() {
    local dest=$1 asset base tmp
    asset="hysteria-linux-$(arch_id)"
    base="https://github.com/apernet/hysteria/releases/latest/download"
    tmp=$(mktemp -d)
    info "Downloading Hysteria 2"
    fetch "$base/$asset" "$tmp/$asset"
    fetch "$base/hashes.txt" "$tmp/hashes.txt"
    verify_sha256 "$tmp/$asset" "$(awk -v a="$asset" '{n=$2; sub(/.*\//,"",n)} n==a {print $1; exit}' "$tmp/hashes.txt")"
    install -m 755 "$tmp/$asset" "$dest"
    rm -rf "$tmp"
}

urlencode() { jq -rn --arg v "$1" '$v|@uri'; }

# ===========================================================================
# Xray: VLESS-REALITY, VMess-WS, Trojan-TLS, Shadowsocks 2022
# ===========================================================================
XRAY_BIN() { echo "$LIB_DIR/xray"; }
xray_conf()  { echo "$ETC_DIR/xray/settings.conf"; }
xray_users() { echo "$ETC_DIR/xray/users"; }      # name uuid trojan_password ss_key
xray_json()  { echo "$ETC_DIR/xray/config.json"; }
xray_get()   { kv_get "$(xray_conf)" "$@"; }

# Accepts both the legacy and current "xray x25519" output labels.
parse_x25519() {
    awk -F': *' -v want="$1" '
        want=="private" && tolower($1) ~ /^private ?key/ {print $2; exit}
        want=="public"  && tolower($1) ~ /^(password|public ?key)/ {print $2; exit}'
}

xray_render() {
    local out=$1 host_domain
    host_domain=$(kv_get "$ETC_DIR/server.conf" domain)
    jq -n \
        --rawfile users "$(xray_users)" \
        --arg tlsdir "$(tls_dir)" \
        --arg domain "$host_domain" \
        --arg reality "$(xray_get reality_port)" \
        --arg sni "$(xray_get reality_sni)" \
        --arg private "$(xray_get reality_private)" \
        --arg sid "$(xray_get reality_sid)" \
        --arg vmess "$(xray_get vmess_port)" \
        --arg vmesspath "$(xray_get vmess_path)" \
        --arg vmesstls "$(xray_get vmess_tls)" \
        --arg trojan "$(xray_get trojan_port)" \
        --arg ss "$(xray_get ss_port)" \
        --arg sskey "$(xray_get ss_key)" '
      ($users | split("\n") | map(select(length>0) | split(" ")
        | {name:.[0], uuid:.[1], trojan:.[2], ss:.[3]})) as $u
      | {certificates:[{certificateFile:($tlsdir+"/domain.crt"), keyFile:($tlsdir+"/domain.key")}]} as $tls
      | {enabled:true, destOverride:["http","tls","quic"]} as $sniff
      | {
          log: {loglevel:"warning"},
          inbounds: [
            (if $reality != "" then {
              tag:"vless-reality", port:($reality|tonumber), protocol:"vless",
              settings:{clients:[$u[]|{id:.uuid, flow:"xtls-rprx-vision", email:.name}], decryption:"none"},
              streamSettings:{network:"tcp", security:"reality",
                realitySettings:{target:($sni+":443"), serverNames:[$sni], privateKey:$private, shortIds:[$sid]}},
              sniffing:$sniff} else empty end),
            (if $vmess != "" then {
              tag:"vmess-ws", port:($vmess|tonumber), protocol:"vmess",
              settings:{clients:[$u[]|{id:.uuid, email:.name}]},
              streamSettings:({network:"ws", wsSettings:{path:$vmesspath}}
                + (if $vmesstls=="yes" then {security:"tls", tlsSettings:$tls} else {} end)),
              sniffing:$sniff} else empty end),
            (if $trojan != "" then {
              tag:"trojan-tls", port:($trojan|tonumber), protocol:"trojan",
              settings:{clients:[$u[]|{password:.trojan, email:.name}]},
              streamSettings:{network:"tcp", security:"tls", tlsSettings:$tls},
              sniffing:$sniff} else empty end),
            (if $ss != "" then {
              tag:"shadowsocks", port:($ss|tonumber), protocol:"shadowsocks",
              settings:{method:"2022-blake3-aes-128-gcm", password:$sskey, network:"tcp,udp",
                clients:[$u[]|{password:.ss, email:.name}]},
              sniffing:$sniff} else empty end)
          ],
          outbounds: [{protocol:"freedom", tag:"direct"}, {protocol:"blackhole", tag:"block"}],
          routing: {domainStrategy:"IPIfNonMatch", rules:[
            {type:"field", outboundTag:"block",
             ip:["0.0.0.0/8","10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16",
                 "172.16.0.0/12","192.168.0.0/16","::1/128","fc00::/7","fe80::/10"]},
            {type:"field", outboundTag:"block", protocol:["bittorrent"]}
          ]}
        }' >"$out"
}

# Renders, validates and activates the configuration; the previous one is
# restored if the service rejects the new file.
xray_apply() {
    local conf new
    conf=$(xray_json)
    new="${conf%.json}.new.json"
    xray_render "$new"
    if ! "$(XRAY_BIN)" run -test -config "$new" >>"$LOG_FILE" 2>&1; then
        rm -f "$new"
        die "Xray rejected the generated configuration."
    fi
    [[ -f $conf ]] && cp -p "$conf" "$conf.previous"
    chown "root:$SVC_USER" "$new"
    chmod 640 "$new"
    chmod 751 "$ETC_DIR/xray"
    mv "$new" "$conf"
    if ! service_start eyad-xray; then
        if [[ -f $conf.previous ]]; then
            mv "$conf.previous" "$conf"
            systemctl restart eyad-xray || true
        fi
        die "Xray could not start with the new configuration."
    fi
    rm -f "$conf.previous"
}

xray_new_user_record() {
    printf '%s %s %s %s\n' "$1" "$("$(XRAY_BIN)" uuid)" "$(openssl rand -hex 16)" "$(openssl rand -base64 16)"
}

xray_install() {
    ensure_base
    local conf answer port sni keys private public domain
    conf=$(xray_conf)
    install -d -m 751 "$ETC_DIR/xray"
    [[ -x $(XRAY_BIN) ]] || download_xray "$(XRAY_BIN)"
    server_host >/dev/null
    touch "$(xray_users)" "$conf"
    chmod 600 "$(xray_users)" "$conf"
    domain=$(kv_get "$ETC_DIR/server.conf" domain)

    info "Choose the inbounds to enable. Existing users and keys are kept."
    port_release xray

    if confirm "Enable VLESS + REALITY (no domain needed)?"; then
        ask_port port "VLESS port" "$(xray_get reality_port 443)" tcp xray
        port_open xray tcp "$port"
        ask sni "Site to imitate (must support TLS 1.3 and HTTP/2)" "$(xray_get reality_sni www.microsoft.com)"
        valid_domain "$sni" || die "Invalid domain name."
        if [[ -z $(xray_get reality_private) ]]; then
            keys=$("$(XRAY_BIN)" x25519)
            private=$(parse_x25519 private <<<"$keys")
            public=$(parse_x25519 public <<<"$keys")
            [[ -n $private && -n $public ]] || die "Could not generate REALITY keys."
            kv_set "$conf" reality_private "$private"
            kv_set "$conf" reality_public "$public"
            kv_set "$conf" reality_sid "$(openssl rand -hex 8)"
        fi
        kv_set "$conf" reality_port "$port"
        kv_set "$conf" reality_sni "$sni"
    else
        kv_set "$conf" reality_port ""
    fi

    if confirm "Enable VMess over WebSocket?"; then
        answer=no
        if domain_cert_present && confirm "Use TLS with the certificate for $domain?"; then answer=yes; fi
        ask_port port "VMess port" "$(xray_get vmess_port 8080)" tcp xray
        port_open xray tcp "$port"
        kv_set "$conf" vmess_port "$port"
        kv_set "$conf" vmess_tls "$answer"
        [[ -n $(xray_get vmess_path) ]] || kv_set "$conf" vmess_path "/$(openssl rand -hex 6)"
    else
        kv_set "$conf" vmess_port ""
    fi

    kv_set "$conf" trojan_port ""
    if ! domain_cert_present; then
        info "Trojan is not offered: it needs a domain certificate (Server menu > TLS certificate)."
    elif confirm "Enable Trojan over TLS?"; then
        ask_port port "Trojan port" 8443 tcp xray
        port_open xray tcp "$port"
        kv_set "$conf" trojan_port "$port"
    fi

    if confirm "Enable Shadowsocks 2022?"; then
        ask_port port "Shadowsocks port" "$(xray_get ss_port 8388)" tcp xray
        port_open xray tcp "$port"
        port_open xray udp "$port"
        kv_set "$conf" ss_port "$port"
        [[ -n $(xray_get ss_key) ]] || kv_set "$conf" ss_key "$(openssl rand -base64 16)"
    else
        kv_set "$conf" ss_port ""
    fi

    [[ -n $(xray_get reality_port)$(xray_get vmess_port)$(xray_get trojan_port)$(xray_get ss_port) ]] \
        || die "No inbound selected."

    [[ -s $(xray_users) ]] || xray_new_user_record admin >>"$(xray_users)"
    write_unit eyad-xray "Xray core" "$(XRAY_BIN) run -config $(xray_json)" "$(low_port_caps)"
    xray_apply
    ok "Xray is running."
    xray_show_user "$(awk 'NR==1{print $1}' "$(xray_users)")"
}

xray_require() { unit_exists eyad-xray || die "Install Xray first."; }

xray_links() {
    local name=$1 uuid trojan sskey host domain tag port vmess_host tls json
    read -r _ uuid trojan sskey < <(rec_get "$(xray_users)" "$name")
    host=$(kv_get "$ETC_DIR/server.conf" host)
    domain=$(kv_get "$ETC_DIR/server.conf" domain)
    tag=$(urlencode "EYAD-$name")

    port=$(xray_get reality_port)
    if [[ -n $port ]]; then
        echo "vless://$uuid@$host:$port?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$(xray_get reality_sni)&fp=chrome&pbk=$(xray_get reality_public)&sid=$(xray_get reality_sid)&type=tcp#$tag-VLESS"
    fi
    port=$(xray_get vmess_port)
    if [[ -n $port ]]; then
        vmess_host=$host tls=""
        if [[ $(xray_get vmess_tls) == yes ]]; then vmess_host=$domain tls=tls; fi
        json=$(jq -cn --arg ps "EYAD-$name-VMess" --arg add "$vmess_host" --arg port "$port" --arg id "$uuid" \
            --arg path "$(xray_get vmess_path)" --arg tls "$tls" \
            '{v:"2",ps:$ps,add:$add,port:$port,id:$id,aid:"0",scy:"auto",net:"ws",type:"none",host:(if $tls=="tls" then $add else "" end),path:$path,tls:$tls,sni:(if $tls=="tls" then $add else "" end)}')
        echo "vmess://$(printf '%s' "$json" | base64 -w0)"
    fi
    port=$(xray_get trojan_port)
    [[ -z $port ]] || echo "trojan://$trojan@$domain:$port?security=tls&sni=$domain&type=tcp#$tag-Trojan"
    port=$(xray_get ss_port)
    if [[ -n $port ]]; then
        echo "ss://2022-blake3-aes-128-gcm:$(urlencode "$(xray_get ss_key):$sskey")@$host:$port#$tag-SS"
    fi
}

xray_show_user() {
    local name=$1 file="$CLIENT_DIR/xray-$1.txt"
    rec_exists "$(xray_users)" "$name" || die "No such user."
    xray_links "$name" >"$file"
    chmod 600 "$file"
    printf '\n%sConnection links for %s%s\n' "$C_BLD" "$name" "$C_OFF"
    cat "$file"
    printf '\nSaved to %s\n' "$file"
}

xray_add_user() {
    xray_require
    local name users
    users=$(xray_users)
    ask_name name "New user name"
    ! rec_exists "$users" "$name" || die "That user already exists."
    cp -p "$users" "$users.bak"
    xray_new_user_record "$name" >>"$users"
    ( xray_apply ) || { mv "$users.bak" "$users"; die "User was not added."; }
    rm -f "$users.bak"
    ok "User $name added."
    xray_show_user "$name"
}

xray_del_user() {
    xray_require
    local name users
    users=$(xray_users)
    rec_list "$users"
    ask_name name "User to remove"
    rec_exists "$users" "$name" || die "No such user."
    confirm "Remove $name?" || return 0
    cp -p "$users" "$users.bak"
    rec_del "$users" "$name"
    ( xray_apply ) || { mv "$users.bak" "$users"; die "User was not removed."; }
    rm -f "$users.bak" "$CLIENT_DIR/xray-$name.txt"
    ok "User $name removed."
}

xray_show_prompt() {
    xray_require
    local name
    rec_list "$(xray_users)"
    ask_name name "User"
    xray_show_user "$name"
}

xray_remove() {
    confirm "Remove Xray, its users and keys?" || return 0
    remove_unit eyad-xray
    port_release xray
    rm -rf "${ETC_DIR:?}/xray" "$(XRAY_BIN)"
    rm -f "$CLIENT_DIR"/xray-*.txt
    ok "Xray removed."
}

# ===========================================================================
# Hysteria 2
# ===========================================================================
HY_BIN() { echo "$LIB_DIR/hysteria"; }
hy_conf()  { echo "$ETC_DIR/hysteria/settings.conf"; }
hy_users() { echo "$ETC_DIR/hysteria/users"; }    # name password
hy_yaml()  { echo "$ETC_DIR/hysteria/config.yaml"; }

hy_render() {
    local cert key name pass
    if [[ $(kv_get "$(hy_conf)" tls) == domain ]]; then
        cert="$(tls_dir)/domain.crt" key="$(tls_dir)/domain.key"
    else
        cert="$(tls_dir)/self.crt" key="$(tls_dir)/self.key"
    fi
    printf 'listen: :%s\n\ntls:\n  cert: %s\n  key: %s\n\nauth:\n  type: userpass\n  userpass:\n' \
        "$(kv_get "$(hy_conf)" port)" "$cert" "$key"
    while read -r name pass; do
        printf '    "%s": "%s"\n' "$name" "$pass"
    done <"$(hy_users)"
    printf '\nmasquerade:\n  type: proxy\n  proxy:\n    url: https://%s/\n    rewriteHost: true\n' \
        "$(kv_get "$(hy_conf)" masquerade)"
}

hy_apply() {
    local yaml
    yaml=$(hy_yaml)
    [[ -s $(hy_users) ]] || die "At least one user is required."
    [[ -f $yaml ]] && cp -p "$yaml" "$yaml.previous"
    hy_render >"$yaml"
    chown "root:$SVC_USER" "$yaml"
    chmod 640 "$yaml"
    if ! service_start eyad-hysteria; then
        if [[ -f $yaml.previous ]]; then
            mv "$yaml.previous" "$yaml"
            systemctl restart eyad-hysteria || true
        fi
        die "Hysteria could not start with the new configuration."
    fi
    rm -f "$yaml.previous"
}

hy_install() {
    ensure_base
    local conf port masq mode=self
    conf=$(hy_conf)
    install -d -m 751 "$ETC_DIR/hysteria"
    [[ -x $(HY_BIN) ]] || download_hysteria "$(HY_BIN)"
    server_host >/dev/null
    port_release hysteria
    ask_port port "UDP port" "$(kv_get "$conf" port 443)" udp hysteria
    ask masq "Site shown to unauthenticated visitors" "$(kv_get "$conf" masquerade news.ycombinator.com)"
    valid_domain "$masq" || die "Invalid domain name."
    ensure_selfsigned_cert
    if domain_cert_present && confirm "Use the certificate for $(kv_get "$ETC_DIR/server.conf" domain)?"; then mode=domain; fi
    kv_set "$conf" port "$port"
    kv_set "$conf" masquerade "$masq"
    kv_set "$conf" tls "$mode"
    touch "$(hy_users)"
    chmod 600 "$(hy_users)"
    [[ -s $(hy_users) ]] || echo "admin $(openssl rand -hex 16)" >>"$(hy_users)"
    port_open hysteria udp "$port"
    write_unit eyad-hysteria "Hysteria 2" "$(HY_BIN) server --config $(hy_yaml)" "$(low_port_caps)"
    hy_apply
    ok "Hysteria 2 is running."
    hy_show_user "$(awk 'NR==1{print $1}' "$(hy_users)")"
}

hy_require() { unit_exists eyad-hysteria || die "Install Hysteria 2 first."; }

hy_link() {
    local name=$1 pass host port query fp
    read -r _ pass < <(rec_get "$(hy_users)" "$name")
    port=$(kv_get "$(hy_conf)" port)
    if [[ $(kv_get "$(hy_conf)" tls) == domain ]]; then
        host=$(kv_get "$ETC_DIR/server.conf" domain)
        query="sni=$host"
    else
        host=$(kv_get "$ETC_DIR/server.conf" host)
        fp=$(openssl x509 -in "$(tls_dir)/self.crt" -noout -fingerprint -sha256)
        fp=${fp#*=}
        fp=${fp//:/}
        query="sni=eyadtech.local&insecure=1&pinSHA256=${fp,,}"
    fi
    echo "hysteria2://$name:$pass@$host:$port/?$query#$(urlencode "EYAD-$name-HY2")"
}

hy_show_user() {
    local file="$CLIENT_DIR/hysteria-$1.txt"
    rec_exists "$(hy_users)" "$1" || die "No such user."
    hy_link "$1" >"$file"
    chmod 600 "$file"
    printf '\n%sConnection link for %s%s\n' "$C_BLD" "$1" "$C_OFF"
    cat "$file"
    printf '\nSaved to %s\n' "$file"
}

hy_add_user() {
    hy_require
    local name users
    users=$(hy_users)
    ask_name name "New user name"
    ! rec_exists "$users" "$name" || die "That user already exists."
    cp -p "$users" "$users.bak"
    echo "$name $(openssl rand -hex 16)" >>"$users"
    ( hy_apply ) || { mv "$users.bak" "$users"; die "User was not added."; }
    rm -f "$users.bak"
    hy_show_user "$name"
}

hy_del_user() {
    hy_require
    local name users
    users=$(hy_users)
    rec_list "$users"
    ask_name name "User to remove"
    rec_exists "$users" "$name" || die "No such user."
    (( $(wc -l <"$users") > 1 )) || die "This is the last user. Remove Hysteria 2 instead."
    confirm "Remove $name?" || return 0
    cp -p "$users" "$users.bak"
    rec_del "$users" "$name"
    ( hy_apply ) || { mv "$users.bak" "$users"; die "User was not removed."; }
    rm -f "$users.bak" "$CLIENT_DIR/hysteria-$name.txt"
    ok "User $name removed."
}

hy_show_prompt() {
    hy_require
    local name
    rec_list "$(hy_users)"
    ask_name name "User"
    hy_show_user "$name"
}

hy_remove() {
    confirm "Remove Hysteria 2 and its users?" || return 0
    remove_unit eyad-hysteria
    port_release hysteria
    rm -rf "${ETC_DIR:?}/hysteria" "$(HY_BIN)"
    rm -f "$CLIENT_DIR"/hysteria-*.txt
    ok "Hysteria 2 removed."
}

# ===========================================================================
# SSH tunneling: OpenSSH, Dropbear, SSL/TLS (stunnel), WebSocket
# ===========================================================================
ssh_conf() { echo "$ETC_DIR/ssh/settings.conf"; }
ssh_get()  { kv_get "$(ssh_conf)" "$@"; }

ssh_unit_name() { if systemctl cat ssh.service &>/dev/null; then echo ssh; else echo sshd; fi; }
ssh_ports() { sshd -T 2>/dev/null | awk '$1=="port"{print $2}'; }

# Writes the managed sshd drop-in: extra ports plus restrictions for tunnel
# accounts. The file is only kept if sshd accepts the resulting configuration.
sshd_apply() {
    local extra backup="" p unit
    extra=$(ssh_get extra_ports)
    grep -Eqs '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config \
        || die "/etc/ssh/sshd_config does not include sshd_config.d; add the Include line first."
    mkdir -p /run/sshd "$(dirname "$SSHD_DROPIN")"
    if [[ -f $SSHD_DROPIN ]]; then backup=$(mktemp); cp -p "$SSHD_DROPIN" "$backup"; fi
    {
        echo "# Managed by EYAD TECH. Changes are overwritten."
        for p in $extra; do echo "Port $p"; done
        if getent group "$SSH_GROUP" >/dev/null; then
            cat <<EOF
Match Group $SSH_GROUP
    PasswordAuthentication yes
    AllowTcpForwarding local
    AllowAgentForwarding no
    X11Forwarding no
    PermitTunnel no
    PermitTTY no
    ForceCommand /bin/false
EOF
        fi
    } >"$SSHD_DROPIN"
    chmod 644 "$SSHD_DROPIN"

    if ! sshd -t; then
        if [[ -n $backup ]]; then mv "$backup" "$SSHD_DROPIN"; else rm -f "$SSHD_DROPIN"; fi
        die "sshd rejected the configuration; nothing was changed."
    fi
    [[ -z $backup ]] || rm -f "$backup"

    systemctl daemon-reload
    if systemctl is-active -q ssh.socket; then
        systemctl restart ssh.socket
    fi
    unit=$(ssh_unit_name)
    systemctl try-reload-or-restart "$unit"
}

# Declaring any Port overrides the default of 22, so ports that are only
# implicit must be listed in the drop-in as well.
ssh_add_port() {
    ensure_base
    local port current p list declared
    install -d -m 700 "$ETC_DIR/ssh"
    current=$(ssh_ports)
    [[ -n $current ]] || die "OpenSSH server is not available."
    echo "Current SSH ports: ${current//$'\n'/ }"
    ask_port port "Additional SSH port" 2222 tcp sshd
    list=$(ssh_get extra_ports)
    declared=$(grep -hiE '^[[:space:]]*Port[[:space:]]+[0-9]+' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' || true)
    if [[ -z $declared && -z $list ]]; then list=${current//$'\n'/ }; fi
    for p in $list; do [[ $p != "$port" ]] || die "Port $port is already configured."; done
    port_open sshd tcp "$port"
    kv_set "$(ssh_conf)" extra_ports "${list:+$list }$port"
    sshd_apply
    ok "SSH now also listens on $port. Existing ports remain open."
    warn "Allow the port in your provider's firewall and test a new login before relying on it."
}

ssh_remove_port() {
    local port list p keep=""
    list=$(ssh_get extra_ports)
    [[ -n $list ]] || die "No managed SSH ports."
    echo "Managed ports: $list"
    ask port "Port to remove"
    [[ " $list " == *" $port "* ]] || die "That port is not managed here."
    (( $(ssh_ports | wc -l) > 1 )) || die "Refusing to remove the only SSH port."
    warn "Make sure your current and future logins do not depend on port $port."
    confirm "Remove it?" || return 0
    for p in $list; do [[ $p == "$port" ]] || keep+="${keep:+ }$p"; done
    kv_set "$(ssh_conf)" extra_ports "$keep"
    sshd_apply
    if ssh_ports | grep -qx "$port"; then
        warn "Port $port is still declared elsewhere in the SSH configuration."
    else
        if ufw_active; then ufw delete allow "$port/tcp" >/dev/null 2>&1 || true; fi
        local tmp
        tmp=$(mktemp "$ETC_DIR/ports.XXXXXX")
        awk -v p="$port" '!($1=="sshd" && $3==p)' "$ETC_DIR/ports" >"$tmp"
        mv "$tmp" "$ETC_DIR/ports"
        ok "Port $port removed."
    fi
}

write_ws_proxy() {
    cat >"$LIB_DIR/ssh-ws.py" <<'PY'
#!/usr/bin/env python3
"""WebSocket-upgrade bridge for SSH tunneling clients.

Answers an HTTP Upgrade request with 101 and then relays the raw byte stream
to one fixed local SSH port, the convention used by SSH tunneling apps.
"""
import asyncio
import sys

LIMIT = 1024
RESPONSE = (b"HTTP/1.1 101 Switching Protocols\r\n"
            b"Upgrade: websocket\r\nConnection: Upgrade\r\n\r\n")


async def pipe(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except (ConnectionError, OSError):
        pass
    finally:
        writer.close()


async def handle(reader, writer, target, slots):
    if slots.locked():
        writer.close()
        return
    async with slots:
        try:
            request = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 15)
            if b"upgrade: websocket" not in request.lower():
                writer.write(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
                await writer.drain()
                writer.close()
                return
            up_reader, up_writer = await asyncio.open_connection("127.0.0.1", target)
            writer.write(RESPONSE)
            await writer.drain()
        except (asyncio.TimeoutError, asyncio.IncompleteReadError,
                asyncio.LimitOverrunError, ConnectionError, OSError):
            writer.close()
            return
        await asyncio.gather(pipe(reader, up_writer), pipe(up_reader, writer))


async def main(listen, target):
    slots = asyncio.Semaphore(LIMIT)
    server = await asyncio.start_server(
        lambda r, w: handle(r, w, target, slots), "0.0.0.0", listen)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main(int(sys.argv[1]), int(sys.argv[2])))
PY
    chmod 755 "$LIB_DIR/ssh-ws.py"
}

stunnel_render() {
    local cert key
    if domain_cert_present; then
        cert="$(tls_dir)/domain.crt" key="$(tls_dir)/domain.key"
    else
        cert="$(tls_dir)/self.crt" key="$(tls_dir)/self.key"
    fi
    cat <<EOF
foreground = yes
pid =
setuid = $SVC_USER
setgid = $SVC_USER
sslVersionMin = TLSv1.2
cert = $cert
key = $key
EOF
    if [[ -n $(ssh_get tls_port) ]]; then
        printf '\n[ssh-tls]\naccept = %s\nconnect = 127.0.0.1:%s\n' "$(ssh_get tls_port)" "$(ssh_get target_port)"
    fi
    if [[ -n $(ssh_get wss_port) ]]; then
        printf '\n[ssh-wss]\naccept = %s\nconnect = 127.0.0.1:%s\n' "$(ssh_get wss_port)" "$(ssh_get ws_port)"
    fi
}

sshstack_install() {
    ensure_base
    local conf port target
    conf=$(ssh_conf)
    install -d -m 700 "$ETC_DIR/ssh"
    pkg_install openssh-server
    server_host >/dev/null
    getent group "$SSH_GROUP" >/dev/null || groupadd --system "$SSH_GROUP"
    grep -qx /bin/false /etc/shells || echo /bin/false >>/etc/shells
    sshd_apply
    target=$(ssh_ports | head -n1)
    kv_set "$conf" target_port "$target"
    port_release sshtunnel

    if confirm "Enable Dropbear?"; then
        pkg_install dropbear-bin
        ask_port port "Dropbear port" "$(ssh_get dropbear_port 109)" tcp sshtunnel
        install -d -m 700 /etc/dropbear
        port_open sshtunnel tcp "$port"
        kv_set "$conf" dropbear_port "$port"
        write_unit eyad-dropbear "Dropbear SSH" "$(command -v dropbear) -F -E -R -w -k -p $port"
        service_start eyad-dropbear
    else
        remove_unit eyad-dropbear
        kv_set "$conf" dropbear_port ""
    fi

    kv_set "$conf" ws_port ""
    if confirm "Enable SSH over WebSocket?"; then
        pkg_install python3
        ask_port port "WebSocket port" 8880 tcp sshtunnel
        port_open sshtunnel tcp "$port"
        kv_set "$conf" ws_port "$port"
        write_ws_proxy
        write_unit eyad-ssh-ws "SSH over WebSocket" "$(command -v python3) $LIB_DIR/ssh-ws.py $port $target" "$(low_port_caps)"
        service_start eyad-ssh-ws
    else
        remove_unit eyad-ssh-ws
    fi

    kv_set "$conf" tls_port ""
    kv_set "$conf" wss_port ""
    if confirm "Enable SSH over SSL/TLS?"; then
        ask_port port "SSL port" 444 tcp sshtunnel
        port_open sshtunnel tcp "$port"
        kv_set "$conf" tls_port "$port"
    fi
    if [[ -n $(ssh_get ws_port) ]] && confirm "Enable WebSocket over SSL/TLS?"; then
        while true; do
            ask_port port "Secure WebSocket port" 445 tcp sshtunnel
            [[ $port != "$(ssh_get tls_port)" ]] && break
            warn "Choose a port different from the SSL port."
        done
        port_open sshtunnel tcp "$port"
        kv_set "$conf" wss_port "$port"
    fi
    if [[ -n $(ssh_get tls_port)$(ssh_get wss_port) ]]; then
        pkg_install stunnel4
        ensure_selfsigned_cert
        stunnel_render >"$ETC_DIR/ssh/stunnel.conf"
        chmod 600 "$ETC_DIR/ssh/stunnel.conf"
        write_unit eyad-stunnel "SSL/TLS tunnel" "$(command -v stunnel4) $ETC_DIR/ssh/stunnel.conf"
        service_start eyad-stunnel
    else
        remove_unit eyad-stunnel
    fi
    kv_set "$conf" installed yes
    ok "SSH tunneling is ready."
    ssh_show_ports
}

ssh_show_ports() {
    printf '\n  Server      : %s\n' "$(kv_get "$ETC_DIR/server.conf" host)"
    printf '  OpenSSH     : %s\n' "$(ssh_ports | tr '\n' ' ')"
    printf '  Dropbear    : %s\n' "$(ssh_get dropbear_port disabled)"
    printf '  WebSocket   : %s\n' "$(ssh_get ws_port disabled)"
    printf '  SSL/TLS     : %s\n' "$(ssh_get tls_port disabled)"
    printf '  Secure WS   : %s\n' "$(ssh_get wss_port disabled)"
}

ssh_require() { [[ $(ssh_get installed) == yes ]] || die "Set up SSH tunneling first."; }

tunnel_users() { getent group "$SSH_GROUP" | awk -F: '{gsub(",","\n",$4); if($4!="") print $4}'; }
is_tunnel_user() { id -nG "$1" 2>/dev/null | tr ' ' '\n' | grep -qx "$SSH_GROUP"; }

ask_tunnel_user() {
    local -n _user=$1
    local _value
    ask_name _value "User name"
    is_tunnel_user "$_value" || die "$_value is not a tunnel account."
    _user=$_value
}

ask_password() {
    local -n _pass=$1
    local _value
    read -rsp "Password (blank to generate): " _value || die "Input closed."
    echo
    [[ -n $_value ]] || _value=$(openssl rand -hex 8)
    (( ${#_value} >= 8 )) || die "Use at least 8 characters."
    [[ $_value != *:* ]] || die "The ':' character is not allowed."
    _pass=$_value
}

ssh_add_user() {
    ssh_require
    local name pass days expiry
    ask_name name "New user name"
    ! id "$name" &>/dev/null || die "An account named $name already exists."
    ask_password pass
    ask days "Valid for how many days" 30
    [[ $days =~ ^[1-9][0-9]{0,3}$ ]] || die "Enter a number of days."
    expiry=$(date -d "+$days days" +%F)
    useradd --no-create-home --shell /bin/false --gid "$SSH_GROUP" --expiredate "$expiry" "$name"
    if ! printf '%s:%s\n' "$name" "$pass" | chpasswd; then
        userdel "$name"
        die "Password was rejected by the system."
    fi
    ok "Account created."
    ssh_show_ports
    printf '  Username    : %s\n  Password    : %s\n  Expires     : %s\n' "$name" "$pass" "$expiry"
}

ssh_list_users() {
    local user expiry state
    printf '%-24s %-14s %s\n' USER EXPIRES STATE
    while read -r user; do
        [[ -n $user ]] || continue
        expiry=$(getent shadow "$user" | cut -d: -f8)
        state=active
        if [[ -n $expiry ]]; then
            (( expiry > $(date +%s) / 86400 )) || state=expired
            expiry=$(date -u -d "@$((expiry * 86400))" +%F)
        fi
        [[ $(getent shadow "$user" | cut -d: -f2) != '!'* ]] || state=locked
        printf '%-24s %-14s %s\n' "$user" "${expiry:-never}" "$state"
    done < <(tunnel_accounts)
}

# Members listed in the group plus accounts using it as their primary group.
tunnel_accounts() {
    local gid
    gid=$(getent group "$SSH_GROUP" | cut -d: -f3) || return 0
    { getent passwd | awk -F: -v g="$gid" '$4==g{print $1}'; tunnel_users; } | sort -u
}

ssh_passwd_user() {
    ssh_require
    local name pass
    ask_tunnel_user name
    ask_password pass
    printf '%s:%s\n' "$name" "$pass" | chpasswd
    ok "New password for $name: $pass"
}

ssh_renew_user() {
    ssh_require
    local name days
    ask_tunnel_user name
    ask days "Days from today" 30
    [[ $days =~ ^[1-9][0-9]{0,3}$ ]] || die "Enter a number of days."
    usermod --expiredate "$(date -d "+$days days" +%F)" "$name"
    ok "$name is valid until $(date -d "+$days days" +%F)."
}

ssh_toggle_lock() {
    ssh_require
    local name
    ask_tunnel_user name
    if [[ $(getent shadow "$name" | cut -d: -f2) == '!'* ]]; then
        usermod --unlock "$name"
        ok "$name unlocked."
    else
        usermod --lock "$name"
        pkill -KILL -u "$name" 2>/dev/null || true
        ok "$name locked and disconnected."
    fi
}

ssh_del_user() {
    ssh_require
    local name
    ssh_list_users
    ask_tunnel_user name
    confirm "Delete $name?" || return 0
    pkill -KILL -u "$name" 2>/dev/null || true
    userdel "$name"
    ok "$name deleted."
}

sshstack_remove() {
    confirm "Remove SSH tunneling services and ALL tunnel accounts? Normal SSH access stays." || return 0
    local user
    while read -r user; do
        [[ -n $user ]] || continue
        pkill -KILL -u "$user" 2>/dev/null || true
        userdel "$user"
    done < <(tunnel_accounts)
    remove_unit eyad-dropbear
    remove_unit eyad-ssh-ws
    remove_unit eyad-stunnel
    port_release sshtunnel
    getent group "$SSH_GROUP" >/dev/null && groupdel "$SSH_GROUP"
    if [[ -f $(ssh_conf) ]]; then
        local extra
        extra=$(ssh_get extra_ports)
        rm -f "$ETC_DIR/ssh/stunnel.conf" "$(ssh_conf)" "$LIB_DIR/ssh-ws.py"
        [[ -z $extra ]] || kv_set "$(ssh_conf)" extra_ports "$extra"
        sshd_apply
    fi
    ok "SSH tunneling removed."
}

# ===========================================================================
# WireGuard
# ===========================================================================
wg_settings() { echo "$ETC_DIR/wireguard/settings.conf"; }
wg_peers()    { echo "$ETC_DIR/wireguard/peers"; }   # name ip public_key preshared_key
wg_get()      { kv_get "$(wg_settings)" "$@"; }

wg_render() {
    local iface name ip pub psk
    iface=$(wg_get iface)
    cat <<EOF
# Managed by EYAD TECH. Changes are overwritten.
[Interface]
Address = $WG_NET.1/24
ListenPort = $(wg_get port)
PrivateKey = $(wg_get private)
PostUp = iptables -I FORWARD -i %i -j ACCEPT; iptables -I FORWARD -o %i -j ACCEPT; iptables -t nat -A POSTROUTING -s $WG_NET.0/24 -o $iface -j MASQUERADE
PostDown = iptables -D FORWARD -i %i -j ACCEPT; iptables -D FORWARD -o %i -j ACCEPT; iptables -t nat -D POSTROUTING -s $WG_NET.0/24 -o $iface -j MASQUERADE
EOF
    while read -r name ip pub psk; do
        printf '\n# %s\n[Peer]\nPublicKey = %s\nPresharedKey = %s\nAllowedIPs = %s/32\n' "$name" "$pub" "$psk" "$ip"
    done <"$(wg_peers)"
}

wg_apply() {
    install -d -m 700 "$WG_DIR"
    wg_render >"$WG_DIR/$WG_IF.conf"
    chmod 600 "$WG_DIR/$WG_IF.conf"
    if systemctl is-active -q "wg-quick@$WG_IF"; then
        wg syncconf "$WG_IF" <(wg-quick strip "$WG_IF")
    else
        service_start "wg-quick@$WG_IF"
    fi
}

wg_next_ip() {
    local i
    for i in $(seq 2 254); do
        if ! awk -v ip="$WG_NET.$i" '$2==ip{f=1} END{exit !f}' "$(wg_peers)"; then
            echo "$WG_NET.$i"
            return 0
        fi
    done
    die "The WireGuard address pool is full."
}

wg_install() {
    ensure_base
    local conf port iface
    conf=$(wg_settings)
    pkg_install wireguard-tools qrencode
    install -d -m 700 "$ETC_DIR/wireguard"
    server_host >/dev/null
    port_release wireguard
    ask_port port "UDP port" "$(wg_get port 51820)" udp wireguard
    iface=$(default_iface)
    [[ -n $iface ]] || die "No default network interface found."
    [[ -n $(wg_get private) ]] || kv_set "$conf" private "$(wg genkey)"
    kv_set "$conf" port "$port"
    kv_set "$conf" iface "$iface"
    touch "$(wg_peers)"
    chmod 600 "$(wg_peers)"
    enable_forwarding
    port_open wireguard udp "$port"
    # A restart is needed so that port and NAT changes take effect.
    systemctl stop "wg-quick@$WG_IF" 2>/dev/null || true
    wg_apply
    ok "WireGuard is running on UDP $port."
    [[ -s $(wg_peers) ]] || info "Add a client from the WireGuard menu."
}

wg_require() { [[ -f $(wg_settings) && -f $WG_DIR/$WG_IF.conf ]] || die "Install WireGuard first."; }

wg_add_client() {
    wg_require
    local name ip priv pub psk file
    ask_name name "Client name"
    ! rec_exists "$(wg_peers)" "$name" || die "That client already exists."
    ip=$(wg_next_ip)
    priv=$(wg genkey)
    pub=$(wg pubkey <<<"$priv")
    psk=$(wg genpsk)
    file="$CLIENT_DIR/wg-$name.conf"
    cat >"$file" <<EOF
[Interface]
PrivateKey = $priv
Address = $ip/32
DNS = 1.1.1.1, 1.0.0.1

[Peer]
PublicKey = $(wg pubkey <<<"$(wg_get private)")
PresharedKey = $psk
Endpoint = $(kv_get "$ETC_DIR/server.conf" host):$(wg_get port)
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
EOF
    chmod 600 "$file"
    echo "$name $ip $pub $psk" >>"$(wg_peers)"
    wg_apply
    ok "Client $name added. Configuration: $file"
    qrencode -t ansiutf8 <"$file"
}

wg_show_client() {
    wg_require
    local name file
    rec_list "$(wg_peers)"
    ask_name name "Client"
    file="$CLIENT_DIR/wg-$name.conf"
    [[ -f $file ]] || die "No configuration file for $name."
    cat "$file"
    qrencode -t ansiutf8 <"$file"
}

wg_del_client() {
    wg_require
    local name
    rec_list "$(wg_peers)"
    ask_name name "Client to remove"
    rec_exists "$(wg_peers)" "$name" || die "No such client."
    confirm "Remove $name?" || return 0
    rec_del "$(wg_peers)" "$name"
    rm -f "$CLIENT_DIR/wg-$name.conf"
    wg_apply
    ok "Client $name removed."
}

wg_remove() {
    confirm "Remove the WireGuard server and all its clients?" || return 0
    systemctl disable -q --now "wg-quick@$WG_IF" 2>/dev/null || true
    port_release wireguard
    rm -f "$WG_DIR/$WG_IF.conf" "$CLIENT_DIR"/wg-*.conf
    rm -rf "${ETC_DIR:?}/wireguard"
    ok "WireGuard removed."
}

# ===========================================================================
# OpenVPN
# ===========================================================================
ovpn_dir()  { echo "$ETC_DIR/openvpn"; }
ovpn_get()  { kv_get "$(ovpn_dir)/settings.conf" "$@"; }
OVPN_CRL() { echo "$(dirname "$OVPN_DIR")/eyad-crl.pem"; }
OVPN_UNIT="openvpn-server@eyad"

easyrsa() {
    EASYRSA_BATCH=1 EASYRSA_PKI="$(ovpn_dir)/pki" EASYRSA_ALGO=ec EASYRSA_CURVE=prime256v1 \
    EASYRSA_CERT_EXPIRE=1825 EASYRSA_CRL_DAYS=3650 \
        /usr/share/easy-rsa/easyrsa "$@" >>"$LOG_FILE" 2>&1
}

ovpn_publish_crl() {
    easyrsa gen-crl
    install -m 644 "$(ovpn_dir)/pki/crl.pem" "$(OVPN_CRL)"
}

ovpn_render() {
    local proto port
    proto=$(ovpn_get proto)
    port=$(ovpn_get port)
    cat <<EOF
# Managed by EYAD TECH. Changes are overwritten.
port $port
proto $proto
dev tun-eyad
dev-type tun
topology subnet
server $OVPN_NET 255.255.255.0
ca $(ovpn_dir)/pki/ca.crt
cert $(ovpn_dir)/pki/issued/server.crt
key $(ovpn_dir)/pki/private/server.key
tls-crypt $(ovpn_dir)/tc.key
crl-verify $(OVPN_CRL)
dh none
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305
auth SHA256
tls-version-min 1.2
remote-cert-tls client
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 1.1.1.1"
push "dhcp-option DNS 1.0.0.1"
keepalive 10 120
user nobody
group nogroup
persist-key
persist-tun
verb 3
EOF
    [[ $proto != udp ]] || echo "explicit-exit-notify 1"
}

write_ovpn_nat() {
    local iface=$1 dropin="$UNIT_DIR/$OVPN_UNIT.service.d"
    cat >"$LIB_DIR/ovpn-nat.sh" <<EOF
#!/bin/sh
# Adds or removes the forwarding and NAT rules for the OpenVPN subnet.
rule() {
    table=\$1; chain=\$2; shift 2
    if [ "\$action" = up ]; then
        iptables -t "\$table" -C "\$chain" "\$@" 2>/dev/null || iptables -t "\$table" -I "\$chain" "\$@"
    else
        iptables -t "\$table" -D "\$chain" "\$@" 2>/dev/null || true
    fi
}
action=\$1
rule filter FORWARD -i tun-eyad -j ACCEPT
rule filter FORWARD -o tun-eyad -j ACCEPT
rule nat POSTROUTING -s $OVPN_NET/24 -o $iface -j MASQUERADE
EOF
    chmod 755 "$LIB_DIR/ovpn-nat.sh"
    install -d -m 755 "$dropin"
    printf '[Service]\nExecStartPost=%s up\nExecStopPost=%s down\n' \
        "$LIB_DIR/ovpn-nat.sh" "$LIB_DIR/ovpn-nat.sh" >"$dropin/eyad-nat.conf"
    chmod 644 "$dropin/eyad-nat.conf"
    systemctl daemon-reload
}

ovpn_install() {
    ensure_base
    local conf proto port iface dir
    dir=$(ovpn_dir)
    conf="$dir/settings.conf"
    pkg_install openvpn easy-rsa
    install -d -m 700 "$dir"
    server_host >/dev/null
    port_release openvpn
    ask proto "Protocol (udp/tcp)" "$(ovpn_get proto udp)"
    [[ $proto == udp || $proto == tcp ]] || die "Protocol must be udp or tcp."
    ask_port port "Port" "$(ovpn_get port 1194)" "$proto" openvpn
    iface=$(default_iface)
    [[ -n $iface ]] || die "No default network interface found."

    if [[ ! -f $dir/pki/issued/server.crt ]]; then
        info "Creating the certificate authority"
        rm -rf "${dir:?}/pki"
        easyrsa init-pki
        EASYRSA_REQ_CN="EYAD TECH CA" easyrsa build-ca nopass
        easyrsa build-server-full server nopass
    fi
    [[ -f $dir/tc.key ]] || openvpn --genkey secret "$dir/tc.key"
    install -d -m 755 "$(dirname "$OVPN_DIR")"
    install -d -m 750 "$OVPN_DIR"
    ovpn_publish_crl

    kv_set "$conf" proto "$proto"
    kv_set "$conf" port "$port"
    ovpn_render >"$OVPN_DIR/eyad.conf"
    chmod 600 "$OVPN_DIR/eyad.conf"
    enable_forwarding
    systemctl stop "$OVPN_UNIT" 2>/dev/null || true
    write_ovpn_nat "$iface"
    port_open openvpn "$proto" "$port"
    service_start "$OVPN_UNIT"
    ok "OpenVPN is running on $port/$proto."
}

ovpn_require() { [[ -f $OVPN_DIR/eyad.conf && -f $(ovpn_dir)/pki/ca.crt ]] || die "Install OpenVPN first."; }

ovpn_clients() {
    local index
    index="$(ovpn_dir)/pki/index.txt"
    [[ -f $index ]] || return 0
    awk -F'\t' '$1=="V"{n=$NF; sub(/^.*CN=/,"",n); if(n!="server") print n}' "$index"
}

ovpn_write_profile() {
    local name=$1 dir file proto
    dir=$(ovpn_dir)
    file="$CLIENT_DIR/$name.ovpn"
    proto=$(ovpn_get proto)
    {
        cat <<EOF
client
dev tun
proto $proto
remote $(kv_get "$ETC_DIR/server.conf" host) $(ovpn_get port)
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305
auth SHA256
setenv opt block-outside-dns
verb 3
<ca>
EOF
        cat "$dir/pki/ca.crt"
        echo "</ca>"
        echo "<cert>"
        openssl x509 -in "$dir/pki/issued/$name.crt"
        echo "</cert>"
        echo "<key>"
        cat "$dir/pki/private/$name.key"
        echo "</key>"
        echo "<tls-crypt>"
        cat "$dir/tc.key"
        echo "</tls-crypt>"
    } >"$file"
    chmod 600 "$file"
    echo "$file"
}

ovpn_add_client() {
    ovpn_require
    local name
    ask_name name "Client name"
    [[ $name != server ]] || die "That name is reserved."
    ! ovpn_clients | grep -qx "$name" || die "That client already exists."
    easyrsa build-client-full "$name" nopass
    ok "Client profile: $(ovpn_write_profile "$name")"
}

ovpn_export_client() {
    ovpn_require
    local name
    ovpn_clients | sed 's/^/  - /'
    ask_name name "Client"
    ovpn_clients | grep -qx "$name" || die "No such client."
    ok "Client profile: $(ovpn_write_profile "$name")"
}

ovpn_revoke_client() {
    ovpn_require
    local name
    ovpn_clients | sed 's/^/  - /'
    ask_name name "Client to revoke"
    ovpn_clients | grep -qx "$name" || die "No such client."
    confirm "Revoke $name permanently?" || return 0
    easyrsa revoke "$name"
    ovpn_publish_crl
    rm -f "$CLIENT_DIR/$name.ovpn"
    systemctl restart "$OVPN_UNIT"
    ok "$name revoked."
}

ovpn_remove() {
    confirm "Remove the OpenVPN server, its certificate authority and all clients?" || return 0
    local name
    while read -r name; do rm -f "$CLIENT_DIR/$name.ovpn"; done < <(ovpn_clients)
    systemctl disable -q --now "$OVPN_UNIT" 2>/dev/null || true
    port_release openvpn
    rm -rf "${UNIT_DIR:?}/$OVPN_UNIT.service.d" "${ETC_DIR:?}/openvpn"
    rm -f "$OVPN_DIR/eyad.conf" "$(OVPN_CRL)" "$LIB_DIR/ovpn-nat.sh"
    systemctl daemon-reload
    ok "OpenVPN removed."
}

# ===========================================================================
# Server administration
# ===========================================================================
system_info() {
    local os
    os=$(. /etc/os-release && echo "$PRETTY_NAME")
    printf '  Hostname  : %s\n  OS        : %s\n  Kernel    : %s (%s)\n' "$(hostname)" "$os" "$(uname -r)" "$(uname -m)"
    printf '  Uptime    : %s\n' "$(uptime -p)"
    printf '  Load      : %s\n' "$(cut -d' ' -f1-3 /proc/loadavg)"
    printf '  CPU cores : %s\n' "$(nproc)"
    printf '  Memory    : %s\n' "$(free -h | awk '/^Mem:/{print $3" used of "$2}')"
    printf '  Swap      : %s\n' "$(free -h | awk '/^Swap:/{print $3" used of "$2}')"
    printf '  Disk (/)  : %s\n' "$(df -h / | awk 'NR==2{print $3" used of "$2" ("$5")"}')"
    printf '  Public IP : %s\n' "$(detect_ip)"
}

system_upgrade() {
    confirm "Update all system packages now?" || return 0
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o DPkg::Lock::Timeout=180 update
    apt-get -o DPkg::Lock::Timeout=180 -o Dpkg::Options::=--force-confold upgrade -y
    if [[ -f /var/run/reboot-required ]]; then warn "A reboot is required to finish the update."; fi
}

enable_bbr() {
    modprobe tcp_bbr 2>/dev/null || true
    grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control || die "This kernel does not provide BBR."
    printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' >"$SYSCTL_DIR/60-eyad-bbr.conf"
    chmod 644 "$SYSCTL_DIR/60-eyad-bbr.conf"
    sysctl -q -p "$SYSCTL_DIR/60-eyad-bbr.conf"
    ok "BBR congestion control is active."
}

create_swap() {
    local size file=/swapfile
    [[ -z $(swapon --show --noheadings) ]] || die "Swap is already configured."
    [[ ! -e $file ]] || die "$file already exists."
    ask size "Swap size in GB" 1
    [[ $size =~ ^[1-9]$|^1[0-6]$ ]] || die "Choose 1-16."
    (( $(df -BG --output=avail / | tail -n1 | tr -dc '0-9') > size + 1 )) || die "Not enough free disk space."
    fallocate -l "${size}G" "$file"
    chmod 600 "$file"
    mkswap "$file" >/dev/null
    swapon "$file" || { rm -f "$file"; die "This system does not allow a swap file."; }
    grep -q "^$file " /etc/fstab || echo "$file none swap sw 0 0" >>/etc/fstab
    ok "${size} GB swap enabled."
}

set_timezone() {
    local zone
    ask zone "Time zone (for example Africa/Casablanca)" "$(timedatectl show -p Timezone --value)"
    timedatectl set-timezone "$zone"
    ok "Time zone set to $zone."
}

firewall_enable() {
    ensure_base
    pkg_install ufw
    local port proto
    for port in $(ssh_ports); do ufw allow "$port/tcp" >/dev/null; done
    if [[ -n ${SSH_CONNECTION:-} ]]; then ufw allow "${SSH_CONNECTION##* }/tcp" >/dev/null; fi
    if [[ -f $ETC_DIR/ports ]]; then
        while read -r _ proto port; do ufw allow "$port/$proto" >/dev/null; done <"$ETC_DIR/ports"
    fi
    if [[ -d /etc/letsencrypt/live/eyad-tech ]]; then ufw allow 80/tcp >/dev/null; fi
    ufw show added
    warn "Any other service on this server that is not listed above will be blocked."
    confirm "Enable the firewall with these rules?" || return 0
    ufw --force enable
}

install_fail2ban() {
    ensure_base
    pkg_install fail2ban python3-systemd
    local ports
    ports=$(ssh_ports | paste -sd, -)
    install -d -m 755 /etc/fail2ban/jail.d
    printf '[sshd]\nenabled = true\nbackend = systemd\nport = %s\nmaxretry = 5\nfindtime = 10m\nbantime = 1h\n' \
        "${ports:-ssh}" >/etc/fail2ban/jail.d/eyad-tech.conf
    chmod 644 /etc/fail2ban/jail.d/eyad-tech.conf
    service_start fail2ban
    ok "Fail2ban is protecting SSH."
}

change_server_address() {
    ensure_base
    local host
    ask host "Public IP or domain used in client configurations" "$(kv_get "$ETC_DIR/server.conf" host "$(detect_ip)")"
    valid_host "$host" || die "Invalid address."
    kv_set "$ETC_DIR/server.conf" host "$host"
    ok "Saved. Display or export client configurations again to pick up the change."
}

reboot_server() { confirm "Reboot the server now?" && systemctl reboot; }

# ===========================================================================
# Monitoring
# ===========================================================================
managed_services() {
    local unit
    for unit in eyad-xray eyad-hysteria eyad-dropbear eyad-ssh-ws eyad-stunnel; do
        ! unit_exists "$unit" || echo "$unit"
    done
    [[ ! -f $WG_DIR/$WG_IF.conf ]] || echo "wg-quick@$WG_IF"
    [[ ! -f $OVPN_DIR/eyad.conf ]] || echo "$OVPN_UNIT"
}

service_status() {
    local unit state color
    local ssh_unit
    ssh_unit=$(ssh_unit_name)
    printf '%-28s %s\n' SERVICE STATE
    for unit in "$ssh_unit" $(managed_services); do
        state=$(systemctl is-active "$unit" 2>/dev/null || true)
        color=$C_RED
        [[ $state != active ]] || color=$C_GRN
        printf '%-28s %s%s%s\n' "$unit" "$color" "${state:-unknown}" "$C_OFF"
    done
}

show_ports() {
    echo "Ports assigned by EYAD TECH:"
    if [[ -s $ETC_DIR/ports ]]; then column -t "$ETC_DIR/ports"; else echo "  (none)"; fi
    printf '\nListening sockets:\n'
    ss -lntup
}

choose_service() {
    local -n _svc=$1
    local _list _i _choice
    mapfile -t _list < <(managed_services)
    (( ${#_list[@]} )) || die "No managed services installed."
    for _i in "${!_list[@]}"; do echo "  $((_i + 1))) ${_list[_i]}"; done
    ask _choice "Service number"
    [[ $_choice =~ ^[1-9][0-9]?$ ]] && (( _choice <= ${#_list[@]} )) || die "Invalid choice."
    _svc=${_list[_choice - 1]}
}

show_logs() { local svc; choose_service svc; journalctl -u "$svc" -n 60 --no-pager; }
restart_one() { local svc; choose_service svc; service_start "$svc"; ok "$svc restarted."; }

restart_all() {
    local unit failed=0
    for unit in $(managed_services); do
        if systemctl restart "$unit"; then ok "$unit restarted."; else warn "$unit failed."; failed=1; fi
    done
    return "$failed"
}

active_connections() {
    echo "Logged-in tunnel accounts:"
    local user count any=0
    while read -r user; do
        [[ -n $user ]] || continue
        count=$(ps -u "$user" --no-headers 2>/dev/null | wc -l || true)
        if (( count > 0 )); then echo "  $user: $count process(es)"; any=1; fi
    done < <(tunnel_accounts)
    (( any )) || echo "  none (Dropbear sessions without a command may not be listed)"
    if [[ -f $WG_DIR/$WG_IF.conf ]]; then
        printf '\nWireGuard peers:\n'
        wg show "$WG_IF" || true
    fi
    if [[ -f /run/openvpn-server/status-eyad.log ]]; then
        printf '\nOpenVPN status:\n'
        cat /run/openvpn-server/status-eyad.log
    fi
    printf '\nEstablished TCP connections per local port:\n'
    ss -Hnt state established | awk '{n=split($3,a,":"); c[a[n]]++} END{for(p in c) print "  port "p": "c[p]}' | sort -k4 -nr | head -n 15
}

# ===========================================================================
# Maintenance
# ===========================================================================
BACKUP_PATHS=(etc/eyad-tech etc/wireguard/wg-eyad.conf etc/openvpn/server/eyad.conf etc/openvpn/eyad-crl.pem root/eyad-tech-clients)

backup_create() {
    local file path present=()
    install -d -m 700 "$BACKUP_DIR"
    for path in "${BACKUP_PATHS[@]}"; do [[ ! -e /$path ]] || present+=("$path"); done
    (( ${#present[@]} )) || die "Nothing to back up yet."
    file="$BACKUP_DIR/eyad-$(date +%Y%m%d-%H%M%S).tar.gz"
    tar -czf "$file" -C / "${present[@]}"
    chmod 600 "$file"
    ok "Backup written to $file"
    warn "It contains private keys. System accounts used for SSH tunneling are not included."
}

# Accepts only regular files and directories under the managed locations.
backup_is_safe() {
    local listing entry allowed path
    listing=$(tar -tzf "$1") || return 1
    while IFS= read -r entry; do
        [[ $entry != /* && "/$entry/" != *"/../"* ]] || return 1
        allowed=0
        for path in "${BACKUP_PATHS[@]}"; do
            if [[ ${entry%/} == "$path" || $entry == "$path/"* ]]; then allowed=1; break; fi
        done
        (( allowed )) || return 1
    done <<<"$listing"
    ! tar -tvzf "$1" | grep -qv '^[-d]'
}

fix_permissions() {
    local dir
    chmod 751 "$ETC_DIR"
    for dir in xray hysteria; do
        [[ -d $ETC_DIR/$dir ]] || continue
        chmod 751 "$ETC_DIR/$dir"
        find "$ETC_DIR/$dir" -type f \( -name config.json -o -name config.yaml \) \
            -exec chown "root:$SVC_USER" {} + -exec chmod 640 {} +
    done
    [[ ! -d $(tls_dir) ]] || secure_tls_files
}

backup_restore() {
    local file
    ls -1 "$BACKUP_DIR"/*.tar.gz 2>/dev/null || true
    ask file "Backup file to restore"
    [[ -f $file ]] || die "File not found."
    backup_is_safe "$file" || die "The archive contains unexpected entries and was rejected."
    warn "Restore onto a server where the same components are already installed."
    confirm "Overwrite the current configuration?" || return 0
    ensure_base
    tar -xzf "$file" -C / --no-same-owner
    fix_permissions
    restart_all
    ok "Configuration restored."
}

# Replaces a core binary and rolls back if the service does not come up.
update_binary() {
    local label=$1 bin=$2 unit=$3 downloader=$4
    [[ -x $bin ]] || return 0
    cp -p "$bin" "$bin.previous"
    "$downloader" "$bin.new"
    mv "$bin.new" "$bin"
    if ( service_start "$unit" ); then
        rm -f "$bin.previous"
        ok "$label updated."
    else
        mv "$bin.previous" "$bin"
        systemctl restart "$unit" || true
        die "$label update failed; the previous version was restored."
    fi
}

update_cores() {
    ensure_base
    [[ -x $(XRAY_BIN) || -x $(HY_BIN) ]] || die "Neither Xray nor Hysteria 2 is installed."
    update_binary "Xray" "$(XRAY_BIN)" eyad-xray download_xray
    update_binary "Hysteria 2" "$(HY_BIN)" eyad-hysteria download_hysteria
}

repo_configured() { [[ $GITHUB_REPO =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ && $GITHUB_REPO != YOUR_GITHUB_USERNAME/* ]]; }

self_update() {
    repo_configured || die "Set GITHUB_REPO at the top of the script to enable updates."
    ensure_base
    local tmp new_version
    tmp=$(mktemp)
    fetch "https://raw.githubusercontent.com/$GITHUB_REPO/$GITHUB_BRANCH/Install.sh" "$tmp"
    head -n 2 "$tmp" | grep -q "EYAD TECH" || die "The downloaded file is not an EYAD TECH script."
    bash -n "$tmp" || die "The downloaded script has syntax errors."
    new_version=$(awk -F'"' '/^VERSION=/{print $2; exit}' "$tmp")
    if cmp -s "$tmp" "$BIN_PATH"; then rm -f "$tmp"; ok "Already up to date ($VERSION)."; return 0; fi
    confirm "Replace version $VERSION with ${new_version:-unknown} from $GITHUB_REPO?" || { rm -f "$tmp"; return 0; }
    install -m 755 "$tmp" "$BIN_PATH.new"
    mv "$BIN_PATH.new" "$BIN_PATH"
    rm -f "$tmp"
    ok "Updated. Exit and run 'eyad' again."
}

uninstall_all() {
    local word
    warn "This removes every EYAD TECH service, user, key and the console itself."
    warn "Installed system packages, backups and OpenSSH access are kept."
    ask word "Type REMOVE to continue"
    [[ $word == REMOVE ]] || return 0
    confirm_all=1
    [[ ! -d $ETC_DIR/xray ]] || xray_remove
    [[ ! -d $ETC_DIR/hysteria ]] || hy_remove
    [[ ! -d $ETC_DIR/wireguard ]] || wg_remove
    [[ ! -d $ETC_DIR/openvpn ]] || ovpn_remove
    [[ $(ssh_get installed) != yes ]] || sshstack_remove
    if [[ -n $(ssh_get extra_ports) ]]; then
        warn "Keeping $SSHD_DROPIN so that your extra SSH ports stay reachable."
    else
        rm -f "$SSHD_DROPIN"
    fi
    rm -f "$SYSCTL_DIR/60-eyad-forward.conf" "$SYSCTL_DIR/60-eyad-bbr.conf" \
        /etc/fail2ban/jail.d/eyad-tech.conf /etc/letsencrypt/renewal-hooks/deploy/eyad-tech.sh
    rm -rf "${ETC_DIR:?}" "${LIB_DIR:?}" "$BIN_PATH"
    id "$SVC_USER" &>/dev/null && userdel "$SVC_USER"
    ok "EYAD TECH has been removed."
}

# ===========================================================================
# Menus
# ===========================================================================
# menu "Title" "Label|function" ...   Entries ending in '>' open submenus.
menu() {
    local title=$1 choice i label action
    shift
    local entries=("$@")
    while true; do
        header "$title"
        for i in "${!entries[@]}"; do
            printf '  %2d) %s\n' "$((i + 1))" "${entries[i]%%|*}"
        done
        printf '   0) Back / Exit\n\n'
        read -rp "Select: " choice || return 0
        [[ $choice != 0 ]] || return 0
        if [[ ! $choice =~ ^[1-9][0-9]?$ ]] || (( choice > ${#entries[@]} )); then
            warn "Invalid selection."
            sleep 1
            continue
        fi
        label=${entries[choice - 1]%%|*}
        action=${entries[choice - 1]##*|}
        if [[ $label == *">" ]]; then
            "$action"
        else
            header "$label"
            run_action "$action"
            [[ -x $BIN_PATH || $action != uninstall_all ]] || exit 0
        fi
    done
}

menu_xray() {
    menu "Xray (VLESS, VMess, Trojan, Shadowsocks)" \
        "Install / reconfigure|xray_install" "Add user|xray_add_user" "Show user links|xray_show_prompt" \
        "Remove user|xray_del_user" "Remove Xray|xray_remove"
}
menu_hysteria() {
    menu "Hysteria 2" \
        "Install / reconfigure|hy_install" "Add user|hy_add_user" "Show user link|hy_show_prompt" \
        "Remove user|hy_del_user" "Remove Hysteria 2|hy_remove"
}
menu_ssh() {
    menu "SSH Tunneling (OpenSSH, Dropbear, SSL, WebSocket)" \
        "Install / reconfigure|sshstack_install" "Create account|ssh_add_user" "List accounts|ssh_list_users" \
        "Change password|ssh_passwd_user" "Set expiry|ssh_renew_user" "Lock / unlock|ssh_toggle_lock" \
        "Delete account|ssh_del_user" "Remove SSH tunneling|sshstack_remove"
}
menu_wireguard() {
    menu "WireGuard" \
        "Install / reconfigure|wg_install" "Add client|wg_add_client" "Show client config and QR|wg_show_client" \
        "Remove client|wg_del_client" "Remove WireGuard|wg_remove"
}
menu_openvpn() {
    menu "OpenVPN" \
        "Install / reconfigure|ovpn_install" "Add client|ovpn_add_client" "Export client profile|ovpn_export_client" \
        "Revoke client|ovpn_revoke_client" "Remove OpenVPN|ovpn_remove"
}
menu_protocols() {
    menu "Protocols" \
        "Xray >|menu_xray" "Hysteria 2 >|menu_hysteria" "SSH tunneling >|menu_ssh" \
        "WireGuard >|menu_wireguard" "OpenVPN >|menu_openvpn"
}
menu_server() {
    menu "Server Administration" \
        "System information|system_info" "Update system packages|system_upgrade" \
        "Server address for clients|change_server_address" "TLS certificate for a domain|issue_domain_cert" \
        "Add SSH port|ssh_add_port" "Remove SSH port|ssh_remove_port" "Enable firewall (UFW)|firewall_enable" \
        "Install Fail2ban for SSH|install_fail2ban" "Enable BBR|enable_bbr" "Create swap file|create_swap" \
        "Set time zone|set_timezone" "Reboot|reboot_server"
}
menu_monitor() {
    menu "Monitoring" \
        "Service status|service_status" "Active connections|active_connections" "Open ports|show_ports" \
        "Service logs|show_logs" "Restart a service|restart_one" "Restart all services|restart_all"
}
menu_maintenance() {
    menu "Maintenance" \
        "Create backup|backup_create" "Restore backup|backup_restore" "Update Xray and Hysteria 2|update_cores" \
        "Update this script|self_update" "Uninstall EYAD TECH|uninstall_all"
}
menu_main() {
    menu "Main Menu" \
        "Protocols >|menu_protocols" "Server administration >|menu_server" \
        "Monitoring >|menu_monitor" "Maintenance >|menu_maintenance"
}

# ===========================================================================
# Entry point
# ===========================================================================
self_install() {
    local source=${BASH_SOURCE[0]}
    [[ -f $source ]] || die "Download the script to a file first, then run it with bash."
    if [[ ! $source -ef $BIN_PATH ]] && ! cmp -s "$source" "$BIN_PATH"; then
        install -m 755 "$source" "$BIN_PATH"
        ok "Console installed. Run 'sudo eyad' at any time."
        sleep 1
    fi
}

usage() {
    cat <<EOF
EYAD TECH VPS Management v$VERSION

Usage: eyad [command]
  (none)     open the management console
  status     show service status
  backup     create a configuration backup
  version    print the version
  help       show this help
EOF
}

main() {
    case ${1:-} in
        help|-h|--help)       usage; return 0 ;;
        version|-v|--version) echo "$VERSION"; return 0 ;;
        ""|status|backup)     ;;
        *) usage >&2; return 2 ;;
    esac
    require_root
    require_supported_os
    exec 9>"$LOCK_FILE"
    flock -n 9 || die "Another EYAD TECH session is already running."
    touch "$LOG_FILE"
    chmod 600 "$LOG_FILE"
    case ${1:-} in
        status) service_status ;;
        backup) backup_create ;;
        *)
            ensure_base
            self_install
            menu_main
            ;;
    esac
}

if [[ ${BASH_SOURCE[0]:-$0} == "$0" ]]; then
    main "$@"
fi
