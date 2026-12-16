function Get-Codex1SharedResolverSignature {
    param([string]$Source, [string]$Entry)

    # Generated bundles use double quotes or backticks for these fixed literals.
    $sourceText = $Source.Replace([char]96, [char]34)
    $cliRoot = '"OpenAI","Codex","bin","codex\.exe"'
    $rgRoot = '"OpenAI","Codex","bin","rg\.exe"'
    $nodeCachePath = '"OpenAI","Codex","runtimes"'
    $candidate = $sourceText -cmatch "$cliRoot|$rgRoot|$nodeCachePath" -or
        ($sourceText.Contains('"codex-code-mode-host.exe"') -and $sourceText.Contains('"cua_node"'))
    if (-not $candidate) { return }

    $identifier = '[A-Za-z_$][\w$]*'
    $member = '\(0,' + $identifier + '\.'
    $cliPlacement = [regex]::Matches($sourceText, '(?<local>' + $identifier + ')\(\[' + $cliRoot + '\]\)')
    if ($cliPlacement.Count -ne 1) { throw "无法确认桌面共享 CLI 缓存位置。$Entry" }
    $localAppData = [regex]::Escape($cliPlacement[0].Groups['local'].Value)
    $siblingLists = [regex]::Matches($sourceText, '(?<list>' + $identifier +
        ')=\[(?<names>"codex-code-mode-host\.exe"(?:,"[a-z0-9-]+\.exe")*)\]')
    if ($siblingLists.Count -ne 1) { throw "无法识别桌面共享 CLI 文件清单。$Entry" }
    $list = [regex]::Escape($siblingLists[0].Groups['list'].Value)
    $names = @('codex.exe') + @($siblingLists[0].Groups['names'].Value.Replace('"','').Split(','))
    if (@($names | Select-Object -Unique).Count -ne $names.Count -or
        @($names | Where-Object { $_ -cnotin @('codex.exe','codex-code-mode-host.exe','codex-windows-sandbox-setup.exe','codex-command-runner.exe') }).Count) {
        throw "桌面共享 CLI 清单包含未支持的文件。$Entry"
    }

    # Match the serializer as a function, then require both generated keys to call it.
    $hashFunctionPattern = 'function (?<fn>' + $identifier + ')\((?<files>' + $identifier +
        ')\)\{let (?<hash>' + $identifier + ')=' + $member + 'createHash\)\("sha256"\);for\(let (?<file>' +
        $identifier + ') of \k<files>\)\k<hash>\.update\(\k<file>\.executableName\)' +
        '(?:[,;]\k<hash>)?\.update\("\\0"\)(?:[,;]\k<hash>)?\.update\(\k<file>\.digest\)' +
        '(?:[,;]\k<hash>)?\.update\("\\0"\);return \k<hash>\.digest\("hex"\)\}'
    $hashFunctions = [regex]::Matches($sourceText, $hashFunctionPattern)
    if ($hashFunctions.Count -ne 1) { throw "无法确认桌面共享运行文件的哈希规则。$Entry" }
    $hasher = [regex]::Escape($hashFunctions[0].Groups['fn'].Value)
    $hashBinding = ',(?<key>' + $identifier + ')=' + $hasher + '\(\k<files>\)\.slice\(0,16\)'

    # Both writers must hash the same name and relative path they use to build the cache.
    $descriptorPattern = 'function (?<fn>' + $identifier + ')\(\{destinationPath:(?<dest>' + $identifier +
        '),executableName:(?<name>' + $identifier + '),sourcePath:(?<src>' + $identifier + ')\}\)\{.{0,900}?' +
        'return\{digest:(?<digest>' + $identifier + ')\(\{destinationPath:\k<dest>,executableName:\k<name>,' +
        'filePath:\k<src>,operation:"hash_source",sourcePath:\k<src>\}\),executableName:\k<name>,' +
        'size:' + $identifier + '\.size,sourcePath:\k<src>\}\}'
    $descriptors = [regex]::Matches($sourceText, $descriptorPattern)
    if ($descriptors.Count -ne 1) { throw "无法确认桌面共享运行文件的摘要映射。$Entry" }
    $descriptor = [regex]::Escape($descriptors[0].Groups['fn'].Value)
    $digest = [regex]::Escape($descriptors[0].Groups['digest'].Value)
    $fileDigest = 'function ' + $digest + '\(\{destinationPath:' + $identifier + ',executableName:' + $identifier +
        ',operation:' + $identifier + ',sourcePath:' + $identifier + ',filePath:(?<path>' + $identifier + ')\}\)' +
        '\{.{0,350}?' + $member + 'createHash\)\("sha256"\);return ' + $identifier + '\(\k<path>,(?<block>' +
        $identifier + ')=>\{(?<fileHash>' + $identifier + ')\.update\(\k<block>\)\}\),\k<fileHash>\.digest\("hex"\)'
    $descriptorMap = '\.map\((?<name>' + $identifier + ')=>' + $descriptor +
        '\(\{destinationPath:\k<dest>,executableName:\k<name>,sourcePath:' + $member + 'join\)\(\k<srcRoot>,\k<name>\)\}\)\)'
    $cliGeneration = 'function\(\{executableName:(?<exe>' + $identifier + '),sourcePath:(?<src>' + $identifier +
        '),stableDestinationPath:(?<dest>' + $identifier + '),windowsSiblingExecutableNames:(?<siblings>' +
        $identifier + ')\}\)\{let (?<srcRoot>' + $identifier + ')=' + $member + 'dirname\)\(\k<src>\),' +
        '(?<files>' + $identifier + ')=\[\k<exe>,\.\.\.\k<siblings>\]' + $descriptorMap + $hashBinding +
        ',(?<root>' + $identifier + ')=' + $member + 'dirname\)\(\k<dest>\),(?<dir>' + $identifier + ')=' +
        $member + 'join\)\(\k<root>,\k<key>\),' + $identifier + '=' + $member + 'join\)\(\k<dir>,\k<exe>\);if\(' +
        $identifier + '\(\k<dir>,\k<files>\)\)'
    $localGeneration = 'function ' + $localAppData + '\((?<parts>' + $identifier + ')\)\{let (?<local>' + $identifier +
        ')=process\.env\.LOCALAPPDATA\?\?' + $member + 'join\)\(' + $member + 'homedir\)\(\),"AppData","Local"\);return ?' +
        $member + 'join\)\(\k<local>,\.\.\.\k<parts>\)\}'
    $nodeGeneration = '(?<runtime>' + $identifier + ')="cua_node".{0,18000}?function\(\{executableName:(?<exe>' +
        $identifier + '),runtimeRoot:(?<srcRoot>' + $identifier + ')\}\)\{let (?<dest>' + $identifier + ')=' +
        $localAppData + '\(\[' + $nodeCachePath + ',\k<runtime>\]\).{0,1200}?(?<files>' + $identifier +
        ')=\["manifest\.json","bin/node\.exe","bin/node_repl\.exe"\]' + $descriptorMap +
        $hashBinding + ',(?<dir>' + $identifier + ')=' + $member + 'join\)\(\k<dest>,\k<key>\),' +
        $identifier + '=' + $member + 'join\)\(\k<dir>,"bin",\k<exe>\);if\(' + $identifier + '\(\k<dir>,\k<files>\)&&' +
        $identifier + '\(' + $member + 'join\)\(\k<dir>,"bin","node_modules"\)\)\)'
    $ripgrep = 'executableName:"win32"===process\.platform\?"rg\.exe":"rg",windowsDestinationPath:"win32"===process\.platform\?' +
        $localAppData + '\(\[' + $rgRoot + '\]\):null'
    $copyDirectory = 'operation:"copy_directory".{0,350}readdirSync\).{0,150}\.isDirectory\(\)'
    $checks = @(
        @{ Pattern=$localGeneration; Part='本地缓存位置' }
        @{ Pattern="windowsSiblingExecutableNames:$list,windowsDestinationPath:"; Part='CLI 文件组调用' }
        @{ Pattern=$fileDigest; Part='文件摘要' }
        @{ Pattern=$cliGeneration; Part='CLI 缓存生成' }
        @{ Pattern=$ripgrep; Part='搜索组件缓存' }
        @{ Pattern=$nodeGeneration; Part='Node 缓存生成' }
        @{ Pattern=$copyDirectory; Part='Node 依赖复制' }
    )
    foreach ($check in $checks) {
        if (-not [regex]::IsMatch($sourceText, $check.Pattern)) {
            throw ('无法确认桌面共享加载规则中的{0}。{1}' -f $check.Part, $Entry)
        }
    }
    [pscustomobject]@{ CliNames=$names; Entry=$Entry }
}

