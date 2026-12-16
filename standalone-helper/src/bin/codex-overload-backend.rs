#![windows_subsystem = "windows"]

use std::ffi::c_void;
use std::fs::OpenOptions;
use std::os::windows::io::AsRawHandle;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

type Handle = *mut c_void;

#[repr(C)]
struct BasicLimits {
    process_time: i64, job_time: i64, flags: u32,
    min_working_set: usize, max_working_set: usize,
    active_process_limit: u32, affinity: usize, priority: u32, scheduling: u32,
}

#[repr(C)]
struct ExtendedLimits {
    basic: BasicLimits, io: [u64; 6], process_memory: usize, job_memory: usize,
    peak_process_memory: usize, peak_job_memory: usize,
}

#[link(name = "kernel32")]
extern "system" {
    fn CreateJobObjectW(attributes: *const c_void, name: *const u16) -> Handle;
    fn SetInformationJobObject(job: Handle, class: i32, info: *const c_void, size: u32) -> i32;
    fn AssignProcessToJobObject(job: Handle, process: Handle) -> i32;
    fn CloseHandle(handle: Handle) -> i32;
}

struct BackendJob(Handle);

impl BackendJob {
    fn new(strict: bool) -> Result<Self, String> {
        let handle = unsafe { CreateJobObjectW(std::ptr::null(), std::ptr::null()) };
        if handle.is_null() { return Err(std::io::Error::last_os_error().to_string()); }
        let job = Self(handle);
        let mut limits: ExtendedLimits = unsafe { std::mem::zeroed() };
        // Ordinary mode supervises the backend and relay while preserving the
        // existing lifetime of detached user programs. Strict mode keeps the tree.
        limits.basic.flags = 0x2000 | if strict { 0 } else { 0x1000 };
        let ok = unsafe { SetInformationJobObject(handle, 9,
            (&limits as *const ExtendedLimits).cast(), std::mem::size_of_val(&limits) as u32) };
        if ok == 0 { return Err(std::io::Error::last_os_error().to_string()); }
        Ok(job)
    }

    fn assign(&self, child: &mut Child) -> Result<(), String> {
        let ok = unsafe { AssignProcessToJobObject(self.0, child.as_raw_handle()) };
        if ok == 0 {
            let error = std::io::Error::last_os_error();
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!("Cannot supervise the assistant backend: {error}"));
        }
        Ok(())
    }
}

impl Drop for BackendJob {
    fn drop(&mut self) { unsafe { CloseHandle(self.0); } }
}

fn required_path(name: &str) -> Result<PathBuf, String> {
    let path = std::env::var_os(name).map(PathBuf::from).ok_or_else(|| format!("{name} is required"))?;
    if !path.is_absolute() || !path.exists() { return Err(format!("{name} is unavailable")); }
    Ok(path)
}

#[derive(serde::Deserialize)]
struct PluginRuntime {
    schema_version: u32,
    backend_cli: PathBuf,
    assistant_root: PathBuf,
    #[serde(default)]
    sandbox_namespace: String,
    timezone: String,
    http_proxy: String,
    https_proxy: String,
    all_proxy: String,
    no_proxy: String,
}

impl PluginRuntime {
    fn proxy_port(&self) -> Result<u16, String> {
        self.all_proxy.strip_prefix("socks5h://127.0.0.1:")
            .and_then(|value| value.parse::<u16>().ok())
            .filter(|port| *port > 0)
            .filter(|_| self.http_proxy == self.all_proxy && self.https_proxy == self.all_proxy)
            .ok_or_else(|| "The instance runtime requires one local SOCKS5 proxy".into())
    }

    fn check_sandbox_binding(&self, home: &Path) -> Result<(), String> {
        if self.sandbox_namespace.is_empty() { return Ok(()); }

        #[derive(serde::Deserialize)]
        struct AdapterSandbox {
            schema: u32,
            cli_path: PathBuf,
            sandbox_profile: PathBuf,
            sandbox_namespace: String,
        }

        let mismatch = "The plugin backend does not match this instance's sandbox";
        if self.sandbox_namespace.len() != 10 || !self.sandbox_namespace.bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        {
            return Err(mismatch.into());
        }
        let home = home.canonicalize().map_err(|_| mismatch)?;
        let cli = self.backend_cli.canonicalize().map_err(|_| mismatch)?;
        let adapters = home.join("adapters");
        let adapter = cli.parent().and_then(Path::parent)
            .filter(|path| path.parent() == Some(adapters.as_path()))
            .ok_or(mismatch)?;
        let raw = std::fs::read_to_string(adapter.join("adapter.json")).map_err(|_| mismatch)?;
        let binding: AdapterSandbox = serde_json::from_str(raw.trim_start_matches('\u{feff}'))
            .map_err(|_| mismatch)?;
        if binding.schema != 1 || binding.sandbox_namespace != self.sandbox_namespace
            || binding.sandbox_profile.canonicalize().map_err(|_| mismatch)? != home
            || binding.cli_path.canonicalize().map_err(|_| mismatch)? != cli
        {
            return Err(mismatch.into());
        }
        Ok(())
    }

