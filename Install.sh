#!/usr/bin/env bash
# EYAD TECH VPS Manager
# Supported: Ubuntu 20.04/22.04/24.04, Debian 11/12
set -uo pipefail

readonly VERSION="1.0.0"
readonly CONF_DIR="${EYAD_CONF_DIR:-/etc/eyadtech}"
readonly LIB_DIR="${EYAD_LIB_DIR:-/usr/local/lib/eyadtech}"
readonly SELF="$LIB_DIR/eyadtech.sh"
readonly BIN_LINK="/usr/local/bin/menu"
readonly ACCOUNTS="$CONF_DIR/accounts.list"
readonly MSG_CONF="$CONF_DIR/message.conf"
readonly MSG_TXT="$CONF_DIR/message.txt"
readonly MSG_OUT="$CONF_DIR/message.rendered"
readonly BACKUP_DIR="$CONF_DIR/backups"
readonly DNS_DIR="$CONF_DIR/slowdns"
readonly DNS_BIN="/usr/local/bin/dnstt-server"
readonly DNS_USER="eyadtech-dns"
readonly DNS_SVC="eyadtech-slowdns"
readonly DNS_PORT=5300
readonly UNIT_DIR="/etc/systemd/system"

RED=$'\033[1;31m'; WHITE=$'\033[1;37m'; GRAY=$'\033[0;90m'
GREEN=$'\033[1;32m'; YELLOW=$'\033[1;33m'; RST=$'\033[0m'

W=60
if [[ -t 1 ]] && command -v tput >/dev/null 2>&1; then
  cols=$(tput cols 2>/dev/null || echo 80)
  (( cols < W + 2 )) && W=$(( cols - 2 ))
  (( W < 44 )) && W=44
fi

# ---------------------------------------------------------------- UI ------
hr()  { printf '%s+%s+%s\n' "$RED" "$(printf '%*s' $((W-2)) '' | tr ' ' '-')" "$RST"; }
row() { printf '%s|%s %-*s %s|%s\n' "$RED" "$WHITE" $((W-4)) "${1:0:W-4}" "$RED" "$RST"; }
kv()  { printf '%s|%s %-16s%s%-*s %s|%s\n' "$RED" "$GRAY" "${1:0:15}" "${3:-$WHITE}" $((W-20)) "${2:0:W-20}" "$RED" "$RST"; }
ctr() { local t=$1; row "$(printf '%*s%s' $(( (W-4-${#t})/2 )) '' "$t")"; }

header() {
  [[ -t 1 ]] && clear
  hr; ctr "EYAD TECH"; ctr "Premium VPS Manager  v$VERSION"; hr
  [[ -n ${1:-} ]] && { ctr "$1"; hr; }
}

ok()   { printf '%s[ OK ]%s %s\n' "$GREEN" "$RST" "$*"; }
err()  { printf '%s[ERR ]%s %s\n' "$RED" "$RST" "$*" >&2; }
warn() { printf '%s[WARN]%s %s\n' "$YELLOW" "$RST" "$*"; }
info() { printf '%s[INFO]%s %s\n' "$GRAY" "$RST" "$*"; }

ask()     { read -r -p "${RED}>${RST} $1" REPLY || exit 0; }
ask_sec() { read -r -s -p "${RED}>${RST} $1" REPLY || exit 0; echo; }
pause()   { read -r -p "${GRAY}Press Enter to continue...${RST}" _ || exit 0; }
confirm() { ask "$1 [y/N]: "; [[ $REPLY =~ ^[Yy]$ ]]; }

need_root() { [[ $EUID -eq 0 ]] || { err "Run as root."; exit 1; }; }

# ------------------------------------------------------------ helpers -----
ssh_svc() { systemctl cat ssh.service >/dev/null 2>&1 && echo ssh || echo sshd; }
ssh_port() { sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}' | grep -E '^[0-9]+$' || echo 22; }
primary_ip() { ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}'; }
svc_state() { systemctl is-active "$1" 2>/dev/null || true; }
hsize() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 B"; }

state_color() { [[ $1 == active ]] && printf '%s' "$GREEN" || printf '%s' "$RED"; }

conf_get() {  # key default
  local v; v=$(awk -F= -v k="$1" '$1==k{print $2; exit}' "$MSG_CONF" 2>/dev/null)
  echo "${v:-$2}"
}
conf_set() {  # key value
  local tmp; tmp=$(mktemp)
  { grep -v "^$1=" "$MSG_CONF" 2>/dev/null; echo "$1=$2"; } > "$tmp"
  install -m 644 "$tmp" "$MSG_CONF"; rm -f "$tmp"
}

