#!/usr/bin/env bash
#
# Deploy the Beelzebub OpenRouter SSH honeypot to a remote VPS (Debian 13 / Vultr).
#
# Usage:
#   ./scripts/deploy-vultr.sh \
#     --host 203.0.113.10 \
#     --user root \
#     --key ~/.ssh/id_ed25519 \
#     --openrouter-key "$OPENROUTER_API_KEY"
#
# Environment variables (optional alternatives to flags):
#   SSH_HOST, SSH_USER, SSH_PORT, SSH_KEY, SSH_PASSWORD, OPENROUTER_API_KEY
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEPLOY_DIR="${REPO_ROOT}/deploy/vps"
REMOTE_DIR="/opt/beelzebub-honeypot"
IMAGE_NAME="beelzebub-honeypot:local"
IMAGE_TAR="/tmp/beelzebub-honeypot-image.tar.gz"

SSH_HOST="${SSH_HOST:-}"
SSH_USER="${SSH_USER:-root}"
SSH_PORT="${SSH_PORT:-22}"
SSH_KEY="${SSH_KEY:-}"
SSH_PASSWORD="${SSH_PASSWORD:-}"
OPENROUTER_API_KEY="${OPENROUTER_API_KEY:-}"
HONEYPOT_PORT="${HONEYPOT_PORT:-2223}"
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
Deploy Beelzebub OpenRouter SSH honeypot to a Vultr/Debian VPS.

Required:
  --host HOST              VPS IP or hostname
  --openrouter-key KEY     OpenRouter API key (or set OPENROUTER_API_KEY)

SSH authentication (pick one):
  --key PATH               Path to SSH private key (recommended)
  --password PASS          SSH password (requires sshpass)

Optional:
  --user USER              SSH user (default: root)
  --port PORT              SSH port (default: 22)
  --honeypot-port PORT     Honeypot SSH port (default: 2223)
  --remote-build           Build Docker image on the VPS instead of locally
  --skip-image-transfer    Reuse existing image on VPS (redeploy configs only)
  --dry-run                Print actions without executing remote changes
  -h, --help               Show this help

Examples:
  export OPENROUTER_API_KEY="sk-or-v1-..."
  ./scripts/deploy-vultr.sh --host 203.0.113.10 --key ~/.ssh/id_ed25519

  ./scripts/deploy-vultr.sh \
    --host 203.0.113.10 \
    --user root \
    --key ~/.ssh/vultr \
    --openrouter-key "$OPENROUTER_API_KEY" \
    --remote-build

What this script does:
  1. Validates local prerequisites (ssh, rsync, docker unless --remote-build)
  2. Installs Docker on Debian if missing
  3. Opens firewall port for the honeypot (ufw)
  4. Uploads minimal honeypot config (ssh-2223-openrouter)
  5. Builds/loads the Beelzebub container image
  6. Starts the honeypot with docker compose and restart policy

After deploy, connect to the honeypot:
  ssh -p 2223 root@YOUR_VPS_IP
  (use any password matching the config regex, e.g. root, 123456)

See scripts/DEPLOY-VULTR.md for the full Vultr + Debian 13 setup guide.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) SSH_HOST="$2"; shift 2 ;;
    --user) SSH_USER="$2"; shift 2 ;;
    --port) SSH_PORT="$2"; shift 2 ;;
    --key) SSH_KEY="$2"; shift 2 ;;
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
  err "--host is required"
  usage
  exit 1
fi

if [[ -z "${OPENROUTER_API_KEY}" ]]; then
  err "--openrouter-key or OPENROUTER_API_KEY is required"
  exit 1
fi

if [[ -z "${SSH_KEY}" && -z "${SSH_PASSWORD}" ]]; then
  err "provide --key or --password for SSH access"
  exit 1
fi

if [[ -n "${SSH_KEY}" && ! -f "${SSH_KEY}" ]]; then
  err "SSH key not found: ${SSH_KEY}"
  exit 1
fi

require_cmd ssh
require_cmd rsync

if [[ "${REMOTE_BUILD}" == false && "${SKIP_IMAGE_TRANSFER}" == false ]]; then
  require_cmd docker
fi

if [[ -n "${SSH_PASSWORD}" ]]; then
  require_cmd sshpass
fi

SSH_BASE=(ssh -p "${SSH_PORT}" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)
RSYNC_SSH=(ssh -p "${SSH_PORT}" -o StrictHostKeyChecking=accept-new)

