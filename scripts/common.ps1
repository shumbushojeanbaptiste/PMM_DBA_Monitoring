$ErrorActionPreference = 'Stop'

$script:ProjectRoot = Split-Path -Parent $PSScriptRoot
$script:EnvFile = Join-Path $script:ProjectRoot '.env'

function Import-PmmEnvironment {
    if (-not (Test-Path -LiteralPath $script:EnvFile)) {
        throw "Missing $script:EnvFile. Copy .env.example to .env and configure it first."
    }

    foreach ($line in Get-Content -LiteralPath $script:EnvFile) {
        $entry = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($entry) -or $entry.StartsWith('#')) {
            continue
        }

        $separator = $entry.IndexOf('=')
        if ($separator -lt 1) {
            continue
        }

        $name = $entry.Substring(0, $separator).Trim()
        $value = $entry.Substring($separator + 1).Trim()
        if (($value.StartsWith('"') -and $value.EndsWith('"')) -or
            ($value.StartsWith("'") -and $value.EndsWith("'"))) {
            $value = $value.Substring(1, $value.Length - 2)
        }

        [Environment]::SetEnvironmentVariable($name, $value, 'Process')
    }
}

function Get-PmmEnvironmentValue {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [string]$DefaultValue
    )

    $value = [Environment]::GetEnvironmentVariable($Name, 'Process')
    if ([string]::IsNullOrWhiteSpace($value)) {
        return $DefaultValue
    }
    return $value
}

function Invoke-PmmCompose {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComposeFile,
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments
    )

    $path = Join-Path $script:ProjectRoot $ComposeFile
    & docker compose --env-file $script:EnvFile -f $path @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "docker compose failed for $ComposeFile (exit code $LASTEXITCODE)."
    }
}

function Assert-DockerEngine {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        throw 'Docker CLI was not found. Install Docker Desktop, then open a new PowerShell window.'
    }

    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $engineInfo = & docker info --format '{{.OSType}}' 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }

    if ($exitCode -ne 0) {
        $context = (& docker context show 2>$null | Out-String).Trim()
        $details = ($engineInfo | Out-String).Trim()
        throw "Docker Engine is unavailable. Start Docker Desktop and wait until its engine is running. Ensure Docker Desktop is using Linux containers, then retry. Current Docker context: '$context'. Docker reported: $details"
    }

    if (($engineInfo | Out-String).Trim() -ne 'linux') {
        throw 'Docker is running with Windows containers. Switch Docker Desktop to Linux containers, then retry.'
    }
}

function Start-Or-RestartPmmService {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComposeFile,
        [Parameter(Mandatory = $true)]
        [string]$ServiceName,
        [Parameter(Mandatory = $true)]
        [string]$ContainerName,
        [switch]$EnsureDataVolume
    )

    Assert-DockerEngine

    if ($EnsureDataVolume) {
        & docker volume create pmm-data | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw 'Could not create or inspect the pmm-data Docker volume.'
        }
    }

    Invoke-PmmCompose -ComposeFile $ComposeFile -Arguments @('config', '--quiet')

    $containers = @(& docker ps -a --filter "name=^/$ContainerName$" --format '{{.Names}}')
    if ($LASTEXITCODE -ne 0) {
        throw 'Docker is unavailable. Start Docker Desktop and try again.'
    }

    $wasRunning = $false
    if ($containers -contains $ContainerName) {
        $running = & docker inspect --format '{{.State.Running}}' $ContainerName
        if ($LASTEXITCODE -ne 0) {
            throw "Could not inspect container $ContainerName."
        }
        $wasRunning = $running.Trim() -eq 'true'
    }

    Invoke-PmmCompose -ComposeFile $ComposeFile -Arguments @('up', '-d', $ServiceName)
    if ($wasRunning) {
        & docker restart $ContainerName
        if ($LASTEXITCODE -ne 0) {
            throw "Could not restart container $ContainerName."
        }
    }
}

function Wait-PmmServerPort {
    param(
        [Parameter(Mandatory = $true)]
        [int]$Port,
        [int]$TimeoutSeconds = 120
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $client.Connect('127.0.0.1', $Port)
            return
        }
        catch [System.Net.Sockets.SocketException] {
            Start-Sleep -Seconds 2
        }
        finally {
            $client.Dispose()
        }
    }

    throw "PMM Server did not accept connections on port $Port within $TimeoutSeconds seconds."
}
