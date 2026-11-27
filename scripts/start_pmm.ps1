. (Join-Path $PSScriptRoot 'common.ps1')
Import-PmmEnvironment

& (Join-Path $PSScriptRoot 'start_server.ps1')
if ($LASTEXITCODE -ne 0) {
    throw 'Starting PMM Server failed.'
}

$port = [int](Get-PmmEnvironmentValue -Name 'PMM_SERVER_PORT' -DefaultValue '8445')
Wait-PmmServerPort -Port $port

& (Join-Path $PSScriptRoot 'start_client.ps1')
if ($LASTEXITCODE -ne 0) {
    throw 'Starting PMM Client failed.'
}
