# PMM Server and MySQL monitoring

This workspace runs Percona Monitoring and Management (PMM) Server and PMM Client
as separate Docker Compose projects. A PMM Client container registers with the
Server and monitors MySQL instances; databases do not need to be in the same
Compose project.

For production monitoring on an Ubuntu VPS, use
[production_vps_script/README.md](./production_vps_script/README.md). It
deploys both PMM Server and PMM Client with Docker Compose and enables PMM's
MySQL slow-log agent; the PowerShell/Compose instructions below are for local
Windows development.

## Architecture

```text
Browser ── HTTPS :8445 ──> PMM Server container
                                  ▲
                                  │ host.docker.internal:8445
                                  │
                         PMM Client container
                           ├── host.docker.internal:3306 ──> MySQL on Windows
                           └── pmm-monitoring network ─────> MySQL container
```

- `pmm_server\docker-compose.yml` runs only PMM Server and stores its data in
  the persistent Docker volume `pmm-data`.
- `pmm_client\docker-compose.yml` runs only PMM Client. Its configuration is
  kept in the persistent `pmm-client-config` volume.
- `pmm-monitoring` is the network used by the PMM Client and optional
  containerized databases. The client reaches PMM Server through the published
  host port, so the two PMM Compose projects do not depend on each other.
- `scripts\` contains Windows PowerShell scripts to start/restart each part and
  register a MySQL service.

The root `.env` file contains local settings and secrets and is ignored by Git.
Do not commit it or share its contents. `.env.example` is a safe template.

## Prerequisites

- Windows with Docker Desktop running in Linux-container mode.
- Docker Compose v2 (`docker compose`).
- PowerShell 5.1 or later.
- A MySQL instance reachable from Docker, plus a dedicated MySQL monitoring
  account. Do not use the MySQL root account for PMM.

If Docker reports that `dockerDesktopLinuxEngine` cannot be found, Docker
Desktop's Linux engine is not running. Open Docker Desktop and wait for it to
show that the engine is running. Confirm the selected container mode is Linux,
then verify from PowerShell:

```powershell
docker info --format '{{.OSType}}'
```

It should print `linux`. If it still fails, check the selected context with
`docker context show` and resolve Docker Desktop startup before rerunning the
PMM script. The start scripts check engine availability before creating
volumes or starting containers.

If PowerShell blocks local scripts, allow them for the current PowerShell
window only:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

Run commands below from the workspace root (`C:\monitoring\database\pmm`).

## Setup and start

1. If `.env` does not exist, copy the example and edit the copy:

   ```powershell
   Copy-Item .env.example .env
   ```

   This workspace already has a `.env`; keep its existing database settings
   and fill in these PMM/MySQL monitoring settings:

   ```dotenv
   PMM_SERVER_PORT=8445
   PMM_NODE_NAME=pmm-client
   PMM_SERVICE_TOKEN=
   MYSQL_HOST=localhost
   MYSQL_PORT=3306
   MYSQL_MONITOR_USER=pmm
   MYSQL_MONITOR_PASSWORD=use-a-unique-monitoring-password
   ```

   Leave `PMM_SERVICE_TOKEN` empty until the Server is up. Use a unique
   monitoring-account password, not the existing application or root password.

2. Start PMM Server:

   ```powershell
   .\scripts\start_server.ps1
   ```

   The script creates the `pmm-data` volume if needed. If PMM Server is already
   running, it restarts the existing container instead of creating another.

3. Open `https://localhost:8445` (or the port set in `PMM_SERVER_PORT`) and
   complete the PMM Server first-login setup. Change any default administrator
   password. In PMM, create a service account/token for PMM Client setup, then
   put its token in `PMM_SERVICE_TOKEN` in `.env`. The client Compose file uses
   the PMM `service_token` account with that token as its password.

4. Start PMM Client:

   ```powershell
   .\scripts\start_client.ps1
   ```

   Or start/restart Server, wait for its port, and then start/restart Client
   with one command:

   ```powershell
   .\scripts\start_pmm.ps1
   ```

   The Server and Client scripts are safe to run again; an existing running
   container is restarted. Check status and startup logs if needed:

   ```powershell
   docker compose --env-file .env -f .\pmm_server\docker-compose.yml ps
   docker compose --env-file .env -f .\pmm_client\docker-compose.yml ps
   docker logs pmm-server
   docker logs pmm-client
   ```

## Prepare a MySQL monitoring account

Create a separate account on the MySQL server using an administrative
connection. For basic monitoring, a starting example is:

```sql
CREATE USER 'pmm'@'%' IDENTIFIED BY 'replace-with-a-unique-password'
  WITH MAX_USER_CONNECTIONS 10;
GRANT SELECT, PROCESS, REPLICATION CLIENT, RELOAD ON *.* TO 'pmm'@'%';
GRANT SELECT ON performance_schema.* TO 'pmm'@'%';
```

