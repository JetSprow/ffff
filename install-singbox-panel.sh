#!/bin/sh
set -eu

log() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
fail() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

CONFIG_DIR="/etc/sing-box"
CONFIG_PATH="$CONFIG_DIR/config.json"
CERT_DIR="$CONFIG_DIR/certs"
URI_FILE="$CONFIG_DIR/panel-uri.txt"

PROTOCOL="$(printf '%s' "${SINGBOX_PROTOCOL:-}" | tr 'A-Z' 'a-z')"
PORT="${SINGBOX_PORT:-}"
PUBLIC_HOST="${SINGBOX_PUBLIC_HOST:-${SINGBOX_HOST:-}}"
NODE_NAME="${SINGBOX_NODE_NAME:-}"
SS_METHOD_INPUT="${SINGBOX_SS_METHOD:-1}"
REALITY_SNI="${SINGBOX_REALITY_SNI:-addons.mozilla.org}"

if [ -z "$PROTOCOL" ]; then
  if [ -n "${SINGBOX_PORT_SS:-}" ]; then PROTOCOL="ss"; PORT="$SINGBOX_PORT_SS"; fi
  if [ -n "${SINGBOX_PORT_HY2:-}" ]; then PROTOCOL="hy2"; PORT="$SINGBOX_PORT_HY2"; fi
  if [ -n "${SINGBOX_PORT_TUIC:-}" ]; then PROTOCOL="tuic"; PORT="$SINGBOX_PORT_TUIC"; fi
  if [ -n "${SINGBOX_PORT_REALITY:-}" ]; then PROTOCOL="vless"; PORT="$SINGBOX_PORT_REALITY"; fi
  if [ -n "${SINGBOX_PORT_ANYTLS:-}" ]; then PROTOCOL="anytls"; PORT="$SINGBOX_PORT_ANYTLS"; fi
fi

case "$PROTOCOL" in
  ss|shadowsocks) PROTOCOL="ss" ;;
  hy2|hysteria2) PROTOCOL="hy2" ;;
  tuic) PROTOCOL="tuic" ;;
  vless|reality|vless-reality) PROTOCOL="vless" ;;
  anytls|anytls-reality) PROTOCOL="anytls" ;;
  *) fail "unsupported SINGBOX_PROTOCOL: ${PROTOCOL:-empty}" ;;
esac

case "$PORT" in
  ''|*[!0-9]*) fail "SINGBOX_PORT must be a number" ;;
esac
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || fail "SINGBOX_PORT out of range: $PORT"

case "$SS_METHOD_INPUT" in
  2|aes-128-gcm) SS_METHOD="aes-128-gcm" ;;
  *) SS_METHOD="2022-blake3-aes-128-gcm" ;;
esac

detect_os() {
  if [ -f /etc/alpine-release ]; then echo alpine; return; fi
  if command -v apt-get >/dev/null 2>&1; then echo debian; return; fi
  if command -v dnf >/dev/null 2>&1; then echo dnf; return; fi
  if command -v yum >/dev/null 2>&1; then echo yum; return; fi
  echo unknown
}

run_timeout() {
  seconds="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$seconds" "$@"
  else
    "$@"
  fi
}

install_base_deps() {
  os="$1"
  log "install base dependencies for $os"
  case "$os" in
    alpine)
      run_timeout 240 apk add --no-cache bash ca-certificates openssl curl coreutils >/dev/null
      ;;
    debian)
      export DEBIAN_FRONTEND=noninteractive
      run_timeout 240 apt-get update -y >/dev/null
      run_timeout 240 apt-get install -y bash ca-certificates openssl curl coreutils >/dev/null
      ;;
    dnf)
      run_timeout 240 dnf install -y bash ca-certificates openssl curl coreutils >/dev/null
      ;;
    yum)
      run_timeout 240 yum install -y bash ca-certificates openssl curl coreutils >/dev/null
      ;;
    *)
      command -v curl >/dev/null 2>&1 || fail "curl not found and unsupported OS"
      command -v openssl >/dev/null 2>&1 || fail "openssl not found and unsupported OS"
      ;;
  esac
  command -v update-ca-certificates >/dev/null 2>&1 && update-ca-certificates >/dev/null 2>&1 || true
}

install_singbox() {
  os="$1"
  if command -v sing-box >/dev/null 2>&1; then
    log "sing-box already installed: $(sing-box version 2>/dev/null | head -n 1 || echo unknown)"
    return
  fi

  log "install sing-box"
  case "$os" in
    alpine)
      run_timeout 300 apk add --no-cache sing-box >/dev/null 2>&1 || \
      run_timeout 300 apk add --no-cache --repository=https://dl-cdn.alpinelinux.org/alpine/edge/community sing-box >/dev/null
      ;;
    debian|dnf|yum|unknown)
      run_timeout 360 sh -c 'curl -fsSL --connect-timeout 15 --max-time 240 --retry 2 https://sing-box.app/install.sh | sh'
      ;;
  esac

  command -v sing-box >/dev/null 2>&1 || fail "sing-box install failed"
  log "sing-box installed: $(sing-box version 2>/dev/null | head -n 1 || echo unknown)"
}