valid_user()   { [[ $1 =~ ^[a-z_][a-z0-9_-]{2,15}$ ]]; }
valid_domain() { [[ $1 =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]; }
valid_pass()   { (( ${#1} >= 6 && ${#1} <= 64 )) && [[ $1 != *[[:space:]]* ]]; }
valid_int()    { [[ $1 =~ ^[0-9]+$ ]] && (( $2 <= $1 && $1 <= $3 )); }  # val min max

is_managed() { [[ -f $ACCOUNTS ]] && awk -v u="$1" '$1==u{f=1} END{exit !f}' "$ACCOUNTS"; }
managed_users() { [[ -s $ACCOUNTS ]] && awk '{print $1}' "$ACCOUNTS"; return 0; }
acct_max() { awk -v u="$1" '$1==u{print $2}' "$ACCOUNTS" 2>/dev/null; }
set_max() {  # user n
  local tmp; tmp=$(mktemp)
  { grep -v "^$1 " "$ACCOUNTS" 2>/dev/null; echo "$1 $2"; } | sort > "$tmp"
  install -m 600 "$tmp" "$ACCOUNTS"; rm -f "$tmp"
}
del_entry() {
  local tmp; tmp=$(mktemp)
  grep -v "^$1 " "$ACCOUNTS" > "$tmp" 2>/dev/null
  install -m 600 "$tmp" "$ACCOUNTS"; rm -f "$tmp"
}
today_days() { echo $(( $(date +%s) / 86400 )); }
exp_days()   { getent shadow "$1" | cut -d: -f8; }
days_date()  { date -u -d "@$(( $1 * 86400 ))" +%F; }
sessions_of() { ps -u "$1" -o args= 2>/dev/null | grep -c '^sshd:' || true; }

pick_managed_user() {  # sets SEL_USER
  SEL_USER=""
  ask "Username: "
  local u=$REPLY
  valid_user "$u" || { err "Invalid username."; return 1; }
  is_managed "$u" || { err "'$u' is not an EYAD TECH account (system accounts are protected)."; return 1; }
  id "$u" >/dev/null 2>&1 || { err "'$u' no longer exists on the system."; return 1; }
  SEL_USER=$u
}

# ------------------------------------------------------ SSH accounts -----
acct_create() {
  header "CREATE SSH ACCOUNT"
  ask "Username (3-16, a-z 0-9 _ -): "; local u=$REPLY
  valid_user "$u" || { err "Invalid username."; return; }
  id "$u" >/dev/null 2>&1 && { err "User already exists."; return; }
  ask_sec "Password (6-64, no spaces): "; local p=$REPLY
  valid_pass "$p" || { err "Invalid password."; return; }
  ask "Validity in days (1-3650): "; local d=$REPLY
  valid_int "$d" 1 3650 || { err "Invalid number of days."; return; }
  ask "Max simultaneous connections (1-100): "; local m=$REPLY
  valid_int "$m" 1 100 || { err "Invalid connection limit."; return; }

  local exp; exp=$(date -d "+$d days" +%F)
  useradd -M -s /usr/sbin/nologin -e "$exp" "$u" || { err "useradd failed."; return; }
  if ! printf '%s:%s\n' "$u" "$p" | chpasswd; then
    userdel "$u" 2>/dev/null; err "Could not set password; account removed."; return
  fi
  set_max "$u" "$m"
  echo; ok "Account created"
  show_account_info "$u" "$p" "$exp" "$m"
}

show_account_info() {  # user pass exp max
  local ip port; ip=$(primary_ip); port=$(ssh_port)
  hr
  kv "Username" "$1"; kv "Password" "$2"; kv "Expires" "$3"; kv "Max logins" "$4"
  kv "Host" "${ip:-unknown}"; kv "SSH port" "$port"
  hr
  echo "SSH : ${ip:-HOST}:$port@$1:$2"
  if [[ -f $DNS_DIR/domain ]]; then
    echo "SlowDNS NS : $(cat "$DNS_DIR/domain")"
    echo "SlowDNS pubkey : $(cat "$DNS_DIR/server.pub" 2>/dev/null)"
  fi
}

acct_delete() {
  header "DELETE SSH ACCOUNT"
  pick_managed_user || return
  confirm "Delete '$SEL_USER' permanently?" || { info "Cancelled."; return; }
  pkill -KILL -u "$SEL_USER" 2>/dev/null
  userdel "$SEL_USER" && del_entry "$SEL_USER" && ok "Deleted $SEL_USER" || err "Deletion failed."
}

acct_passwd() {
  header "CHANGE PASSWORD"
  pick_managed_user || return
  ask_sec "New password: "; local p=$REPLY
  valid_pass "$p" || { err "Invalid password."; return; }
  printf '%s:%s\n' "$SEL_USER" "$p" | chpasswd && ok "Password updated for $SEL_USER" || err "Failed."
}

acct_renew() {
  header "RENEW ACCOUNT"
  pick_managed_user || return
  ask "Days to add (1-3650): "; local d=$REPLY
  valid_int "$d" 1 3650 || { err "Invalid number of days."; return; }
  local cur base new; cur=$(exp_days "$SEL_USER"); base=$(today_days)
  [[ -n $cur ]] && (( cur > base )) && base=$cur
  new=$(( base + d ))
  usermod -e "$(days_date "$new")" "$SEL_USER" && ok "New expiry: $(days_date "$new")" || err "Failed."
}

acct_setmax() {
  header "CONNECTION LIMIT"
  pick_managed_user || return
  ask "Max simultaneous connections (1-100): "
  valid_int "$REPLY" 1 100 || { err "Invalid number."; return; }
  set_max "$SEL_USER" "$REPLY" && ok "Limit set to $REPLY for $SEL_USER"
}

acct_list() {
  header "SSH ACCOUNTS"
  local u e t n=0 today; today=$(today_days)
  row "$(printf '%-16s %-11s %-5s %s' USER EXPIRES LIMIT STATE)"; hr
  for pass in active expired; do
    while read -r u; do
      [[ -z $u ]] && continue
      id "$u" >/dev/null 2>&1 || continue
      e=$(exp_days "$u"); local st=active
      [[ -n $e ]] && (( e <= today )) && st=expired
      [[ $st == "$pass" ]] || continue
      row "$(printf '%-16s %-11s %-5s %s' "$u" "${e:+$(days_date "$e")}" "$(acct_max "$u")" "$st")"
      n=$((n+1))
    done < <(managed_users)
  done
  (( n == 0 )) && row "No accounts yet."
  hr
}

acct_purge_expired() {
  local u e today n=0; today=$(today_days)
  while read -r u; do
    [[ -z $u ]] && continue
    id "$u" >/dev/null 2>&1 || continue
    e=$(exp_days "$u")
    if [[ -n $e ]] && (( e <= today )); then
      pkill -KILL -u "$u" 2>/dev/null
      userdel "$u" && del_entry "$u" && { ok "Removed $u"; n=$((n+1)); }
    fi
  done < <(managed_users)
  info "$n expired account(s) removed."
}

online_list() {
  header "CONNECTED USERS"
  local port; port=$(ssh_port)
  local found=0 line peer pids pid owner seen=" "
  while read -r line; do
    peer=$(awk '{print $4}' <<<"$line")
    pids=$(grep -o 'pid=[0-9]*' <<<"$line" | cut -d= -f2)
    for pid in $pids; do
      owner=$(ps -o user= -p "$pid" 2>/dev/null | tr -d ' ')
      if [[ -n $owner ]] && is_managed "$owner"; then
        row "$(printf '%-16s %s' "$owner" "$peer")"; found=1; break
      fi
    done
  done < <(ss -Htnp state established "( sport = :$port )" 2>/dev/null)
  (( found )) || row "No managed users connected."
  hr
  local u
  while read -r u; do
    [[ -z $u ]] && continue
    id "$u" >/dev/null 2>&1 || continue
    kv "$u" "$(sessions_of "$u") / $(acct_max "$u") sessions"
  done < <(managed_users)
  hr
}

# Enforce per-account connection limits and expiry (run by systemd timer).
enforce() {
  local u max exp today cnt over; today=$(today_days)
  while read -r u max; do
    [[ -z $u ]] && continue
    id "$u" >/dev/null 2>&1 || continue
    exp=$(exp_days "$u")
    if [[ -n $exp ]] && (( exp <= today )); then
      pkill -KILL -u "$u" -f '^sshd:' 2>/dev/null; continue
    fi
    mapfile -t pids < <(ps -u "$u" -o pid=,etimes=,args= 2>/dev/null | awk '$3 ~ /^sshd:/{print $2, $1}' | sort -n | awk '{print $2}')
    cnt=${#pids[@]}
    if (( cnt > max )); then
      over=$(( cnt - max ))
      kill -KILL "${pids[@]:0:over}" 2>/dev/null
    fi
  done < "$ACCOUNTS"
}

menu_accounts() {
  while true; do
    header "SSH ACCOUNTS"
    row "[1] Create account      [4] Renew account"
    row "[2] Delete account      [5] List accounts"
    row "[3] Change password     [6] Set connection limit"
    row "[0] Back"; hr
    ask "Choice: "
    case $REPLY in
      1) acct_create;; 2) acct_delete;; 3) acct_passwd;;
      4) acct_renew;;  5) acct_list;;   6) acct_setmax;;
      0) return;; *) err "Invalid choice";;
    esac
    pause
  done
}

