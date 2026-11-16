#![windows_subsystem = "windows"]

use std::os::windows::{ffi::OsStrExt, process::CommandExt};
use std::path::PathBuf;
use std::process::Command;

#[link(name = "user32")]
extern "system" {
    fn MessageBoxW(window: *mut core::ffi::c_void, text: *const u16, title: *const u16, flags: u32) -> i32;
}

fn error(message: &str) {
    let text: Vec<u16> = std::ffi::OsStr::new(message).encode_wide().chain(Some(0)).collect();
    let title: Vec<u16> = "雪花Codex助手".encode_utf16().chain(Some(0)).collect();
    unsafe { MessageBoxW(std::ptr::null_mut(), text.as_ptr(), title.as_ptr(), 0x10); }
}

fn launch() -> Result<(), String> {
    let executable = std::env::current_exe().map_err(|e| e.to_string())?;
    let root = executable.parent().ok_or("无法定位助手目录。")?;
    let app = root.join("app");
    let script = app.join("desktop-start.ps1");
    let python = app.join("runtime/python/python.exe");
    if !script.is_file() || !python.is_file() {
        return Err("请先把压缩包完整解压到一个文件夹，再双击启动助手。".into());
    }
    let windows = std::env::var_os("SystemRoot").ok_or("无法定位 Windows 目录。")?;
    let powershell = PathBuf::from(windows).join("System32/WindowsPowerShell/v1.0/powershell.exe");
    Command::new(powershell)
        .args(["-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-File"])
        .arg(script).current_dir(&app)
        .env("PYTHONNOUSERSITE", "1").env("PYTHONDONTWRITEBYTECODE", "1")
        .creation_flags(0x0800_0000)
        .spawn().map_err(|e| format!("助手未能启动：{e}"))?;
    Ok(())
}

fn main() {
    if let Err(message) = launch() { error(&message); std::process::exit(1); }
}
