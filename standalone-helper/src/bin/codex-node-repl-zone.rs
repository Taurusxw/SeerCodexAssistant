#![windows_subsystem = "windows"]

use std::{
    path::PathBuf,
    process::{Command, Stdio},
};

use serde::Deserialize;

#[derive(Debug, Deserialize)]
struct RuntimeConfig {
    schema_version: u32,
    timezone: String,
    http_proxy: String,
    https_proxy: String,
    all_proxy: String,
    no_proxy: String,
}

fn load_runtime_config() -> Result<RuntimeConfig, String> {
    let home = std::env::var_os("CODEX_HOME")
        .ok_or("CODEX_HOME is required for the isolated Node runtime.")?;
    let path = PathBuf::from(home).join("codex1-runtime.json");
    let bytes = std::fs::read(&path)
        .map_err(|error| format!("Cannot read {}: {error}", path.display()))?;
    let runtime: RuntimeConfig = serde_json::from_slice(&bytes)
        .map_err(|error| format!("Invalid runtime configuration {}: {error}", path.display()))?;
    if runtime.schema_version != 1 || runtime.timezone.trim().is_empty() {
        return Err("The runtime configuration requires schema_version 1 and an IANA timezone.".into());
    }
    let port = runtime.all_proxy.strip_prefix("socks5h://127.0.0.1:")
        .and_then(|value| value.parse::<u16>().ok());
    if !port.is_some_and(|value| value > 0)
        || runtime.http_proxy != runtime.all_proxy
        || runtime.https_proxy != runtime.all_proxy
    {
        return Err("The runtime configuration requires one local SOCKS5 proxy for HTTP, HTTPS and ALL_PROXY.".into());
    }
    Ok(runtime)
}

fn extend_env_allowlist(command: &mut Command, names: &[&str]) {
    let existing = std::env::var("NODE_REPL_UNTRUSTED_ENV_ALLOWLIST").unwrap_or_default();
    let mut allowlist: Vec<String> = existing
        .split(',')
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .map(str::to_owned)
        .collect();
    for name in names {
        if !allowlist.iter().any(|current| current.eq_ignore_ascii_case(name)) {
            allowlist.push((*name).to_owned());
        }
    }
    command.env("NODE_REPL_UNTRUSTED_ENV_ALLOWLIST", allowlist.join(","));
}

fn set_proxy_module(command: &mut Command) -> Result<(), String> {
    let executable = std::env::current_exe().map_err(|error| error.to_string())?;
    let directory = executable.parent().ok_or("Cannot locate the Node proxy module directory.")?;
    let module = directory.join("node-repl-proxy.cjs");
    if !module.is_file() {
        return Err(format!("Node proxy module is missing: {}", module.display()));
    }
    let module_path = module.to_string_lossy().replace('\\', "/");
    let require = format!("--require=\"{}\"", module_path);
    let existing = std::env::var("NODE_OPTIONS").unwrap_or_default();
    let options = if existing.trim().is_empty() {
        require
    } else {
        format!("{} {}", existing.trim(), require)
    };
    command.env("NODE_OPTIONS", options);
    Ok(())
}

fn hide_console(command: &mut Command) {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }
}

fn run() -> Result<i32, String> {
    let node_path = std::env::var_os("NODE_REPL_NODE_PATH")
        .ok_or("NODE_REPL_NODE_PATH is required for the isolated Node runtime.")?;
    let runtime = load_runtime_config()?;
    let mut validation = Command::new(&node_path);
    validation.args([
        "-e",
        "try { new Intl.DateTimeFormat('en-US', {timeZone: process.argv[1]}); } catch { process.exit(1); }",
        "--",
        &runtime.timezone,
    ]).env_remove("NODE_OPTIONS").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    hide_console(&mut validation);
    let status = validation.status().map_err(|error| format!("Cannot validate the Node timezone: {error}"))?;
    if !status.success() {
        return Err(format!("Unknown IANA timezone in runtime configuration: {}", runtime.timezone));
    }
    let original = PathBuf::from(node_path).with_file_name("node_repl.exe");
    if !original.is_file() {
        return Err(format!("Original Node REPL is missing: {}", original.display()));
    }
    let mut command = Command::new(original);
    command
        .args(std::env::args_os().skip(1))
        .stdin(Stdio::inherit())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit());

    command.env("CODEX_TIMEZONE", &runtime.timezone);
    command.env("TZ", &runtime.timezone);
    for (key, value) in [
        ("HTTP_PROXY", &runtime.http_proxy),
        ("HTTPS_PROXY", &runtime.https_proxy),
        ("ALL_PROXY", &runtime.all_proxy),
        ("NO_PROXY", &runtime.no_proxy),
    ] {
        command.env(key, value);
    }
    extend_env_allowlist(
        &mut command,
        &["TZ", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "NODE_OPTIONS"],
    );
    set_proxy_module(&mut command)?;
    hide_console(&mut command);
    command.status().map(|status| status.code().unwrap_or(1))
        .map_err(|error| format!("Cannot start the isolated Node REPL: {error}"))
}

fn main() {
    match run() {
        Ok(code) => std::process::exit(code),
        Err(error) => {
            eprintln!("Codex1 Node runtime: {error}");
            std::process::exit(2);
        }
    }
}