# ---------------------------------------------------- Server message -----
COLOR_NAMES=(Red White Green Yellow Cyan Blue Magenta Gray)
COLOR_CODES=(31 37 32 33 36 34 35 90)

render_message() {
  if [[ $(conf_get enabled 0) == 1 && -s $MSG_TXT ]]; then
    local code; code=${COLOR_CODES[$(( $(conf_get color 1) - 1 ))]:-37}
    printf '\n\033[1;%sm%s\033[0m\n\n' "$code" "$(cat "$MSG_TXT")" > "$MSG_OUT.tmp"
  else
    : > "$MSG_OUT.tmp"
  fi
  chmod 644 "$MSG_OUT.tmp"; mv -f "$MSG_OUT.tmp" "$MSG_OUT"
}

read_text() {
  echo "Type the message. Finish with a line containing only: END" >&2
  local line out=""
  while IFS= read -r line; do
    [[ $line == END ]] && break
    out+="$line"$'\n'
  done
  out=${out%$'\n'}
  printf '%s' "${out:0:600}" | tr -d '\000-\010\013-\037\177'
}

pick_color() {  # echoes chosen index
  local i
  for i in "${!COLOR_NAMES[@]}"; do
    printf '  %s%d%s) \033[1;%sm%s\033[0m\n' "$RED" $((i+1)) "$RST" "${COLOR_CODES[$i]}" "${COLOR_NAMES[$i]}" >&2
  done
  ask "Color number (1-8): "
  valid_int "$REPLY" 1 8 && echo "$REPLY" || echo ""
}

message_editor() {
  local text color dirty=0 c
  text=$(cat "$MSG_TXT" 2>/dev/null || true); color=$(conf_get color 1)
  while true; do
    header "SERVER MESSAGE EDITOR"
    kv "Status" "$([[ $(conf_get enabled 0) == 1 ]] && echo enabled || echo disabled)"
    kv "Color" "${COLOR_NAMES[$((color-1))]}"
    kv "Unsaved" "$( ((dirty)) && echo YES || echo no)" "$( ((dirty)) && echo "$YELLOW" || echo "$GREEN")"
    hr; echo "Preview:"
    if [[ -n $text ]]; then printf '\033[1;%sm%s\033[0m\n' "${COLOR_CODES[$((color-1))]}" "$text"; else echo "(empty)"; fi
    echo; hr
    row "[S] Save   [T] Edit text   [C] Color   [D] Discard/Back"; hr
    ask "Choice: "
    case ${REPLY,,} in
      t) text=$(read_text); dirty=1;;
      c) c=$(pick_color); if [[ -n $c ]]; then color=$c; dirty=1; else err "Invalid color"; sleep 1; fi;;
      s)
        if [[ -z $text ]]; then err "Message is empty."; sleep 1; continue; fi
        printf '%s' "$text" > "$MSG_TXT.tmp" && chmod 644 "$MSG_TXT.tmp" && mv -f "$MSG_TXT.tmp" "$MSG_TXT"
        conf_set color "$color"
        [[ -z $(conf_get enabled "") ]] && conf_set enabled 1
        render_message; ok "Message saved."; return;;
      d) if (( dirty )) && ! confirm "Discard unsaved changes?"; then continue; fi; return;;
      *) ;;
    esac
  done
}

