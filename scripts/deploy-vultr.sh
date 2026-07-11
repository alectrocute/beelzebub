#!/usr/bin/env bash
#
# Deploy the multi-protocol Beelzebub honeypot + dashboard to a remote VPS (Debian 13 / Vultr).
#
# Usage (credentials from repo .env by default):
#   # .env contains: VPS_IP=...  VPS_PASS='...'  OPENROUTER_API_KEY=...
#   ./scripts/deploy-vultr.sh
#
# Or override via flags / env:
#   ./scripts/deploy-vultr.sh --host 203.0.113.10 --password '...'
#
# Environment variables:
#   VPS_IP, VPS_PASS          preferred (also loaded from .env)
#   SSH_HOST, SSH_PASSWORD    aliases / overrides for the above
#   SSH_USER, SSH_PORT, OPENROUTER_API_KEY, DASHBOARD_PORT
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEPLOY_DIR="${REPO_ROOT}/deploy/vps"
REMOTE_DIR="/opt/beelzebub-honeypot"
IMAGE_NAME="beelzebub-honeypot:local"
# Vultr shared CPU is amd64; local Mac builds are often arm64 — force the VPS arch.
TARGET_PLATFORM="${TARGET_PLATFORM:-linux/amd64}"

# Load local .env if present (OPENROUTER_API_KEY, VPS_IP, VPS_PASS, etc.)
if [[ -f "${REPO_ROOT}/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "${REPO_ROOT}/.env"
  set +a
fi

# Prefer VPS_IP / VPS_PASS from .env; allow SSH_* overrides.
SSH_HOST="${SSH_HOST:-${VPS_IP:-}}"
SSH_USER="${SSH_USER:-root}"
SSH_PORT="${SSH_PORT:-22}"
SSH_PASSWORD="${SSH_PASSWORD:-${VPS_PASS:-}}"
OPENROUTER_API_KEY="${OPENROUTER_API_KEY:-}"
HONEYPOT_PORT="${HONEYPOT_PORT:-2223}"
DASHBOARD_PORT="${DASHBOARD_PORT:-47821}"
# Decoy ports published by deploy/vps/docker-compose.yml (admin SSH 22 is separate).
DECOY_PORTS=(23 80 389 1433 1883 2222 2223 3306 5432 6379 8080 11211)
REMOTE_BUILD=false
DRY_RUN=false
SKIP_IMAGE_TRANSFER=false

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log() { printf '%b\n' "${GREEN}==>${NC} $*"; }
warn() { printf '%b\n' "${YELLOW}warning:${NC} $*"; }
err() { printf '%b\n' "${RED}error:${NC} $*" >&2; }

usage() {
  cat <<'EOF'
Deploy multi-protocol Beelzebub honeypot + monitoring dashboard to a Vultr/Debian VPS.

Required (from .env or flags):
  VPS_IP / --host          VPS IP or hostname
  VPS_PASS / --password    SSH password (requires sshpass)
  OPENROUTER_API_KEY       OpenRouter API key (or --openrouter-key)

Optional:
  --user USER              SSH username (default: root)
  --port PORT              Admin SSH port (default: 22)
  --honeypot-port PORT     LLM SSH honeypot port (default: 2223)
  --remote-build           Build Docker image on the VPS instead of locally
  --skip-image-transfer    Reuse existing image on VPS (redeploy configs only)
  --dry-run                Print actions without executing remote changes
  -h, --help               Show this help

Examples:
  # Put VPS_IP, VPS_PASS, OPENROUTER_API_KEY in .env, then:
  ./scripts/deploy-vultr.sh

  ./scripts/deploy-vultr.sh --skip-image-transfer

What this script does:
  1. Installs Docker on Debian if missing
  2. Opens UFW for decoy ports + dashboard (keeps admin SSH on 22)
  3. Uploads multi-service configs + dashboard
  4. Streams/builds the Beelzebub image
  5. Starts beelzebub + nginx dashboard via docker compose

After deploy:
  Dashboard:  http://YOUR_VPS_IP:47821
  LLM SSH:    ssh -p 2223 root@YOUR_VPS_IP

See scripts/DEPLOY-VULTR.md for the full guide.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) SSH_HOST="$2"; shift 2 ;;
    --user) SSH_USER="$2"; shift 2 ;;
    --port) SSH_PORT="$2"; shift 2 ;;
    --password) SSH_PASSWORD="$2"; shift 2 ;;
    --openrouter-key) OPENROUTER_API_KEY="$2"; shift 2 ;;
    --honeypot-port) HONEYPOT_PORT="$2"; shift 2 ;;
    --remote-build) REMOTE_BUILD=true; shift ;;
    --skip-image-transfer) SKIP_IMAGE_TRANSFER=true; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) err "unknown argument: $1"; usage; exit 1 ;;
  esac
