function Add-RepairResult {
    param([string]$Name, [ValidateSet('ok','fixed','attention','failed')][string]$State, [string]$Message)
    $labels = @{ ok = '正常'; fixed = '已修复'; attention = '待处理'; failed = '失败' }
    [void]$script:RepairResults.Add([pscustomobject]@{ Name = $Name; State = $State; Message = $Message })
    Write-Host ('[{0}] {1}：{2}' -f $labels[$State], $Name, $Message)
}

function Backup-RepairFile {
    param([string]$Path)
    $name = '{0}-{1}' -f [Guid]::NewGuid().ToString('N').Substring(0,8), [IO.Path]::GetFileName($Path)
    $destination = Join-Path $script:RepairRunRoot $name
    Copy-Item -LiteralPath $Path -Destination $destination -ErrorAction Stop
    [void]$script:RepairBackups.Add([pscustomobject]@{ Original = $Path; Backup = $destination })
    return $destination
}

function Write-RepairText {
    param([string]$Path, [string]$Text, [string]$ExpectedText)
    if ([IO.File]::ReadAllText($Path) -cne $ExpectedText) { throw '文件正在被其他程序修改，本次保留原文件。' }
    $backup = Backup-RepairFile $Path
    $temporary = $Path + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temporary, $Text, (New-Object Text.UTF8Encoding($false)))
        if ([IO.File]::ReadAllText($Path) -cne $ExpectedText) { throw '文件已变化，本次保留原文件。' }
        [IO.File]::Replace($temporary, $Path, [NullString]::Value)
    }
    finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}

function Get-RunningCodexDesktop {
    @(Get-CimInstance Win32_Process -Filter "Name='ChatGPT.exe' OR Name='Codex.exe'" -ErrorAction Stop |
        Where-Object { $_.Name -eq 'codex.exe' -or $_.ExecutablePath -match '(?i)[\\/]OpenAI\.Codex_[^\\/]+[\\/]' })
}

function Get-CodexResolverContract {
    param([string]$Resources)
    $archive = Join-Path $Resources 'app.asar'
    $stream = [IO.File]::OpenRead($archive)
    $reader = New-Object IO.BinaryReader($stream)
    try {
        if ($reader.ReadUInt32() -ne 4) { throw '安装包归档格式已变化，需要适配。' }
        $headerSize = $reader.ReadUInt32()
        $null = $reader.ReadUInt32()
        $jsonSize = $reader.ReadUInt32()
        if ($jsonSize -gt 67108864 -or $jsonSize -gt $stream.Length) { throw '安装包归档索引异常。' }
        $header = [Text.Encoding]::UTF8.GetString($reader.ReadBytes($jsonSize)) | ConvertFrom-Json
        $build = $header.files.'.vite'.files.build.files
        $entries = @($build.PSObject.Properties | Where-Object { $_.Name -match '\.js$' -and $_.Value.PSObject.Properties['offset'] })
        $resolvers = New-Object 'System.Collections.Generic.List[object]'
        foreach ($item in $entries) {
            $entry = $item.Value
            $null = $stream.Seek(8 + $headerSize + [long]$entry.offset, [IO.SeekOrigin]::Begin)
            $source = [Text.Encoding]::UTF8.GetString($reader.ReadBytes([int]$entry.size))
            # Bundlers change chunk names and use either double quotes or backticks.
            $siblings = [regex]::Match($source, '=\[(?<names>["`]codex-code-mode-host\.exe["`](?:,["`][^"`]+\.exe["`])*)\]')
            if (-not $siblings.Success) { continue }
            $hashRule = [regex]::IsMatch($source, '\.update\(\w+\.executableName\).*?\.update\(["`]\\0["`]\).*?\.update\(\w+\.digest\).*?\.update\(["`]\\0["`]\)')
            if (-not $hashRule -or -not $source.Contains('.slice(0,16)')) {
                throw '当前版本的运行时哈希规则已变化，需要适配；已保留现有运行文件。'
            }
            $names = @('codex.exe') + @([regex]::Matches($siblings.Groups['names'].Value, '["`](?<name>[^"`]+\.exe)["`]') | ForEach-Object { $_.Groups['name'].Value })
            if (@($names | Where-Object { $_ -match '[\\/]|\.\.' }).Count -gt 0) { throw '运行文件清单包含异常路径。' }
            [void]$resolvers.Add([pscustomobject]@{ CliNames = $names; Resolver = $item.Name })
        }
        if ($resolvers.Count -ne 1) { throw '未能唯一识别当前版本的运行时加载规则，需要适配。' }
        return $resolvers[0]
    }
    finally { $reader.Dispose(); $stream.Dispose() }
}

