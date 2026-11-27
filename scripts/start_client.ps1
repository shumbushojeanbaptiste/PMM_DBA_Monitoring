. (Join-Path $PSScriptRoot 'common.ps1')
Import-PmmEnvironment

if ([string]::IsNullOrWhiteSpace((Get-PmmEnvironmentValue -Name 'PMM_SERVICE_TOKEN'))) {
    throw 'Set PMM_SERVICE_TOKEN in the root .env file before starting the PMM Client.'
}

Start-Or-RestartPmmService `
    -ComposeFile 'pmm_client\docker-compose.yml' `
    -ServiceName 'pmm-client' `
    -ContainerName 'pmm-client'

Write-Host 'PMM Client is running and configured to connect to PMM Server.'
