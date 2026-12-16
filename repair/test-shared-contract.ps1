$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'shared-contract.ps1')

$resolver = @'
let d="cua_node",h=["codex-code-mode-host.exe","codex-windows-sandbox-setup.exe","codex-command-runner.exe"];
function F(e){let t=process.env.LOCALAPPDATA??(0,a.join)((0,b.homedir)(),"AppData","Local");return(0,a.join)(t,...e)}
function C(e){let r="codex.exe",n=F(["OpenAI","Codex","bin","codex.exe"]);return v({executableName:r,windowsSiblingExecutableNames:h,windowsDestinationPath:n})}
function G(e,h,r,s){return function({executableName:e,sourcePath:s,stableDestinationPath:r,windowsSiblingExecutableNames:h}){let w=(0,a.dirname)(s),p=[e,...h].map(e=>N({destinationPath:r,executableName:e,sourcePath:(0,a.join)(w,e)})),k=H(p).slice(0,16),u=(0,a.dirname)(r),v=(0,a.join)(u,k),j=(0,a.join)(v,e);if(V(v,p))return j}({executableName:e,sourcePath:s,stableDestinationPath:r,windowsSiblingExecutableNames:h})}
function R(){return v({executableName:"win32"===process.platform?"rg.exe":"rg",windowsDestinationPath:"win32"===process.platform?F(["OpenAI","Codex","bin","rg.exe"]):null})}
function K(e,s){return function({executableName:e,runtimeRoot:s}){let r=F(["OpenAI","Codex","runtimes",d]),p=["manifest.json","bin/node.exe","bin/node_repl.exe"].map(e=>N({destinationPath:r,executableName:e,sourcePath:(0,a.join)(s,e)})),k=H(p).slice(0,16),l=(0,a.join)(r,k),n=(0,a.join)(l,"bin",e);if(V(l,p)&&I((0,a.join)(l,"bin","node_modules")))return n}({executableName:e,runtimeRoot:s})}
function D(src,dst){return C({operation:"copy_directory"},()=>{for(const n of (0,a.readdirSync)(src)){if(n.isDirectory())D(src,dst)}})}
function N({destinationPath:d,executableName:e,sourcePath:s}){let n=stat(s);return{digest:S({destinationPath:d,executableName:e,filePath:s,operation:"hash_source",sourcePath:s}),executableName:e,size:n.size,sourcePath:s}}
function S({destinationPath:d,executableName:e,operation:o,sourcePath:s,filePath:f}){let t=(0,b.createHash)("sha256");return R(f,n=>{t.update(n)}),t.digest("hex")}
function H(e){let t=(0,b.createHash)("sha256");for(let r of e)t.update(r.executableName),t.update("\0"),t.update(r.digest),t.update("\0");return t.digest("hex")}
'@
$resolver = $resolver -replace '[\r\n]+',''
$fixtureParent = Join-Path $PSScriptRoot '.test-fixtures'
$fixture = Join-Path $fixtureParent ([Guid]::NewGuid().ToString('N'))
$package = [pscustomobject]@{ InstallLocation=$fixture }
$resources = Join-Path $fixture 'app\resources'
$archive = Join-Path $resources 'app.asar'

function Write-ContractArchive([string[]]$Chunks) {
    $offset = 0
    $entries = [ordered]@{}
    $bytes = foreach ($index in 0..($Chunks.Count - 1)) {
        $chunk = [Text.Encoding]::UTF8.GetBytes($Chunks[$index])
        $entries["chunk-$index.js"] = @{ offset=[string]$offset; size=$chunk.Length }
        $offset += $chunk.Length
        $chunk
    }
    $header = @{ files=@{ '.vite'=@{ files=@{ build=@{ files=$entries } } } } }
    $json = [Text.Encoding]::UTF8.GetBytes(($header | ConvertTo-Json -Compress -Depth 10))
    $padding = (4 - $json.Length % 4) % 4
    $writer = [IO.BinaryWriter]::new([IO.File]::Create($archive))
    try {
        foreach ($value in @(4, (8 + $json.Length + $padding), (4 + $json.Length + $padding), $json.Length)) {
            $writer.Write([uint32]$value)
        }
        $writer.Write($json)
        $writer.Write([byte[]]::new($padding))
        $writer.Write([byte[]]$bytes)
    }
    finally { $writer.Dispose() }
}

