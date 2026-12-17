#!/usr/bin/env bash
# Removes the Ookla Speedtest Server installed by install-ookla.sh: the service, /opt/ookla, its
# certificate and renewal hook, and the ufw rules it added. Your DNS records on Cloudflare stay: delete them there.
#
#   curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/ookla-speedtest-server/main/uninstall-ookla.sh | sudo bash
set -uo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Please run as root: sudo bash $0" >&2; exit 1; }
INFO_FILE=/root/ookla-speedtest.txt
DOMAIN="${SPEEDTEST_DOMAIN:-}"
[ -z "${DOMAIN}" ] && [ -f "${INFO_FILE}" ] && DOMAIN="$(sed -nE 's/^Host:[[:space:]]+([^:]+):8080.*/\1/p' "${INFO_FILE}")"

echo "==> Stopping OoklaServer"
systemctl disable --now ooklaserver 2>/dev/null || true
pids="$(pgrep -x OoklaServer || true)"
[ -n "${pids}" ] && kill ${pids} 2>/dev/null
rm -f /etc/systemd/system/ooklaserver.service
systemctl daemon-reload

echo "==> Removing files"
rm -rf /opt/ookla
rm -f /etc/letsencrypt/renewal-hooks/deploy/ookla-restart.sh "${INFO_FILE}"

if [ -n "${DOMAIN}" ] && command -v certbot >/dev/null && [ -d "/etc/letsencrypt/live/${DOMAIN}" ]; then
  echo "==> Deleting the certificate of ${DOMAIN}"
  certbot delete --non-interactive --cert-name "${DOMAIN}" || true
fi

if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
  echo "==> Removing the ufw rules added by the installer (comment 'Ookla Speedtest')"
  # Only our rules, by number, last first (the numbers shift after each delete).
  for n in $(ufw status numbered | grep 'Ookla Speedtest' | sed -nE 's/^\[ *([0-9]+)\].*/\1/p' | sort -rn); do
    ufw --force delete "${n}" >/dev/null || true
  done
fi

echo
echo "Ookla Speedtest Server removed.${DOMAIN:+ Delete the DNS records of ${DOMAIN} on Cloudflare if you no longer need them.}"
echo "certbot stays installed (apt remove certbot to remove it)."
