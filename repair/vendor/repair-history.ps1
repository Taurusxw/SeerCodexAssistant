if (-not ('CodexRepair.RolloutBytes' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Collections.Generic;
namespace CodexRepair {
    public static class RolloutBytes {
        static readonly Regex Ordinal = new Regex(@"^\s*\{\s*(?:""timestamp""\s*:\s*""[^""]*""\s*,\s*)?""ordinal""\s*:\s*(\d+)", RegexOptions.Compiled);
        public static byte[] Header(string path) {
            using (var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) using (var output = new MemoryStream()) {
                var buffer = new byte[8192]; int count;
                while ((count = file.Read(buffer, 0, buffer.Length)) > 0) {
                    int end = Array.IndexOf(buffer, (byte)10, 0, count);
                    output.Write(buffer, 0, end >= 0 ? end + 1 : count);
                    if (end >= 0) return output.ToArray();
                    if (output.Length > 16777216) throw new IOException("Session metadata exceeds the supported size.");
                }
                return output.ToArray();
            }
        }
        public static Dictionary<long,long> Boundaries(string path, long[] exclusiveOrdinals) {
            var wanted = new HashSet<long>(exclusiveOrdinals);
            var found = new Dictionary<long,long>();
            var duplicate = new HashSet<long>();
            using (var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                var buffer = new byte[65536]; var prefix = new byte[2048];
                long position = 0; long snapshotLength = file.Length; int prefixLength = 0; bool nonempty = false; int count;
                Action finish = delegate {
                    var match = Ordinal.Match(Encoding.UTF8.GetString(prefix, 0, prefixLength).TrimStart('\uFEFF'));
                    long ordinal;
                    if (match.Success && long.TryParse(match.Groups[1].Value, out ordinal) && wanted.Contains(ordinal + 1)) {
                        if (found.ContainsKey(ordinal + 1)) duplicate.Add(ordinal + 1);
                        else found[ordinal + 1] = position;
                    }
                    prefixLength = 0; nonempty = false;
                };
                while (position < snapshotLength && (count = file.Read(buffer, 0, (int)Math.Min(buffer.Length, snapshotLength - position))) > 0) {
                    for (int i = 0; i < count; i++) {
                        byte value = buffer[i]; position++;
                        if (prefixLength < prefix.Length) prefix[prefixLength++] = value;
                        nonempty = true;
                        if (value == 10) finish();
                    }
                }
                if (nonempty) finish();
            }
            foreach (var ordinal in duplicate) found.Remove(ordinal);
            return found;
        }
        public static void ReplaceHeader(string path, byte[] before, byte[] after) {
            if (before.Length != after.Length) throw new IOException("The metadata byte length must remain unchanged.");
            using (var file = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None)) {
                var actual = new byte[before.Length]; int read = 0;
                while (read < actual.Length) { int n = file.Read(actual, read, actual.Length - read); if (n == 0) break; read += n; }
                if (read != before.Length) throw new IOException("The rollout changed before repair.");
                for (int i = 0; i < before.Length; i++) if (before[i] != actual[i]) throw new IOException("The rollout changed before repair.");
                file.Position = 0; file.Write(after, 0, after.Length); file.Flush(true);
            }
        }
        public static bool IsBoundary(string path, long offset, long nextOrdinal) {
            using (var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                if (offset <= 0 || offset > file.Length) return offset == 0 && nextOrdinal == 0;
                file.Position = offset - 1;
                if (file.ReadByte() != 10) return false;
                long cursor = offset - 1, start = 0;
                var buffer = new byte[65536]; bool found = false;
                while (cursor > 0 && !found) {
                    int count = (int)Math.Min(cursor, buffer.Length);
                    long begin = cursor - count; file.Position = begin;
                    int n = file.Read(buffer, 0, count);
                    for (int i = n - 1; i >= 0; i--) if (buffer[i] == 10) { start = begin + i + 1; found = true; break; }
                    cursor = begin;
                }
                file.Position = start;
                int length = (int)Math.Min(2048, offset - start);
                var prefix = new byte[length]; file.Read(prefix, 0, length);
                string text = Encoding.UTF8.GetString(prefix).TrimStart('\uFEFF');
                var match = Ordinal.Match(text);
                long ordinal;
                if (!match.Success || !long.TryParse(match.Groups[1].Value, out ordinal)) return false;
                if (ordinal + 1 == nextOrdinal) return true;
                // Native projection consumes trailing settings notifications without
                // advancing its materialized-history ordinal.
                return offset == file.Length && ordinal == nextOrdinal && Regex.IsMatch(text, @"""payload""\s*:\s*\{\s*""type""\s*:\s*""thread_settings_applied""");
            }
        }
    }
}
'@
}