function Get-Codex1SharedRuntimeContract {
    param([Parameter(Mandatory)]$Package)

    if (-not $Package.PSObject.Properties['InstallLocation'] -or
        -not [IO.Path]::IsPathRooted([string]$Package.InstallLocation)) {
        throw '缺少 Codex 安装包位置，无法检查桌面共享运行文件。'
    }
    $resources = Join-Path $Package.InstallLocation 'app\resources'
    $archive = Join-Path $resources 'app.asar'
    if (-not [IO.File]::Exists($archive) -or -not [IO.File]::Exists((Join-Path $resources 'codex.exe'))) {
        throw '当前安装包的桌面共享运行文件布局需要适配。'
    }

    $stream = [IO.File]::OpenRead($archive)
    $reader = [IO.BinaryReader]::new($stream)
    try {
        if ($stream.Length -lt 16 -or $reader.ReadUInt32() -ne 4) { throw '安装包归档格式需要适配。' }
        $headerSize = [long]$reader.ReadUInt32()
        $payloadSize = [long]$reader.ReadUInt32()
        $jsonSize = [long]$reader.ReadUInt32()
        $dataStart = 8 + $headerSize
        if ($dataStart -gt $stream.Length -or $headerSize -ne (4 + $payloadSize) -or
            $jsonSize -lt 1 -or $jsonSize -gt 64MB -or $dataStart -lt (16 + $jsonSize)) {
            throw '安装包归档索引异常。'
        }
        try {
            $header = [Text.Encoding]::UTF8.GetString($reader.ReadBytes([int]$jsonSize)) | ConvertFrom-Json -ErrorAction Stop
            $build = $header.files.'.vite'.files.build.files
        }
        catch { throw '安装包归档索引无法读取。' }
        if (-not $build) {
            throw '当前安装包的桌面代码布局需要适配。'
        }
        $contracts = @(foreach ($item in $build.PSObject.Properties) {
            if ($item.Name -cnotlike '*.js') { continue }
            $entry = $item.Value
            $offset = 0L
            $size = 0L
            if (-not ($entry.PSObject.Properties['offset'] -and $entry.PSObject.Properties['size']) -or
                -not [long]::TryParse([string]$entry.offset, [ref]$offset) -or
                -not [long]::TryParse([string]$entry.size, [ref]$size) -or
                $offset -lt 0 -or $size -lt 0 -or $size -gt 32MB -or
                $offset -gt ($stream.Length - $dataStart - $size)) {
                throw ('安装包的桌面代码条目需要适配。{0}' -f $item.Name)
            }
            $null = $stream.Seek($dataStart + $offset, [IO.SeekOrigin]::Begin)
            $source = [Text.Encoding]::UTF8.GetString($reader.ReadBytes([int]$size))
            Get-Codex1SharedResolverSignature -Source $source -Entry $item.Name
        })
    }
    finally { $reader.Dispose() }

    if (-not $contracts.Count) { throw '未识别到当前安装包的桌面共享加载规则。' }
    $cliNames = $contracts[0].CliNames
    foreach ($contract in $contracts) {
        if (($contract.CliNames -join ',') -cne ($cliNames -join ',')) {
            throw '安装包内的桌面共享文件清单不一致。'
        }
    }

    $nodeRoot = Join-Path $resources 'cua_node'
    $nodeNames = @('manifest.json','bin/node.exe','bin/node_repl.exe')
    foreach ($path in @($cliNames + 'rg.exe' | ForEach-Object { Join-Path $resources $_ }) +
        @($nodeNames | ForEach-Object { Join-Path $nodeRoot $_ })) {
        if (-not [IO.File]::Exists($path)) { throw "安装包缺少共享运行组件。$path" }
    }
    if (-not [IO.Directory]::Exists((Join-Path $nodeRoot 'bin\node_modules'))) {
        throw '安装包缺少共享 Node 运行依赖。'
    }
    [pscustomobject]@{ CliNames=$cliNames; Resources=$resources; Resolvers=@($contracts.Entry) }
}
