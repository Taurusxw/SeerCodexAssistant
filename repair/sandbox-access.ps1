[CmdletBinding()]
param([string]$ConfigRoot,[switch]$ElevatedWorker)

function Assert-CodexSandboxAccessPath {
    param([string]$Path,[string]$ProfileRoot)
    $root=[IO.Path]::GetFullPath($ProfileRoot).TrimEnd('\')
    $full=[IO.Path]::GetFullPath($Path).TrimEnd('\')
    if($full -ine $root -and -not $full.StartsWith($root+'\',[StringComparison]::OrdinalIgnoreCase)){throw '沙盒维护目标超出了当前实例资料目录。'}
    for($cursor=$full;$cursor;$cursor=[IO.Path]::GetDirectoryName($cursor)){
        $item=Get-Item -LiteralPath $cursor -Force -ErrorAction SilentlyContinue
        if($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw ('沙盒维护目标是目录链接，已停止处理：'+$cursor)}
    }
}

function Get-CodexSandboxBinOwnerSid {
    param([string]$Path)
    (Get-Acl -LiteralPath $Path -ErrorAction Stop).GetOwner([Security.Principal.SecurityIdentifier]).Value
}

function Test-CodexSandboxAccessAdmin {
    (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Set-CodexSandboxBinSystemOwner {
    param([string]$Path)
    if(-not ('CodexSandboxOwner.Native' -as [type])){
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
namespace CodexSandboxOwner {
    public static class Native {
        [StructLayout(LayoutKind.Sequential)] struct Luid { public uint Low; public int High; }
        [StructLayout(LayoutKind.Sequential)] struct Privilege { public uint Count; public Luid Id; public uint Attributes; }
        [StructLayout(LayoutKind.Sequential)] struct TagInfo { public uint Attributes; public uint Tag; }
        [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr value);
        [DllImport("advapi32.dll", SetLastError=true)] static extern bool OpenProcessToken(IntPtr process,uint access,out IntPtr token);
        [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool LookupPrivilegeValue(string system,string name,out Luid id);
        [DllImport("advapi32.dll", SetLastError=true)] static extern bool AdjustTokenPrivileges(IntPtr token,bool disable,ref Privilege value,int length,out Privilege previous,out int needed);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern SafeFileHandle CreateFile(string path,uint access,uint share,IntPtr security,uint disposition,uint flags,IntPtr template);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetFileInformationByHandleEx(SafeFileHandle handle,int kind,out TagInfo info,uint size);
        [DllImport("advapi32.dll")] static extern uint SetSecurityInfo(SafeFileHandle handle,int type,uint information,byte[] owner,IntPtr group,IntPtr dacl,IntPtr sacl);
        public static void SetSystemOwner(string path) {
            IntPtr token;
            if(!OpenProcessToken(GetCurrentProcess(),0x28,out token)) throw new Win32Exception();
            Privilege previous=new Privilege();
            bool adjusted=false;
            try {
                Luid id;
                if(!LookupPrivilegeValue(null,"SeRestorePrivilege",out id)) throw new Win32Exception();
                Privilege request=new Privilege { Count=1,Id=id,Attributes=2 };
                int needed;
                if(!AdjustTokenPrivileges(token,false,ref request,Marshal.SizeOf(typeof(Privilege)),out previous,out needed)) throw new Win32Exception();
                int error=Marshal.GetLastWin32Error();
                if(error!=0) throw new Win32Exception(error);
                adjusted=true;
                using(SafeFileHandle directory=CreateFile(path,0xA0000,3,IntPtr.Zero,3,0x02200000,IntPtr.Zero)) {
                    if(directory.IsInvalid) throw new Win32Exception();
                    TagInfo info;
                    if(!GetFileInformationByHandleEx(directory,9,out info,8)) throw new Win32Exception();
                    if((info.Attributes&0x400)!=0) throw new InvalidOperationException("Sandbox-bin is a reparse point.");
                    SecurityIdentifier system=new SecurityIdentifier("S-1-5-18");
                    byte[] sid=new byte[system.BinaryLength];
                    system.GetBinaryForm(sid,0);
                    uint result=SetSecurityInfo(directory,1,1,sid,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero);
                    if(result!=0) throw new Win32Exception((int)result);
                }
            } finally {
                if(adjusted) {
                    Privilege unused;int needed;
                    AdjustTokenPrivileges(token,false,ref previous,Marshal.SizeOf(typeof(Privilege)),out unused,out needed);
                }
                CloseHandle(token);
            }
        }
    }
}
'@
    }
    [CodexSandboxOwner.Native]::SetSystemOwner($Path)
}

function Repair-Codex1SandboxAccess {
    param([Parameter(Mandatory)][string]$ConfigRoot,[switch]$ElevatedWorker)
    $root=[IO.Path]::GetFullPath($ConfigRoot).TrimEnd('\')
    if($root -notmatch '^[A-Za-z]:\\' -or $root.Contains('"')){throw '沙盒维护需要本机实例资料目录的完整路径。'}
    if(-not (Test-Path -LiteralPath $root -PathType Container)){throw '当前实例资料目录不存在。'}
    $bin=Join-Path $root '.sandbox-bin'
    Assert-CodexSandboxAccessPath -Path $bin -ProfileRoot $root
    if(-not (Test-Path -LiteralPath $bin -PathType Container)){[void][IO.Directory]::CreateDirectory($bin)}
    $owner=Get-CodexSandboxBinOwnerSid $bin
    $state=Join-Path $root 'assistant-instance\repair-sandbox-state'
    $backup=Join-Path $state 'sandbox-bin-owner-before.json'
    if($owner -eq 'S-1-5-18'){return [pscustomobject]@{Changed=$false;OwnerSid=$owner;BackupPath=$backup}}
    if(-not (Test-CodexSandboxAccessAdmin)){
        if($ElevatedWorker){throw 'Windows 未授予沙盒维护所需的管理员权限。'}
        $powershell=Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $info=New-Object Diagnostics.ProcessStartInfo
        $info.FileName=$powershell
        $info.Arguments='-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$PSCommandPath+'" -ConfigRoot "'+$root+'" -ElevatedWorker'
        $info.UseShellExecute=$true
        $info.Verb='runas'
        $info.WindowStyle=[Diagnostics.ProcessWindowStyle]::Hidden
        $startedAt=[datetime]::UtcNow
        $worker=[Diagnostics.Process]::Start($info)
        try {
            if(-not $worker.WaitForExit(120000)){throw 'Windows 沙盒权限维护仍在等待完成，请查看授权窗口。'}
            if($worker.ExitCode -ne 0){
                $detail=Join-Path $state 'sandbox-bin-owner-error.json'
                Assert-CodexSandboxAccessPath -Path $detail -ProfileRoot $root
                if((Test-Path -LiteralPath $detail) -and (Get-Item -LiteralPath $detail).LastWriteTimeUtc -ge $startedAt){
                    $failure=Get-Content -LiteralPath $detail -Raw -Encoding UTF8|ConvertFrom-Json
                    throw ('Windows 沙盒权限维护失败：'+$failure.Message)
                }
                throw ('Windows 沙盒权限维护失败，退出码：'+$worker.ExitCode)
            }
        } finally {$worker.Dispose()}
    }else{
        Assert-CodexSandboxAccessPath -Path $backup -ProfileRoot $root
        [void][IO.Directory]::CreateDirectory($state)
        if(-not (Test-Path -LiteralPath $backup)){
            $before=[ordered]@{Path=$bin;OwnerSid=$owner;Sddl=(Get-Acl -LiteralPath $bin).Sddl}
            [IO.File]::WriteAllText($backup,($before|ConvertTo-Json),(New-Object Text.UTF8Encoding($true)))
        }
        Assert-CodexSandboxAccessPath -Path $bin -ProfileRoot $root
        # Native provisioning runs as SYSTEM and replaces the protected DACL.
        # SYSTEM ownership keeps its implicit WRITE_DAC across those replacements.
        # The DACL and the sandbox group's read/execute access remain intact.
        Set-CodexSandboxBinSystemOwner -Path $bin
    }
    $after=Get-CodexSandboxBinOwnerSid $bin
    if($after -ne 'S-1-5-18'){throw '沙盒维护目录所有者核对失败。'}
    [pscustomobject]@{Changed=$true;OwnerSid=$after;BackupPath=$backup}
}

if($MyInvocation.InvocationName -eq '.'){return}
$ErrorActionPreference='Stop'
try {
    Repair-Codex1SandboxAccess -ConfigRoot $ConfigRoot -ElevatedWorker:$ElevatedWorker
}catch{
    $failure=$_
    if($ElevatedWorker){
        try {
            $root=[IO.Path]::GetFullPath($ConfigRoot).TrimEnd('\')
            $detail=Join-Path $root 'assistant-instance\repair-sandbox-state\sandbox-bin-owner-error.json'
            Assert-CodexSandboxAccessPath -Path $detail -ProfileRoot $root
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($detail))
            [IO.File]::WriteAllText($detail,(@{Message=$failure.Exception.Message}|ConvertTo-Json),(New-Object Text.UTF8Encoding($true)))
        }catch{}
    }
    Write-Error $failure -ErrorAction Continue
    exit 1
}
