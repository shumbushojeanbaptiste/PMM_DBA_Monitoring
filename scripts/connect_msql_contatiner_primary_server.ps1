[CmdletBinding()]
param(
    [string]$ContainerName = 'mysql-primary',
    [string]$ServiceName = 'mysql-primary',
    [string]$NetworkName = 'pmm-monitoring',
    [string]$ClusterName = 'mysql-dr-lab',
    [string]$ReplicationSet = 'primary'
)

. (Join-Path $PSScriptRoot 'common.ps1')
Import-PmmEnvironment

$mysqlUser = Get-PmmEnvironmentValue -Name 'MYSQL_PRIMARY_MONITOR_USER'
$mysqlPassword = Get-PmmEnvironmentValue -Name 'MYSQL_PRIMARY_MONITOR_PASSWORD'
if ([string]::IsNullOrWhiteSpace($mysqlUser) -or [string]::IsNullOrWhiteSpace($mysqlPassword)) {
    throw 'Set MYSQL_PRIMARY_MONITOR_USER and MYSQL_PRIMARY_MONITOR_PASSWORD in the root .env file.'
}

if ($ServiceName -notmatch '^[A-Za-z0-9._-]+$') {
    throw 'ServiceName may contain only letters, numbers, dots, underscores, and hyphens.'
}

$clientRunning = @(& docker ps --filter 'name=^/pmm-client$' --format '{{.Names}}')
if ($LASTEXITCODE -ne 0 -or $clientRunning -notcontains 'pmm-client') {
    throw 'PMM Client is not running. Start it with .\scripts\start_client.ps1 first.'
}

$mysqlRunning = @(& docker ps --filter "name=^/$ContainerName$" --format '{{.Names}}')
if ($LASTEXITCODE -ne 0 -or $mysqlRunning -notcontains $ContainerName) {
    throw "MySQL container '$ContainerName' is not running."
}

$network = @(& docker network inspect $NetworkName 2>$null)
if ($LASTEXITCODE -ne 0) {
    throw "Docker network '$NetworkName' does not exist. Start PMM Client first."
}

$clientNetworksJson = & docker inspect --format '{{json .NetworkSettings.Networks}}' pmm-client
if ($LASTEXITCODE -ne 0) {
    throw 'Could not inspect PMM Client network membership.'
}
$clientNetworks = $clientNetworksJson | ConvertFrom-Json
if ($clientNetworks.PSObject.Properties.Name -notcontains $NetworkName) {
    throw "PMM Client is not attached to '$NetworkName'. Restart PMM Client before registering MySQL."
}

$mysqlNetworksJson = & docker inspect --format '{{json .NetworkSettings.Networks}}' $ContainerName
if ($LASTEXITCODE -ne 0) {
    throw "Could not inspect MySQL container '$ContainerName'."
}
$mysqlNetworks = $mysqlNetworksJson | ConvertFrom-Json
if ($mysqlNetworks.PSObject.Properties.Name -notcontains $NetworkName) {
    & docker network connect $NetworkName $ContainerName
    if ($LASTEXITCODE -ne 0) {
        throw "Could not attach '$ContainerName' to '$NetworkName'."
    }
}

$clientStatus = Invoke-PmmCompose -ComposeFile 'pmm_client\docker-compose.yml' -Arguments @(
    'exec',
    '-T',
    'pmm-client',
    'pmm-admin',
    'status'
)
if (($clientStatus -join "`n") -notmatch 'Connected\s*:\s*true') {
    throw 'PMM Client is not connected to PMM Server. Check it with docker exec pmm-client pmm-admin status.'
}

$registeredJson = Invoke-PmmCompose -ComposeFile 'pmm_client\docker-compose.yml' -Arguments @(
    'exec',
    '-T',
    'pmm-client',
    'pmm-admin',
    'inventory',
    'list',
    'services',
    '--json'
)
$registeredServices = ($registeredJson -join "`n") | ConvertFrom-Json
$existingService = @($registeredServices.services | Where-Object {
    $_.service_type -eq 'SERVICE_TYPE_MYSQL_SERVICE' -and
    $_.service_name -eq $ServiceName
} | Select-Object -First 1)

$reRegister = $false
if ($existingService.Count -gt 0) {
    $agentsJson = Invoke-PmmCompose -ComposeFile 'pmm_client\docker-compose.yml' -Arguments @(
        'exec',
        '-T',
        'pmm-client',
        'pmm-admin',
        'inventory',
        'list',
        'agents',
        '--json'
    )
    $agents = (($agentsJson -join "`n") | ConvertFrom-Json).agents
    $mysqlExporter = @($agents | Where-Object {
        $_.agent_type -eq 'AGENT_TYPE_MYSQLD_EXPORTER' -and
        $_.service_id -eq $existingService[0].service_id
    } | Select-Object -First 1)

    if ($mysqlExporter.Count -gt 0) {
        $owner = @($agents | Where-Object {
            $_.agent_type -eq 'AGENT_TYPE_PMM_AGENT' -and
            $_.agent_id -eq $mysqlExporter[0].pmm_agent_id
        } | Select-Object -First 1)
        if ($owner.Count -gt 0 -and $owner[0].status -eq 'DISCONNECTED') {
            Write-Warning "PMM service '$ServiceName' belongs to disconnected agent '$($owner[0].agent_id)'. Removing that stale registration and re-adding it on the connected PMM Client."
            Invoke-PmmCompose -ComposeFile 'pmm_client\docker-compose.yml' -Arguments @(
                'exec',
                '-T',
                'pmm-client',
                'pmm-admin',
                'remove',
                'mysql',
                $ServiceName
            )
            $reRegister = $true
        }
    }
}

$operation = 'add'
$resultVerb = 'added'
if ($existingService.Count -gt 0 -and -not $reRegister) {
    $operation = 'update'
    $resultVerb = 'updated'
}

$arguments = @(
    'exec',
    '-T',
    'pmm-client',
    'pmm-admin',
    $operation,
    'mysql',
    "--username=$mysqlUser",
    "--password=$mysqlPassword",
    "--host=$ContainerName",
    '--port=3306',
    "--service-name=$ServiceName",
    '--query-source=perfschema'
)
if (-not [string]::IsNullOrWhiteSpace($ClusterName)) {
    $arguments += "--cluster=$ClusterName"
}
if (-not [string]::IsNullOrWhiteSpace($ReplicationSet)) {
    $arguments += "--replication-set=$ReplicationSet"
}

Invoke-PmmCompose -ComposeFile 'pmm_client\docker-compose.yml' -Arguments $arguments

Write-Host "MySQL service '$ServiceName' was $resultVerb on cluster '$ClusterName' (replication set '$ReplicationSet')."
Write-Host "It uses internal container endpoint $ContainerName`:3306 and Performance Schema query analytics."