rand_hex() {
  openssl rand -hex "$1"
}

rand_b64() {
  openssl rand -base64 "$1" | tr -d '\r\n'
}

rand_uuid() {
  if [ -r /proc/sys/kernel/random/uuid ]; then
    cat /proc/sys/kernel/random/uuid
  else
    h="$(rand_hex 16)"
    printf '%s-%s-%s-%s-%s\n' "$(printf '%s' "$h" | cut -c1-8)" "$(printf '%s' "$h" | cut -c9-12)" "$(printf '%s' "$h" | cut -c13-16)" "$(printf '%s' "$h" | cut -c17-20)" "$(printf '%s' "$h" | cut -c21-32)"
  fi
}

url_encode() {
  printf '%s' "$1" | sed 's/%/%25/g; s/:/%3A/g; s/+/%2B/g; s/\//%2F/g; s/=/%3D/g; s/#/%23/g; s/?/%3F/g; s/&/%26/g'
}

get_public_ip() {
  for url in https://api.ipify.org https://ipinfo.io/ip https://icanhazip.com; do
    ip="$(curl -4fsSL --connect-timeout 5 --max-time 8 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    case "$ip" in
      *.*.*.*) printf '%s\n' "$ip"; return ;;
    esac
  done
  printf 'YOUR_SERVER_IP\n'
}

write_cert_if_needed() {
  case "$PROTOCOL" in
    hy2|tuic)
      mkdir -p "$CERT_DIR"
      if [ ! -s "$CERT_DIR/fullchain.pem" ] || [ ! -s "$CERT_DIR/privkey.pem" ]; then
        log "generate self-signed TLS certificate"
        openssl req -x509 -newkey rsa:2048 -nodes \
          -keyout "$CERT_DIR/privkey.pem" \
          -out "$CERT_DIR/fullchain.pem" \
          -days 3650 \
          -subj "/CN=www.bing.com" >/dev/null 2>&1
      fi
      ;;
  esac
}