done

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    err "missing required command: $1"
    exit 1
  fi
}

if [[ -z "${SSH_HOST}" ]]; then
  err "VPS_IP / --host is required (set in .env or pass --host)"
  usage
  exit 1
fi

if [[ -z "${SSH_PASSWORD}" ]]; then
  err "VPS_PASS / --password is required (set in .env or pass --password)"
  usage
  exit 1
fi

if [[ -z "${OPENROUTER_API_KEY}" ]]; then
  err "OPENROUTER_API_KEY is required (set in .env or pass --openrouter-key)"
  exit 1
fi

require_cmd ssh
require_cmd sshpass
require_cmd tar

if [[ "${REMOTE_BUILD}" == false && "${SKIP_IMAGE_TRANSFER}" == false ]]; then
  require_cmd docker
fi

# Keepalives prevent idle drops after long remote steps (Docker install).
# Prefer password auth only — disable pubkey to avoid hanging on key prompts.
SSH_OPTS=(
  -p "${SSH_PORT}"
  -o StrictHostKeyChecking=accept-new
  -o ConnectTimeout=20
  -o ServerAliveInterval=15
  -o ServerAliveCountMax=6
  -o PreferredAuthentications=password
  -o PubkeyAuthentication=no
  -o NumberOfPasswordPrompts=1
)

SSH_TARGET="${SSH_USER}@${SSH_HOST}"
export SSHPASS="${SSH_PASSWORD}"

run_ssh() {
  sshpass -e ssh "${SSH_OPTS[@]}" "${SSH_TARGET}" "$@"
}

# Retry a command a few times — useful right after Docker install / ufw enable.
retry() {
  local attempts="$1"
  shift
  local n=1
  until "$@"; do
    if (( n >= attempts )); then
      return 1
    fi
    warn "retry ${n}/${attempts} failed, waiting 3s..."
    sleep 3
    n=$((n + 1))
  done
}

# Upload a local directory tree via tar|ssh (tiny payloads; avoids flaky rsync+sshpass).
# COPYFILE_DISABLE=1 stops macOS from packing AppleDouble junk (._*.yaml) that breaks YAML parsing.
upload_dir() {
  local src_dir="$1"
  local remote_parent="$2"
  if [[ "${DRY_RUN}" == true ]]; then
    log "[dry-run] tar-upload ${src_dir} -> ${SSH_TARGET}:${remote_parent}"
    return 0
  fi
  # shellcheck disable=SC2029
  COPYFILE_DISABLE=1 tar -C "${src_dir}" \
    --exclude '._*' \
    --exclude '.DS_Store' \
    --exclude '.AppleDouble' \
    -czf - . | run_ssh "mkdir -p '${remote_parent}' && tar -C '${remote_parent}' -xzf - && find '${remote_parent}' -name '._*' -delete && find '${remote_parent}' -name '.DS_Store' -delete"
}