function Assert-Rejected([string[]]$Chunks) {
    Write-ContractArchive $Chunks
    $accepted = $false
    try { $accepted = $null -ne (Get-Codex1SharedRuntimeContract -Package $package) }
    catch {}
    if ($accepted) { throw 'An unknown shared runtime contract was accepted.' }
}

try {
    [void][IO.Directory]::CreateDirectory((Join-Path $resources 'cua_node\bin\node_modules'))
    $expected = @('codex.exe','codex-code-mode-host.exe','codex-windows-sandbox-setup.exe','codex-command-runner.exe')
    foreach ($name in $expected + @('rg.exe','cua_node/manifest.json','cua_node/bin/node.exe','cua_node/bin/node_repl.exe')) {
        [IO.File]::WriteAllText((Join-Path $resources $name), $name)
    }
    Write-ContractArchive @($resolver)
    if ((Get-Codex1SharedRuntimeContract -Package $package).Resolvers.Count -ne 1) {
        throw 'A known single-bundle resolver was rejected.'
    }
    Write-ContractArchive @($resolver, $resolver.Replace([char]34, [char]96), 'console.log("unrelated")')
    $contract = Get-Codex1SharedRuntimeContract -Package $package
    if ($contract.Resolvers.Count -ne 2 -or ($contract.CliNames -join ',') -cne ($expected -join ',')) {
        throw 'Equivalent bundled resolvers did not yield the expected contract.'
    }

    Assert-Rejected @($resolver, $resolver.Replace(',"codex-command-runner.exe"',''))
    Assert-Rejected @($resolver, $resolver.Replace('.slice(0,16)', '.slice(0,17)'))
    Assert-Rejected @($resolver, $resolver.Replace('("sha256");return R', '("sha512");return R'))
    $cliMap = 'e=>N({destinationPath:r,executableName:e,sourcePath:(0,a.join)(w,e)})'
    Assert-Rejected @($resolver, $resolver.Replace($cliMap, ('e=>({...'+$cliMap.Substring(3)+',executableName:"different.exe"})')))
    Assert-Rejected @($resolver, $resolver.Replace('sourcePath:(0,a.join)(s,e)', 'sourcePath:(0,a.join)(s,"different.exe")'))
    Assert-Rejected @($resolver, $resolver.Replace('filePath:s,operation:"hash_source"', 'filePath:"different.exe",operation:"hash_source"'))
    Assert-Rejected @($resolver, $resolver.Replace('(l,"bin","node_modules")', '(r,"bin","node_modules")'))
    Assert-Rejected @($resolver, $resolver.Replace('"bin/node_repl.exe"', '"bin/repl.exe"'))
    Assert-Rejected @($resolver, $resolver.Replace('"Codex","runtimes"', '"Codex","runtimes-new"'))
    Assert-Rejected @($resolver, $resolver.Replace('"Codex","bin","rg.exe"', '"Codex","new-bin","rg.exe"'))
    Assert-Rejected @($resolver, $resolver.Replace('operation:"copy_directory"', 'operation:"copy_file"'))
    Assert-Rejected @($resolver, 'const unexpected=["OpenAI","Codex","runtimes","cua_node"]')
    Assert-Rejected @('console.log("unknown")')
    [IO.File]::Delete((Join-Path $resources 'rg.exe'))
    Assert-Rejected @($resolver)
    Write-Output 'PASS: shared resolver agreement, drift rejection, and package layout.'
}
finally {
    $rootPath = [IO.Path]::GetFullPath($fixtureParent).TrimEnd('\') + '\'
    $fixturePath = [IO.Path]::GetFullPath($fixture)
    if (-not $fixturePath.StartsWith($rootPath, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Unexpected shared contract fixture path.'
    }
    if ([IO.Directory]::Exists($fixturePath)) { [IO.Directory]::Delete($fixturePath, $true) }
}
