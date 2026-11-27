#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"
COMPOSE_FILE="${SCRIPT_DIR}/docker-compose.yml"

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

if [[ "${EUID}" -ne 0 ]]; then
    fail "Run as root: sudo ${BASH_SOURCE[0]}"
fi

[[ -f "${ENV_FILE}" ]] || fail "Missing ${ENV_FILE}. Copy .env.example to .env and configure it."
chmod 600 "${ENV_FILE}"
command -v docker >/dev/null 2>&1 || fail 'Docker is required. Install and start Docker Engine first.'
docker compose version >/dev/null 2>&1 || fail 'Docker Compose v2 is required (docker compose).'

if ! engine_type="$(docker info --format '{{.OSType}}' 2>&1)"; then
    fail "Docker Engine is unavailable. Start the Docker service and retry. Details: ${engine_type}"
fi
[[ "${engine_type}" == linux ]] || fail 'Docker must be running Linux containers on this Ubuntu VPS.'

docker compose --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}" config --quiet
docker compose --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}" up -d pmm-server

published_address="$(docker compose --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}" port pmm-server 8443)"
[[ -n "${published_address}" ]] || fail 'Could not determine the published PMM Server port.'
port="${published_address##*:}"
host="${published_address%:*}"
printf 'Waiting for PMM Server on port %s' "${port}"
server_ready=false
for attempt in {1..60}; do
    if (echo >"/dev/tcp/${host}/${port}") 2>/dev/null; then
        server_ready=true
        break
    fi
    printf '.'
    sleep 2
done
printf '\n'
[[ "${server_ready}" == true ]] || fail "PMM Server did not listen on ${host}:${port}."

printf 'PMM Server is ready. Reach it through an SSH tunnel to https://localhost:%s.\n' "${port}"
