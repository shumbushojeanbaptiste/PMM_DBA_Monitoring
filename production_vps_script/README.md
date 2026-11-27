# Ubuntu production VPS: PMM Server and Client containers

This folder runs both Percona Monitoring and Management (PMM) Server and PMM
Client as Docker Compose services on the Ubuntu VPS. PMM Server data and PMM
Client configuration persist in separate Docker volumes.

The client uses Linux host networking so it can reach local MySQL at
`127.0.0.1`. The MySQL slow-log directory is bind-mounted read-only at the same
path inside the client container, enabling `mysql_slowlog_agent` and allowing
the agent to follow log rotation.

## Requirements and access model

- Ubuntu with Docker Engine and Docker Compose v2 (`docker compose`) installed
  and running.
- Root/sudo access on the VPS.
- Local MySQL with slow-query logging enabled to a file.
- A dedicated MySQL monitoring account. Do not use the MySQL root account.

By default, the PMM Server UI is bound to `127.0.0.1:8445`, so it is not exposed
to the public internet. Access it through an SSH tunnel. The PMM Client also
connects to the Server over loopback. The server image uses a self-signed TLS
certificate by default; the client template allows insecure TLS only for this
local loopback connection. For remote UI access, keep it behind a VPN or a
reverse proxy with a trusted certificate and restrict access to administrators.

The client uses push monitoring and does not require inbound PMM exporter
ports. Host networking reduces network isolation for the client, so keep the
VPS firewall's inbound policy restrictive.

## 1. Prepare MySQL

Check active MySQL slow-query settings as an administrator:

```sql
SHOW GLOBAL VARIABLES
WHERE Variable_name IN ('slow_query_log', 'slow_query_log_file', 'log_output');
```

For slow-log collection, `slow_query_log` must be `ON`, `log_output` must
include `FILE`, and the path returned by `slow_query_log_file` must be readable
by the PMM Client container. Use a dedicated directory for the slow log and
mount only that directory read-only; do not mount the MySQL data directory.
Set `MYSQL_SLOWLOG_DIR` to the directory and `MYSQL_SLOWLOG_FILE` to the exact
absolute file path reported by MySQL. Keeping the directory mounted allows log
rotation to replace the file without leaving the container attached to an old
file. Paths vary between installations.

If logging is not enabled, configure it through your normal MySQL change
process. For example, on MySQL versions supporting `SET PERSIST`:

```sql
SET PERSIST slow_query_log = ON;
SET PERSIST log_output = 'FILE';
```

For a dedicated directory, create it with permissions that let MySQL write
logs and the PMM Client container read them. For example, after confirming the
MySQL service account and approved path, create the directory before setting
the slow-log file path:

```bash
sudo install -d -o mysql -g mysql -m 0750 /var/log/mysql/pmm
```

Then set `slow_query_log_file` to a file in that directory and verify the
resulting path before running the setup script:

```sql
SET PERSIST slow_query_log_file = '/var/log/mysql/pmm/mysql-slow.log';
```

Slow logs can contain query text and sensitive values. Set an appropriate
`long_query_time`, apply your data-handling policy, and configure log rotation
and retention before enabling this in production.

Create a dedicated monitor account. This example assumes MySQL is listening on
`127.0.0.1:3306`; adjust the account host and privileges to match your MySQL
version and security policy:

```sql
CREATE USER 'pmm'@'127.0.0.1' IDENTIFIED BY 'replace-with-a-unique-password'
  WITH MAX_USER_CONNECTIONS 10;
GRANT SELECT, PROCESS, REPLICATION CLIENT, RELOAD ON *.* TO 'pmm'@'127.0.0.1';
GRANT SELECT ON performance_schema.* TO 'pmm'@'127.0.0.1';
```

The setup script verifies that the slow-log directory and file are readable on
the VPS and inside the PMM Client container. It stops with an error if file
permissions or Docker user-namespace settings prevent access.

## 2. Copy the deployment folder to the VPS

From PowerShell in the workspace root:

```powershell
scp -r .\production_vps_script user@your-vps:~/production_vps_script
```

Replace `user@your-vps` with your SSH login and reachable VPS address. Then
connect and move the folder into `/opt/pmm`:

```powershell
ssh user@your-vps
```

```bash
sudo mkdir -p /opt/pmm
sudo cp -a ~/production_vps_script /opt/pmm/
cd /opt/pmm/production_vps_script
```

## 3. Configure the VPS

Create the private environment file:

```bash
sudo cp .env.example .env
sudo nano .env
sudo chmod 600 .env
```

The defaults run PMM Server on loopback port `8445` and use the local
self-signed certificate. Set `PMM_NODE_NAME` to a unique name, fill in
`MYSQL_MONITOR_PASSWORD`, and set the slow-log directory and file paths to
match MySQL. Leave the PMM token placeholder in place until the Server has
started.

## 4. Start PMM Server and create a service token

Start only PMM Server for its first-time setup:

```bash
sudo chmod 700 start_server.sh
sudo ./start_server.sh
```

From a second PowerShell window on your workstation, open an SSH tunnel:

```powershell
ssh -L 8446:127.0.0.1:8445 user@your-vps
```

Open `https://localhost:8446`, complete PMM's first-login setup, and change
the administrator password. The default certificate is self-signed, so the
browser will show a certificate warning over this SSH tunnel. In PMM, create a
service account/token for the PMM Client.

On the VPS, set the token as `PMM_SERVICE_TOKEN` in
`/opt/pmm/production_vps_script/.env`. Keep the file private:

```bash
sudo nano /opt/pmm/production_vps_script/.env
sudo chmod 600 /opt/pmm/production_vps_script/.env
```

## 5. Start the PMM Client and register MySQL

On the VPS:

```bash
cd /opt/pmm/production_vps_script
sudo chmod 700 setup_mysql_monitoring.sh
sudo ./setup_mysql_monitoring.sh
```

The script validates Docker, the PMM token, and the slow-log paths; starts the
Server and Client containers; then adds or updates the MySQL service with
`--query-source=slowlog`. It waits for `mysql_slowlog_agent` to report
`Running`.

Check the result:

```bash
docker exec pmm-client-production pmm-admin status
docker exec pmm-client-production pmm-admin list
docker logs --tail 100 pmm-server-production
```

Keep the SSH tunnel open to use PMM in your browser. Select the MySQL service
named by `MYSQL_SERVICE_NAME`. Metrics should appear shortly; Query Analytics
requires query activity that meets the configured slow-query threshold.

## Re-running and troubleshooting

Re-running the setup script reconciles both containers and updates the named
MySQL service in place. PMM data and client configuration persist in the
`pmm-production-server-data` and `pmm-production-client-config` volumes.

If setup fails, verify:

1. `docker info --format '{{.OSType}}'` prints `linux`.
2. `slow_query_log=ON` and `log_output` includes `FILE`.
3. `MYSQL_SLOWLOG_FILE` exactly matches `slow_query_log_file` and is in
   `MYSQL_SLOWLOG_DIR`.
4. The mounted log directory and file are readable inside the client container.
5. MySQL accepts the monitor user's TCP connection at the configured host and
   port.
6. PMM Client is connected to the local PMM Server.

Useful diagnostics:

```bash
docker compose --env-file .env -f docker-compose.yml ps
docker compose --env-file .env -f docker-compose.yml logs --tail 100
docker exec pmm-client-production pmm-admin status
docker exec pmm-client-production pmm-admin list
```

To stop containers without deleting persisted PMM data:

```bash
docker compose --env-file .env -f docker-compose.yml down
```

Do not use `down --volumes` unless you intentionally want to delete PMM data
and client configuration.
