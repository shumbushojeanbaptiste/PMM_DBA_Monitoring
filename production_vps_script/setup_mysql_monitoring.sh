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

while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ -z "${line//[[:space:]]/}" || "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ "${line}" == *=* ]] || fail "Invalid setting in .env; expected KEY=value."

    key="${line%%=*}"
    value="${line#*=}"
    key="${key//[[:space:]]/}"

    if [[ "${value}" == \"*\" && "${value}" == *\" ]]; then
        value="${value:1:${#value}-2}"
    elif [[ "${value}" == \'*\' && "${value}" == *\' ]]; then
        value="${value:1:${#value}-2}"
    fi

    case "${key}" in
        PMM_SERVER_HOST|PMM_SERVER_PORT|PMM_SERVER_BIND_ADDRESS|PMM_SERVER_USERNAME|PMM_SERVICE_TOKEN|PMM_SERVER_INSECURE_TLS|\
        PMM_NODE_NAME|MYSQL_SERVICE_NAME|MYSQL_HOST|MYSQL_PORT|MYSQL_MONITOR_USER|\
        MYSQL_MONITOR_PASSWORD|MYSQL_SLOWLOG_DIR|MYSQL_SLOWLOG_FILE)
            printf -v "${key}" '%s' "${value}"
            export "${key}"
            ;;
        *)
            fail "Unsupported setting '${key}' in production .env."
            ;;
    esac
done < "${ENV_FILE}"

PMM_SERVER_PORT="${PMM_SERVER_PORT:-443}"
PMM_SERVER_BIND_ADDRESS="${PMM_SERVER_BIND_ADDRESS:-127.0.0.1}"
PMM_SERVER_USERNAME="${PMM_SERVER_USERNAME:-service_token}"
PMM_SERVER_INSECURE_TLS="${PMM_SERVER_INSECURE_TLS:-0}"
PMM_NODE_NAME="${PMM_NODE_NAME:-production-vps}"
MYSQL_SERVICE_NAME="${MYSQL_SERVICE_NAME:-mysql-${PMM_NODE_NAME}}"
MYSQL_HOST="${MYSQL_HOST:-127.0.0.1}"
MYSQL_PORT="${MYSQL_PORT:-3306}"

for name in PMM_SERVER_HOST PMM_SERVICE_TOKEN MYSQL_MONITOR_USER MYSQL_MONITOR_PASSWORD MYSQL_SLOWLOG_FILE; do
    [[ -n "${!name:-}" ]] || fail "Set ${name} in ${ENV_FILE}."
done
[[ -n "${MYSQL_SLOWLOG_DIR:-}" ]] || fail "Set MYSQL_SLOWLOG_DIR in ${ENV_FILE}."

[[ "${PMM_SERVER_HOST}" != *"://"* && "${PMM_SERVER_HOST}" != */* ]] || \
    fail "PMM_SERVER_HOST must be a hostname or IP address without a scheme or path."
[[ "${PMM_SERVICE_TOKEN}" != replace-with-* ]] || fail "Set the real PMM_SERVICE_TOKEN in ${ENV_FILE}."
[[ "${PMM_SERVICE_TOKEN}" =~ ^[A-Za-z0-9._~-]+$ ]] || \
    fail "PMM_SERVICE_TOKEN must contain only URL-safe token characters."
[[ "${PMM_SERVER_USERNAME}" =~ ^[A-Za-z0-9._-]+$ ]] || \
    fail "PMM_SERVER_USERNAME contains unsupported characters."
[[ "${PMM_SERVER_PORT}" =~ ^[0-9]+$ ]] && (( PMM_SERVER_PORT >= 1 && PMM_SERVER_PORT <= 65535 )) || \
    fail "PMM_SERVER_PORT must be between 1 and 65535."
[[ "${MYSQL_PORT}" =~ ^[0-9]+$ ]] && (( MYSQL_PORT >= 1 && MYSQL_PORT <= 65535 )) || \
    fail "MYSQL_PORT must be between 1 and 65535."
[[ "${PMM_SERVER_INSECURE_TLS}" == 0 || "${PMM_SERVER_INSECURE_TLS}" == 1 ]] || \
    fail "PMM_SERVER_INSECURE_TLS must be 0 or 1."
[[ "${PMM_SERVER_BIND_ADDRESS}" != *:* && "${PMM_SERVER_BIND_ADDRESS}" != *[[:space:]]* ]] || \
    fail "PMM_SERVER_BIND_ADDRESS must be an IPv4 address."
[[ "${PMM_NODE_NAME}" =~ ^[A-Za-z0-9._-]+$ ]] || fail "PMM_NODE_NAME contains unsupported characters."
[[ "${MYSQL_SERVICE_NAME}" =~ ^[A-Za-z0-9._-]+$ ]] || fail "MYSQL_SERVICE_NAME contains unsupported characters."
[[ "${MYSQL_SLOWLOG_FILE}" == /* ]] || fail "MYSQL_SLOWLOG_FILE must be an absolute path."
[[ "${MYSQL_SLOWLOG_DIR}" == /* && "${MYSQL_SLOWLOG_DIR}" != / ]] || \
    fail "MYSQL_SLOWLOG_DIR must be an absolute directory other than /."
[[ "$(dirname -- "${MYSQL_SLOWLOG_FILE}")" == "${MYSQL_SLOWLOG_DIR}" ]] || \
    fail "MYSQL_SLOWLOG_FILE must be directly inside MYSQL_SLOWLOG_DIR."
[[ -d "${MYSQL_SLOWLOG_DIR}" && -r "${MYSQL_SLOWLOG_DIR}" ]] || \
    fail "MySQL slow-log directory is missing or unreadable on the VPS: ${MYSQL_SLOWLOG_DIR}"
[[ -f "${MYSQL_SLOWLOG_FILE}" && -r "${MYSQL_SLOWLOG_FILE}" ]] || \
    fail "MySQL slow log is missing or unreadable on the VPS: ${MYSQL_SLOWLOG_FILE}"
[[ -f "${COMPOSE_FILE}" ]] || fail "Missing ${COMPOSE_FILE}."

command -v docker >/dev/null 2>&1 || fail 'Docker is required. Install and start Docker Engine first.'
docker compose version >/dev/null 2>&1 || fail 'Docker Compose v2 is required (docker compose).'

if ! engine_type="$(docker info --format '{{.OSType}}' 2>&1)"; then
    fail "Docker Engine is unavailable. Start the Docker service and retry. Details: ${engine_type}"
fi
[[ "${engine_type}" == linux ]] || fail 'Docker must be running Linux containers on this Ubuntu VPS.'

compose() {
    docker compose --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}" "$@"
}

compose config --quiet
compose up -d pmm-server

printf 'Waiting for PMM Server'
server_ready=false
for attempt in {1..60}; do
    if (echo >"/dev/tcp/${PMM_SERVER_HOST}/${PMM_SERVER_PORT}") 2>/dev/null; then
        server_ready=true
        break
    fi
    printf '.'
    sleep 2
done
printf '\n'
[[ "${server_ready}" == true ]] || fail "PMM Server did not listen on ${PMM_SERVER_HOST}:${PMM_SERVER_PORT}."

compose up -d pmm-client

printf 'Waiting for PMM Client to connect'
client_connected=false
status_output=''
expected_server_url="https://${PMM_SERVER_HOST}:${PMM_SERVER_PORT}/"
for attempt in {1..30}; do
    status_output="$(compose exec -T pmm-client pmm-admin status 2>&1 || true)"
    if grep -Eq 'Connected[[:space:]]*:[[:space:]]*true' <<< "${status_output}"; then
        server_matches=false
        if grep -Fq "${expected_server_url}" <<< "${status_output}"; then
            server_matches=true
        elif [[ "${PMM_SERVER_PORT}" == 443 ]] &&
            grep -Fq "https://${PMM_SERVER_HOST}/" <<< "${status_output}"; then
            server_matches=true
        fi
        if [[ "${server_matches}" != true ]]; then
            fail "PMM Client is connected to a different server. Review docker compose logs before changing its registration."
        fi
        client_connected=true
        break
    fi
    printf '.'
    sleep 2
done
printf '\n'

if [[ "${client_connected}" != true ]]; then
    printf '%s\n' "${status_output}" >&2
    fail 'PMM Client did not connect. Check the PMM Server address, token, TLS certificate, and outbound firewall access.'
fi

if ! compose exec -T pmm-client sh -c 'test -r "$MYSQL_SLOWLOG_FILE"'; then
    fail "The slow-log file is not readable inside the PMM Client container: ${MYSQL_SLOWLOG_FILE}. Check its host permissions and Docker user-namespace settings."
fi

services_json="$(compose exec -T pmm-client pmm-admin list --json)"
if grep -Fq "\"service_name\":\"${MYSQL_SERVICE_NAME}\"" <<< "${services_json}"; then
    operation=update
else
    operation=add
fi

compose exec -T pmm-client pmm-admin "${operation}" mysql \
    --service-name="${MYSQL_SERVICE_NAME}" \
    --host="${MYSQL_HOST}" \
    --port="${MYSQL_PORT}" \
    --username="${MYSQL_MONITOR_USER}" \
    --password="${MYSQL_MONITOR_PASSWORD}" \
    --query-source=slowlog

printf 'Waiting for the MySQL slow-log agent to start'
agent_running=false
for attempt in {1..20}; do
    agent_list="$(compose exec -T pmm-client pmm-admin list)"
    if awk '$1 == "mysql_slowlog_agent" && $2 == "Running" { found = 1 } END { exit !found }' \
        <<< "${agent_list}"; then
        agent_running=true
        break
    fi
    printf '.'
    sleep 3
done
printf '\n'

if [[ "${agent_running}" != true ]]; then
    printf '%s\n' "${agent_list}" >&2
    fail "MySQL is registered, but mysql_slowlog_agent did not reach Running. Check slow_query_log, log_output=FILE, the configured path, and container read access."
fi

printf "PMM monitoring is configured for MySQL service '%s' using slowlog.\n" "${MYSQL_SERVICE_NAME}"
printf 'Check status with: docker exec pmm-client-production pmm-admin status && docker exec pmm-client-production pmm-admin list\n'
