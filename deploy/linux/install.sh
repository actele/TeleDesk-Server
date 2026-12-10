#!/usr/bin/env bash
set -euo pipefail

BUNDLE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SERVICE_USER=teledesk
DATA_DIR=/var/lib/teledesk
CERT_DIR=$DATA_DIR/certs
DB_DIR=$DATA_DIR/db
LOG_DIR=/var/log/teledesk
ENV_DIR=/etc/teledesk
ENV_FILE=$ENV_DIR/server.env
BIN_PATH=/usr/local/bin/teledesk_server
WEB_PATH=/usr/share/teledesk/admin
UNIT_PATH=/etc/systemd/system/teledesk-server.service

PORT=9090
EXTERNAL_IP=${EXTERNAL_IP:-}
LOCAL_IP=${LOCAL_IP:-}
CERT_SOURCE=
ADMIN_USERNAME=
ADMIN_PASSWORD=
ADMIN_PASSWORD_FILE=
ADMIN_PORT=
TURN=auto
FIREWALL=auto
WITH_UPDATER=auto
BINARY=
ADMIN_DIR=
NEW_CERT=0
STAGE=

usage() {
  cat <<'EOF'
Usage: sudo ./install.sh [options]

Install the native TeleDesk signaling server as a systemd service.

  --binary PATH          teledesk_server binary (auto-detected in the bundle)
  --admin-dir PATH       admin web assets (auto-detected in the bundle)
  --port N               signaling port (default: 9090)
  --external-ip ADDR     public IPv4 or hostname clients use (default: detected)
  --local-ip ADDR        Coturn bind address (default: detected)
  --cert-source DIR      import api.teledesk.cn.key/_bundle.crt/_root.crt
  --admin-user NAME      enable the admin dashboard and set its username
  --admin-password-file F  read the admin password from the first line of F
  --admin-port N         serve the admin dashboard on a separate port
  --turn                 install and configure Coturn on this host
  --no-turn              skip Coturn (default: skip unless already configured)
  --updater              install the admin update worker (needs python3)
  --no-updater           do not install the update worker
  --no-firewall          do not add ufw/firewalld rules
  -h, --help             show this help

With --admin-user, the password is read interactively (or from
--admin-password-file in non-interactive shells). Re-running the script
upgrades the binary and web assets while keeping the certificate, database,
environment file and Coturn secret in place.
EOF
}

log() { printf '[teledesk] %s\n' "$*"; }
warn() { printf '[teledesk] warning: %s\n' "$*" >&2; }
die() { printf '[teledesk] error: %s\n' "$*" >&2; exit 1; }

cleanup() {
  if [[ -n $STAGE && -d $STAGE ]]; then
    rm -rf "$STAGE"
  fi
}
trap cleanup EXIT

while [[ $# -gt 0 ]]; do
  case $1 in
    --binary) BINARY=${2:?}; shift 2 ;;
    --admin-dir) ADMIN_DIR=${2:?}; shift 2 ;;
    --port) PORT=${2:?}; shift 2 ;;
    --external-ip) EXTERNAL_IP=${2:?}; shift 2 ;;
    --local-ip) LOCAL_IP=${2:?}; shift 2 ;;
    --cert-source) CERT_SOURCE=${2:?}; shift 2 ;;
    --admin-user) ADMIN_USERNAME=${2:?}; shift 2 ;;
    --admin-password-file) ADMIN_PASSWORD_FILE=${2:?}; shift 2 ;;
    --admin-port) ADMIN_PORT=${2:?}; shift 2 ;;
    --turn) TURN=yes; shift ;;
    --no-turn) TURN=no; shift ;;
    --updater) WITH_UPDATER=yes; shift ;;
    --no-updater) WITH_UPDATER=no; shift ;;
    --no-firewall) FIREWALL=no; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "run as root (sudo ./install.sh)"
[[ -d /run/systemd/system ]] || die "systemd is not running on this host"
[[ $PORT =~ ^[0-9]+$ ]] && ((PORT >= 1 && PORT <= 65535)) || die "invalid --port"
if [[ -n $ADMIN_PORT ]]; then
  [[ $ADMIN_PORT =~ ^[0-9]+$ ]] && ((ADMIN_PORT >= 1 && ADMIN_PORT <= 65535)) || die "invalid --admin-port"