# Upload a single local file via ssh stdin.
upload_file() {
  local src_file="$1"
  local remote_file="$2"
  if [[ "${DRY_RUN}" == true ]]; then
    log "[dry-run] upload ${src_file} -> ${SSH_TARGET}:${remote_file}"
    return 0
  fi
  # shellcheck disable=SC2029
  run_ssh "mkdir -p \"\$(dirname '${remote_file}')\" && cat > '${remote_file}'" < "${src_file}"
}

if [[ "${DRY_RUN}" == false ]]; then
  log "Testing SSH connection to ${SSH_TARGET}:${SSH_PORT}..."
  retry 3 run_ssh "echo connected"
fi

if [[ "${REMOTE_BUILD}" == false && "${SKIP_IMAGE_TRANSFER}" == false ]]; then
  log "Building Docker image locally (${IMAGE_NAME}) for ${TARGET_PLATFORM}..."
  if [[ "${DRY_RUN}" == false ]]; then
    # Avoid "exec format error" when building on Apple Silicon for an amd64 VPS.
    docker build --platform "${TARGET_PLATFORM}" -t "${IMAGE_NAME}" "${REPO_ROOT}"
  else
    log "[dry-run] docker build --platform ${TARGET_PLATFORM} -t ${IMAGE_NAME} ${REPO_ROOT}"
  fi
fi

REMOTE_SETUP=$(cat <<'REMOTE_EOF'
set -euo pipefail

REMOTE_DIR="__REMOTE_DIR__"
DASHBOARD_PORT="__DASHBOARD_PORT__"
DECOY_PORTS_STR="__DECOY_PORTS__"

if ! command -v docker >/dev/null 2>&1; then
  echo "Installing Docker..."
  apt-get update -qq
  apt-get install -y ca-certificates curl gnupg ufw
  curl -fsSL https://get.docker.com | sh
  systemctl enable --now docker
else
  apt-get update -qq
  apt-get install -y ufw || true
fi

if ! docker compose version >/dev/null 2>&1; then
  apt-get install -y docker-compose-plugin || true
fi

mkdir -p "${REMOTE_DIR}/configurations/services" "${REMOTE_DIR}/dashboard"

if command -v ufw >/dev/null 2>&1; then
  ufw allow OpenSSH || true
  for p in ${DECOY_PORTS_STR}; do
    ufw allow "${p}/tcp" || true
  done
  ufw allow "${DASHBOARD_PORT}/tcp" || true
  ufw --force enable || true
fi

echo "Remote bootstrap complete."
REMOTE_EOF
)

DECOY_PORTS_STR="${DECOY_PORTS[*]}"
REMOTE_SETUP="${REMOTE_SETUP//__REMOTE_DIR__/${REMOTE_DIR}}"
REMOTE_SETUP="${REMOTE_SETUP//__DASHBOARD_PORT__/${DASHBOARD_PORT}}"
REMOTE_SETUP="${REMOTE_SETUP//__DECOY_PORTS__/${DECOY_PORTS_STR}}"

log "Bootstrapping remote host (Docker, firewall)..."
if [[ "${DRY_RUN}" == true ]]; then
  log "[dry-run] remote bootstrap via SSH"
else
  run_ssh "bash -s" <<< "${REMOTE_SETUP}"
  # Give the host a moment after docker/ufw churn before the next SSH session.
  sleep 2
  retry 5 run_ssh "echo ready"
fi

log "Uploading honeypot configuration to ${REMOTE_DIR}..."
if [[ "${DRY_RUN}" == false ]]; then
  upload_dir "${DEPLOY_DIR}/configurations" "${REMOTE_DIR}/configurations"
  upload_dir "${DEPLOY_DIR}/dashboard" "${REMOTE_DIR}/dashboard"
  upload_file "${DEPLOY_DIR}/docker-compose.yml" "${REMOTE_DIR}/docker-compose.yml"

  log "Writing remote .env..."
  ENV_FILE="$(mktemp)"
  chmod 600 "${ENV_FILE}"
  {
    printf 'OPENROUTER_API_KEY=%s\n' "${OPENROUTER_API_KEY}"
    printf 'DASHBOARD_PORT=%s\n' "${DASHBOARD_PORT}"
  } > "${ENV_FILE}"
  upload_file "${ENV_FILE}" "${REMOTE_DIR}/.env"
  run_ssh "chmod 600 '${REMOTE_DIR}/.env'"
  rm -f "${ENV_FILE}"
