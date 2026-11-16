if (-not ('CodexRepair.Sqlite' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
namespace CodexRepair {
    public class ProjectionPointer {
        public string ThreadId;
        public long Before, After, Ordinal;
    }
    public static class Sqlite {
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_open_v2(byte[] path, out IntPtr db, int flags, IntPtr vfs);
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_close(IntPtr db);
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_busy_timeout(IntPtr db, int ms);
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern IntPtr sqlite3_errmsg(IntPtr db);
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int count, out IntPtr statement, IntPtr tail);
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_step(IntPtr statement);
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_finalize(IntPtr statement);
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_column_count(IntPtr statement);
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern IntPtr sqlite3_column_name(IntPtr statement, int column);
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_column_type(IntPtr statement, int column);
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern long sqlite3_column_int64(IntPtr statement, int column);
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern IntPtr sqlite3_column_text(IntPtr statement, int column);
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_changes(IntPtr db);
        [DllImport("winsqlite3.dll", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_exec(IntPtr db, byte[] sql, IntPtr callback, IntPtr arg, IntPtr error);
        static byte[] Utf8(string value) { return Encoding.UTF8.GetBytes(value + "\0"); }
        static string Text(IntPtr pointer) {
            if (pointer == IntPtr.Zero) return null;
            int length = 0; while (Marshal.ReadByte(pointer, length) != 0) length++;
            var bytes = new byte[length]; Marshal.Copy(pointer, bytes, 0, length); return Encoding.UTF8.GetString(bytes);
        }
        static IntPtr Open(string path, int flags) {
            IntPtr db; int code = sqlite3_open_v2(Utf8(path), out db, flags, IntPtr.Zero);
            if (code != 0) { string message = db == IntPtr.Zero ? "Cannot open database" : Text(sqlite3_errmsg(db)); if (db != IntPtr.Zero) sqlite3_close(db); throw new InvalidOperationException(message); }
            sqlite3_busy_timeout(db, 4000); return db;
        }
        static void Exec(IntPtr db, string sql) {
            if (sqlite3_exec(db, Utf8(sql), IntPtr.Zero, IntPtr.Zero, IntPtr.Zero) != 0) throw new InvalidOperationException(Text(sqlite3_errmsg(db)));
        }
        public static List<Dictionary<string,object>> Query(string path, string sql) {
            IntPtr db = Open(path, 1), statement = IntPtr.Zero;
            try {
                if (sqlite3_prepare_v2(db, Utf8(sql), -1, out statement, IntPtr.Zero) != 0) throw new InvalidOperationException(Text(sqlite3_errmsg(db)));
                var rows = new List<Dictionary<string,object>>(); int code;
                while ((code = sqlite3_step(statement)) == 100) {
                    var row = new Dictionary<string,object>();
                    for (int i = 0; i < sqlite3_column_count(statement); i++) {
                        int type = sqlite3_column_type(statement, i);
                        row[Text(sqlite3_column_name(statement, i))] = type == 5 ? null : type == 1 ? (object)sqlite3_column_int64(statement, i) : Text(sqlite3_column_text(statement, i));
                    }
                    rows.Add(row);
                }
                if (code != 101) throw new InvalidOperationException(Text(sqlite3_errmsg(db)));
                return rows;
            }
            finally { if (statement != IntPtr.Zero) sqlite3_finalize(statement); sqlite3_close(db); }
        }
        public static void Execute(string path, string sql, bool create) {
            IntPtr db = Open(path, create ? 6 : 2);
            try { Exec(db, sql); } finally { sqlite3_close(db); }
        }
        public static int FixProjection(string path, ProjectionPointer[] pointers) {
            IntPtr db = Open(path, 2); bool committed = false;
            try {
                Exec(db, "BEGIN IMMEDIATE");
                foreach (var pointer in pointers) {
                    if (pointer.After < 0 || pointer.Before < 0 || pointer.Ordinal < 0) throw new InvalidOperationException("Invalid projection pointer");
                    string id = pointer.ThreadId.Replace("'", "''");
                    Exec(db, "UPDATE thread_history_projection_state SET next_rollout_byte_offset=" + pointer.After + " WHERE thread_id='" + id + "' AND next_rollout_byte_offset=" + pointer.Before + " AND next_rollout_ordinal=" + pointer.Ordinal);
                    if (sqlite3_changes(db) != 1) throw new InvalidOperationException("Projection changed concurrently; no rows were repaired.");
                }
                Exec(db, "COMMIT"); committed = true; return pointers.Length;
            }
            finally { if (!committed) { try { Exec(db, "ROLLBACK"); } catch {} } sqlite3_close(db); }
        }
    }
}
'@
}

function Repair-CodexProjection {
    param([string]$ConfigRoot, [bool]$AllowWrite)
    $database = Join-Path $ConfigRoot 'thread_history_1.sqlite'
    $state = Join-Path $ConfigRoot 'state_5.sqlite'
    if (-not [IO.File]::Exists($database) -or -not [IO.File]::Exists($state)) { Add-RepairResult '聊天分支缓存' ok '当前版本没有此历史投影缓存。'; return }
    $paths = @{}
    foreach ($row in [CodexRepair.Sqlite]::Query($state, 'SELECT id,rollout_path FROM threads')) { $paths[[string]$row['id']] = [string]$row['rollout_path'] }
    $sessions = @{}; $rows = [CodexRepair.Sqlite]::Query($database, 'SELECT thread_id,next_rollout_byte_offset,next_rollout_ordinal FROM thread_history_projection_state')
    foreach ($row in $rows) {
        $id = [string]$row['thread_id']
        if ($paths.ContainsKey($id) -and [IO.File]::Exists($paths[$id])) {
            $meta = Get-LineageMetadata $paths[$id]
            if ($meta.Id -eq $id) { $sessions[$id] = $meta }
        }
    }
    $deltas = Get-ProviderSyncDeltas -ConfigRoot $ConfigRoot -Sessions $sessions
    $pointers = New-Object 'System.Collections.Generic.List[CodexRepair.ProjectionPointer]'
    $unproven = 0; $unprovenRows = @()
    foreach ($row in $rows) {
        $id = [string]$row['thread_id']
        if (-not $sessions.ContainsKey($id)) { continue }
        $offset = [long]$row['next_rollout_byte_offset']; $ordinal = [long]$row['next_rollout_ordinal']
        if ([CodexRepair.RolloutBytes]::IsBoundary($sessions[$id].Path,$offset,$ordinal)) { continue }
        $candidates = @()
        if ($deltas.ContainsKey($id)) {
            foreach ($delta in $deltas[$id]) {
                $after = $offset - $delta
                if ($after -ne $offset -and [CodexRepair.RolloutBytes]::IsBoundary($sessions[$id].Path,$after,$ordinal)) { $candidates += $after }
            }
        }
        $candidates = @($candidates | Select-Object -Unique)
        if ($candidates.Count -ne 1) {
            $unproven++
            $unprovenRows += [pscustomobject]@{ThreadId=$id;Offset=$offset;Ordinal=$ordinal;FileBytes=(Get-Item -LiteralPath $sessions[$id].Path).Length;HasProviderEvidence=$deltas.ContainsKey($id)}
            continue
        }
        $pointer = New-Object CodexRepair.ProjectionPointer
        $pointer.ThreadId = $id; $pointer.Before = $offset; $pointer.After = $candidates[0]; $pointer.Ordinal = $ordinal
        $pointers.Add($pointer)
    }
    $fixed = 0
    if ($pointers.Count -gt 0 -and $AllowWrite) {
        $receipt = Join-Path $script:RepairRunRoot 'projection-pointers.before.json'
        [IO.File]::WriteAllText($receipt, (ConvertTo-Json -InputObject @($pointers.ToArray()) -Depth 5), (New-Object Text.UTF8Encoding($true)))
        [void]$script:RepairBackups.Add([pscustomobject]@{Original=$database;Backup=$receipt;Kind='projection_state_rows'})
        $fixed = [CodexRepair.Sqlite]::FixProjection($database,$pointers.ToArray())
        Add-RepairResult '聊天分支缓存' fixed ('已校正 {0} 个有备份依据的缓存指针，原指针已保存；会话正文保持原样。' -f $fixed)
    }
    elseif ($pointers.Count -gt 0) { Add-RepairResult '聊天分支缓存' attention ('发现 {0} 个可修复的历史缓存指针，请关闭 Codex 后再次运行。' -f $pointers.Count) }
    elseif ($unproven -eq 0) { Add-RepairResult '聊天分支缓存' ok ('已核对 {0} 个本地会话的历史缓存指针。' -f $sessions.Count) }
    if ($unproven -gt 0) { Add-RepairResult '聊天分支缓存' attention ('有 {0} 个缓存位置需要进一步核对，已保留原记录。' -f $unproven) }
    return [pscustomobject]@{Checked=$sessions.Count;Fixed=$fixed;Pending=($pointers.Count-$fixed);Unproven=$unproven;UnprovenRecords=$unprovenRows;Candidates=@($pointers.ToArray())}
}
