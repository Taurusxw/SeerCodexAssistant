# Private repair copies use the desktop's content keys and the instance's repair lock.
. (Join-Path $PSScriptRoot 'node-cache.ps1')
function Repair-CodexDesktopRuntimeCache {
    param(
        [string]$SourceDirectory, [string]$DestinationRoot,
        [ValidateSet('Cli','Node','Ripgrep')][string]$RuntimeKind='Cli',
        [string[]]$CliNames=@('codex.exe','codex-code-mode-host.exe','codex-windows-sandbox-setup.exe','codex-command-runner.exe'),
        [switch]$IncludeNode, [switch]$IncludeRipgrep,
        [string]$ResourceDirectory=$SourceDirectory
    )
    Assert-Codex1RepairPath $DestinationRoot
    $entryPoint=$CliNames[0]
    $names=$CliNames
    if($RuntimeKind -eq 'Node'){
        $names=@('manifest.json','bin/node.exe','bin/node_repl.exe')
        $entryPoint='bin\node.exe'
    }elseif($RuntimeKind -eq 'Ripgrep'){
        $names=@('rg.exe')
        $entryPoint='rg.exe'
    }
    $manifest=Get-CodexDesktopRuntimeManifest -SourceDirectory $SourceDirectory -Names $names
    if($RuntimeKind -eq 'Node'){
        $nodeTree=Read-CodexNodeCacheTree -Root $SourceDirectory -KnownFiles $manifest.Files
        $manifest.Files=@($nodeTree.Files|Sort-Object {$_.Name -eq 'manifest.json'})
    }
    $destination=Join-Path $DestinationRoot $manifest.Hash
    Assert-Codex1RepairPath $destination
    $result=[pscustomobject]@{Path=(Join-Path $destination $entryPoint);Hash=$manifest.Hash;RepairedFiles=0;NodeRuntime=$null;RipgrepRuntime=$null}
    if($RuntimeKind -eq 'Node' -and [IO.Directory]::Exists($destination)){
        $existingTree=try{Read-CodexNodeCacheTree -Root $destination -ExpectedFiles $nodeTree.Files}catch{$null}
        if($existingTree -and $existingTree.Hash -ceq $nodeTree.Hash){
            Write-CodexNodeCacheInventory -Directory $DestinationRoot -Key $manifest.Hash -TreeHash $nodeTree.Hash
            return $result
        }
    }
    $directories=@{}
    $repaired=0
    foreach($file in $manifest.Files){
        $target=Join-Path $destination $file.Name
        $parent=[IO.Path]::GetDirectoryName($target)
        if(-not $directories.ContainsKey($parent)){
            Assert-Codex1RepairPath $parent
            $directories[$parent]=$true
        }
        $existing=Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
        if($existing -and ($existing.PSIsContainer -or ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint))){
            throw "运行文件的目标路径不可用。$target"
        }
        if($existing -and $existing.Length -eq $file.Length -and
            (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -eq $file.Digest){continue}
        $temporary=$target+'.'+[Guid]::NewGuid().ToString('N')+'.tmp'
        [void][IO.Directory]::CreateDirectory($parent)
        try{
            Copy-Item -LiteralPath $file.Source -Destination $temporary -ErrorAction Stop
            if(-not (Test-CodexDesktopRuntimeFile -Path $temporary -Descriptor $file)){throw "运行文件副本未通过校验。$($file.Name)"}
            Assert-Codex1RepairPath $target
            if($existing){
                $current=Get-Item -LiteralPath $target -Force -ErrorAction Stop
                if($current.Length -ne $existing.Length -or $current.LastWriteTimeUtc -ne $existing.LastWriteTimeUtc -or
                    $current.CreationTimeUtc -ne $existing.CreationTimeUtc){throw "运行文件在修复期间发生变化。$($file.Name)"}
                $backup=Join-Path $script:RepairRunRoot ([Guid]::NewGuid().ToString('N')+'-'+[IO.Path]::GetFileName($target))
                Assert-Codex1RepairPath $backup
                [IO.File]::Replace($temporary,$target,$backup)
                [void]$script:RepairBackups.Add([pscustomobject]@{Original=$target;Backup=$backup})
            }else{[IO.File]::Move($temporary,$target)}
            $repaired++
        }finally{
            if([IO.File]::Exists($temporary)){[IO.File]::Delete($temporary)}
        }
    }
    if($RuntimeKind -eq 'Node'){
        $verified=Read-CodexNodeCacheTree -Root $destination -ExpectedFiles $nodeTree.Files
        if(-not $verified){
            $expected=@{}
            foreach($file in $nodeTree.Files){$expected[$file.Name]=$file}
            $actual=Read-CodexNodeCacheTree -Root $destination
            foreach($file in $actual.Files){
                if($expected.ContainsKey($file.Name)){continue}
                Assert-Codex1RepairPath $file.Source
                $backup=Join-Path $script:RepairRunRoot ([Guid]::NewGuid().ToString('N')+'-'+[IO.Path]::GetFileName($file.Source))
                Assert-Codex1RepairPath $backup
                if(-not (Test-CodexDesktopRuntimeFile -Path $file.Source -Descriptor $file)){throw 'Node 备用文件在备份前发生变化。'}
                [IO.File]::Move($file.Source,$backup)
                [void]$script:RepairBackups.Add([pscustomobject]@{Original=$file.Source;Backup=$backup})
                $repaired++
            }
            $verified=Read-CodexNodeCacheTree -Root $destination -ExpectedFiles $nodeTree.Files
        }
        if(-not $verified -or $verified.Hash -cne $nodeTree.Hash){throw 'Node 备用目录未通过完整校验。'}
        Write-CodexNodeCacheInventory -Directory $DestinationRoot -Key $manifest.Hash -TreeHash $verified.Hash
    }
    if($RuntimeKind -eq 'Cli'){
        if($IncludeRipgrep){
            $result.RipgrepRuntime=Repair-CodexDesktopRuntimeCache -RuntimeKind Ripgrep -SourceDirectory $ResourceDirectory -DestinationRoot $DestinationRoot
        }
        if($IncludeNode){
            $result.NodeRuntime=Repair-CodexDesktopRuntimeCache -RuntimeKind Node -SourceDirectory (Join-Path $ResourceDirectory 'cua_node') -DestinationRoot (Join-Path (Split-Path -Parent $DestinationRoot) 'runtimes\cua_node')
        }
    }
    $result.RepairedFiles=$repaired
    $result
}