if [[ -n "${SSH_KEY}" ]]; then
  SSH_BASE+=(-i "${SSH_KEY}")
  RSYNC_SSH+=(-i "${SSH_KEY}")
fi

SSH_TARGET="${SSH_USER}@${SSH_HOST}"

run_ssh() {
  if [[ -n "${SSH_PASSWORD}" ]]; then
    sshpass -p "${SSH_PASSWORD}" "${SSH_BASE[@]}" "${SSH_TARGET}" "$@"
  else
    "${SSH_BASE[@]}" "${SSH_TARGET}" "$@"
  fi
}

run_rsync() {
  local src="$1"
  local dest="$2"
  shift 2
  if [[ "${DRY_RUN}" == true ]]; then
    log "[dry-run] rsync ${src} -> ${SSH_TARGET}:${dest} $*"
    return 0
  fi
  if [[ -n "${SSH_PASSWORD}" ]]; then
    sshpass -p "${SSH_PASSWORD}" rsync -az --delete -e "$(printf '%q ' "${RSYNC_SSH[@]}")" "$@" "${src}" "${SSH_TARGET}:${dest}"
  else
    rsync -az --delete -e "$(printf '%q ' "${RSYNC_SSH[@]}")" "$@" "${src}" "${SSH_TARGET}:${dest}"
  fi
}

if [[ "${DRY_RUN}" == false ]]; then
  log "Testing SSH connection to ${SSH_TARGET}:${SSH_PORT}..."
  run_ssh "echo connected"
fi

if [[ "${REMOTE_BUILD}" == false && "${SKIP_IMAGE_TRANSFER}" == false ]]; then
  log "Building Docker image locally (${IMAGE_NAME})..."
  if [[ "${DRY_RUN}" == false ]]; then
    docker build -t "${IMAGE_NAME}" "${REPO_ROOT}"
    log "Saving image to ${IMAGE_TAR}..."
    docker save "${IMAGE_NAME}" | gzip > "${IMAGE_TAR}"
  else
    log "[dry-run] docker build -t ${IMAGE_NAME} ${REPO_ROOT}"
  fi
fi

REMOTE_SETUP=$(cat <<'REMOTE_EOF'
set -euo pipefail

REMOTE_DIR="__REMOTE_DIR__"
HONEYPOT_PORT="__HONEYPOT_PORT__"
REMOTE_BUILD="__REMOTE_BUILD__"
SKIP_IMAGE_TRANSFER="__SKIP_IMAGE_TRANSFER__"

if ! command -v docker >/dev/null 2>&1; then
  echo "Installing Docker..."
  apt-get update -qq
  apt-get install -y ca-certificates curl gnupg ufw rsync
  curl -fsSL https://get.docker.com | sh
  systemctl enable --now docker
else
  apt-get update -qq
  apt-get install -y ufw rsync || true
fi

if ! docker compose version >/dev/null 2>&1; then
  apt-get install -y docker-compose-plugin || true
fi

mkdir -p "${REMOTE_DIR}/configurations/services"

if command -v ufw >/dev/null 2>&1; then
  ufw allow OpenSSH || true
  ufw allow "${HONEYPOT_PORT}/tcp" || true
  ufw --force enable || true
fi

if [[ "${REMOTE_BUILD}" == "true" && "${SKIP_IMAGE_TRANSFER}" == "false" ]]; then
  echo "Remote build requested; source must already be synced to ${REMOTE_DIR}/src"
fi

echo "Remote bootstrap complete."
REMOTE_EOF
)

REMOTE_SETUP="${REMOTE_SETUP//__REMOTE_DIR__/${REMOTE_DIR}}"
REMOTE_SETUP="${REMOTE_SETUP//__HONEYPOT_PORT__/${HONEYPOT_PORT}}"
REMOTE_SETUP="${REMOTE_SETUP//__REMOTE_BUILD__/${REMOTE_BUILD}}"
REMOTE_SETUP="${REMOTE_SETUP//__SKIP_IMAGE_TRANSFER__/${SKIP_IMAGE_TRANSFER}}"

log "Bootstrapping remote host (Docker, firewall)..."
if [[ "${DRY_RUN}" == true ]]; then
  log "[dry-run] remote bootstrap via SSH"
else
  run_ssh "bash -s" <<< "${REMOTE_SETUP}"
fi

