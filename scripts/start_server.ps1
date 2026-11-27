. (Join-Path $PSScriptRoot 'common.ps1')
Import-PmmEnvironment

Start-Or-RestartPmmService `
    -ComposeFile 'pmm_server\docker-compose.yml' `
    -ServiceName 'pmm-server' `
    -ContainerName 'pmm-server' `
    -EnsureDataVolume

$port = [int](Get-PmmEnvironmentValue -Name 'PMM_SERVER_PORT' -DefaultValue '8445')
Write-Host "PMM Server is running at https://localhost:$port"