write_config() {
  mkdir -p "$CONFIG_DIR"
  uuid="$(rand_uuid)"
  password="$(rand_b64 16)"
  password_hex="$(rand_hex 12)"
  reality_private=""
  reality_public=""
  reality_sid=""
  anytls_user="u$(rand_hex 4)"
  anytls_password="$(rand_hex 16)"

  case "$PROTOCOL" in
    vless|anytls)
      keys="$(sing-box generate reality-keypair)"
      reality_private="$(printf '%s\n' "$keys" | awk '/PrivateKey/ {print $NF}')"
      reality_public="$(printf '%s\n' "$keys" | awk '/PublicKey/ {print $NF}')"
      reality_sid="$(sing-box generate rand 8 --hex)"
      [ -n "$reality_private" ] && [ -n "$reality_public" ] && [ -n "$reality_sid" ] || fail "generate reality keys failed"
      printf '%s' "$reality_public" > "$CONFIG_DIR/.reality_pub"
      printf '%s' "$reality_sid" > "$CONFIG_DIR/.reality_sid"
      ;;
  esac

  case "$PROTOCOL" in
    ss)
      if [ "$SS_METHOD" = "2022-blake3-aes-128-gcm" ]; then ss_password="$password"; else ss_password="$password_hex"; fi
      cat > "$CONFIG_PATH" <<EOF
{
  "log": {"level": "info", "timestamp": true},
  "inbounds": [{
    "type": "shadowsocks",
    "tag": "ss-in",
    "listen": "::",
    "listen_port": $PORT,
    "method": "$SS_METHOD",
    "password": "$ss_password"
  }],
  "outbounds": [{"type": "direct", "tag": "direct-out"}]
}
EOF
      userinfo="$SS_METHOD:$ss_password"
      link="ss://$(url_encode "$userinfo")@$PUBLIC_HOST:$PORT#ss${NODE_NAME:+-$NODE_NAME}"
      ;;
    hy2)
      cat > "$CONFIG_PATH" <<EOF
{
  "log": {"level": "info", "timestamp": true},
  "inbounds": [{
    "type": "hysteria2",
    "tag": "hy2-in",
    "listen": "::",
    "listen_port": $PORT,
    "users": [{"password": "$password"}],
    "tls": {
      "enabled": true,
      "alpn": ["h3"],
      "certificate_path": "$CERT_DIR/fullchain.pem",
      "key_path": "$CERT_DIR/privkey.pem"
    }
  }],
  "outbounds": [{"type": "direct", "tag": "direct-out"}]
}
EOF
      link="hy2://$(url_encode "$password")@$PUBLIC_HOST:$PORT/?sni=www.bing.com&alpn=h3&insecure=1#hy2${NODE_NAME:+-$NODE_NAME}"
      ;;
    tuic)
      cat > "$CONFIG_PATH" <<EOF
{
  "log": {"level": "info", "timestamp": true},
  "inbounds": [{
    "type": "tuic",
    "tag": "tuic-in",
    "listen": "::",
    "listen_port": $PORT,
    "users": [{"uuid": "$uuid", "password": "$password"}],
    "congestion_control": "bbr",
    "tls": {
      "enabled": true,
      "alpn": ["h3"],
      "certificate_path": "$CERT_DIR/fullchain.pem",
      "key_path": "$CERT_DIR/privkey.pem"
    }
  }],
  "outbounds": [{"type": "direct", "tag": "direct-out"}]
}
EOF
      link="tuic://$uuid:$(url_encode "$password")@$PUBLIC_HOST:$PORT/?congestion_control=bbr&alpn=h3&sni=www.bing.com&insecure=1#tuic${NODE_NAME:+-$NODE_NAME}"
      ;;
    vless)
      cat > "$CONFIG_PATH" <<EOF
{
  "log": {"level": "info", "timestamp": true},
  "inbounds": [{
    "type": "vless",
    "tag": "vless-in",
    "listen": "::",
    "listen_port": $PORT,
    "users": [{"uuid": "$uuid", "flow": "xtls-rprx-vision"}],
    "tls": {
      "enabled": true,
      "server_name": "$REALITY_SNI",
      "reality": {
        "enabled": true,
        "handshake": {"server": "$REALITY_SNI", "server_port": 443},
        "private_key": "$reality_private",
        "short_id": ["$reality_sid"]
      }
    }
  }],
  "outbounds": [{"type": "direct", "tag": "direct-out"}]
}
EOF
      link="vless://$uuid@$PUBLIC_HOST:$PORT?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$REALITY_SNI&fp=chrome&pbk=$reality_public&sid=$reality_sid#reality${NODE_NAME:+-$NODE_NAME}"
      ;;
    anytls)
      cat > "$CONFIG_PATH" <<EOF
{
  "log": {"level": "info", "timestamp": true},
  "inbounds": [{
    "type": "anytls",
    "tag": "anytls-in",
    "listen": "::",
    "listen_port": $PORT,
    "users": [{"name": "$anytls_user", "password": "$anytls_password"}],
    "padding_scheme": [],
    "tls": {
      "enabled": true,
      "server_name": "$REALITY_SNI",
      "reality": {
        "enabled": true,
        "handshake": {"server": "$REALITY_SNI", "server_port": 443},
        "private_key": "$reality_private",
        "short_id": ["$reality_sid"]
      }
    }
  }],
  "outbounds": [{"type": "direct", "tag": "direct-out"}]
}
EOF
      link="anytls://$(url_encode "$anytls_password")@$PUBLIC_HOST:$PORT/?security=reality&sni=$REALITY_SNI&fp=chrome&pbk=$reality_public&sid=$reality_sid#anytls${NODE_NAME:+-$NODE_NAME}"
      ;;
  esac

  sing-box check -c "$CONFIG_PATH" >/dev/null || fail "sing-box config check failed"
  printf '%s\n' "$link" > "$URI_FILE"
  log "subscription URL generated"
  printf 'SUBSCRIPTION_URL=%s\n' "$link"
}

setup_service() {
  bin="$(command -v sing-box)"
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=sing-box service
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$bin run -c $CONFIG_PATH
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now sing-box
    systemctl restart sing-box
    return
  fi

  if command -v rc-service >/dev/null 2>&1; then
    cat > /etc/init.d/sing-box <<EOF
#!/sbin/openrc-run
name="sing-box"
description="sing-box service"
command="$bin"
command_args="run -c $CONFIG_PATH"
command_background="yes"
pidfile="/run/sing-box.pid"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.err"
supervisor=supervise-daemon
supervise_daemon_args="--respawn-max 0 --respawn-delay 3"
depend() {
  need net
}
EOF
    chmod +x /etc/init.d/sing-box
    rc-update add sing-box default >/dev/null 2>&1 || true
    rc-service sing-box restart
    return
  fi

  pkill -x sing-box >/dev/null 2>&1 || true
  nohup "$bin" run -c "$CONFIG_PATH" >/var/log/sing-box.log 2>/var/log/sing-box.err &
}

if [ -z "$PUBLIC_HOST" ]; then
  PUBLIC_HOST="$(get_public_ip)"
fi
[ -n "$PUBLIC_HOST" ] || fail "SINGBOX_PUBLIC_HOST is empty"

OS="$(detect_os)"
log "protocol=$PROTOCOL port=$PORT host=$PUBLIC_HOST"
install_base_deps "$OS"
install_singbox "$OS"
write_cert_if_needed
write_config
setup_service

sleep 1
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  systemctl is-active --quiet sing-box || fail "sing-box service is not active"
elif command -v rc-service >/dev/null 2>&1; then
  rc-service sing-box status >/dev/null 2>&1 || fail "sing-box service is not running"
fi

log "Sing-box deployed"
log "config: $CONFIG_PATH"
log "uri: $URI_FILE"
printf 'SUBSCRIPTION_URL=%s\n' "$(cat "$URI_FILE")"
cat "$URI_FILE"