fi
if [[ -n $ADMIN_USERNAME ]]; then
  [[ $ADMIN_USERNAME =~ ^[A-Za-z0-9_.-]+$ ]] || die "--admin-user may only contain letters, digits, dot, dash and underscore"
fi
case $(uname -m) in
  x86_64|amd64) HOST_ARCH=amd64 ;;
  aarch64|arm64) HOST_ARCH=arm64 ;;
  *) die "unsupported architecture: $(uname -m)" ;;
esac

first_file() {
  local candidate
  for candidate in "$@"; do
    if [[ -f $candidate ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

if [[ -z $BINARY ]]; then
  BINARY=$(first_file "$BUNDLE_DIR/teledesk_server" "$BUNDLE_DIR/../teledesk_server" \
    "$BUNDLE_DIR/../../dist/teledesk_server" || true)
fi
[[ -n $BINARY && -f $BINARY ]] || die "teledesk_server not found; pass --binary"

if [[ -z $ADMIN_DIR ]]; then
  ADMIN_DIR=$(first_file "$BUNDLE_DIR/admin/index.html" "$BUNDLE_DIR/../admin/index.html" \
    "$BUNDLE_DIR/../../src/admin/web/index.html" || true)
  [[ -n $ADMIN_DIR ]] && ADMIN_DIR=$(dirname -- "$ADMIN_DIR")
fi
[[ -n $ADMIN_DIR && -f $ADMIN_DIR/index.html ]] || die "admin web assets not found; pass --admin-dir"

GEN_CERTS=$(first_file "$BUNDLE_DIR/generate_certs.sh" "$BUNDLE_DIR/../generate_certs.sh" \
  "$BUNDLE_DIR/../../docker/generate_certs.sh" || true)
INSTALL_PY=$(first_file "$BUNDLE_DIR/install-linux.py" "$BUNDLE_DIR/../install-linux.py" \
  "$BUNDLE_DIR/../../updater/install-linux.py" || true)
UPDATE_PY=$(first_file "$BUNDLE_DIR/teledesk-update.py" "$BUNDLE_DIR/../teledesk-update.py" \
  "$BUNDLE_DIR/../../updater/teledesk-update.py" || true)

assert_private_file() {
  [[ -e $1 ]] || return 0
  if [[ -n $(find "$1" -maxdepth 0 -perm /022 -print -quit 2>/dev/null) ]]; then
    die "$1 is writable by group or other; move the release to a private directory"
  fi
}

assert_private_tree() {
  [[ -e $1 ]] || return 0
  if [[ -n $(find "$1" -perm /022 -print -quit 2>/dev/null) ]]; then
    die "$1 or a file below it is writable by group or other; move the release to a private directory"
  fi
}

stage_assets() {
  assert_private_tree "$BUNDLE_DIR"
  assert_private_file "$BINARY"
  assert_private_tree "$ADMIN_DIR"
  assert_private_file "$GEN_CERTS"
  assert_private_file "$INSTALL_PY"
  assert_private_file "$UPDATE_PY"

  STAGE=$(mktemp -d)
  chmod 0700 "$STAGE"
  install -m 0755 "$BINARY" "$STAGE/teledesk_server"
  BINARY=$STAGE/teledesk_server
  cp -a "$ADMIN_DIR" "$STAGE/admin"
  ADMIN_DIR=$STAGE/admin
  if [[ -n $GEN_CERTS ]]; then
    install -m 0755 "$GEN_CERTS" "$STAGE/generate_certs.sh"
    GEN_CERTS=$STAGE/generate_certs.sh
  fi
  if [[ -n $INSTALL_PY ]]; then
    install -m 0755 "$INSTALL_PY" "$STAGE/install-linux.py"
    INSTALL_PY=$STAGE/install-linux.py
  fi
  if [[ -n $UPDATE_PY ]]; then
    install -m 0755 "$UPDATE_PY" "$STAGE/teledesk-update.py"
    UPDATE_PY=$STAGE/teledesk-update.py
  fi
  install -m 0644 "$BUNDLE_DIR/teledesk-server.service" "$STAGE/teledesk-server.service"
  BUNDLE_DIR=$STAGE
}

stage_assets

detect_ip() {
  command -v ip >/dev/null 2>&1 || return 1
  ip -4 route get 1.1.1.1 2>/dev/null |
    awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }'
}

if [[ -z $EXTERNAL_IP ]]; then
  detected=$(detect_ip || true)
  if [[ -n $detected && -t 0 ]]; then
    read -r -p "[teledesk] public IP or hostname clients use [$detected]: " answer
    EXTERNAL_IP=${answer:-$detected}
  elif [[ -n $detected ]]; then
    EXTERNAL_IP=$detected
    warn "using detected address $EXTERNAL_IP; pass --external-ip if clients use another one"
  else
    die "cannot detect a public address; pass --external-ip"
  fi
fi
[[ $EXTERNAL_IP != *[[:space:]]* ]] || die "invalid --external-ip"

install_dependencies() {
  command -v apt-get >/dev/null 2>&1 || {
    warn "non-Debian host: install libsqlite3-0, libstdc++6, openssl, ca-certificates and curl manually"
    return 0
  }
  local packages=()
  command -v openssl >/dev/null 2>&1 || packages+=(openssl)
  command -v curl >/dev/null 2>&1 || packages+=(curl)
  command -v ip >/dev/null 2>&1 || packages+=(iproute2)
  grep -q 'libsqlite3\.so\.0' <<<"$(ldconfig -p 2>/dev/null)" || packages+=(libsqlite3-0)
  grep -q 'libstdc++\.so\.6' <<<"$(ldconfig -p 2>/dev/null)" || packages+=(libstdc++6)
  [[ -f /etc/ssl/certs/ca-certificates.crt ]] || packages+=(ca-certificates)
  if [[ ${#packages[@]} -gt 0 ]]; then
    log "installing runtime packages: ${packages[*]}"
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${packages[@]}"
  fi
}

ensure_user_and_directories() {
  if ! getent group "$SERVICE_USER" >/dev/null; then
    groupadd --system "$SERVICE_USER"
  fi
  if ! getent passwd "$SERVICE_USER" >/dev/null; then
    useradd --system --gid "$SERVICE_USER" --home-dir "$DATA_DIR" \
      --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
  fi
  install -d -m 0755 "$DATA_DIR"
  install -d -o root -g "$SERVICE_USER" -m 0750 "$CERT_DIR"
  install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0750 "$DB_DIR" "$LOG_DIR"
  install -d -m 0700 "$ENV_DIR"
  if [[ ! -f $ENV_FILE ]]; then
    install -m 0600 /dev/null "$ENV_FILE"
  else
    chmod 0600 "$ENV_FILE"
  fi
}

env_value() {
  sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1
}

resolve_admin_password() {
  [[ -n $ADMIN_USERNAME ]] || return 0
  local existing confirm prompt
  existing=$(env_value ADMIN_PASSWORD || true)
  if [[ -n $ADMIN_PASSWORD_FILE ]]; then
    assert_private_file "$ADMIN_PASSWORD_FILE"
    [[ -f $ADMIN_PASSWORD_FILE && -r $ADMIN_PASSWORD_FILE ]] ||
      die "cannot read --admin-password-file: $ADMIN_PASSWORD_FILE"
    IFS= read -r ADMIN_PASSWORD <"$ADMIN_PASSWORD_FILE" || true
    [[ -n $ADMIN_PASSWORD ]] || die "admin password file is empty"
  elif [[ -t 0 ]]; then
    prompt='[teledesk] admin password: '
    [[ -n $existing ]] && prompt='[teledesk] new admin password (Enter to keep): '
    read -r -s -p "$prompt" ADMIN_PASSWORD || true
    printf '\n'
    if [[ -n $ADMIN_PASSWORD ]]; then
      read -r -s -p '[teledesk] confirm admin password: ' confirm || true
      printf '\n'
      [[ $ADMIN_PASSWORD == "$confirm" ]] || die "admin passwords do not match"
    elif [[ -n $existing ]]; then
      ADMIN_PASSWORD=$existing
    else
      die "admin password is required"
    fi
  elif [[ -n $existing ]]; then
    ADMIN_PASSWORD=$existing
  else
    die "non-interactive install: pass --admin-password-file"
  fi
  case $ADMIN_PASSWORD in
    *[\"\\]*) die "admin password must not contain double quotes or backslashes" ;;
  esac
}

set_env() {
  local key=$1 value=$2 tmp
  [[ $key =~ ^[A-Z_][A-Z0-9_]*$ ]] || die "invalid environment key: $key"
  [[ $value != *$'\n'* ]] || die "$key must be a single line"
  tmp=$(mktemp)
  grep -v "^${key}=" "$ENV_FILE" >"$tmp" 2>/dev/null || true
  printf '%s=%s\n' "$key" "$value" >>"$tmp"
  cat "$tmp" >"$ENV_FILE"
  rm -f "$tmp"
  chmod 0600 "$ENV_FILE"
}

install_certificates() {
  if [[ -n $CERT_SOURCE ]]; then
    local name
    for name in api.teledesk.cn.key api.teledesk.cn_bundle.crt; do
      [[ -f $CERT_SOURCE/$name ]] || die "missing $name in $CERT_SOURCE"
    done
    install -o root -g "$SERVICE_USER" -m 0640 "$CERT_SOURCE/api.teledesk.cn.key" "$CERT_DIR/"
    install -m 0644 "$CERT_SOURCE/api.teledesk.cn_bundle.crt" "$CERT_DIR/"
    if [[ -f $CERT_SOURCE/api.teledesk.cn_root.crt ]]; then
      install -m 0644 "$CERT_SOURCE/api.teledesk.cn_root.crt" "$CERT_DIR/"
    else
      warn "no api.teledesk.cn_root.crt in --cert-source; distribute the signing CA manually"
    fi
    return 0
  fi
  if [[ -s $CERT_DIR/api.teledesk.cn.key && -s $CERT_DIR/api.teledesk.cn_bundle.crt ]]; then
    log "reusing the certificate under $CERT_DIR"
    return 0
  fi
  [[ $EXTERNAL_IP =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] ||
    die "generating a certificate needs an IPv4 --external-ip (or pass --cert-source)"
  [[ -n $GEN_CERTS ]] || die "generate_certs.sh not found; pass --cert-source"
  local staging
  staging=$(mktemp -d)
  bash "$GEN_CERTS" "$EXTERNAL_IP" "$staging" >/dev/null
  install -o root -g "$SERVICE_USER" -m 0640 "$staging/api.teledesk.cn.key" "$CERT_DIR/"
  install -m 0644 "$staging/api.teledesk.cn_bundle.crt" "$staging/api.teledesk.cn_root.crt" "$CERT_DIR/"
  mkdir -p "$DATA_DIR/client"
  install -m 0644 "$staging/api.teledesk.cn_root.crt" "$DATA_DIR/client/api.teledesk.cn_root.crt"
  rm -rf "$staging"
  NEW_CERT=1
}

install_server() {
  if [[ -f $BIN_PATH ]] && ! cmp -s "$BINARY" "$BIN_PATH"; then
    cp -a "$BIN_PATH" "$BIN_PATH.bak.$(date +%Y%m%d%H%M%S)"
  fi
  install -m 0755 "$BINARY" "$BIN_PATH"

  install -d -m 0755 "$(dirname -- "$WEB_PATH")"
  local staging
  staging=$(mktemp -d "$(dirname -- "$WEB_PATH")/.admin.XXXXXX")
  cp -a "$ADMIN_DIR/." "$staging/"
  chmod -R a+rX "$staging"
  rm -rf "$WEB_PATH"
  mv "$staging" "$WEB_PATH"
}

install_unit() {
  install -d -m 0755 "$(dirname -- "$UNIT_PATH")"
  install -m 0644 "$BUNDLE_DIR/teledesk-server.service" "$UNIT_PATH"
  systemctl daemon-reload
  systemctl enable teledesk-server.service >/dev/null
  if systemctl is-active --quiet teledesk-server.service; then
    systemctl restart teledesk-server.service
  else
    systemctl start teledesk-server.service
  fi
}

configure_turn() {
  command -v apt-get >/dev/null 2>&1 || die "--turn requires apt-get (Debian/Ubuntu)"
  [[ $EXTERNAL_IP =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] ||
    die "Coturn needs an IPv4 --external-ip (got $EXTERNAL_IP)"
  if ! dpkg -s coturn >/dev/null 2>&1; then
    log "installing coturn"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends coturn
  fi
  if [[ -z $LOCAL_IP ]]; then
    if command -v ip >/dev/null 2>&1 &&
      grep -qx "$EXTERNAL_IP" <<<"$(ip -4 -o addr show scope global 2>/dev/null | awk '{ print $4 }' | cut -d/ -f1)"; then
      LOCAL_IP=$EXTERNAL_IP
    else
      LOCAL_IP=$(detect_ip || true)
    fi
  fi
  [[ -n $LOCAL_IP ]] || die "cannot detect the Coturn bind address; pass --local-ip"

  local secret
  secret=$(env_value COTURN_AUTH_SECRET)
  [[ -n $secret ]] || secret=$(openssl rand -hex 32)

  if [[ ! -f $ENV_DIR/turnserver.conf.original && -f /etc/turnserver.conf ]]; then
    cp -p /etc/turnserver.conf "$ENV_DIR/turnserver.conf.original"
  fi

  local config
  config=$(mktemp)
  chmod 0640 "$config"
  cat >"$config" <<EOF
listening-ip=$LOCAL_IP
relay-ip=$LOCAL_IP
external-ip=$EXTERNAL_IP/$LOCAL_IP
listening-port=3478
min-port=50000
max-port=60000
realm=teledesk
fingerprint
use-auth-secret
static-auth-secret=$secret
no-tls
no-dtls
no-cli
no-multicast-peers
denied-peer-ip=10.0.0.0-10.255.255.255
denied-peer-ip=172.16.0.0-172.31.255.255
denied-peer-ip=192.168.0.0-192.168.255.255
denied-peer-ip=169.254.0.0-169.254.255.255
denied-peer-ip=100.100.100.200
syslog
EOF
  install -o root -g turnserver -m 0640 "$config" /etc/turnserver.conf
  rm -f "$config"

  if [[ -f /etc/default/coturn ]]; then
    if grep -q '^TURNSERVER_ENABLED=' /etc/default/coturn; then
      sed -i 's/^TURNSERVER_ENABLED=.*/TURNSERVER_ENABLED=1/' /etc/default/coturn
    else
      printf 'TURNSERVER_ENABLED=1\n' >>/etc/default/coturn
    fi
  fi

  set_env COTURN_PUBLIC_HOST "$EXTERNAL_IP"
  set_env COTURN_PORT 3478
  set_env COTURN_AUTH_SECRET "$secret"
  TURN=yes
  systemctl enable coturn.service >/dev/null 2>&1 || true
  systemctl restart coturn.service
}

open_firewall() {
  [[ $FIREWALL == auto ]] || return 0
  local relay=no
  [[ $TURN == yes || $TURN == configured ]] && relay=yes
  if command -v ufw >/dev/null 2>&1 && grep -qi '^Status: active' <<<"$(ufw status 2>/dev/null)"; then
    ufw allow "$PORT"/tcp >/dev/null || true
    if [[ $relay == yes ]]; then
      ufw allow 3478/tcp >/dev/null || true
      ufw allow 3478/udp >/dev/null || true
      ufw allow 50000:60000/udp >/dev/null || true
    fi
    log "opened ports in ufw"
  elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port="$PORT"/tcp >/dev/null || true
    if [[ $relay == yes ]]; then
      firewall-cmd --permanent --add-port=3478/tcp >/dev/null || true
      firewall-cmd --permanent --add-port=3478/udp >/dev/null || true
      firewall-cmd --permanent --add-port=50000-60000/udp >/dev/null || true
    fi
    firewall-cmd --reload >/dev/null || true
    log "opened ports in firewalld"
  fi
}

install_updater() {
  case $WITH_UPDATER in
    no) return 0 ;;
    yes)
      [[ -n $INSTALL_PY && -n $UPDATE_PY ]] || die "--updater needs install-linux.py and teledesk-update.py in the bundle"
      command -v python3 >/dev/null 2>&1 || {
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3
      }
      ;;
    auto)
      [[ -n $INSTALL_PY && -n $UPDATE_PY ]] || {
        warn "update worker not bundled; skipping (use the package from the release page for auto-updates)"
        return 0
      }
      if ! command -v python3 >/dev/null 2>&1; then
        warn "python3 not installed; skipping the update worker"
        return 0
      fi
      ;;
  esac

  log "installing the admin update worker"
  local dir
  dir=$(dirname -- "$INSTALL_PY")
  (
    cd "$dir"
    python3 "$INSTALL_PY" systemd --port "$PORT"
  )
}

verify_service() {
  command -v curl >/dev/null 2>&1 || {
    warn "curl not installed; skipped the local health check"
    return 0
  }
  for _ in $(seq 1 30); do
    if [[ -f $CERT_DIR/api.teledesk.cn_root.crt ]] &&
      curl -fsS --cacert "$CERT_DIR/api.teledesk.cn_root.crt" \
        --connect-to "$EXTERNAL_IP:$PORT:127.0.0.1:$PORT" \
        "https://$EXTERNAL_IP:$PORT/stats" >/dev/null 2>&1; then
      log "local health check passed on port $PORT"
      return 0
    fi
    if [[ ! -f $CERT_DIR/api.teledesk.cn_root.crt ]] &&
      curl -fsSk --resolve "$EXTERNAL_IP:$PORT:127.0.0.1" \
        "https://$EXTERNAL_IP:$PORT/stats" >/dev/null 2>&1; then
      log "local health check passed on port $PORT"
      return 0
    fi
    sleep 1
  done
  systemctl --no-pager --lines=0 status teledesk-server.service || true
  die "health check failed; inspect: journalctl -u teledesk-server -n 50"
}

log "target architecture: $HOST_ARCH"
install_dependencies
ensure_user_and_directories
resolve_admin_password
install_certificates
install_server

set_env TELEDESK_SERVER_PORT "$PORT"
if [[ -n $ADMIN_USERNAME ]]; then
  set_env ADMIN_USERNAME "$ADMIN_USERNAME"
fi
if [[ -n $ADMIN_PASSWORD ]]; then
  set_env ADMIN_PASSWORD "$ADMIN_PASSWORD"
  unset ADMIN_PASSWORD
fi
if [[ -n $ADMIN_PORT ]]; then
  set_env TELEDESK_ADMIN_PORT "$ADMIN_PORT"
fi

case $TURN in
  auto)
    if [[ -n $(env_value COTURN_PUBLIC_HOST) && -n $(env_value COTURN_AUTH_SECRET) ]]; then
      TURN=configured
    else
      TURN=no
    fi
    ;;
esac

if [[ $TURN == yes ]]; then
  configure_turn
fi

install_unit
install_updater
open_firewall
verify_service

log "installation complete"
printf '  service      : teledesk-server.service (%s)\n' "$(systemctl is-active teledesk-server.service)"
printf '  binary       : %s\n' "$BIN_PATH"
printf '  certificate  : %s\n' "$CERT_DIR"
printf '  environment  : %s\n' "$ENV_FILE"
printf '  signaling    : %s:%s (TCP)\n' "$EXTERNAL_IP" "$PORT"
if [[ -n $ADMIN_USERNAME ]]; then
  printf '  admin        : https://%s:%s/admin\n' "$EXTERNAL_IP" "${ADMIN_PORT:-$PORT}"
else
  printf '  admin        : disabled (set --admin-user)\n'
fi
if [[ $TURN == yes || $TURN == configured ]]; then
  printf '  turn         : udp/tcp 3478, relay udp 50000-60000\n'
else
  printf '  turn         : not configured; rerun with --turn if clients cannot connect directly\n'
fi
if [[ $NEW_CERT -eq 1 ]]; then
  printf '\nImport this CA on both clients: %s\n' "$DATA_DIR/client/api.teledesk.cn_root.crt"
fi
printf 'Logs: journalctl -u teledesk-server -f  |  %s/*.log\n' "$LOG_DIR"
