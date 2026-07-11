# Deploy Beelzebub Multi-Service Honeypot on Vultr (Debian 13)

This guide covers provisioning the cheapest Vultr VPS and deploying a multi-protocol Beelzebub honeypot stack with a live monitoring dashboard.

## What you get

- **12 decoy services** across SSH, HTTP, TELNET, and TCP
- LLM responses via OpenRouter (`openrouter/free`) for SSH :2223, HTTP :80 fallback, and PostgreSQL :5432
- Monitoring dashboard on obscure port **47821**
- Docker-based deployment with auto-restart
- Admin SSH stays on port **22** (never remapped to a honeypot)

---

## 1. Create the Vultr VPS

1. Log in to [Vultr](https://my.vultr.com/)
2. **Deploy** → **Cloud Compute** → **Shared CPU** (cheapest)
3. Choose a location near you
4. **Image:** Debian 13 (Trixie) x64
5. **Plan:** smallest available (1 GB RAM preferred for multi-service)
6. **Authentication:** Password (this deploy script uses **user/password**)
7. Enable **IPv4**
8. Deploy

Note the server IP and root password when provisioning finishes.

### Vultr cloud firewall (if enabled)

Allow TCP:

| Port | Purpose |
|------|---------|
| 22 | Real admin SSH |
| 23 | TELNET decoy |
| 80 | HTTP Wordpress + LLM |
| 389 | LDAP |
| 1433 | MSSQL |
| 1883 | MQTT |
| 2222 | SSH static decoy |
| 2223 | SSH OpenRouter LLM |
| 3306 | MySQL |
| 5432 | PostgreSQL + LLM |
| 6379 | Redis |
| 8080 | HTTP Apache 401 |
| 11211 | Memcached |
| 47821 | Monitoring dashboard |

---

## 2. Prepare your local machine

```bash
# macOS
brew install hudochenkov/sshpass/sshpass

# Put credentials in repo .env (gitignored):
#   OPENROUTER_API_KEY=sk-or-v1-...
#   VPS_IP=203.0.113.10
#   VPS_PASS='your-password'   # quote if it contains $ or other special chars
```

---

## 3. One-command deploy

From the beelzebub repo root (reads `VPS_IP` / `VPS_PASS` / `OPENROUTER_API_KEY` from `.env`):

```bash
chmod +x scripts/deploy-vultr.sh
./scripts/deploy-vultr.sh
```

### Override via flags

```bash
./scripts/deploy-vultr.sh \
  --host 203.0.113.10 \
  --user root \
  --port 22 \
  --password "$VPS_PASS" \
  --honeypot-port 2223
```

Environment variable equivalents:

| Flag | Env var |
|------|---------|
| `--host` | `VPS_IP` (or `SSH_HOST`) |
| `--user` | `SSH_USER` |
| `--port` | `SSH_PORT` |
| `--password` | `VPS_PASS` (or `SSH_PASSWORD`) |
| `--openrouter-key` | `OPENROUTER_API_KEY` |
| (compose) | `DASHBOARD_PORT` (default `47821`) |

### Build on the VPS instead of locally

```bash
./scripts/deploy-vultr.sh --remote-build
```

### Redeploy config / dashboard only

```bash
./scripts/deploy-vultr.sh --skip-image-transfer
```

---

## 4. Verify

### Dashboard

```text
http://YOUR_VPS_IP:47821
```

Shows live Prometheus event counters (total + per protocol) and the decoy inventory. Refreshes every 5 seconds.

### LLM SSH honeypot

```bash
ssh -p 2223 root@YOUR_VPS_IP
# password: root, 123456, qwerty, etc.
```

### Static SSH decoy

```bash
ssh -p 2222 root@YOUR_VPS_IP
```

### Logs

```bash
ssh root@YOUR_VPS_IP 'cd /opt/beelzebub-honeypot && docker compose logs -f'
```

---

## 5. Service inventory

| Port | Service | Type |
|------|---------|------|
| 2223 | SSH OpenRouter LLM | LLM |
| 2222 | SSH static decoy | Static |
| 80 | HTTP Wordpress + LLM fallback | LLM |
| 8080 | HTTP Apache 401 | Static |
| 23 | TELNET | Static |
| 3306 | MySQL banner | TCP |
| 5432 | PostgreSQL + OpenRouter | LLM |
| 6379 | Redis | TCP |
| 1433 | MSSQL | TCP |
| 1883 | MQTT | TCP |
| 11211 | Memcached | TCP |
| 389 | LDAP / AD DC | TCP |
| 47821 | Monitoring dashboard | nginx |

---

## 6. What the script installs remotely

| Path | Purpose |
|------|---------|
| `/opt/beelzebub-honeypot/` | Deployment root |
| `/opt/beelzebub-honeypot/docker-compose.yml` | beelzebub + dashboard |
| `/opt/beelzebub-honeypot/.env` | `OPENROUTER_API_KEY`, `DASHBOARD_PORT` |
| `/opt/beelzebub-honeypot/configurations/` | Core + service YAMLs |
| `/opt/beelzebub-honeypot/dashboard/` | Static monitor UI + nginx.conf |

---

## 7. Troubleshooting

### Dashboard shows "metrics unreachable"

- Check both containers: `docker compose ps`
- Confirm nginx can reach beelzebub: `docker compose logs dashboard`
- Prometheus is internal-only (`expose: 2112`), not published publicly

### `exec /main: exec format error`

Image built for arm64 on Apple Silicon. Redeploy **without** `--skip-image-transfer` (script builds `--platform linux/amd64`).

### `._*.yaml` / control characters

macOS AppleDouble junk — the deploy script strips these. Redeploy with `--skip-image-transfer`.

### Remote build OOM

Use local build (default), or add 1G swap on the VPS.

### OpenRouter empty key

Ensure `/opt/beelzebub-honeypot/.env` has `OPENROUTER_API_KEY=sk-or-...` and restart:

```bash
cd /opt/beelzebub-honeypot && docker compose --env-file .env up -d
```

---

## 8. Security notes

- Never commit API keys or VPS passwords — use `.env` (gitignored)
- Port 47821 is obscure but not secret; treat the dashboard as sensitive
- Keep real admin SSH locked down (strong password / keys, fail2ban optional)
- Rotate OpenRouter keys if exposed

---

## 9. Cost estimate (Vultr)

| Item | Approx. cost |
|------|--------------|
| Cheapest VPS | ~$3.50–$6/mo |
| OpenRouter free tier | $0 (routing may vary) |

Total: roughly the cost of the VPS alone.
