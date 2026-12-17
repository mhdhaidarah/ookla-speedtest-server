#!/usr/bin/env bash
# Ookla Speedtest Server (OoklaServer) installer: a ready server, end to end.
#
#   curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/ookla-speedtest-server/main/install-ookla.sh | sudo bash
#
# What it does:
#   - Shows what to create first: the DNS records on Cloudflare (DNS only, grey cloud), and the ports
#     to forward (destination NAT) when the server is behind a router
#   - Asks for the host name, then waits until the DNS name points at this server
#   - Downloads the newest OoklaServer from Ookla (install.speedtest.net, stable)
#   - Gets a real Let's Encrypt certificate (certbot, port 80) and renews it by itself
#   - Runs OoklaServer under systemd: starts at boot, restarts if it stops
#   - Opens the ports in ufw / firewalld when they are active
#   - Checks everything and prints what to enter in Ookla's Server Tester
#
# Run it again at any time: it updates OoklaServer to the newest version and checks everything again.
# Options (environment variables):
#   SPEEDTEST_DOMAIN=speedtest.example.com   the host name (no question asked)
#   LE_EMAIL=you@example.com                 e-mail for Let's Encrypt (optional)
#   EXTRA_ALLOWED_DOMAINS="*.example.com"    more sites allowed to embed tests (crossdomain)
#   DNS_WAIT=900                             seconds to wait for the DNS records (default 900)
set -euo pipefail

INSTALL_DIR="/opt/ookla"
PROPS="${INSTALL_DIR}/OoklaServer.properties"
UNIT="/etc/systemd/system/ooklaserver.service"
HOOK="/etc/letsencrypt/renewal-hooks/deploy/ookla-restart.sh"
INFO_FILE="/root/ookla-speedtest.txt"
DOWNLOAD_BASE="https://install.speedtest.net/ooklaserver"
DNS_WAIT="${DNS_WAIT:-900}"

log()  { echo -e "\n\033[1;36m==> $*\033[0m"; }
warn() { echo -e "\033[1;33mWARNING: $*\033[0m"; }
die()  { echo -e "\033[1;31mERROR: $*\033[0m" >&2; exit 1; }
b()    { echo -e "\033[1m$*\033[0m"; }