fi

if [[ "${REMOTE_BUILD}" == true && "${SKIP_IMAGE_TRANSFER}" == false ]]; then
  log "Uploading source for remote Docker build..."
  if [[ "${DRY_RUN}" == false ]]; then
    # Stream a filtered tarball — still no rsync.
    # shellcheck disable=SC2029
    COPYFILE_DISABLE=1 tar -C "${REPO_ROOT}" \
      --exclude .git \
      --exclude logs \
      --exclude beelzebub \
      --exclude '.env' \
      --exclude 'deploy/vps/.env' \
      --exclude '._*' \
      --exclude '.DS_Store' \
      -czf - . | run_ssh "rm -rf '${REMOTE_DIR}/src' && mkdir -p '${REMOTE_DIR}/src' && tar -C '${REMOTE_DIR}/src' -xzf -"
    run_ssh "docker build -t ${IMAGE_NAME} ${REMOTE_DIR}/src"
  else
    log "[dry-run] tar-upload repo and docker build on remote"
  fi
elif [[ "${SKIP_IMAGE_TRANSFER}" == false ]]; then
  log "Streaming Docker image to VPS over SSH (may take a minute)..."
  if [[ "${DRY_RUN}" == false ]]; then
    # Stream gzip'd image directly into docker load — no temp file / scp / rsync.
    docker save "${IMAGE_NAME}" | gzip | run_ssh "gunzip | docker load"
  else
    log "[dry-run] docker save | ssh docker load"
  fi
fi

log "Starting honeypot stack..."
START_CMD="cd ${REMOTE_DIR} && docker compose --env-file .env down || true && docker compose --env-file .env up -d"
if [[ "${DRY_RUN}" == true ]]; then
  log "[dry-run] ${START_CMD}"
else
  run_ssh "${START_CMD}"
fi

log "Checking container status..."
if [[ "${DRY_RUN}" == false ]]; then
  run_ssh "cd ${REMOTE_DIR} && docker compose ps && docker compose logs --tail=30"
fi

cat <<EOF

${GREEN}Deploy complete.${NC}

Monitoring dashboard:
  http://${SSH_HOST}:${DASHBOARD_PORT}

LLM SSH honeypot:
  ssh -p ${HONEYPOT_PORT} root@${SSH_HOST}
  (weak passwords: root, qwerty, 123456, postgres)

Decoy ports open:
  23/tcp    TELNET
  80/tcp    HTTP Wordpress + LLM
  389/tcp   LDAP
  1433/tcp  MSSQL
  1883/tcp  MQTT
  2222/tcp  SSH static
  2223/tcp  SSH OpenRouter LLM
  3306/tcp  MySQL
  5432/tcp  PostgreSQL + LLM
  6379/tcp  Redis
  8080/tcp  HTTP Apache 401
  11211/tcp Memcached
  ${DASHBOARD_PORT}/tcp  Dashboard

Admin SSH remains on port ${SSH_PORT} (not a honeypot).

Useful remote commands:
  sshpass -e ssh -p ${SSH_PORT} ${SSH_TARGET} 'cd ${REMOTE_DIR} && docker compose logs -f'
  sshpass -e ssh -p ${SSH_PORT} ${SSH_TARGET} 'cd ${REMOTE_DIR} && docker compose restart'
  sshpass -e ssh -p ${SSH_PORT} ${SSH_TARGET} 'cd ${REMOTE_DIR} && docker compose down'

Vultr firewall reminder:
  Allow the decoy ports above (and ${DASHBOARD_PORT}) in the Vultr control panel if cloud firewall is enabled.

EOF
