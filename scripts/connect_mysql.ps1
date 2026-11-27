[CmdletBinding()]
param(
    [ValidateSet('Local', 'Docker')]
    [string]$Target = 'Local',
    [string]$ContainerName,
    [string]$HostName,
    [string]$ServiceName,
    [ValidateSet('perfschema', 'slowlog', 'none')]
    [string]$QuerySource = 'perfschema'
)

. (Join-Path $PSScriptRoot 'common.ps1')
Import-PmmEnvironment

$mysqlUser = Get-PmmEnvironmentValue -Name 'MYSQL_MONITOR_USER'
$mysqlPassword = Get-PmmEnvironmentValue -Name 'MYSQL_MONITOR_PASSWORD'
if ([string]::IsNullOrWhiteSpace($mysqlUser) -or [string]::IsNullOrWhiteSpace($mysqlPassword)) {
    throw 'Set MYSQL_MONITOR_USER and MYSQL_MONITOR_PASSWORD in the root .env file.'
}

$port = Get-PmmEnvironmentValue -Name 'MYSQL_PORT' -DefaultValue '3306'
if ($port -notmatch '^\d+$' -or [int]$port -lt 1 -or [int]$port -gt 65535) {
    throw "MYSQL_PORT must be a valid TCP port; received '$port'."
}

if ($Target -eq 'Docker') {
    if ([string]::IsNullOrWhiteSpace($ContainerName)) {
        throw 'For a Docker database, specify -ContainerName with its running MySQL container name.'
    }

    $container = @(& docker ps --filter "name=^/$ContainerName$" --format '{{.Names}}')
    if ($LASTEXITCODE -ne 0 -or $container -notcontains $ContainerName) {
        throw "MySQL container '$ContainerName' is not running."
    }

    $networkJson = & docker inspect --format '{{json .NetworkSettings.Networks}}' $ContainerName
    if ($LASTEXITCODE -ne 0) {
        throw "Could not inspect MySQL container '$ContainerName'."
    }
    $networkInfo = $networkJson | ConvertFrom-Json
    if ($networkInfo.PSObject.Properties.Name -notcontains 'pmm-monitoring') {
        & docker network connect pmm-monitoring $ContainerName
        if ($LASTEXITCODE -ne 0) {
            throw "Could not attach '$ContainerName' to the pmm-monitoring network. Start the PMM Client first."
        }
    }

    if ([string]::IsNullOrWhiteSpace($HostName)) {
        $HostName = $ContainerName
    }
}
elseif ([string]::IsNullOrWhiteSpace($HostName)) {
    $HostName = Get-PmmEnvironmentValue -Name 'MYSQL_HOST' -DefaultValue 'host.docker.internal'
}

if ($Target -eq 'Local' -and $HostName -in @('localhost', '127.0.0.1', '::1')) {
    $HostName = 'host.docker.internal'
}

if ([string]::IsNullOrWhiteSpace($ServiceName)) {
    if ($Target -eq 'Docker') {
        $ServiceName = "mysql-$ContainerName"
    }
    else {
        $ServiceName = 'mysql-local'
    }
}

if ([string]::IsNullOrWhiteSpace($ServiceName)) {
    if ($Target -eq 'Docker') {
        $ServiceName = "mysql-$ContainerName"
    }
    else {
        $ServiceName = 'mysql-local'
    }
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
}).Count -gt 0

$operation = 'add'
$resultVerb = 'added'
if ($existingService) {
    $operation = 'update'
    $resultVerb = 'updated'
}

Invoke-PmmCompose -ComposeFile 'pmm_client\docker-compose.yml' -Arguments @(
    'exec',
    '-T',
    'pmm-client',
    'pmm-admin',
    $operation,
    'mysql',
    "--username=$mysqlUser",
    "--password=$mysqlPassword",
    "--host=$HostName",
    "--port=$port",
    "--service-name=$ServiceName",
    "--query-source=$QuerySource"
)

Write-Host "MySQL service '$ServiceName' was $resultVerb with query source '$QuerySource'. Check PMM > Inventory and the MySQL dashboards."
