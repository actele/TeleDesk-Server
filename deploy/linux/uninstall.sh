#!/usr/bin/env bash
set -euo pipefail

SERVICE_USER=teledesk
DATA_DIR=/var/lib/teledesk
LOG_DIR=/var/log/teledesk
ENV_DIR=/etc/teledesk
UPDATER_STATE=/var/lib/teledesk-updater
BIN_PATH=/usr/local/bin/teledesk_server
WORKER_PATH=/usr/local/libexec/teledesk-update.py
WEB_ROOT=/usr/share/teledesk
UNIT_DIR=/etc/systemd/system

PURGE=0
while [[ $# -gt 0 ]]; do
  case $1 in
    --purge) PURGE=1; shift ;;
    -h|--help)
      printf 'Usage: sudo ./uninstall.sh [--purge]\n'
      printf '  --purge  also delete data, logs, certificates and the service user\n'
      exit 0
      ;;
    *) printf 'error: unknown argument: %s\n' "$1" >&2; exit 1 ;;
  esac
done

[[ $EUID -eq 0 ]] || { printf 'error: run as root\n' >&2; exit 1; }

for unit in teledesk-updater.service teledesk-server.service; do
  systemctl disable --now "$unit" >/dev/null 2>&1 || true
done

rm -f "$UNIT_DIR/teledesk-server.service" "$UNIT_DIR/teledesk-updater.service"
rm -rf "$UNIT_DIR/teledesk-server.service.d"
systemctl daemon-reload

rm -f "$BIN_PATH" "$BIN_PATH".bak.* "$WORKER_PATH"
rm -rf "$WEB_ROOT"

if [[ $PURGE -eq 1 ]]; then
  systemctl disable --now coturn.service >/dev/null 2>&1 || true
  rm -rf "$DATA_DIR" "$LOG_DIR" "$ENV_DIR" "$UPDATER_STATE"
  userdel "$SERVICE_USER" >/dev/null 2>&1 || true
  groupdel "$SERVICE_USER" >/dev/null 2>&1 || true
  printf 'Purged data, logs, certificates and the %s user.\n' "$SERVICE_USER"
  printf 'Coturn was stopped; /etc/turnserver.conf and the coturn package were kept.\n'
else
  printf 'Removed the service, binary and web assets.\n'
  printf 'Kept %s, %s and %s; rerun with --purge to delete them.\n' "$DATA_DIR" "$LOG_DIR" "$ENV_DIR"
fi