menu_message() {
  while true; do
    header "SERVER MESSAGE"
    kv "Status" "$([[ $(conf_get enabled 0) == 1 && -s $MSG_TXT ]] && echo enabled || echo disabled)"
    kv "Color" "${COLOR_NAMES[$(( $(conf_get color 1) - 1 ))]:-Red}"
    hr
    row "[1] Create / edit message (text and color)"
    row "[2] Enable message"
    row "[3] Disable message"
    row "[4] Delete message"
    row "[5] Show current message"
    row "[0] Back"; hr
    ask "Choice: "
    case $REPLY in
      1) message_editor; continue;;
      2) if [[ -s $MSG_TXT ]]; then conf_set enabled 1; render_message; ok "Enabled."; else err "No saved message yet."; fi;;
      3) conf_set enabled 0; render_message; ok "Disabled.";;
      4) if confirm "Delete the saved message?"; then rm -f "$MSG_TXT"; conf_set enabled 0; render_message; ok "Deleted."; fi;;
      5) if [[ -s $MSG_TXT ]]; then cat "$MSG_OUT"; else info "No saved message."; fi;;
      0) return;; *) err "Invalid choice";;
    esac
    pause
  done
}

# Show the message after login (interactive shells) and before auth via sshd Banner.
setup_message_delivery() {
  mkdir -p "$CONF_DIR"; [[ -f $MSG_OUT ]] || : > "$MSG_OUT"; chmod 644 "$MSG_OUT"
  cat > /etc/profile.d/eyadtech-msg.sh <<'EOF'
# EYAD TECH server message
if [ -n "${PS1:-}" ] && [ -r /etc/eyadtech/message.rendered ]; then
  cat /etc/eyadtech/message.rendered 2>/dev/null
fi
true
EOF
  chmod 644 /etc/profile.d/eyadtech-msg.sh

  command -v sshd >/dev/null 2>&1 || { warn "sshd not found; banner skipped."; return 0; }
  local cur; cur=$(sshd -T 2>/dev/null | awk '$1=="banner"{print $2}')
  [[ $cur == "$MSG_OUT" ]] && return 0
  if [[ -n $cur && $cur != none ]]; then
    warn "sshd already uses banner '$cur'; leaving it untouched."; return 0
  fi
  local main=/etc/ssh/sshd_config target="" bak=""
  if grep -qE '^[[:space:]]*Include[[:space:]].*sshd_config\.d' "$main" && [[ -d /etc/ssh/sshd_config.d ]]; then
    target=/etc/ssh/sshd_config.d/00-eyadtech.conf
    printf 'Banner %s\n' "$MSG_OUT" > "$target"
  else
    bak=$(mktemp); cp -a "$main" "$bak"
    printf '\n# EYAD TECH\nBanner %s\n' "$MSG_OUT" >> "$main"
  fi
  if sshd -t 2>/dev/null; then
    systemctl reload "$(ssh_svc)" 2>/dev/null || true
    ok "SSH banner configured."
  else
    [[ -n $target ]] && rm -f "$target"
    [[ -n $bak ]] && cp -a "$bak" "$main"
    warn "sshd rejected the banner config; reverted. Message will show on shell login only."
  fi
  [[ -n $bak ]] && rm -f "$bak"
  return 0
}

# ---------------------------------------------------------- SlowDNS ------
dns_installed() { [[ -x $DNS_BIN && -f $DNS_DIR/server.key && -f $DNS_DIR/domain ]]; }

go_ok() {
  command -v go >/dev/null 2>&1 || return 1
  local minor; minor=$(go version | sed -n 's/.*go1\.\([0-9]*\).*/\1/p')
  [[ -n $minor ]] && (( minor >= 18 ))
}

write_dns_unit() {
  cat > "$UNIT_DIR/$DNS_SVC.service" <<EOF
[Unit]
Description=EYAD TECH SlowDNS (dnstt server)
After=network-online.target
Wants=network-online.target

[Service]
User=$DNS_USER
Group=$DNS_USER
EnvironmentFile=$DNS_DIR/service.env
ExecStartPre=+$SELF --redirect add
ExecStart=$DNS_BIN -udp :$DNS_PORT -privkey-file $DNS_DIR/server.key \${DNS_DOMAIN} 127.0.0.1:\${DNS_TARGET}
ExecStopPost=+$SELF --redirect del
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
CapabilityBoundingSet=
RestrictAddressFamilies=AF_INET AF_INET6

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

write_dns_env() {  # domain
  printf 'DNS_DOMAIN=%s\nDNS_TARGET=%s\n' "$1" "$(ssh_port)" > "$DNS_DIR/service.env"
  printf '%s\n' "$1" > "$DNS_DIR/domain"
  chmod 644 "$DNS_DIR/service.env" "$DNS_DIR/domain"
}

redirect() {  # add|del
  local args=(-p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT")
  case ${1:-} in
    add) iptables -t nat -C PREROUTING "${args[@]}" 2>/dev/null || iptables -t nat -A PREROUTING "${args[@]}";;
    del) while iptables -t nat -C PREROUTING "${args[@]}" 2>/dev/null; do iptables -t nat -D PREROUTING "${args[@]}" || break; done;;
    *) return 1;;
  esac
}

dns_open_ufw() {
  command -v ufw >/dev/null 2>&1 || return 0
  ufw status 2>/dev/null | grep -q '^Status: active' || return 0
  ufw allow 53/udp >/dev/null && ufw allow "$DNS_PORT"/udp >/dev/null && ok "UFW: opened 53/udp and $DNS_PORT/udp"
}

dns_install() {
  header "INSTALL SLOWDNS"
  if dns_installed; then warn "SlowDNS is already installed. Use 'Change domain' to modify it."; return; fi
  ask "Tunnel domain (e.g. t.example.com): "; local domain=${REPLY,,}
  valid_domain "$domain" || { err "Invalid domain."; return; }
  command -v git >/dev/null || { err "git is required."; return; }
  local tmp; tmp=$(mktemp -d)
  dns_build_install "$domain" "$tmp"
  rm -rf "$tmp"
}