function Repair-NodeReplPaths {
    param([string]$ConfigRoot, $Runtime, [bool]$AllowWrite)
    $path = Join-Path $ConfigRoot 'config.toml'
    if (-not [IO.File]::Exists($path)) { Add-RepairResult '用户配置' attention '未找到 config.toml，保留现有账号和数据。'; return }
    $text = [IO.File]::ReadAllText($path)
    if ([string]::IsNullOrWhiteSpace($text)) { Add-RepairResult '用户配置' attention '配置文件为空，可从此前备份恢复；本工具不自动选择旧配置。'; return }
    if ($null -eq $Runtime -or $null -eq $Runtime.NodeRuntime) { Add-RepairResult '用户配置' ok '现有配置已保留。'; return }
    $nodeRoot = Split-Path -Parent (Split-Path -Parent $Runtime.NodeRuntime.Path)
    $pattern = '(?ms)^\[mcp_servers\.node_repl(?:\.env)?\][^\r\n]*\r?\n.*?(?=^\[|\z)'
    $replacement = $text
    foreach ($match in [regex]::Matches($text, $pattern)) {
        $block = $match.Value
        foreach ($escaped in @($false, $true)) {
            $plain = if ($escaped) { $block.Replace('\\', '\') } else { $block }
            $roots = [regex]::Matches($plain, '(?i)[A-Z]:\\[^"''\r\n;]*?\\OpenAI\\Codex\\runtimes\\cua_node\\[0-9a-f]{16}')
            foreach ($root in $roots) {
                $old = $root.Value
                if ($old -cne $nodeRoot) {
                    if ($escaped) { $block = $block.Replace($old.Replace('\','\\'), $nodeRoot.Replace('\','\\')) }
                    else { $block = $block.Replace($old, $nodeRoot) }
                }
            }
        }
        $cliPattern = '(?m)^(CODEX_CLI_PATH\s*=\s*)(?<value>"[^"\r\n]*"|''[^''\r\n]*'')'
        $cli = [regex]::Match($block, $cliPattern)
        if ($cli.Success) {
            $raw = $cli.Groups['value'].Value
            $oldPath = if ($raw.StartsWith('"')) { $raw | ConvertFrom-Json } else { $raw.Substring(1,$raw.Length-2) }
            if ($oldPath -match '(?i)\\OpenAI\\Codex\\bin\\[0-9a-f]{16}\\codex\.exe$') {
                $value = if ($raw.StartsWith('"')) { '"' + $Runtime.Path.Replace('\','\\') + '"' } else { "'" + $Runtime.Path + "'" }
                $block = $block.Replace($cli.Value, $cli.Groups[1].Value + $value)
            }
        }
        $replacement = $replacement.Replace($match.Value, $block)
    }
    if ($replacement -ceq $text) { Add-RepairResult '用户配置' ok '运行路径与当前版本一致，记忆和其他设置保持原样。'; return }
    if (-not $AllowWrite) { Add-RepairResult '用户配置' attention '检测到旧版运行路径；请关闭 Codex 后再次运行本工具。'; return }
    Write-RepairText -Path $path -Text $replacement -ExpectedText $text
    Add-RepairResult '用户配置' fixed '已更新 Node/CUA 运行路径；原配置已备份，记忆和其他设置保持原样。'
}

function Test-CodexConnection {
    $settings = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    $target = [Uri]'https://chatgpt.com/'
    $proxy = [Net.WebRequest]::GetSystemWebProxy()
    $route = $proxy.GetProxy($target)
    if ($route -ne $target) {
        $client = New-Object Net.Sockets.TcpClient
        try {
            $pending = $client.BeginConnect($route.Host, $route.Port, $null, $null)
            if (-not $pending.AsyncWaitHandle.WaitOne(1500)) { throw '连接代理端口超时' }
            $client.EndConnect($pending)
        }
        catch { Add-RepairResult '网络入口' attention ('系统代理无法连接：{0}:{1}。请启动代理软件或修正系统代理。' -f $route.Host,$route.Port); return }
        finally { $client.Close() }
    }
    $request = [Net.HttpWebRequest]::Create($target)
    $request.Method = 'HEAD'; $request.Timeout = 8000; $request.ReadWriteTimeout = 8000
    $request.Proxy = $proxy
    $response = $null
    try { $response = $request.GetResponse() }
    catch [Net.WebException] {
        if ($null -ne $_.Exception.Response) { $response = $_.Exception.Response }
        else { Add-RepairResult '网络入口' attention ('站点连接失败：{0}。运行文件修复完成后仍需恢复网络连接。' -f $_.Exception.Status); return }
    }
    try { Add-RepairResult '网络入口' ok ('站点入口可达（HTTP {0}）；账号登录和会话长连接需在 Codex 中确认。' -f [int]$response.StatusCode) }
    finally { if ($null -ne $response) { $response.Close() } }
}
