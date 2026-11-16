function Get-CodexPrivateFileDigest {
    param([string]$Path,[Security.Cryptography.SHA256]$Sha)
    $stream=[IO.File]::OpenRead($Path)
    try{[BitConverter]::ToString($Sha.ComputeHash($stream)).Replace('-','').ToLowerInvariant()}
    finally{$stream.Dispose()}
}

function Read-CodexNodeCacheTree {
    param([string]$Root,[object[]]$KnownFiles=@(),[object[]]$ExpectedFiles=@(),[switch]$MetadataOnly,[switch]$Retiring)
    $base=[IO.Path]::GetFullPath($Root).TrimEnd('\')
    $known=@{}
    foreach($file in $KnownFiles){$known[$file.Name]=$file}
    $expected=@{}
    foreach($file in $ExpectedFiles){$expected[$file.Name]=$file}
    $dirs=[Collections.Generic.Stack[IO.DirectoryInfo]]::new()
    $dirs.Push([IO.DirectoryInfo]::new($base))
    $files=[Collections.Generic.List[object]]::new()
    $state=[Collections.Generic.List[string]]::new()
    $sha=[Security.Cryptography.SHA256]::Create()
    try{
        while($dirs.Count){
            $directory=$dirs.Pop()
            if($directory.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Node 备用目录包含链接。'}
            $prefix=$directory.FullName.Substring($base.Length).TrimStart('\').Replace('\','/')
            $state.Add(('D:{0}:{1}:{2}' -f $prefix,$directory.CreationTimeUtc.Ticks,$directory.LastWriteTimeUtc.Ticks))
            $empty=$true
            foreach($entry in $directory.EnumerateFileSystemInfos()){
                $empty=$false
                if($entry.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Node 备用文件包含链接。'}
                if($entry -is [IO.DirectoryInfo]){$dirs.Push($entry);continue}
                $name=$entry.FullName.Substring($base.Length+1).Replace('\','/')
                if($expected.Count -and (-not $expected.ContainsKey($name) -or $expected[$name].Length -ne $entry.Length)){return}
                $state.Add(('F:{0}:{1}:{2}:{3}' -f $name,$entry.Length,$entry.CreationTimeUtc.Ticks,$entry.LastWriteTimeUtc.Ticks))
                if($MetadataOnly){continue}
                $digest=if($known.ContainsKey($name) -and $known[$name].Length -eq $entry.Length){
                    $known[$name].Digest
                }else{Get-CodexPrivateFileDigest -Path $entry.FullName -Sha $sha}
                if($expected.Count -and $digest -cne $expected[$name].Digest){return}
                $files.Add([pscustomobject]@{Name=$name;Source=$entry.FullName;Length=$entry.Length;Digest=$digest})
            }
            if($Retiring -and $empty){throw 'Node 备用组含无法核实的空目录。'}
        }
        if($expected.Count -and $files.Count -ne $expected.Count){return}
        $state.Sort([StringComparer]::Ordinal)
        $treeHash=''
        if(-not $MetadataOnly){
            $records=[Collections.Generic.List[string]]::new()
            foreach($file in $files){$records.Add(('{0}:{1}:{2}' -f $file.Name,$file.Length,$file.Digest))}
            $records.Sort([StringComparer]::Ordinal)
            $treeHash=[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($records -join "`n")))).Replace('-','').ToLowerInvariant()
        }
        [pscustomobject]@{Files=$files.ToArray();Stamp=($state -join "`n");Hash=$treeHash}
    }finally{$sha.Dispose()}
}

function Write-CodexNodeCacheInventory {
    param([string]$Directory,[string]$Key,[string]$TreeHash)
    $path=Join-Path $Directory ($Key+'.node-cache.json')
    Assert-Codex1RepairPath $path
    $text=[ordered]@{schema_version=1;runtime_key=$Key;tree_sha256=$TreeHash}|ConvertTo-Json -Compress
    if([IO.File]::Exists($path) -and [IO.File]::ReadAllText($path) -ceq $text){return}
    $pending=$path+'.'+[Guid]::NewGuid().ToString('N')+'.tmp'
    try{
        [IO.File]::WriteAllText($pending,$text,[Text.UTF8Encoding]::new($false))
        if([IO.File]::Exists($path)){[IO.File]::Replace($pending,$path,[NullString]::Value)}
        else{[IO.File]::Move($pending,$path)}
    }finally{if([IO.File]::Exists($pending)){[IO.File]::Delete($pending)}}
}