[ "$(id -u)" -eq 0 ] || die "Please run as root:  sudo bash $0"
LOG=/var/log/ookla-speedtest-install.log
# ------------------------------------------------------------------ progress (shows the person it is working)
# Every long step runs in the background with its output in ${LOG}; the screen shows a progress bar (apt) or a
# spinner with the elapsed time (and, for steps that report progress, each progress line in full). A failed step prints the end of the log and stops.
echo "==== $(date -u +"%F %T UTC")" >> "${LOG}"; chmod 600 "${LOG}"
TTY_OUT=0; [ -t 2 ] && TTY_OUT=1
# The real width of the person's terminal, followed on resize. Only bash's own checkwinsize is used: under
# sudo-rs (Ubuntu 26.04) any stty/tput or terminal read from a child process is stopped and the installer freezes.
shopt -s checkwinsize
_cols() { /bin/true; COLS="${COLUMNS:-100}"; [ "${COLS}" -ge 40 ] 2>/dev/null || COLS=100; }
_cols
_line() { printf '\r\033[K%s' "${1:0:$((COLS - 1))}" >&2; }
_bar() {   # _bar <percent> <text>
  local p="$1" w=24 f; [ "${p}" -gt 100 ] && p=100; f=$((p * w / 100))
  _line "  [$(printf '%*s' "${f}" '' | tr ' ' '#')$(printf '%*s' $((w - f)) '' | tr ' ' '.')] $(printf '%3d' "${p}")%  $2"
}
_fail() {  # _fail <label> <exit code>
  echo >&2; echo -e "\033[1;31m  x ${1} failed (exit ${2}). Last lines of ${LOG}:\033[0m" >&2
  tail -n 25 "${LOG}" | sed 's/^/    /' >&2
  die "${1} failed. Full log: ${LOG}"
}
_done() { [ ${TTY_OUT} = 1 ] && _line ""; [ ${TTY_OUT} = 1 ] && printf '\r' >&2; echo -e "  \033[1;32mok\033[0m ${1} ($(( SECONDS - $2 ))s)" >&2; }
_watch() { # _watch <pid> <label> <start>: spinner + elapsed time until <pid> ends. With STEP_SHOW=<regex> set,
           # every new log line that matches is printed in full above the spinner (nothing is cut).
  local pid="$1" label="$2" t0="$3" i=0 s='|/-\' last=0 seen
  seen="$(wc -l < "${LOG}")"
  _show_new() {
    local n; n="$(wc -l < "${LOG}")"
    [ "${n}" -gt "${seen}" ] || return 0
    [ ${TTY_OUT} = 1 ] && _line ""
    sed -n "$((seen + 1)),${n}p" "${LOG}" | tr -d '\r' | grep -E "${STEP_SHOW}" \
      | sed -E 's#^[0-9]{2}/[0-9]{2}/[0-9]{4} ##; s#^#    #' >&2 || true
    seen="${n}"
  }
  trap 'kill "${pid}" 2>/dev/null; echo >&2; die "Stopped."' INT TERM
  [ ${TTY_OUT} = 1 ] || echo "  ... ${label}" >&2
  while kill -0 "${pid}" 2>/dev/null; do
    [ -n "${STEP_SHOW:-}" ] && _show_new
    if [ ${TTY_OUT} = 1 ]; then
      (( i % 8 )) || _cols
      _line "  ${s:i++%4:1} ${label}  ($(( SECONDS - t0 ))s)"
      sleep 0.25
    else
      sleep 1; if [ $(( SECONDS - last )) -ge 30 ]; then last=${SECONDS}; echo "  ... still working: ${label} ($(( SECONDS - t0 ))s)" >&2; fi
    fi
  done
  [ -n "${STEP_SHOW:-}" ] && _show_new
  trap - INT TERM
}
step() {   # step "<label>" command [args...]   (a shell function works too)
  local label="$1" t0=${SECONDS} pid rc=0; shift
  echo "---- ${label}: $*" >> "${LOG}"
  "$@" < /dev/null >> "${LOG}" 2>&1 &
  pid=$!
  _watch "${pid}" "${label}" "${t0}"
  wait "${pid}" || rc=$?
  [ ${rc} = 0 ] || _fail "${label}" "${rc}"
  _done "${label}" "${t0}"
}
apt_step() { # apt_step "<label>" <apt-get arguments>: a real progress bar, downloads then installs
  local label="$1" t0=${SECONDS} pid rc=0 fifo kind pkg pct msg last=-1; shift
  fifo="$(mktemp -u)"; mkfifo -m 600 "${fifo}"
  echo "---- ${label}: apt-get $*" >> "${LOG}"
  DEBIAN_FRONTEND=noninteractive apt-get -y -q -o APT::Status-Fd=3 "$@" < /dev/null 3> "${fifo}" >> "${LOG}" 2>&1 &
  pid=$!
  trap 'kill "${pid}" 2>/dev/null; rm -f "${fifo}"; echo >&2; die "Stopped."' INT TERM
  [ ${TTY_OUT} = 1 ] && _bar 0 "${label}"
  while IFS=: read -r kind pkg pct msg; do
    pct="${pct%%.*}"; [[ "${pct}" =~ ^[0-9]+$ ]] || continue
    case "${kind}" in
      dlstatus) [ ${TTY_OUT} = 1 ] && _bar "${pct}" "Downloading  ${msg}" ;;
      pmstatus) [ ${TTY_OUT} = 1 ] && _bar "${pct}" "Installing   ${pkg}" ;;
      *) continue ;;
    esac
    if [ ${TTY_OUT} = 0 ] && [ $(( pct / 25 )) != "${last}" ]; then last=$(( pct / 25 )); echo "  ... ${label}: ${kind%status} ${pct}%" >&2; fi
  done < "${fifo}"
  wait "${pid}" || rc=$?
  trap - INT TERM; rm -f "${fifo}"
  [ ${rc} = 0 ] || _fail "${label}" "${rc}"
  _done "${label}" "${t0}"
}
fetch() {  # fetch "<label>" <url> <file>: a download with a progress bar
  local label="$1" url="$2" out="$3"
  if [ ${TTY_OUT} = 1 ]; then
    echo "  ${label}" >&2
    curl -fL --progress-bar --retry 3 -o "${out}" "${url}" || die "Could not download ${url}"
  else
    curl -fsSL --retry 3 -o "${out}" "${url}" || die "Could not download ${url}"
  fi
}
wait_until() { # wait_until "<label>" <seconds> command...: retry every 3s up to <seconds>, showing the wait; 0 = ready
  local label="$1" limit="$2" t0=${SECONDS} i=0 s='|/-\' last=0; shift 2
  [ ${TTY_OUT} = 1 ] || echo "  ... ${label}" >&2
  while [ $(( SECONDS - t0 )) -lt "${limit}" ]; do
    if "$@" >/dev/null 2>&1; then [ ${TTY_OUT} = 1 ] && _line "" && printf '\r' >&2; return 0; fi
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
      if [ ${TTY_OUT} = 1 ]; then _line "  ${s:i++%4:1} ${label}  ($(( SECONDS - t0 ))s)"
      elif [ $(( SECONDS - last )) -ge 30 ]; then last=${SECONDS}; echo "  ... still waiting: ${label} ($(( SECONDS - t0 ))s)" >&2; fi
      sleep 0.25
    done
  done
  [ ${TTY_OUT} = 1 ] && _line "" && printf '\r' >&2
  return 1
}

