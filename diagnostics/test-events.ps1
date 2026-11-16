$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'events.ps1')
$owner=Join-Path (Split-Path -Parent $PSScriptRoot) '.runtime\diagnostics\validation'
$fixture=Join-Path $owner ('events-'+[guid]::NewGuid().ToString('N'))
try{
    $profile=Join-Path $fixture 'profile'
    Write-AssistantErrorEvent -ProfileDir $profile -ErrorText 'curl 56 Connection reset token=fixture-secret'
    Write-AssistantErrorEvent -ProfileDir $profile -ErrorText 'Cargo failed while building'
    Write-AssistantErrorEvent -ProfileDir $profile -ErrorText 'at capacity'
    $path=Join-Path $profile 'assistant-instance\error-events.jsonl'
    $raw=[IO.File]::ReadAllText($path)
    $rows=@(Get-Content -LiteralPath $path -Encoding UTF8|ForEach-Object {$_|ConvertFrom-Json})
    if($rows.Count -ne 3 -or ($rows.category -join ',') -ne 'network,build,capacity'){throw 'Persistent operation classification failed.'}
    if($raw -match 'fixture-secret|curl|Cargo'){throw 'Exception content leaked into statistics.'}
    if(@($rows[0].PSObject.Properties.Name).Count -ne 3 -or $rows[0].at -le 0){throw 'Unexpected event schema.'}
    [pscustomobject]@{Status='passed';Checks=3}
}finally{
    if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine [IO.Path]::GetFullPath($owner)){throw 'Event fixture escaped its owner.'}
    if(Test-Path -LiteralPath $fixture){Remove-Item -LiteralPath $fixture -Recurse -Force}
}