function Get-CodexPrivateRuntimeKey {
    param([IO.DirectoryInfo]$Directory)
    if($Directory.Attributes -band [IO.FileAttributes]::ReparsePoint){return}
    if($Directory.Name -match '^[0-9a-f]{16}$'){return $Directory.Name}
    if($Directory.Name -match '^\.retired-([0-9a-f]{16})-[0-9a-f]{32}$'){return $Matches[1]}
}

function Get-CodexPrivateRuntimeGroup {
    param([IO.DirectoryInfo]$Directory)
    $key=Get-CodexPrivateRuntimeKey $Directory
    if(-not $key){return}
    $entries=@(Get-ChildItem -LiteralPath $Directory.FullName -Force -ErrorAction Stop | Sort-Object Name)
    if(@($entries|Where-Object {$_.PSIsContainer -or ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)}).Count){return}
    $kind='Cli'
    $cli=@($entries.Name|Where-Object {$_ -in @('codex.exe','codex')})
    if($entries.Count -eq 1 -and $entries[0].Name -ieq 'rg.exe'){
        $kind='Ripgrep';$names=@('rg.exe')
    }elseif($cli.Count -eq 1){
        $names=@($cli[0])+@('codex-code-mode-host.exe','codex-windows-sandbox-setup.exe','codex-command-runner.exe'|
            Where-Object {$_ -in $entries.Name})
    }else{return}
    if($names.Count -ne $entries.Count){return}
    $written=$Directory.LastWriteTimeUtc
    $details=@(foreach($file in $entries){
        if($file.LastWriteTimeUtc -gt $written){$written=$file.LastWriteTimeUtc}
        '{0}:{1}:{2}:{3}' -f $file.Name,$file.Length,$file.CreationTimeUtc.Ticks,$file.LastWriteTimeUtc.Ticks
    })
    [pscustomobject]@{
        Path=$Directory.FullName;Key=$key;Retired=($Directory.Name -ine $key);Kind=$kind;Names=$names;Written=$written
        Stamp=($Directory.CreationTimeUtc.Ticks.ToString()+':'+$Directory.LastWriteTimeUtc.Ticks+':'+($details -join '|'))
    }
}