function Get-LineageMetadata {
    param([string]$Path)
    $bytes = [CodexRepair.RolloutBytes]::Header($Path)
    $line = [Text.Encoding]::UTF8.GetString($bytes)
    $meta = $line.TrimStart([char]0xfeff).TrimEnd("`r","`n") | ConvertFrom-Json
    if ($meta.type -ne 'session_meta') { throw '会话文件缺少首行 session_meta。' }
    $payload = $meta.payload
    $id = if ($payload.PSObject.Properties['id']) { [string]$payload.id } else { [string]$payload.session_id }
    $base = if ($payload.PSObject.Properties['history_base']) { $payload.history_base } else { $null }
    [pscustomobject]@{ Path = $Path; Id = $id; Bytes = $bytes; Line = $line; Meta = $meta; Base = $base }
}

function Test-EquivalentMetadata {
    param($Left,$Right)
    if ($null -eq $Left -or $null -eq $Right) { return $null -eq $Left -and $null -eq $Right }
    if ($Left -is [pscustomobject]) {
        if ($Right -isnot [pscustomobject]) { return $false }
        $names = @($Left.PSObject.Properties.Name)
        if ($names.Count -ne @($Right.PSObject.Properties.Name).Count) { return $false }
        foreach ($name in $names) {
            if (-not $Right.PSObject.Properties[$name] -or -not (Test-EquivalentMetadata $Left.$name $Right.$name)) { return $false }
        }
        return $true
    }
    if ($Left -is [array]) {
        if ($Right -isnot [array] -or $Left.Count -ne $Right.Count) { return $false }
        for ($i=0;$i -lt $Left.Count;$i++) { if (-not (Test-EquivalentMetadata $Left[$i] $Right[$i])) { return $false } }
        return $true
    }
    return $Left.GetType() -eq $Right.GetType() -and $Left -ceq $Right
}