Use your own password and enter the same value as `MYSQL_MONITOR_PASSWORD` in
`.env`. Restrict the account's allowed source host instead of `%` where
practical. Confirm MySQL accepts connections from Docker; a MySQL server bound
only to `127.0.0.1` inside its own container/host may not be reachable.

## Register MySQL with PMM

### MySQL running on the Windows host

Set `MYSQL_HOST=localhost` in `.env`. The script translates this to
`host.docker.internal`, which is the Windows host address from inside Docker.
Then run:

```powershell
.\scripts\connect_mysql.ps1 -Target Local -ServiceName mysql-local
```

To override the connection host or port, set `MYSQL_HOST`/`MYSQL_PORT` in
`.env`, or pass `-HostName` to the script. `localhost`, `127.0.0.1`, and `::1`
are all translated to `host.docker.internal` for this target.

The script uses `performance_schema` for query analytics by default. This is
important for a MySQL server running on Windows: its slow-query log file path
is a Windows path and is not readable from inside the PMM Client container.
Use `-QuerySource slowlog` only when the configured slow-query log file is
accessible to PMM Client; use `-QuerySource none` to disable query analytics.
If the service already exists, the script updates it in place (including
`mysql-local`) rather than trying to register a duplicate.

### MySQL running in a Docker container

Start PMM Server and Client first. Set the monitoring username/password in
`.env`, then supply the MySQL container name:

```powershell
.\scripts\connect_mysql.ps1 -Target Docker `
  -ContainerName mysql-primary `
  -ServiceName mysql-primary
```

The script attaches the running MySQL container to `pmm-monitoring` if needed
and uses its container name as the database host. This attachment lasts across
container restarts but may be lost if the database container is recreated. For
a durable setup, add `pmm-monitoring` as an external network to that database's
Compose service, while retaining its existing network:

```yaml
services:
  mysql:
    networks:
      - default
      - pmm-monitoring

networks:
  pmm-monitoring:
    external: true
    name: pmm-monitoring
```

Use the actual MySQL service/container name in `-ContainerName`. If PMM cannot
connect, check that MySQL listens on port `3306`, the monitoring account is
allowed from the PMM Client network, and the database container is attached to
`pmm-monitoring`.

### `mysql-primary` replication container

The running `mysql-primary` container publishes host port `3307`, but the PMM
Client connects over the shared Docker network using `mysql-primary:3306`.
Create a separate PMM account on this MySQL instance; do not reuse the app,
backup, replication, or root accounts:

```powershell
docker exec -it mysql-primary mysql -uroot -p
```

In the MySQL prompt:

```sql
CREATE USER 'pmm_monitor'@'%' IDENTIFIED BY 'use-a-unique-monitoring-password'
  WITH MAX_USER_CONNECTIONS 10;
GRANT SELECT, PROCESS, REPLICATION CLIENT, RELOAD ON *.* TO 'pmm_monitor'@'%';
GRANT SELECT ON performance_schema.* TO 'pmm_monitor'@'%';
```

Restrict the account's host to the `pmm-monitoring` subnet where possible.
Because port `3307` is published on all host interfaces, restrict its inbound
firewall access as well.

Set the separate account values in the root `.env`:

```dotenv
MYSQL_PRIMARY_MONITOR_USER=pmm_monitor
MYSQL_PRIMARY_MONITOR_PASSWORD=use-the-same-unique-monitoring-password
```

Then register it:

```powershell
.\scripts\connect_msql_contatiner_primary_server.ps1
```

The script attaches `mysql-primary` to `pmm-monitoring` without removing its
existing network, and adds or updates the PMM service with cluster
`mysql-dr-lab`, replication set `primary`, and `performance_schema` query
analytics. It checks PMM Server inventory (not only the current client's local
service list), so rerunning it updates an existing service instead of attempting
a duplicate add. If that service belongs to a disconnected PMM Client agent, the
script warns, removes the stale registration, and adds it to the currently
connected client. Check registration with:

```powershell
docker exec pmm-client pmm-admin list
```

For replication dashboards and topology, register the replica containers too;
monitoring only the primary cannot show metrics collected from the replicas.

Use distinct `-ServiceName` values for separate MySQL instances. Rerunning the
script with an existing service name updates that service in place. View
registered services and MySQL dashboards in the PMM UI at
`https://localhost:8445`.

To confirm the client is connected and the MySQL exporter is running:

```powershell
docker exec pmm-client pmm-admin status
docker exec pmm-client pmm-admin list
```

In PMM, open **PMM > Explore** or a MySQL dashboard and select the `mysql-local`
service. Allow a minute for metrics to appear after registration. Query
analytics data in QAN depends on MySQL query activity and Performance Schema
being enabled.

## Stop services

Stop one service without deleting its data:

```powershell
docker compose --env-file .env -f .\pmm_client\docker-compose.yml stop
docker compose --env-file .env -f .\pmm_server\docker-compose.yml stop
```

Do not remove the `pmm-data` or `pmm-client-config` volumes unless you
intentionally want to delete PMM's persisted data/configuration.