# ------------------------------------------------------------------ helpers
local_ip4() { ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true; }
# The address the internet sees (Cloudflare's trace page answers with the caller's address).
public_ip4() { curl -4 -fsS --max-time 8 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p' || true; }
public_ip6() { curl -6 -fsS --max-time 8 'https://[2606:4700:4700::1111]/cdn-cgi/trace' 2>/dev/null | sed -n 's/^ip=//p' || true; }
norm_ip() { if command -v python3 >/dev/null; then python3 -c 'import ipaddress,sys; print(ipaddress.ip_address(sys.argv[1]))' "$1" 2>/dev/null || echo "$1"; else echo "$1"; fi; }
# Public DNS answer (Cloudflare DNS over HTTPS), so a local resolver cache never hides a fresh record.
dns_lookup() { # dns_lookup <name> <A|AAAA>
  local t=1; [ "$2" = AAAA ] && t=28
  curl -fsS --max-time 8 -H 'accept: application/dns-json' "https://cloudflare-dns.com/dns-query?name=$1&type=$2" 2>/dev/null \
    | grep -oE "\"type\":${t},\"TTL\":[0-9]+,\"data\":\"[^\"]+\"" | sed -E 's/.*"data":"([^"]+)"/\1/' || true
}
cf_proxied() { curl -fsS --max-time 6 "http://$1/cdn-cgi/trace" 2>/dev/null | grep -q '^fl='; }
listening() { # listening <tcp|udp> <port>
  if [ "$1" = tcp ]; then ss -Hltn "sport = :$2" 2>/dev/null | grep -q .; else ss -Hlun "sport = :$2" 2>/dev/null | grep -q .; fi
}
port_owner() { ss -Hltnp "sport = :$1" 2>/dev/null | sed -nE 's/.*users:\(\("([^"]+)".*/\1/p' | head -1 || true; }

# ------------------------------------------------------------------ checks before anything is changed
. /etc/os-release 2>/dev/null || true
case "${ID:-}" in
  ubuntu|debian) ;;
  *) case " ${ID_LIKE:-} " in *" debian "*|*" ubuntu "*) ;; *) die "This installer supports Ubuntu and Debian (found: ${PRETTY_NAME:-unknown})." ;; esac ;;
esac
case "$(uname -m)" in
  x86_64)         PKG="linux-x86_64-static-musl" ;;
  aarch64|arm64)  PKG="linux-aarch64-static-musl" ;;
  *) die "Unsupported CPU $(uname -m): OoklaServer is built for x86_64 and aarch64." ;;
esac
command -v curl >/dev/null || { log "Installing curl"; apt_step "curl" install curl ca-certificates; }

log "Finding this server's addresses"
LOCAL4="$(local_ip4)"
PUB4="${PUBLIC_IP:-$(public_ip4)}"; PUB6="${PUBLIC_IP6:-$(public_ip6)}"
[ -n "${PUB4}" ] || die "This server cannot reach the internet over IPv4 (https://1.1.1.1 did not answer)."
[ -n "${PUB6}" ] && PUB6="$(norm_ip "${PUB6}")"
NAT=0; [ -n "${LOCAL4}" ] && [ "${LOCAL4}" != "${PUB4}" ] && NAT=1
echo "  Public IPv4:  ${PUB4}"
[ ${NAT} = 1 ] && echo "  Server IPv4:  ${LOCAL4}  (behind NAT: the router forwards to it)"
echo "  Public IPv6:  ${PUB6:-none (IPv4 only: fine)}"