function Get-ProviderSyncDeltas {
    param([string]$ConfigRoot, [hashtable]$Sessions)
    $deltas = @{}
    $root = Join-Path $ConfigRoot 'backups_state\provider-sync'
    if (-not [IO.Directory]::Exists($root)) { return $deltas }
    foreach ($directory in @(Get-ChildItem -LiteralPath $root -Directory)) {
        $metadataPath = Join-Path $directory.FullName 'metadata.json'
        $backupPath = Join-Path $directory.FullName 'session-meta-backup.json'
        if (-not [IO.File]::Exists($metadataPath) -or -not [IO.File]::Exists($backupPath)) { continue }
        $metadata = [IO.File]::ReadAllText($metadataPath) | ConvertFrom-Json
        if ($metadata.namespace -ne 'provider-sync' -or $metadata.managedBy -ne 'Codex++ provider sync') { continue }
        $entries = [IO.File]::ReadAllText($backupPath) | ConvertFrom-Json
        foreach ($entry in $entries) {
            foreach ($line in @($entry.originalSessionMetaLines)) {
                $old = $line | ConvertFrom-Json
                $id = [string]$old.payload.id
                if (-not $Sessions.ContainsKey($id)) { continue }
                $current = $Sessions[$id]
                $oldPath = [IO.Path]::GetFullPath($entry.path)
                $newPath = [IO.Path]::GetFullPath($current.Path)
                if ($oldPath.StartsWith('\\?\')) { $oldPath = $oldPath.Substring(4) }
                if ($newPath.StartsWith('\\?\')) { $newPath = $newPath.Substring(4) }
                if (-not [string]::Equals($oldPath,$newPath,[StringComparison]::OrdinalIgnoreCase)) {
                    # Archiving moves a rollout without changing its metadata or contents.
                    $homePath = [IO.Path]::GetFullPath($ConfigRoot).TrimEnd('\') + '\'
                    $sessionPath = $homePath + 'sessions\'
                    $archivePath = $homePath + 'archived_sessions\'
                    $knownMove = $oldPath.StartsWith($sessionPath,[StringComparison]::OrdinalIgnoreCase) -and $newPath.StartsWith($archivePath,[StringComparison]::OrdinalIgnoreCase)
                    if (-not $knownMove -or -not [string]::Equals([IO.Path]::GetFileName($oldPath),[IO.Path]::GetFileName($newPath),[StringComparison]::OrdinalIgnoreCase)) { continue }
                }
                $providerPattern = '("model_provider"\s*:\s*)"[^"\\]*"'
                $provider = [string]$current.Meta.payload.model_provider
                if ($provider -notmatch '^[\w.-]+$') { continue }
                $transformed = [regex]::Replace([string]$line, $providerPattern, { param($m) $m.Groups[1].Value + '"' + $provider + '"' }, 1)
                $offsetPattern = '("end_byte_offset"\s*:\s*)\d+'
                $normalizeOld = [regex]::Replace($transformed, $offsetPattern, '${1}0')
                $normalizeNew = [regex]::Replace($current.Line.TrimEnd("`r","`n"), $offsetPattern, '${1}0')
                if ($normalizeOld -cne $normalizeNew) {
                    $old.payload.model_provider = $provider
                    if ($old.payload.PSObject.Properties['history_base'] -and $current.Meta.payload.PSObject.Properties['history_base']) {
                        $old.payload.history_base.end_byte_offset = $current.Meta.payload.history_base.end_byte_offset
                    }
                    if (-not (Test-EquivalentMetadata $old $current.Meta)) { continue }
                }
                $delta = [Text.Encoding]::UTF8.GetByteCount([string]$line) - [Text.Encoding]::UTF8.GetByteCount($current.Line.TrimEnd("`r","`n"))
                if (-not $deltas.ContainsKey($id)) { $deltas[$id] = New-Object 'System.Collections.Generic.List[long]' }
                if (-not $deltas[$id].Contains($delta)) { $deltas[$id].Add($delta) }
            }
        }
    }
    return $deltas
}

function Repair-CodexHistory {
    param([string]$ConfigRoot, [bool]$AllowWrite)
    $sessions = @{}; $duplicates = @{}; $invalid = 0
    foreach ($name in @('sessions','archived_sessions')) {
        $root = Join-Path $ConfigRoot $name
        if (-not [IO.Directory]::Exists($root)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.jsonl')) {
            try {
                $meta = Get-LineageMetadata $file.FullName
                if ([string]::IsNullOrWhiteSpace($meta.Id)) { $invalid++; continue }
                if ($sessions.ContainsKey($meta.Id)) { $duplicates[$meta.Id] = $true } else { $sessions[$meta.Id] = $meta }
            }
            catch { $invalid++ }
        }
    }
    $refs = @($sessions.Values | Where-Object { $null -ne $_.Base })
    $boundaries = @{}; $issues = 0; $fixed = 0; $pending = 0
    $deltas = Get-ProviderSyncDeltas -ConfigRoot $ConfigRoot -Sessions $sessions
    foreach ($group in @($refs | Group-Object { [string]$_.Base.thread_id })) {
        $id = [string]$group.Name
        if (-not $sessions.ContainsKey($id) -or $duplicates.ContainsKey($id)) { $issues += $group.Count; continue }
        $ordinals = [long[]]@($group.Group | ForEach-Object { [long]$_.Base.end_ordinal_exclusive } | Select-Object -Unique)
        $boundaries[$id] = [CodexRepair.RolloutBytes]::Boundaries($sessions[$id].Path, $ordinals)
    }
    foreach ($child in $refs) {
        $parent = [string]$child.Base.thread_id
        if ($duplicates.ContainsKey($child.Id) -or -not $boundaries.ContainsKey($parent)) { continue }
        $ordinal = [long]$child.Base.end_ordinal_exclusive
        $oldOffset = [long]$child.Base.end_byte_offset
        if (-not $boundaries[$parent].ContainsKey($ordinal)) { $issues++; continue }
        $actualOffset = [long]$boundaries[$parent][$ordinal]
        if ($oldOffset -eq $actualOffset) { continue }
        $difference = $oldOffset - $actualOffset
        $proven = $deltas.ContainsKey($parent) -and $deltas[$parent].Contains($difference)
        if (-not $proven -or ([string]$oldOffset).Length -ne ([string]$actualOffset).Length) { $issues++; continue }
        if (-not $AllowWrite -or @(Get-RunningCodexDesktop).Count -gt 0) { $pending++; continue }
        # Fixed-width metadata edits preserve all body bytes and descendant cutoffs.
        $pattern = '("end_byte_offset"\s*:\s*)' + [regex]::Escape([string]$oldOffset) + '(?=\s*[,}])'
        if ([regex]::Matches($child.Line, $pattern).Count -ne 1) { $issues++; continue }
        $next = [regex]::Replace($child.Line, $pattern, '${1}' + [string]$actualOffset)
        $bytes = [Text.Encoding]::UTF8.GetBytes($next)
        if ($bytes.Length -ne $child.Bytes.Length) { $issues++; continue }
        $null = Backup-RepairFile $child.Path
        [CodexRepair.RolloutBytes]::ReplaceHeader($child.Path, $child.Bytes, $bytes)
        $fixed++
    }
    $details = '扫描 {0} 个会话、{1} 条历史引用' -f $sessions.Count,$refs.Count
    if ($fixed -gt 0) { Add-RepairResult '会话历史' fixed ($details + ('；已修复 {0} 处有备份依据的偏移，原会话已备份。' -f $fixed)) }
    elseif ($issues -eq 0 -and $pending -eq 0 -and $invalid -eq 0 -and $duplicates.Count -eq 0) { Add-RepairResult '会话历史' ok ($details + '，历史引用正常。') }
    if ($pending -gt 0) { Add-RepairResult '会话历史' attention ('发现 {0} 处可修复偏移，请关闭 Codex 后再次运行。' -f $pending) }
    if ($issues -gt 0 -or $invalid -gt 0 -or $duplicates.Count -gt 0) { Add-RepairResult '会话历史' attention ('有 {0} 处引用、{1} 个首行或 {2} 个重复编号需要进一步排查，已保留原文件。' -f $issues,$invalid,$duplicates.Count) }
    return [pscustomobject]@{ Scanned = $sessions.Count; References = $refs.Count; Fixed = $fixed; Pending = $pending; Issues = $issues; Invalid = $invalid; Duplicates = $duplicates.Count }
}

function Disable-BrokenProviderSync {
    param([string]$SettingsPath)
    if (-not [IO.File]::Exists($SettingsPath)) { Add-RepairResult 'Codex++ 自动同步' ok '未安装此同步组件。'; return }
    $text = [IO.File]::ReadAllText($SettingsPath)
    $settings = $text | ConvertFrom-Json
    if (-not $settings.PSObject.Properties['providerSyncEnabled'] -or -not $settings.providerSyncEnabled) {
        Add-RepairResult 'Codex++ 自动同步' ok '会改写历史首行的自动供应商同步已关闭。'; return
    }
    $pattern = '("providerSyncEnabled"\s*:\s*)true\b'
    if ([regex]::Matches($text,$pattern).Count -ne 1) { throw '同步设置格式已变化，需要适配。' }
    $next = [regex]::Replace($text,$pattern,'${1}false')
    Write-RepairText -Path $SettingsPath -Text $next -ExpectedText $text
    Add-RepairResult 'Codex++ 自动同步' fixed '已关闭会改写历史首行的自动供应商同步，原设置已备份。'
}
