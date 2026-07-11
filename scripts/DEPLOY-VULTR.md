# Deploy Beelzebub OpenRouter Honeypot on Vultr (Debian 13)

This guide covers provisioning the cheapest Vultr VPS and deploying the OpenRouter SSH honeypot from `configurations/services/ssh-2223-openrouter.yaml`.

## What you get

- A single SSH deception service on port **2223**
- LLM responses via OpenRouter using the **`openrouter/free`** model
- Docker-based deployment with auto-restart
- Minimal footprint suitable for Vultr's $3.50–$6/month plans

The honeypot runs separately from your real SSH admin session on port 22.

---

## 1. Create the Vultr VPS

1. Log in to [Vultr](https://my.vultr.com/)
2. **Deploy** → **Cloud Compute** → **Shared CPU** (cheapest)
3. Choose a location near you
4. **Image:** Debian 13 (Trixie) x64
5. **Plan:** smallest available (512 MB–1 GB RAM is enough)
6. **Authentication:** Password (or SSH keys — this deploy script uses **user/password**)
7. Enable **IPv4**
8. Deploy

Note the server IP and root password when provisioning finishes.

### Vultr cloud firewall (if enabled)

In Vultr → **Network** → **Firewall**, allow:

| Protocol | Port | Notes |
|----------|------|-------|
| TCP | 22 | Your real SSH admin access |
| TCP | 2223 | Beelzebub honeypot |

---

## 2. Prepare your local machine

Requirements on your laptop/desktop:

- `ssh`, `sshpass`, `tar`
- Docker (for local image build) **or** use `--remote-build` on a VPS with ≥1 GB RAM
- OpenRouter API key from [openrouter.ai/keys](https://openrouter.ai/keys)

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

### Apple Silicon / exec format error

If the container logs `exec /main: exec format error`, the image was built for arm64 but the VPS is amd64. The deploy script builds with `--platform linux/amd64` by default. Rebuild and redeploy (do **not** use `--skip-image-transfer`).

### Build on the VPS instead of locally

Useful if you don't have Docker locally, or prefer a native amd64 build on the VPS:

```bash
./scripts/deploy-vultr.sh \
  --host YOUR_VPS_IP \
  --password 'your-vps-password' \
  --openrouter-key "$OPENROUTER_API_KEY" \
  --remote-build
```

### Redeploy config only (skip image transfer)

```bash
./scripts/deploy-vultr.sh \
  --host YOUR_VPS_IP \
  --password 'your-vps-password' \
  --openrouter-key "$OPENROUTER_API_KEY" \
  --skip-image-transfer
```

---

## 4. Verify the honeypot

```bash
# Connect to the deception SSH service (not real admin SSH)
ssh -p 2223 root@YOUR_VPS_IP
```

When prompted for a password, try one from the honeypot config (e.g. `root`, `123456`, `qwerty`).

Run a command inside the fake shell:

```bash
ls
pwd
whoami
```

You should get LLM-generated terminal output.

Check logs on the VPS:

```bash
ssh root@YOUR_VPS_IP 'cd /opt/beelzebub-honeypot && docker compose logs -f'
```

---

## 5. What the script installs remotely

| Path | Purpose |
|------|---------|
| `/opt/beelzebub-honeypot/` | Deployment root |
| `/opt/beelzebub-honeypot/docker-compose.yml` | Container definition |
| `/opt/beelzebub-honeypot/.env` | `OPENROUTER_API_KEY` (mode 600) |
| `/opt/beelzebub-honeypot/configurations/` | Minimal beelzebub configs |

Remote setup steps:

1. Installs Docker via [get.docker.com](https://get.docker.com) if missing
2. Configures `ufw` to allow SSH (22) and honeypot (2223)
3. Uploads configs from `deploy/vps/`
4. Builds or loads the Beelzebub image
5. Starts `docker compose up -d` with restart policy

---

## 6. Manual deploy (without the script)

If you prefer doing it by hand on the VPS:

```bash
# On the VPS
apt update && apt install -y ca-certificates curl ufw
curl -fsSL https://get.docker.com | sh
ufw allow OpenSSH && ufw allow 2223/tcp && ufw enable

mkdir -p /opt/beelzebub-honeypot
```

Copy `deploy/vps/` to the server, set `.env`, build/load the image, then:

```bash
cd /opt/beelzebub-honeypot
docker compose --env-file .env up -d
```

---

## 7. Updating

After pulling code changes locally:

```bash
./scripts/deploy-vultr.sh \
  --host YOUR_VPS_IP \
  --password 'your-vps-password' \
  --openrouter-key "$OPENROUTER_API_KEY"
```

To update only configuration:

```bash
./scripts/deploy-vultr.sh ... --skip-image-transfer
```

---

## 8. Troubleshooting

### Cannot connect on port 2223

- Check Vultr cloud firewall allows TCP 2223
- On VPS: `ufw status` and `ss -tlnp | grep 2223`
- Check container: `docker compose ps`

### `openRouterKey is empty` in logs

- Ensure `/opt/beelzebub-honeypot/.env` contains `OPENROUTER_API_KEY=sk-or-...`
- Restart: `docker compose --env-file .env up -d`

### Remote build runs out of memory

- Use local build (default) instead of `--remote-build`
- Or add swap on the VPS:

```bash
fallocate -l 1G /swapfile
chmod 600 /swapfile
mkswap /swapfile
swapon /swapfile
echo '/swapfile none swap sw 0 0' >> /etc/fstab
```

### Honeypot responds slowly

The free OpenRouter model can have queue latency. Set a specific model in `deploy/vps/configurations/services/ssh-2223-openrouter.yaml`:

```yaml
plugin:
  llmProvider: "openrouter"
  llmModel: "openrouter/free"
```

---

## 9. Security notes

- Never commit API keys to git — use `OPENROUTER_API_KEY` env var
- Port 2223 is intentionally exposed to attract scanners; keep real admin SSH locked down (key-only, fail2ban, non-default port optional)
- Rotate OpenRouter keys if exposed
- Review `passwordRegex` in the service config to match your deception scenario

---

## 10. Cost estimate (Vultr)

| Item | Approx. cost |
|------|--------------|
| Cheapest VPS | ~$3.50–$6/mo |
| OpenRouter free tier | $0 (model routing may vary) |
| Bandwidth | Usually included in base plan |

Total: roughly the cost of the VPS alone for a basic deployment.