dns_build_install() {  # domain tmpdir
  local domain=$1 tmp=$2

  info "Cloning official dnstt source..."
  git clone https://www.bamsoftware.com/git/dnstt.git "$tmp/dnstt" >/dev/null 2>&1 || { err "git clone failed."; return; }

  local gobin=go
  if ! go_ok; then
    local arch; case $(uname -m) in x86_64) arch=amd64;; aarch64) arch=arm64;; *) err "Unsupported CPU architecture."; return;; esac
    info "Fetching Go toolchain (build-time only)..."
    curl -fsSL "https://go.dev/dl/go1.22.5.linux-$arch.tar.gz" | tar -C "$tmp" -xz || { err "Go download failed."; return; }
    gobin="$tmp/go/bin/go"
  fi

  info "Building dnstt-server..."
  ( cd "$tmp/dnstt/dnstt-server" && GOCACHE="$tmp/cache" GOPATH="$tmp/gopath" CGO_ENABLED=0 "$gobin" build -o "$tmp/dnstt-server" . ) >"$tmp/build.log" 2>&1 \
    || { err "Build failed:"; tail -n 8 "$tmp/build.log"; return; }

  info "Testing binary (key generation)..."
  mkdir -p "$tmp/keytest"
  "$tmp/dnstt-server" -gen-key -privkey-file "$tmp/keytest/k" -pubkey-file "$tmp/keytest/p" >/dev/null 2>&1 \
    && [[ -s $tmp/keytest/k && -s $tmp/keytest/p ]] || { err "Binary self-test failed; not installing."; return; }

  getent group "$DNS_USER" >/dev/null || groupadd --system "$DNS_USER"
  id "$DNS_USER" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin -g "$DNS_USER" "$DNS_USER"
  install -d -m 750 -o root -g "$DNS_USER" "$DNS_DIR"
  install -m 755 "$tmp/dnstt-server" "$DNS_BIN"

  if [[ -f $DNS_DIR/server.key ]]; then
    info "Existing keys found; keeping them."
  else
    install -m 640 -o root -g "$DNS_USER" "$tmp/keytest/k" "$DNS_DIR/server.key"
    install -m 644 "$tmp/keytest/p" "$DNS_DIR/server.pub"
  fi
  write_dns_env "$domain"
  write_dns_unit
  dns_open_ufw
  systemctl enable --now "$DNS_SVC" >/dev/null 2>&1
  sleep 2
  ok "SlowDNS installed."; dns_status; dns_client_info
}

dns_status() {
  local domain; domain=$(cat "$DNS_DIR/domain" 2>/dev/null)
  hr
  local st; st=$(svc_state "$DNS_SVC")
  kv "Service" "${st:-inactive}" "$(state_color "$st")"
  if ss -ulnH "sport = :$DNS_PORT" 2>/dev/null | grep -q .; then kv "UDP $DNS_PORT" "listening" "$GREEN"; else kv "UDP $DNS_PORT" "not listening" "$RED"; fi
  if iptables -t nat -C PREROUTING -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" 2>/dev/null; then kv "53 -> $DNS_PORT" "redirect active" "$GREEN"; else kv "53 -> $DNS_PORT" "redirect missing" "$RED"; fi
  kv "Domain" "${domain:-unset}"
  if [[ -n $domain ]] && command -v dig >/dev/null 2>&1; then
    local ns ip mine; ns=$(dig +short NS "$domain" @1.1.1.1 2>/dev/null | head -n1)
    if [[ -z $ns ]]; then kv "NS record" "not found" "$YELLOW"
    else
      ip=$(dig +short A "$ns" @1.1.1.1 2>/dev/null | head -n1); mine=$(primary_ip)
      kv "NS record" "${ns%.}"
      if [[ -n $ip && $ip == "$mine" ]]; then kv "NS points to" "$ip (this server)" "$GREEN"
      else kv "NS points to" "${ip:-no A record} (server: ${mine:-?})" "$YELLOW"; fi
    fi
  fi
  hr
  info "These checks do not prove the tunnel works end to end; test with a real dnstt client."
}

dns_client_info() {
  dns_installed || { err "SlowDNS is not installed."; return; }
  local domain pub ip; domain=$(cat "$DNS_DIR/domain"); pub=$(cat "$DNS_DIR/server.pub"); ip=$(primary_ip)
  hr; ctr "SLOWDNS CLIENT SETTINGS"; hr
  kv "NS (domain)" "$domain"; kv "Public key" "${pub:0:40}"
  kv "DNS resolver" "8.8.8.8 or 1.1.1.1"; kv "SSH target" "127.0.0.1:$(ssh_port)"
  hr
  echo "Public key : $pub"
  echo "Client cmd : dnstt-client -udp 8.8.8.8:53 -pubkey-file server.pub $domain 127.0.0.1:1080"
  echo
  echo "DNS records required (Cloudflare: set both to 'DNS only', grey cloud):"
  echo "  A   ns.<your-domain>   ->  ${ip:-SERVER_IP}"
  echo "  NS  $domain  ->  ns.<your-domain>"
}

dns_change_domain() {
  dns_installed || { err "SlowDNS is not installed."; return; }
  ask "New tunnel domain: "; local d=${REPLY,,}
  valid_domain "$d" || { err "Invalid domain."; return; }
  write_dns_env "$d"; systemctl restart "$DNS_SVC"; sleep 1; ok "Domain updated."; dns_status
}

menu_protocols() {
  while true; do
    header "PROTOCOLS"
    kv "SSH" "$(svc_state "$(ssh_svc)")" "$(state_color "$(svc_state "$(ssh_svc)")")"
    if dns_installed; then kv "SlowDNS" "$(svc_state "$DNS_SVC")" "$(state_color "$(svc_state "$DNS_SVC")")"; else kv "SlowDNS" "not installed" "$GRAY"; fi
    hr
    row "[1] Install SlowDNS        [4] Change SlowDNS domain"
    row "[2] SlowDNS status         [5] Restart SlowDNS"
    row "[3] SlowDNS client config  [0] Back"; hr
    ask "Choice: "
    case $REPLY in
      1) dns_install;;
      2) dns_installed && { header "SLOWDNS STATUS"; dns_status; } || err "SlowDNS is not installed.";;
      3) dns_client_info;;
      4) dns_change_domain;;
      5) dns_installed && { systemctl restart "$DNS_SVC" && ok "Restarted."; } || err "SlowDNS is not installed.";;
      0) return;; *) err "Invalid choice";;
    esac
    pause
  done
}