# ------------------------------------------------------------------ what to prepare first
show_help() {
  local srv="${LOCAL4:-<server-ip>}"
  cat <<HELP

======================================================================
 BEFORE YOU CONTINUE: prepare these 2 things
======================================================================

 1) The host name on Cloudflare
    dash.cloudflare.com -> your domain -> DNS -> Records -> Add record

    Type   Name        Content                     Proxy status            TTL
    A      speedtest   ${PUB4}$(printf '%*s' $((28 - ${#PUB4})) '')DNS only (grey cloud)   Auto
HELP
  [ -n "${PUB6}" ] && printf '    AAAA   speedtest   %s%*sDNS only (grey cloud)   Auto   (optional, IPv6)\n' "${PUB6}" $((28 - ${#PUB6})) ''
  cat <<HELP

    -> The host name is then speedtest.<your-domain>, e.g. speedtest.example.com
    -> The proxy MUST be OFF (grey cloud, "DNS only"). Through Cloudflare the
       test would measure Cloudflare, not this server, and Cloudflare does not
       carry ports 5060 / 8080.
HELP
  [ -z "${PUB6}" ] && echo "    -> This server has no IPv6: do NOT add an AAAA record."
  cat <<HELP
    -> Domain not on Cloudflare? Create the same records at your DNS provider.

 2) The ports, open to this server from the internet
    TCP 80           certificate from Let's Encrypt (issue + renewal)
    TCP + UDP 5060   speed test
    TCP + UDP 8080   speed test (HTTPS)

    Cloud VPS: allow them in the provider's firewall too, if one is attached
    (Linode Cloud Firewall, AWS Security Group, Hetzner Firewall ...).
HELP
  if [ ${NAT} = 1 ]; then
    echo
    b "    This server is BEHIND A ROUTER (it is ${srv}, the internet sees ${PUB4})."
    echo "    Destination NAT (port forward) on the router, to ${srv}:"
  else
    echo
    echo "    If the server sits behind a router (on premises), forward on the router"
    echo "    (destination NAT) to the server's own IP (${srv} here):"
  fi
  cat <<HELP
      public ${PUB4}  TCP 80, 5060, 8080  ->  ${srv}  same ports
      public ${PUB4}  UDP 5060, 8080      ->  ${srv}  same ports

    MikroTik:
      /ip firewall nat add chain=dstnat dst-address=${PUB4} protocol=tcp dst-port=80,5060,8080 action=dst-nat to-addresses=${srv} comment="Ookla Speedtest"
      /ip firewall nat add chain=dstnat dst-address=${PUB4} protocol=udp dst-port=5060,8080 action=dst-nat to-addresses=${srv} comment="Ookla Speedtest"
    (public IP from PPPoE / changing: use in-interface=<WAN> instead of dst-address)
    IPv6 is not NATed: allow TCP 80 and TCP + UDP 5060, 8080 to the server's
    IPv6 address in the router's IPv6 firewall (forward chain).
======================================================================

HELP
}

DOMAIN="${SPEEDTEST_DOMAIN:-}"
if [ -z "${DOMAIN}" ]; then
  show_help
  # The answer is read in the main shell only: under sudo-rs a child process that reads the terminal is stopped.
  if { exec 3</dev/tty; } 2>/dev/null; then
    while :; do
      read -r -u 3 -p "When the records are created, enter the host name (e.g. speedtest.example.com): " DOMAIN || die "No answer."
      DOMAIN="$(echo "${DOMAIN}" | tr 'A-Z' 'a-z' | sed -E 's#^[a-z]+://##; s#[/:].*$##; s/^ +| +$//g')"
      [[ "${DOMAIN}" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{1,62}$ ]] && break
      echo "  \"${DOMAIN}\" is not a host name. Example: speedtest.example.com"
    done
    { exec 3<&-; } 2>/dev/null
  else
    die "No terminal to ask the host name. Run:  curl -fsSL <url> | sudo SPEEDTEST_DOMAIN=speedtest.example.com bash"
  fi
else
  DOMAIN="$(echo "${DOMAIN}" | tr 'A-Z' 'a-z')"
  [[ "${DOMAIN}" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{1,62}$ ]] || die "SPEEDTEST_DOMAIN=${DOMAIN} is not a host name."
fi

# ------------------------------------------------------------------ DNS must point here before the certificate
DNS_STATUS=""
dns_ok() {
  local a aaaa x
  a="$(dns_lookup "${DOMAIN}" A)"; aaaa="$(dns_lookup "${DOMAIN}" AAAA)"
  if [ -z "${a}" ]; then DNS_STATUS="${DOMAIN} has no A record yet (it must be ${PUB4})."; return 1; fi
  if [ "${a}" != "${PUB4}" ]; then
    if cf_proxied "${DOMAIN}"; then DNS_STATUS="${DOMAIN} is PROXIED by Cloudflare (orange cloud). Click the cloud so it turns grey (DNS only)."
    else DNS_STATUS="${DOMAIN} A = $(echo ${a}), it must be only ${PUB4}."; fi
    return 1
  fi
  if [ -z "${PUB6}" ]; then
    if [ -n "${aaaa}" ]; then DNS_STATUS="${DOMAIN} has an AAAA record ($(echo ${aaaa})) but this server has no IPv6: delete the AAAA record."; return 1; fi
  elif [ -n "${aaaa}" ]; then
    for x in ${aaaa}; do x="$(norm_ip "${x}")"
      [ "${x}" = "${PUB6}" ] || { DNS_STATUS="${DOMAIN} AAAA = $(echo ${aaaa}), it must be only ${PUB6}."; return 1; }
    done
  fi
  DNS_STATUS=""; return 0
}
log "Checking the DNS records of ${DOMAIN}"
if ! dns_ok; then
  echo "  ${DNS_STATUS}"
  echo "  Fix it on Cloudflare now; it is checked again every few seconds (up to $((DNS_WAIT / 60)) min)."
  wait_until "Waiting for the DNS records" "${DNS_WAIT}" dns_ok || die "${DNS_STATUS}"
fi
HAS_AAAA=0; [ -n "${PUB6}" ] && [ -n "$(dns_lookup "${DOMAIN}" AAAA)" ] && HAS_AAAA=1
echo -e "  \033[1;32mok\033[0m ${DOMAIN} -> ${PUB4}$( [ ${HAS_AAAA} = 1 ] && echo " and ${PUB6}")"
[ -n "${PUB6}" ] && [ ${HAS_AAAA} = 0 ] && echo "  (no AAAA record: IPv4 only, which is fine. Add AAAA ${PUB6} any time for IPv6.)"

# ------------------------------------------------------------------ ports must be free
for p in 80 5060 8080; do
  o="$(port_owner "${p}")"
  if [ -n "${o}" ] && [ "${o}" != "OoklaServer" ]; then
    if [ "${p}" = 80 ]; then die "TCP port 80 is used by '${o}'. Let's Encrypt needs it free (stop/remove ${o}, or move it to another port), then run again."; fi
    die "TCP port ${p} is used by '${o}'. OoklaServer needs ports 5060 and 8080; free it and run again."
  fi
done

# ------------------------------------------------------------------ packages
log "Installing packages"
apt_step "Updating the package lists" update
apt_step "certbot" install certbot ca-certificates openssl iproute2 tar gzip

# ------------------------------------------------------------------ firewall on this server
open_firewall() {
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 80/tcp comment 'Ookla Speedtest (Lets Encrypt)'; ufw allow 5060 comment 'Ookla Speedtest'; ufw allow 8080 comment 'Ookla Speedtest'
    echo "ufw: opened 80/tcp, 5060, 8080"
  elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    for r in 80/tcp 5060/tcp 5060/udp 8080/tcp 8080/udp; do firewall-cmd --permanent --add-port="${r}"; done
    firewall-cmd --reload; echo "firewalld: opened 80/tcp, 5060, 8080"
  else
    echo "no active ufw/firewalld"
  fi
}
log "Opening the ports on this server"
step "Firewall" open_firewall

# ------------------------------------------------------------------ OoklaServer (newest stable from Ookla)
stop_old() {
  systemctl stop ooklaserver 2>/dev/null || true
  # A copy started by Ookla's own script (ooklaserver.sh) is not managed by systemd: stop every one.
  local pids; pids="$(pgrep -x OoklaServer || true)"
  [ -n "${pids}" ] && { kill ${pids} 2>/dev/null || true; sleep 3; pids="$(pgrep -x OoklaServer || true)"; [ -n "${pids}" ] && kill -9 ${pids} 2>/dev/null || true; }
  rm -f "${INSTALL_DIR}/OoklaServer.pid"
}
install_daemon() {
  local tmp; tmp="$(mktemp -d)"
  curl -fsSL --retry 3 -o "${tmp}/ookla.tgz" "${DOWNLOAD_BASE}/stable/OoklaServer-${PKG}.tgz"
  tar -xzf "${tmp}/ookla.tgz" -C "${tmp}"
  [ -x "${tmp}/OoklaServer" ] || { echo "OoklaServer not found in the package"; return 1; }
  stop_old
  install -d -m 755 "${INSTALL_DIR}"
  install -m 755 "${tmp}/OoklaServer" "${INSTALL_DIR}/OoklaServer"
  install -m 644 "${tmp}/OoklaServer.properties.default" "${INSTALL_DIR}/OoklaServer.properties.default"
  [ -f "${PROPS}" ] || install -m 644 "${tmp}/OoklaServer.properties.default" "${PROPS}"
  rm -rf "${tmp}"
}
log "Installing OoklaServer"
step "Downloading OoklaServer (${PKG}) from install.speedtest.net" install_daemon

# ------------------------------------------------------------------ certificate (Let's Encrypt, standalone on port 80)
issue_cert() {
  local mail=(--register-unsafely-without-email); [ -n "${LE_EMAIL:-}" ] && mail=(-m "${LE_EMAIL}")
  certbot certonly --standalone --non-interactive --agree-tos --keep-until-expiring \
    --cert-name "${DOMAIN}" -d "${DOMAIN}" "${mail[@]}" && return 0
  echo
  echo "HINT: Let's Encrypt could not reach http://${DOMAIN}/ (TCP 80) on this server."
  echo "HINT: check the router port forward (TCP 80 -> ${LOCAL4}), the cloud firewall, and that the cloud is grey (DNS only)."
  return 1
}
log "Getting the certificate"
step "Let's Encrypt certificate for ${DOMAIN}" issue_cert
CERT="/etc/letsencrypt/live/${DOMAIN}/fullchain.pem"; KEY="/etc/letsencrypt/live/${DOMAIN}/privkey.pem"
[ -f "${CERT}" ] && [ -f "${KEY}" ] || die "The certificate files are missing in /etc/letsencrypt/live/${DOMAIN}/"
install -d -m 755 "$(dirname "${HOOK}")"
cat > "${HOOK}" <<'H'
#!/bin/sh
# Renewed certificate -> OoklaServer reloads it (installed by install-ookla.sh)
systemctl restart ooklaserver
H
chmod 755 "${HOOK}"

# ------------------------------------------------------------------ settings
log "Writing the settings"
BASE_DOMAIN="${DOMAIN#*.}"; [[ "${BASE_DOMAIN}" == *.* ]] || BASE_DOMAIN="${DOMAIN}"
ALLOWED="*.ookla.com, *.speedtest.net, *.${BASE_DOMAIN}${EXTRA_ALLOWED_DOMAINS:+, ${EXTRA_ALLOWED_DOMAINS}}"
BEGIN="# ---- BEGIN install-ookla.sh (replaced on every run; your own settings go above)"
END="# ---- END install-ookla.sh"
sed -i "/^${BEGIN//\//\\/}\$/,/^${END//\//\\/}\$/d" "${PROPS}"
# The same keys set elsewhere in the file would fight with ours: comment them out.
sed -i -E 's/^([[:space:]]*(openSSL\.server\.certificateFile|openSSL\.server\.privateKeyFile|OoklaServer\.allowedDomains)[[:space:]]*=)/# \1/' "${PROPS}"
cat >> "${PROPS}" <<P
${BEGIN}
openSSL.server.certificateFile = ${CERT}
openSSL.server.privateKeyFile = ${KEY}
OoklaServer.allowedDomains = ${ALLOWED}
${END}
P
echo "  ${PROPS}: certificate + allowedDomains (${ALLOWED})"

# ------------------------------------------------------------------ systemd: starts at boot, restarts if it stops
cat > "${UNIT}" <<U
[Unit]
Description=Ookla Speedtest Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${INSTALL_DIR}/OoklaServer --pidfile=${INSTALL_DIR}/OoklaServer.pid
Restart=always
RestartSec=5
KillMode=control-group
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
U
start_service() { systemctl daemon-reload && systemctl enable ooklaserver && systemctl restart ooklaserver; }
log "Starting OoklaServer (systemd)"
step "ooklaserver.service" start_service
wait_until "Waiting for OoklaServer on port 8080" 90 listening tcp 8080 || { journalctl -u ooklaserver -n 30 --no-pager >&2; die "OoklaServer did not open port 8080."; }

# ------------------------------------------------------------------ final checks
log "Checking"
FAILS=0
latency_ok() { [ "$(curl -fsS --max-time 10 --resolve "${DOMAIN}:8080:127.0.0.1" "https://${DOMAIN}:8080/speedtest/latency.txt" | tr -d '\r\n')" = "test=test" ]; }
issuer_le() { echo | openssl s_client -connect 127.0.0.1:8080 -servername "${DOMAIN}" 2>/dev/null | openssl x509 -noout -issuer 2>/dev/null | grep -q "Let's Encrypt"; }
renew_ok() { certbot renew --dry-run --cert-name "${DOMAIN}" --no-random-sleep-on-renew >> "${LOG}" 2>&1; }
run_check() { CHECK_LABEL="$1"; shift; if "$@" >/dev/null 2>&1; then printf '  \033[1;32mok\033[0m      %s\n' "${CHECK_LABEL}"; else printf '  \033[1;31mFAILED\033[0m  %s\n' "${CHECK_LABEL}"; FAILS=$((FAILS + 1)); fi; }
wait_until "Waiting for HTTPS on 8080" 60 latency_ok || true
run_check "service running"                            systemctl is-active --quiet ooklaserver
run_check "starts at boot"                             systemctl is-enabled --quiet ooklaserver
run_check "listening TCP 5060"                         listening tcp 5060
run_check "listening TCP 8080"                         listening tcp 8080
run_check "listening UDP 5060"                         listening udp 5060
run_check "listening UDP 8080"                         listening udp 8080
run_check "https://${DOMAIN}:8080 answers (valid certificate)" latency_ok
run_check "certificate issued by Let's Encrypt"        issuer_le
printf '  ..      certificate renewal test (about 30 s)\r'
run_check "certificate renewal test (certbot dry run)" renew_ok

umask 077
cat > "${INFO_FILE}" <<INFO
Ookla Speedtest Server - installed $(date -u +'%Y-%m-%d %H:%M UTC')
Host:            ${DOMAIN}:8080
Public IPv4:     ${PUB4}$( [ ${NAT} = 1 ] && echo " (forwarded to ${LOCAL4})")
Public IPv6:     ${PUB6:-none}
Certificate:     ${CERT} (renews by itself)
Settings:        ${PROPS}
Service:         systemctl status|restart ooklaserver ; journalctl -u ooklaserver
INFO
chmod 600 "${INFO_FILE}"

cat <<SUMMARY

======================================================================
$( [ ${FAILS} = 0 ] && echo " Ookla Speedtest Server is installed and running." || echo " Installed, but ${FAILS} check(s) FAILED: see above and ${LOG}" )

  Host:      ${DOMAIN}:8080
  IPv4:      ${PUB4}$( [ ${NAT} = 1 ] && echo "  (router forwards to ${LOCAL4})")
  IPv6:      ${PUB6:-none}

  Next:
  1) Test it from the internet: https://www.ookla.com/host
     -> Server Tester -> enter  ${DOMAIN}:8080
     Every check must say PASSED (the IPv6 checks only with an AAAA record).
  2) Register the server with Ookla (Host a Server) using the HOST NAME
     ${DOMAIN}:8080 - never the IP address.

  Manage:    sudo systemctl status ooklaserver
             sudo systemctl restart ooklaserver
             sudo journalctl -u ooklaserver -f
  Saved to:  ${INFO_FILE}

  Do not use Ookla's ooklaserver.sh start/restart: systemd runs it.
======================================================================
SUMMARY
echo
b "LAST STEP: open  https://www.ookla.com/host  -> Server Tester"
b "           enter  ${DOMAIN}:8080   -> every check must say PASSED."
echo
