$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'events.ps1')
$owner=Join-Path (Split-Path -Parent $PSScriptRoot) '.runtime\diagnostics\validation'
$fixture=Join-Path $owner ('events-'+[guid]::NewGuid().ToString('N'))
try{
    $profile=Join-Path $fixture 'profile'
    Write-AssistantErrorEvent -ProfileDir $profile -ErrorText 'curl 56 Connection reset token=fixture-secret'
    Write-AssistantErrorEvent -ProfileDir $profile -ErrorText 'Cargo failed while building'
    Write-AssistantErrorEvent -ProfileDir $profile -ErrorText 'at capacity'
    Write-AssistantErrorEvent -ProfileDir $profile -ErrorText 'HTTP 401 unauthorized' -Source 'Chat 接入'
    Write-AssistantErrorEvent -ProfileDir $profile -ErrorText 'HTTP 401 unauthorized' -Source '启动与线路'
    Write-AssistantErrorEvent -ProfileDir $profile -ErrorText 'tunnel_control_plane_unreachable' -Source 'Chat 接入'
    $path=Join-Path $profile 'assistant-instance\error-events.jsonl'
    $raw=[IO.File]::ReadAllText($path)
    $rows=@(Get-Content -LiteralPath $path -Encoding UTF8|ForEach-Object {$_|ConvertFrom-Json})
    if($rows.Count -ne 6 -or ($rows.category -join ',') -ne 'network,build,capacity,auth,auth,tunnel'){throw 'Persistent operation classification failed.'}
    if($rows[3].source -ne 'Chat 接入' -or $rows[4].source -ne '启动与线路'){throw 'Authentication classification lost the operation source.'}
    if($raw -match 'fixture-secret|curl|Cargo'){throw 'Exception content leaked into statistics.'}
    if(@($rows[0].PSObject.Properties.Name).Count -ne 3 -or $rows[0].at -le 0){throw 'Unexpected event schema.'}
    [pscustomobject]@{Status='passed';Checks=4}
}finally{
    if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine [IO.Path]::GetFullPath($owner)){throw 'Event fixture escaped its owner.'}
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
}