# ------------------------------------------------------ Server info ------
cpu_usage() {
  local a b c d e f g idle1 tot1 idle2 tot2
  read -r _ a b c d e f g _ < /proc/stat; idle1=$((d+e)); tot1=$((a+b+c+d+e+f+g))
  sleep 0.5
  read -r _ a b c d e f g _ < /proc/stat; idle2=$((d+e)); tot2=$((a+b+c+d+e+f+g))
  (( tot2 > tot1 )) && echo $(( 100 * ( (tot2-tot1) - (idle2-idle1) ) / (tot2-tot1) )) || echo 0
}

server_info() {
  header "SERVER INFORMATION"
  local mt ma disk
  mt=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo); ma=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo)
  disk=$(df -h / | awk 'NR==2{print $3" / "$2" ("$5")"}')
  kv "Hostname" "$(hostname)"; kv "OS" "$(. /etc/os-release; echo "$PRETTY_NAME")"
  kv "Uptime" "$(uptime -p)"; kv "CPU" "$(cpu_usage)% of $(nproc) core(s)"
  kv "Load average" "$(cut -d' ' -f1-3 /proc/loadavg)"
  kv "RAM" "$((mt-ma)) / $mt MB"; kv "Disk /" "$disk"
  kv "Public IP" "$(primary_ip)"
  hr; ctr "INTERFACES"; hr
  local i; while read -r i; do kv "${i%% *}" "${i#* }"; done < <(ip -4 -o addr show | awk '{print $2" "$4}')
  hr; ctr "TRAFFIC (since boot)"; hr
  awk -F'[: ]+' 'NR>2 && $2!="lo"{print $2, $3, $11}' /proc/net/dev | while read -r n rx tx; do
    kv "$n" "RX $(hsize "$rx")  TX $(hsize "$tx")"
  done
  hr; ctr "LISTENING PORTS"; hr
  ss -tulnH 2>/dev/null | awk '{print $1" "$5}' | sort -u | while read -r p a; do kv "$p" "$a"; done
  hr
}

# -------------------------------------------------- Service monitor ------
service_list() {
  local s=("$(ssh_svc)" eyadtech-enforce.timer)
  dns_installed && s+=("$DNS_SVC")
  systemctl cat ufw.service >/dev/null 2>&1 && s+=(ufw)
  systemctl cat fail2ban.service >/dev/null 2>&1 && s+=(fail2ban)
  printf '%s\n' "${s[@]}"
}

menu_services() {
  while true; do
    header "SERVICE MONITOR"
    local i=1 s names=()
    while read -r s; do
      names+=("$s"); kv "[$i] $s" "$(svc_state "$s")" "$(state_color "$(svc_state "$s")")"; i=$((i+1))
    done < <(service_list)
    hr; row "Select a number to manage it, or 0 to go back"; hr
    ask "Choice: "
    [[ $REPLY == 0 ]] && return
    valid_int "$REPLY" 1 "${#names[@]}" || { err "Invalid choice"; sleep 1; continue; }
    local svc=${names[$((REPLY-1))]}
    header "SERVICE: $svc"
    row "[1] Start  [2] Stop  [3] Restart  [4] Error log  [0] Back"; hr
    ask "Choice: "
    case $REPLY in
      1) systemctl start "$svc" && ok "Started";;
      2) confirm "Stop $svc?" && systemctl stop "$svc" && ok "Stopped";;
      3) systemctl restart "$svc" && ok "Restarted";;
      4) journalctl -u "$svc" -p warning -n 40 --no-pager;;
      *) continue;;
    esac
    pause
  done
}

# ----------------------------------------------------------- Security ----
menu_security() {
  while true; do
    header "SECURITY"
    local ufw_s=not-installed f2b=not-installed
    command -v ufw >/dev/null && ufw_s=$(ufw status | awk 'NR==1{print $2}')
    command -v fail2ban-client >/dev/null && f2b=$(svc_state fail2ban)
    kv "UFW" "$ufw_s"; kv "Fail2ban" "$f2b"; kv "SSH port" "$(ssh_port)"; hr
    row "[1] Enable UFW (keeps SSH/SlowDNS ports open)"
    row "[2] Install / enable Fail2ban for SSH"
    row "[3] Show firewall rules"
    row "[0] Back"; hr
    ask "Choice: "
    case $REPLY in
      1)
        apt-get install -y ufw >/dev/null 2>&1 || { err "Could not install ufw."; pause; continue; }
        warn "SSH port $(ssh_port) will be allowed before enabling."
        confirm "Enable UFW now?" || { pause; continue; }
        ufw allow "$(ssh_port)/tcp" >/dev/null
        dns_installed && { ufw allow 53/udp >/dev/null; ufw allow "$DNS_PORT/udp" >/dev/null; }
        ufw --force enable >/dev/null && ok "UFW enabled.";;
      2)
        apt-get install -y fail2ban python3-systemd >/dev/null 2>&1 || { err "Could not install fail2ban."; pause; continue; }
        install -d /etc/fail2ban/jail.d
        printf '[sshd]\nenabled = true\nport = %s\nmaxretry = 5\nbantime = 1h\nfindtime = 10m\n' "$(ssh_port)" > /etc/fail2ban/jail.d/eyadtech.local
        systemctl enable --now fail2ban >/dev/null 2>&1; systemctl restart fail2ban; sleep 2
        fail2ban-client status sshd >/dev/null 2>&1 && ok "Fail2ban sshd jail is running." || err "sshd jail is not running; check: journalctl -u fail2ban";;
      3) command -v ufw >/dev/null && ufw status verbose; iptables -t nat -S PREROUTING;;
      0) return;; *) err "Invalid choice";;
    esac
    pause
  done
}

