$ErrorActionPreference='Stop'
$project=Split-Path -Parent $PSScriptRoot
. (Join-Path $project 'launcher-core.ps1')
$owner=[IO.Path]::GetFullPath((Join-Path $project '.runtime\proxy-error-tests'))
$fixture=Join-Path $owner ([Guid]::NewGuid().ToString('N'))
$profile=Join-Path $fixture '用户资料 with spaces'
[void][IO.Directory]::CreateDirectory($fixture)
try {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'suites.ps1') -Destination $fixture
    $program=@'
import json, sys
if sys.argv[1] == 'success':
    print(json.dumps({'Status': 'ok', 'StateRoot': sys.argv[-1]}))
elif sys.argv[1] == 'structured':
    print(json.dumps({'Status': 'failed', 'Message': '线路配置不存在。'}))
    sys.exit(1)
else:
    def nested(depth):
        if depth:
            return nested(depth - 1)
        raise OSError(433, '指定不存在的设备。', r'C:\测试环境\Lib\zoneinfo')
    nested(12)
'@
    [IO.File]::WriteAllText((Join-Path $fixture 'runtime.py'),$program,[Text.UTF8Encoding]::new($false))
    . (Join-Path $fixture 'suites.ps1')
    $encoding=[Console]::OutputEncoding.CodePage
    $reply=Invoke-ProxyEnvironmentRuntime -ProfileDir $profile -Arguments @('success')
    if($reply.Status -ne 'ok' -or $reply.StateRoot -ne (Join-Path $profile 'clash-runtime')){throw 'The runtime changed a Unicode or spaced profile path.'}
    $message=''
    try {Invoke-ProxyEnvironmentRuntime -ProfileDir $profile -Arguments @('structured')} catch {$message=$_.Exception.Message}
    if($message -ne '线路配置不存在。'){throw 'A structured failure lost its original message.'}
    $message=''
    try {Invoke-ProxyEnvironmentRuntime -ProfileDir $profile -Arguments @('traceback')} catch {$message=$_.Exception.Message}
    if($message -notmatch 'Traceback \(most recent call last\):' -or $message -notmatch 'OSError:.*433.*指定不存在的设备' -or $message -notmatch 'zoneinfo'){
        throw ('The runtime lost its complete Unicode traceback: '+$message)
    }
    if($ErrorActionPreference -ne 'Stop' -or [Console]::OutputEncoding.CodePage -ne $encoding){throw 'Native output capture changed its caller settings.'}
    [pscustomobject]@{Status='passed';PowerShell=$PSVersionTable.PSVersion.ToString();Checks='Unicode paths, structured failures, complete traceback, caller settings preserved'}
} finally {
    if([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($fixture)) -ine $owner){throw 'Fixture cleanup escaped its owner.'}
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