    fn load_for_plugin() -> Result<Option<Self>, String> {
        // MCP servers receive a filtered environment. CODEX_HOME identifies the
        // same launch contract used by the instance's isolated Node runtime.
        if std::env::var_os("CODEX_ASSISTANT_REAL_CLI").is_some() { return Ok(None); }
        let home = required_path("CODEX_HOME")?;
        let path = home.join("codex1-runtime.json");
        let bytes = std::fs::read(&path).map_err(|error| format!("Cannot read {}: {error}", path.display()))?;
        let runtime: Self = serde_json::from_slice(&bytes)
            .map_err(|error| format!("Invalid instance backend configuration {}: {error}", path.display()))?;
        if runtime.schema_version != 1 || runtime.timezone.trim().is_empty()
            || !runtime.backend_cli.is_absolute() || !runtime.backend_cli.is_file()
            || !runtime.assistant_root.is_absolute() || !runtime.assistant_root.is_dir()
        {
            return Err("The instance backend configuration has invalid paths or timezone".into());
        }
        let current = std::env::current_exe().and_then(std::fs::canonicalize).map_err(|error| error.to_string())?;
        if std::fs::canonicalize(&runtime.backend_cli).map_err(|error| error.to_string())? == current {
            return Err("The instance backend cannot point to its retry wrapper".into());
        }
        runtime.proxy_port()?;
        runtime.check_sandbox_binding(&home)?;
        Ok(Some(runtime))
    }

    fn apply(&self, command: &mut Command) -> Result<(), String> {
        command.env("CODEX_ASSISTANT_REAL_CLI", &self.backend_cli)
            .env("CODEX_ASSISTANT_ROOT", &self.assistant_root)
            .env("CODEX_ASSISTANT_PROXY_PORT", self.proxy_port()?.to_string())
            .env("CODEX_SQLITE_HOME", required_path("CODEX_HOME")?)
            .env("CODEX_TIMEZONE", &self.timezone).env("TZ", &self.timezone)
            .env("HTTP_PROXY", &self.http_proxy).env("HTTPS_PROXY", &self.https_proxy)
            .env("ALL_PROXY", &self.all_proxy).env("NO_PROXY", &self.no_proxy);
        if self.sandbox_namespace.is_empty() {
            command.env_remove("CODEX_ASSISTANT_SANDBOX_NAMESPACE");
        } else {
            command.env("CODEX_ASSISTANT_SANDBOX_NAMESPACE", &self.sandbox_namespace)
                .env_remove("CODEX_WINDOWS_REGISTERED_CORE");
        }
        Ok(())
    }
}