# ------------------------------------------------------------ Backup -----
backup_create() {
  install -d -m 700 "$BACKUP_DIR"
  local stage out u hash exp max; stage=$(mktemp -d)
  out="$BACKUP_DIR/eyadtech-$(date +%Y%m%d-%H%M%S).tar.gz"
  mkdir -p "$stage/conf"
  tar --exclude=./backups -C "$CONF_DIR" -cf - . | tar -C "$stage/conf" -xf -
  : > "$stage/users.dat"
  while read -r u max; do
    [[ -z $u ]] && continue
    id "$u" >/dev/null 2>&1 || continue
    hash=$(getent shadow "$u" | cut -d: -f2); exp=$(exp_days "$u")
    printf '%s:%s:%s:%s\n' "$u" "$hash" "${exp:-}" "$max" >> "$stage/users.dat"
  done < <(cat "$ACCOUNTS" 2>/dev/null)
  tar -C "$stage" -czf "$out" . && chmod 600 "$out" && ok "Backup created: $out" || err "Backup failed."
  rm -rf "$stage"
}

backup_restore() {
  local files=() f i=1
  mapfile -t files < <(ls -1t "$BACKUP_DIR"/eyadtech-*.tar.gz 2>/dev/null)
  (( ${#files[@]} )) || { err "No backups found in $BACKUP_DIR"; return; }
  for f in "${files[@]}"; do kv "[$i]" "$(basename "$f")"; i=$((i+1)); done
  ask "Backup number: "
  valid_int "$REPLY" 1 "${#files[@]}" || { err "Invalid choice."; return; }
  local sel=${files[$((REPLY-1))]}
  confirm "Restore from $(basename "$sel")? Existing settings will be replaced." || return
  local tmp; tmp=$(mktemp -d)
  tar -C "$tmp" -xzf "$sel" || { err "Archive is corrupted."; rm -rf "$tmp"; return; }
  [[ -d $tmp/conf && -f $tmp/users.dat ]] || { err "Not a valid EYAD TECH backup."; rm -rf "$tmp"; return; }

  local ts; ts=$(date +%s)
  if [[ -f $tmp/conf/slowdns/server.key && -f $DNS_DIR/server.key ]] && ! cmp -s "$tmp/conf/slowdns/server.key" "$DNS_DIR/server.key"; then
    cp -a "$DNS_DIR/server.key" "$DNS_DIR/server.key.bak.$ts"; cp -a "$DNS_DIR/server.pub" "$DNS_DIR/server.pub.bak.$ts" 2>/dev/null
    info "Previous SlowDNS keys kept as *.bak.$ts"
  fi
  local keep_pub=0
  [[ -d $tmp/conf/slowdns ]] && { install -d -m 750 -o root -g "$DNS_USER" "$DNS_DIR" 2>/dev/null || install -d -m 750 "$DNS_DIR"
    cp -a "$tmp/conf/slowdns/." "$DNS_DIR/"
    chmod 640 "$DNS_DIR/server.key" 2>/dev/null; chgrp "$DNS_USER" "$DNS_DIR/server.key" 2>/dev/null; keep_pub=1; }
  for f in message.txt message.conf accounts.list update.url; do
    [[ -f $tmp/conf/$f ]] && cp -a "$tmp/conf/$f" "$CONF_DIR/$f"
  done
  chmod 600 "$ACCOUNTS" 2>/dev/null

  local u hash exp max n=0
  while IFS=: read -r u hash exp max; do
    valid_user "$u" || { warn "Skipping invalid entry '$u'"; continue; }
    [[ $hash =~ ^[A-Za-z0-9./\$,=+!*-]+$ ]] || { warn "Skipping $u: bad hash"; continue; }
    if ! id "$u" >/dev/null 2>&1; then
      useradd -M -s /usr/sbin/nologin "$u" || { warn "Could not create $u"; continue; }
    fi
    usermod -p "$hash" "$u"
    if [[ $exp =~ ^[0-9]+$ ]]; then usermod -e "$(days_date "$exp")" "$u"; else usermod -e "" "$u"; fi
    is_managed "$u" || set_max "$u" "${max:-2}"
    n=$((n+1))
  done < "$tmp/users.dat"
  rm -rf "$tmp"
  render_message
  if dns_installed; then write_dns_env "$(cat "$DNS_DIR/domain")"; systemctl restart "$DNS_SVC" 2>/dev/null; fi
  ok "Restore complete: $n account(s)."
}

menu_backup() {
  while true; do
    header "BACKUP & RESTORE"
    row "[1] Create backup"; row "[2] Restore backup"; row "[3] List backups"; row "[0] Back"; hr
    ask "Choice: "
    case $REPLY in
      1) backup_create;; 2) backup_restore;;
      3) ls -lh "$BACKUP_DIR" 2>/dev/null || info "No backups yet.";;
      0) return;; *) err "Invalid choice";;
    esac
    pause
  done
}

# ---------------------------------------------------------- Advanced -----
menu_advanced() {
  while true; do
    header "ADVANCED"
    row "[1] Remove all expired accounts now"
    row "[2] Run limit/expiry enforcement now"
    row "[3] Show enforcement timer status"
    row "[0] Back"; hr
    ask "Choice: "
    case $REPLY in
      1) acct_purge_expired;;
      2) enforce && ok "Done.";;
      3) systemctl status eyadtech-enforce.timer --no-pager | head -n 8;;
      0) return;; *) err "Invalid choice";;
    esac
    pause
  done
}