function Get-CodexPrivateRuntimeReferences {
    param([string]$ProfileDir)
    $values=@(foreach($profile in @($ProfileDir,(Join-Path $env:USERPROFILE '.codex'),(Join-Path $env:USERPROFILE '.codex1'))|Select-Object -Unique){
        foreach($name in 'config.toml','.env','codex1-runtime.json'){
            $path=Join-Path $profile $name
            if([IO.File]::Exists($path)){[IO.File]::ReadAllText($path)}
        }
    })
    $values+=@(foreach($scope in 'User','Machine'){[Environment]::GetEnvironmentVariables($scope).Values})
    $values+=@(foreach($process in Get-Codex1ProcessSnapshot){$process.ExecutablePath;$process.CommandLine})
    $values -join "`n"
}

function Clear-CodexPrivateRuntimeCache {
    param([string]$ProfileDir,$Runtime,$Package)
    if(-not $Runtime){return}
    $root=Join-Path $ProfileDir 'assistant-instance\repair-runtime\bin'
    Assert-Codex1RepairPath $root
    $incompleteRetired=0
    $groups=@(foreach($entry in Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction Stop){
        $group=Get-CodexPrivateRuntimeGroup $entry
        if($group){$group}
        elseif($entry.Name -like '.retired-*'){$incompleteRetired++}
    })
    $current=@{Cli=[IO.Path]::GetDirectoryName($Runtime.Path)}
    if($Runtime.RipgrepRuntime){$current.Ripgrep=[IO.Path]::GetDirectoryName($Runtime.RipgrepRuntime.Path)}
    $nodeRoot=Join-Path $ProfileDir 'assistant-instance\repair-runtime\runtimes\cua_node'
    if($Runtime.NodeRuntime){
        Assert-Codex1RepairPath $nodeRoot
        $current.Node=[IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($Runtime.NodeRuntime.Path))
        $groups+=@(foreach($entry in Get-ChildItem -LiteralPath $nodeRoot -Directory -Force -ErrorAction Stop){
            $key=Get-CodexPrivateRuntimeKey $entry
            if(-not $key){
                if($entry.Name -like '.retired-*'){$incompleteRetired++}
                continue
            }
            [pscustomobject]@{
                Path=$entry.FullName;Key=$key;Retired=($entry.Name -ine $key);Kind='Node';Written=$entry.LastWriteTimeUtc
                InventoryPath=(Join-Path $nodeRoot ($key+'.node-cache.json'))
                Names=@('bin\node.exe','bin\node_repl.exe');Stamp=''
            }
        })
    }
    $cutoff=[DateTime]::UtcNow.AddDays(-1)
    $candidates=@(foreach($kind in $current.Keys){
        $sameKind=@($groups|Where-Object Kind -eq $kind)
        if(-not @($sameKind|Where-Object Path -ieq $current[$kind]).Count){continue}
        $sameKind | Where-Object {-not $_.Retired -and $_.Path -ine $current[$kind]} |
            Sort-Object Written -Descending | Select-Object -Skip 1 | Where-Object Written -le $cutoff
        $sameKind | Where-Object {$_.Retired -and $_.Written -le $cutoff}
    })
    if(-not $candidates.Count -and -not $incompleteRetired){return}
    $references=if($candidates.Count){Get-CodexPrivateRuntimeReferences $ProfileDir}else{''}
    $referenced=0;$deferred=$incompleteRetired;$removed=0;$untracked=0
    $verified=@(foreach($group in $candidates){
        if($references.IndexOf($group.Key,[StringComparison]::OrdinalIgnoreCase) -ge 0){$referenced++;continue}
        try{
            Assert-Codex1RepairPath $group.Path
            if($group.Kind -eq 'Node'){
                Assert-Codex1RepairPath $group.InventoryPath
                if(-not [IO.File]::Exists($group.InventoryPath)){$untracked++;continue}
                $inventory=Get-Content -LiteralPath $group.InventoryPath -Encoding UTF8 -Raw|ConvertFrom-Json
                if($inventory.schema_version -ne 1 -or $inventory.runtime_key -cne $group.Key -or $inventory.tree_sha256 -notmatch '^[a-f0-9]{64}$'){$deferred++;continue}
                $tree=Read-CodexNodeCacheTree -Root $group.Path -Retiring
                if($tree.Hash -cne $inventory.tree_sha256){$deferred++;continue}
                $group.Stamp=$tree.Stamp
            }else{
                $manifest=Get-CodexDesktopRuntimeManifest -SourceDirectory $group.Path -Names $group.Names
                if($manifest.Hash -ine $group.Key){$deferred++;continue}
            }
            $group
        }catch{$deferred++}
    })
    if($verified.Count){
        $state=Get-Codex1RepairLifecycleStatus -ProfileDir $ProfileDir
        if($state.WriteBlocked){
            Add-RepairResult '官方备用缓存' skipped $state.WriteBlockedReason
            return
        }
        if($state.Running -or
            ($Package.PackageFullName -and (Get-CodexDesktopPackage).PackageFullName -cne $Package.PackageFullName)){
            Add-RepairResult '官方备用缓存' skipped '检测到实例启动或 Codex 安装包切换，已保留备用缓存。'
            return
        }
        $references=Get-CodexPrivateRuntimeReferences $ProfileDir
        foreach($group in $verified){
            try{
                if($references.IndexOf($group.Key,[StringComparison]::OrdinalIgnoreCase) -ge 0){$referenced++;continue}
                Assert-Codex1RepairPath $group.Path
                $owner=if($group.Kind -eq 'Node'){$nodeRoot}else{$root}
                if([IO.Path]::GetDirectoryName($group.Path) -ine $owner){throw '备用缓存超出本实例目录。'}
                $latest=if($group.Kind -eq 'Node'){Read-CodexNodeCacheTree -Root $group.Path -MetadataOnly -Retiring}
                    else{Get-CodexPrivateRuntimeGroup (Get-Item -LiteralPath $group.Path -Force -ErrorAction Stop)}
                if(-not $latest -or $latest.Stamp -cne $group.Stamp){$deferred++;continue}
                $handles=[Collections.Generic.List[IO.FileStream]]::new()
                try{
                    foreach($name in $group.Names){
                        $path=Join-Path $group.Path $name
                        Assert-Codex1RepairPath $path
                        $handles.Add([IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::None))
                    }
                }finally{foreach($handle in $handles){$handle.Dispose()}}
                # Detach the verified group before deletion so partial removal never leaves a cache with a valid key.
                $retired=$group.Path
                if(-not $group.Retired){
                    $retired=Join-Path $owner ('.retired-'+$group.Key+'-'+[Guid]::NewGuid().ToString('N'))
                    Assert-Codex1RepairPath $retired
                    [IO.Directory]::Move($group.Path,$retired)
                }
                try{
                    Assert-Codex1RepairPath $retired
                    $moved=if($group.Kind -eq 'Node'){Read-CodexNodeCacheTree -Root $retired -MetadataOnly -Retiring}
                        else{Get-CodexPrivateRuntimeGroup (Get-Item -LiteralPath $retired -Force -ErrorAction Stop)}
                    if(-not $moved -or $moved.Stamp -cne $group.Stamp){throw '备用目录在清理前发生变化。'}
                }catch{
                    Assert-Codex1RepairPath $retired
                    if(-not $group.Retired -and -not [IO.Directory]::Exists($group.Path)){[IO.Directory]::Move($retired,$group.Path)}
                    throw
                }
                if($group.Kind -eq 'Node'){
                    [IO.Directory]::Delete($retired,$true)
                    if(-not [IO.Directory]::Exists((Join-Path $owner $group.Key)) -and
                        -not [IO.Directory]::GetDirectories($owner,('.retired-'+$group.Key+'-*')).Length){
                        Assert-Codex1RepairPath $group.InventoryPath
                        [IO.File]::Delete($group.InventoryPath)
                    }
                }else{
                    foreach($name in $group.Names){
                        $path=Join-Path $retired $name
                        Assert-Codex1RepairPath $path
                        [IO.File]::Delete($path)
                    }
                    [IO.Directory]::Delete($retired)
                }
                $removed++
            }catch{$deferred++}
        }
    }
    $state=if($deferred){'attention'}elseif($removed){'fixed'}else{'ok'}
    $message="已清理 $removed 组旧备用文件，保留 $referenced 组仍被引用的文件。"
    if($untracked){$message+="另有 $untracked 组旧 Node 备用文件缺少完整校验记录，已保留。"}
    if($deferred){$message+="另有 $deferred 组因占用或无法核实而保留。"}
    Add-RepairResult '官方备用缓存' $state $message
}