log "Uploading honeypot configuration to ${REMOTE_DIR}..."
if [[ "${DRY_RUN}" == false ]]; then
  run_ssh "mkdir -p ${REMOTE_DIR}/configurations/services"
  run_rsync "${DEPLOY_DIR}/configurations/" "${REMOTE_DIR}/configurations/"
  run_rsync "${DEPLOY_DIR}/docker-compose.yml" "${REMOTE_DIR}/docker-compose.yml"

  log "Writing remote .env with OPENROUTER_API_KEY..."
  ENV_FILE="$(mktemp)"
  chmod 600 "${ENV_FILE}"
  printf 'OPENROUTER_API_KEY=%s\n' "${OPENROUTER_API_KEY}" > "${ENV_FILE}"
  if [[ -n "${SSH_PASSWORD}" ]]; then
    sshpass -p "${SSH_PASSWORD}" rsync -az -e "$(printf '%q ' "${RSYNC_SSH[@]}")" "${ENV_FILE}" "${SSH_TARGET}:${REMOTE_DIR}/.env"
  else
    rsync -az -e "$(printf '%q ' "${RSYNC_SSH[@]}")" "${ENV_FILE}" "${SSH_TARGET}:${REMOTE_DIR}/.env"
  fi
  rm -f "${ENV_FILE}"
fi

if [[ "${REMOTE_BUILD}" == true && "${SKIP_IMAGE_TRANSFER}" == false ]]; then
  log "Syncing repository source for remote Docker build..."
  if [[ "${DRY_RUN}" == false ]]; then
    run_ssh "mkdir -p ${REMOTE_DIR}/src"
    run_rsync "${REPO_ROOT}/" "${REMOTE_DIR}/src/" \
      --exclude .git \
      --exclude logs \
      --exclude beelzebub \
      --exclude deploy/vps/.env
    run_ssh "docker build -t ${IMAGE_NAME} ${REMOTE_DIR}/src"
  else
    log "[dry-run] rsync repo and docker build on remote"
  fi
elif [[ "${SKIP_IMAGE_TRANSFER}" == false ]]; then
  log "Uploading Docker image to VPS (this may take a minute)..."
  if [[ "${DRY_RUN}" == false ]]; then
    SCP_BASE=(scp -P "${SSH_PORT}" -o StrictHostKeyChecking=accept-new)
    if [[ -n "${SSH_KEY}" ]]; then
      SCP_BASE+=(-i "${SSH_KEY}")
    fi
    if [[ -n "${SSH_PASSWORD}" ]]; then
      sshpass -p "${SSH_PASSWORD}" "${SCP_BASE[@]}" "${IMAGE_TAR}" "${SSH_TARGET}:${IMAGE_TAR}"
    else
      "${SCP_BASE[@]}" "${IMAGE_TAR}" "${SSH_TARGET}:${IMAGE_TAR}"
    fi
    run_ssh "gunzip -c ${IMAGE_TAR} | docker load && rm -f ${IMAGE_TAR}"
    rm -f "${IMAGE_TAR}"
  else
    log "[dry-run] scp ${IMAGE_TAR} and docker load on remote"
  fi
fi

log "Starting honeypot container..."
START_CMD="cd ${REMOTE_DIR} && docker compose --env-file .env down || true && docker compose --env-file .env up -d"
if [[ "${DRY_RUN}" == true ]]; then
  log "[dry-run] ${START_CMD}"
else
  run_ssh "${START_CMD}"
fi

log "Checking container status..."
if [[ "${DRY_RUN}" == false ]]; then
  run_ssh "cd ${REMOTE_DIR} && docker compose ps && docker compose logs --tail=20"
fi

cat <<EOF

${GREEN}Deploy complete.${NC}

Honeypot SSH endpoint:
  ssh -p ${HONEYPOT_PORT} root@${SSH_HOST}

Example weak passwords accepted by the honeypot:
  root, qwerty, 123456, postgres

Useful remote commands:
  ssh ${SSH_KEY:+-i ${SSH_KEY} }-p ${SSH_PORT} ${SSH_TARGET} 'cd ${REMOTE_DIR} && docker compose logs -f'
  ssh ${SSH_KEY:+-i ${SSH_KEY} }-p ${SSH_PORT} ${SSH_TARGET} 'cd ${REMOTE_DIR} && docker compose restart'
  ssh ${SSH_KEY:+-i ${SSH_KEY} }-p ${SSH_PORT} ${SSH_TARGET} 'cd ${REMOTE_DIR} && docker compose down'

Vultr firewall reminder:
  Also allow TCP ${HONEYPOT_PORT} in the Vultr control panel if cloud firewall is enabled.

EOF