# ------------------------------------------------------------ Update -----
update_script() {
  header "UPDATE SCRIPT"
  local url; url=$(cat "$CONF_DIR/update.url" 2>/dev/null)
  if [[ -z $url ]]; then ask "URL of the new Install.sh (https): "; url=$REPLY; fi
  [[ $url =~ ^https://[^[:space:]]+$ ]] || { err "Only https URLs are accepted."; return; }
  local tmp; tmp=$(mktemp)
  curl -fsSL --max-time 60 "$url" -o "$tmp" || { err "Download failed."; rm -f "$tmp"; return; }
  bash -n "$tmp" 2>/dev/null && grep -q 'EYAD TECH VPS Manager' "$tmp" || { err "Downloaded file is not a valid EYAD TECH script."; rm -f "$tmp"; return; }
  info "New version: $(sed -n 's/^readonly VERSION="\(.*\)"/\1/p' "$tmp" | head -n1)  (current: $VERSION)"
  confirm "Apply update? Accounts, keys and messages are preserved." || { rm -f "$tmp"; return; }
  cp -a "$SELF" "$SELF.prev"
  install -m 755 "$tmp" "$SELF"; rm -f "$tmp"
  if "$SELF" --self-check >/dev/null 2>&1 && "$SELF" --post-update; then
    printf '%s\n' "$url" > "$CONF_DIR/update.url"; chmod 600 "$CONF_DIR/update.url"
    ok "Updated. Restart the menu to use the new version."
  else
    cp -a "$SELF.prev" "$SELF"; err "New version failed its self-check; rolled back to the previous version."
  fi
}

# ----------------------------------------------------- Install / boot ----
check_os() {
  [[ -r /etc/os-release ]] || { err "Cannot detect OS."; return 1; }
  local id ver; id=$(. /etc/os-release; echo "$ID"); ver=$(. /etc/os-release; echo "$VERSION_ID")
  case "$id:$ver" in
    ubuntu:20.04|ubuntu:22.04|ubuntu:24.04|debian:11|debian:12) ok "Supported OS: $id $ver";;
    *) err "Unsupported OS: $id $ver (supported: Ubuntu 20.04/22.04/24.04, Debian 11/12)"; return 1;;
  esac
  [[ -d /run/systemd/system ]] || { err "systemd is required."; return 1; }
}

setup_enforcer() {
  cat > "$UNIT_DIR/eyadtech-enforce.service" <<EOF
[Unit]
Description=EYAD TECH account limit and expiry enforcement

[Service]
Type=oneshot
ExecStart=$SELF --enforce
EOF
  cat > "$UNIT_DIR/eyadtech-enforce.timer" <<'EOF'
[Unit]
Description=Run EYAD TECH enforcement every 30 seconds

[Timer]
OnBootSec=60
OnUnitActiveSec=30
AccuracySec=5

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now eyadtech-enforce.timer >/dev/null 2>&1
}

post_update() {
  setup_enforcer; setup_message_delivery
  dns_installed && write_dns_unit
  return 0
}

install_self() {
  need_root; header "INSTALLATION"
  check_os || exit 1
  local src; src=$(readlink -f "$0")
  [[ -f $src ]] || { err "Run from a saved file: curl -fsSL <url> -o Install.sh && bash Install.sh"; exit 1; }

  info "Installing dependencies..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null 2>&1
  apt-get install -y -qq curl git ca-certificates iptables iproute2 procps dnsutils openssl >/dev/null 2>&1 \
    || { err "Dependency installation failed."; exit 1; }

  install -d -m 755 "$LIB_DIR"; install -d -m 700 "$CONF_DIR"
  [[ -f $ACCOUNTS ]] || install -m 600 /dev/null "$ACCOUNTS"
  [[ -f $MSG_CONF ]] || { printf 'enabled=0\ncolor=1\n' > "$MSG_CONF"; chmod 644 "$MSG_CONF"; }
  [[ $src == "$SELF" ]] || install -m 755 "$src" "$SELF"
  ln -sf "$SELF" "$BIN_LINK"

  post_update
  ok "EYAD TECH $VERSION installed. Launch anytime with: menu"
  sleep 1
  exec "$SELF"
}

main_menu() {
  need_root
  while true; do
    header
    local ip st; ip=$(primary_ip); st=$(svc_state "$(ssh_svc)")
    kv "Server IP" "${ip:-unknown}"; kv "Uptime" "$(uptime -p)"
    kv "RAM" "$(free -m | awk 'NR==2{print $3" / "$2" MB"}')"; kv "Disk /" "$(df -h / | awk 'NR==2{print $3" / "$2" ("$5")"}')"
    kv "SSH" "$st" "$(state_color "$st")"
    if dns_installed; then st=$(svc_state "$DNS_SVC"); kv "SlowDNS" "$st" "$(state_color "$st")"; else kv "SlowDNS" "not installed" "$GRAY"; fi
    kv "Accounts" "$(managed_users | wc -l) managed"
    hr
    row " 1) SSH Accounts            7) Security"
    row " 2) Protocols               8) Service Monitor"
    row " 3) Connected Users         9) Server Message"
    row " 4) Server Information     10) Update Script"
    row " 5) Advanced Features      11) Exit"
    row " 6) Backup & Restore"
    hr
    ask "Select [1-11]: "
    case $REPLY in
      1) menu_accounts;;
      2) menu_protocols;;
      3) online_list; pause;;
      4) server_info; pause;;
      5) menu_advanced;;
      6) menu_backup;;
      7) menu_security;;
      8) menu_services;;
      9) menu_message;;
      10) update_script; pause;;
      11|0|q) clear; exit 0;;
      *) err "Invalid choice"; sleep 1;;
    esac
  done
}

main() {
  case "${1:-}" in
    --enforce)      enforce;;
    --redirect)     redirect "${2:-}";;
    --post-update)  post_update;;
    --self-check)   echo "EYAD TECH $VERSION OK";;
    --version)      echo "$VERSION";;
    *)
      if [[ $(readlink -f "$0") == "$SELF" ]]; then main_menu; else install_self; fi;;
  esac
}

[[ ${BASH_SOURCE[0]} == "$0" ]] && main "$@"
