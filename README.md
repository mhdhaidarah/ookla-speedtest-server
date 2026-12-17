# Install Ookla Speedtest Server

## Option A One Command Install
```bash
curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/ookla-speedtest-server/main/install-ookla.sh | sudo bash
```
First it shows what to create on Cloudflare and which ports to open (or forward on your router), then asks for the host name and does the rest: OoklaServer, a Let's Encrypt certificate that renews by itself, a systemd service that starts at boot, and a final check. At the end it prints the host to enter in Ookla's Server Tester and saves it to `/root/ookla-speedtest.txt`.

Ubuntu or Debian, x86_64 or arm64. IPv4 is enough; IPv6 is optional.

### Give the host name in the command (no question asked)
```bash
curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/ookla-speedtest-server/main/install-ookla.sh | sudo SPEEDTEST_DOMAIN=speedtest.example.com bash
```

### Update OoklaServer / check everything again
Run the same command again.

### Uninstall
```bash
curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/ookla-speedtest-server/main/uninstall-ookla.sh | sudo bash
```

## Before you start

### 1. DNS record on Cloudflare
dash.cloudflare.com -> your domain -> **DNS** -> **Records** -> **Add record**

| Type | Name | Content | Proxy status | TTL |
|---|---|---|---|---|
| A | speedtest | the server's public IPv4 | **DNS only (grey cloud)** | Auto |
| AAAA | speedtest | the server's public IPv6 (optional) | **DNS only (grey cloud)** | Auto |

The host name is then `speedtest.<your-domain>`. The proxy **must be off** (grey cloud): through Cloudflare the test measures Cloudflare, not your server, and Cloudflare does not carry ports 5060 / 8080. No IPv6 on the server: do not add the AAAA record.

### 2. Ports
| Port | Used for |
|---|---|
| 80/TCP | Let's Encrypt certificate (issue and renewal) |
| 5060/TCP + UDP | Speed test |
| 8080/TCP + UDP | Speed test (HTTPS) |

On a cloud VPS, allow them in the provider's firewall too if one is attached. The installer opens them in ufw / firewalld when active.

### 3. Server behind a router: destination NAT
Forward the public IP to the server's own (private) IP, same ports:

| Public | Protocol | Ports | To |
|---|---|---|---|
| public IP | TCP | 80, 5060, 8080 | server IP |
| public IP | UDP | 5060, 8080 | server IP |

MikroTik:
```
/ip firewall nat add chain=dstnat dst-address=<public-IP> protocol=tcp dst-port=80,5060,8080 action=dst-nat to-addresses=<server-IP> comment="Ookla Speedtest"
/ip firewall nat add chain=dstnat dst-address=<public-IP> protocol=udp dst-port=5060,8080 action=dst-nat to-addresses=<server-IP> comment="Ookla Speedtest"
```
Public IP from PPPoE or changing: use `in-interface=<WAN>` instead of `dst-address`. IPv6 is not NATed: allow the same ports to the server's IPv6 address in the router's IPv6 firewall.

## Option B Manual Install

### Install OoklaServer
```bash
sudo apt update
sudo apt install -y curl certbot
sudo mkdir -p /opt/ookla && cd /opt/ookla
sudo curl -fsSLO https://install.speedtest.net/ooklaserver/stable/OoklaServer-linux-x86_64-static-musl.tgz
sudo tar -xzf OoklaServer-linux-x86_64-static-musl.tgz && sudo rm OoklaServer-linux-x86_64-static-musl.tgz
sudo cp OoklaServer.properties.default OoklaServer.properties
```
arm64 server: `OoklaServer-linux-aarch64-static-musl.tgz`.

### Certificate (port 80 must reach the server)
```bash
sudo certbot certonly --standalone -d speedtest.example.com --non-interactive --agree-tos --register-unsafely-without-email
```
OoklaServer's own Let's Encrypt option does not produce a certificate on an unregistered server: use certbot.

### Settings
```bash
sudo tee -a /opt/ookla/OoklaServer.properties <<'EOF'
openSSL.server.certificateFile = /etc/letsencrypt/live/speedtest.example.com/fullchain.pem
openSSL.server.privateKeyFile = /etc/letsencrypt/live/speedtest.example.com/privkey.pem
OoklaServer.allowedDomains = *.ookla.com, *.speedtest.net, *.example.com
EOF
```

### Restart OoklaServer when the certificate renews
```bash
printf '#!/bin/sh\nsystemctl restart ooklaserver\n' | sudo tee /etc/letsencrypt/renewal-hooks/deploy/ookla-restart.sh
sudo chmod +x /etc/letsencrypt/renewal-hooks/deploy/ookla-restart.sh
```

### systemd service (starts at boot, restarts if it stops)
```bash
sudo nano /etc/systemd/system/ooklaserver.service
```
```ini
[Unit]
Description=Ookla Speedtest Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/ookla
ExecStart=/opt/ookla/OoklaServer --pidfile=/opt/ookla/OoklaServer.pid
Restart=always
RestartSec=5
KillMode=control-group
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
```
```bash
sudo systemctl daemon-reload
sudo systemctl enable --now ooklaserver
```
Do not use Ookla's `ooklaserver.sh start/restart` alongside it: it leaves extra copies running.

### Check
```bash
sudo systemctl status ooklaserver --no-pager
curl https://speedtest.example.com:8080/speedtest/latency.txt     # test=test
sudo certbot renew --dry-run --no-random-sleep-on-renew            # all simulated renewals succeeded
```

## Test and register
1. https://www.ookla.com/host -> **Server Tester** -> enter `speedtest.example.com:8080`. Every check must say PASSED (the IPv6 checks only with an AAAA record).
2. Register the server with Ookla using the **host name** `speedtest.example.com:8080`, never the IP address.

Official guide: https://support.ookla.com/hc/en-us/articles/44460678818193-OoklaServer-Installation-Linux-Unix