fn run() -> Result<i32, String> {
    let plugin_runtime = PluginRuntime::load_for_plugin()?;
    let real_cli = match &plugin_runtime {
        Some(runtime) => runtime.backend_cli.clone(),
        None => required_path("CODEX_ASSISTANT_REAL_CLI")?,
    };
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let model_command = args.iter().any(|arg| arg == "app-server" || arg == "exec" || arg == "review");
    let inspect_only = args.iter().any(|arg| arg == "--version" || arg == "-V" || arg == "--help" || arg == "-h");
    let mut backend = Command::new(&real_cli);
    backend.args(&args).env_remove("CODEX_CAPACITY_RETRY").creation_flags(0x08000000)
        .stdin(Stdio::inherit()).stdout(Stdio::inherit()).stderr(Stdio::inherit());
    if let Some(runtime) = &plugin_runtime { runtime.apply(&mut backend)?; }
    if !model_command || inspect_only {
        return backend.status().map(|status| status.code().unwrap_or(1)).map_err(|error| error.to_string());
    }

    let root = match &plugin_runtime {
        Some(runtime) => runtime.assistant_root.clone(),
        None => required_path("CODEX_ASSISTANT_ROOT")?,
    };
    let environment = std::fs::read_to_string(root.join("strict-network/.venv/pyvenv.cfg"))
        .map_err(|error| error.to_string())?;
    let python = environment.lines().find_map(|line| line.strip_prefix("executable = "))
        .map(PathBuf::from).ok_or("The Python base interpreter is unavailable")?;
    let script = root.join("third_party/codex-overload-fix/relay/relay.py");
    if !python.is_file() || !script.is_file() { return Err("The embedded retry relay is incomplete".into()); }
    let nonce = format!("{}-{}", std::process::id(), SystemTime::now().duration_since(UNIX_EPOCH).map_err(|error| error.to_string())?.as_nanos());
    let session = root.join(".runtime/capacity").join(&nonce);
    std::fs::create_dir_all(&session).map_err(|error| error.to_string())?;
    let ready_path = session.join("ready.json");
    let log = OpenOptions::new().create(true).append(true).open(session.join("relay.log")).map_err(|error| error.to_string())?;
    let stderr = log.try_clone().map_err(|error| error.to_string())?;
    let mut relay = Command::new(python);
    relay.arg("-u").arg(script).args(["--port", "0", "--max-attempts", "0", "--total-budget", "0"])
        .arg("--ready-file").arg(&ready_path).arg("--nonce").arg(&nonce)
        .stdin(Stdio::null()).stdout(Stdio::from(log)).stderr(Stdio::from(stderr)).creation_flags(0x08000000);
    let fixture = std::env::var("CODEX_ASSISTANT_TEST_UPSTREAM").unwrap_or_default();
    if !fixture.is_empty() {
        let address = fixture.strip_prefix("http://127.0.0.1:").ok_or("Only a loopback HTTP test upstream is allowed")?;
        let port = address.split('/').next().unwrap_or("").parse::<u16>().map_err(|_| "Invalid test upstream port")?;
        if port == 0 { return Err("Invalid test upstream port".into()); }
        relay.arg("--upstream").arg(&fixture);
        relay.args(["--network-backoff-base", "0.02", "--network-backoff-max", "0.02"]);
    } else {
        let port = match &plugin_runtime {
            Some(runtime) => runtime.proxy_port()?,
            None => std::env::var("CODEX_ASSISTANT_PROXY_PORT").map_err(|_| "The selected proxy port is required")?
                .parse::<u16>().map_err(|_| "The selected proxy port is invalid")?,
        };
        if port == 0 { return Err("The selected proxy port is invalid".into()); }
        relay.arg("--proxy").arg(format!("http://127.0.0.1:{port}"));
    }
    let strict = std::env::var_os("CODEX_ASSISTANT_STRICT_MODE").as_deref()
        == Some(std::ffi::OsStr::new("1"));
    let job = BackendJob::new(strict)?;
    let mut relay = relay.spawn().map_err(|error| format!("Cannot start the retry relay: {error}"))?;
    job.assign(&mut relay)?;
    let deadline = Instant::now() + Duration::from_secs(15);
    let port = loop {
        if let Some(status) = relay.try_wait().map_err(|error| error.to_string())? {
            return Err(format!("The retry relay exited before startup: {status}"));
        }
        if ready_path.is_file() {
            let receipt: serde_json::Value = serde_json::from_slice(&std::fs::read(&ready_path).map_err(|error| error.to_string())?)
                .map_err(|error| error.to_string())?;
            if receipt["nonce"].as_str() != Some(&nonce) || receipt["pid"].as_u64() != Some(u64::from(relay.id())) {
                return Err("Unexpected retry relay startup receipt".into());
            }
            let port = receipt["port"].as_u64().and_then(|value| u16::try_from(value).ok()).filter(|value| *value > 0)
                .ok_or("Invalid retry relay listening port")?;
            break port;
        }
        if Instant::now() >= deadline { return Err("The retry relay did not become ready".into()); }
        std::thread::sleep(Duration::from_millis(25));
    };
    backend.env("CODEX_ASSISTANT_RETRY_URL", format!("http://127.0.0.1:{port}/backend-api/codex"));
    let mut child = backend.spawn().map_err(|error| error.to_string())?;
    job.assign(&mut child)?;
    loop {
        if let Some(status) = child.try_wait().map_err(|error| error.to_string())? { return Ok(status.code().unwrap_or(1)); }
        if let Some(status) = relay.try_wait().map_err(|error| error.to_string())? {
            return Err(format!("The retry relay stopped while the backend was active: {status}"));
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn main() {
    match run() {
        Ok(code) => std::process::exit(code),
        Err(error) => { eprintln!("SeerCodexAssistant: {error}"); std::process::exit(2); }
    }
}
