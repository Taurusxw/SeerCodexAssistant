// Local package validation and strict candidate process support.
// Cockpit-derived portions retain CC BY-NC-SA 4.0; see README.md.
use crate::cockpit_package_launcher::{LaunchReply, LaunchRequest};
use quick_xml::{events::Event, Reader};
use std::{
    io,
    os::windows::{io::{AsRawHandle, FromRawHandle, OwnedHandle}, process::CommandExt},
    path::{Component, Path},
    process::Child,
};
use windows::{
    core::PCWSTR,
    Win32::{
        Foundation::{HANDLE, WAIT_EVENT, WAIT_OBJECT_0, WAIT_TIMEOUT},
        System::{
            Diagnostics::ToolHelp::{
                CreateToolhelp32Snapshot, Thread32First, Thread32Next, THREADENTRY32, TH32CS_SNAPTHREAD,
            },
            Threading::{
                GetProcessIdOfThread, OpenEventW, OpenMutexW, OpenProcess, OpenThread, ReleaseMutex, ResumeThread,
                SetEvent, WaitForMultipleObjects, WaitForSingleObject, CREATE_SUSPENDED, EVENT_MODIFY_STATE,
                MUTEX_MODIFY_STATE, PROCESS_SYNCHRONIZE, SYNCHRONIZATION_SYNCHRONIZE,
                THREAD_QUERY_LIMITED_INFORMATION, THREAD_SUSPEND_RESUME,
            },
        },
    },
};

pub(super) fn codex_manifest_app_id(root: &Path, executable: &Path, manifest: &str) -> Option<String> {
    let Ok(expected) = std::fs::canonicalize(executable) else { return None; };
    let Ok(canonical_root) = std::fs::canonicalize(root) else { return None; };
    if !expected.starts_with(&canonical_root) || !expected.file_name().is_some_and(|v| v.to_string_lossy().eq_ignore_ascii_case("ChatGPT.exe")) { return None; }
    let mut reader = Reader::from_str(manifest);
    let mut matched = None;
    loop {
        match reader.read_event() {
            Ok(Event::Start(element) | Event::Empty(element)) if element.local_name().as_ref() == b"Application" => {
                let mut id = None;
                let mut executable = None;
                for attr in element.attributes() {
                    let Ok(attr) = attr else { return None; };
                    let Ok(value) = attr.decoded_and_normalized_value(quick_xml::XmlVersion::Implicit1_0, reader.decoder()) else { return None; };
                    match attr.key.as_ref() {
                        b"Id" => id = Some(value.into_owned()),
                        b"Executable" => executable = Some(value.into_owned()),
                        _ => {}
                    }
                }
                if let (Some(id), Some(executable)) = (id, executable) {
                    let relative = Path::new(&executable);
                    if relative.is_absolute() || relative.components().any(|c| !matches!(c, Component::Normal(_))) { continue; }
                    if !id.trim().is_empty() && std::fs::canonicalize(root.join(relative)).ok().as_ref() == Some(&expected) {
                        if matched.is_some() { return None; }
                        matched = Some(id);
                    }
                }
            }
            Ok(Event::Eof) => return matched,
            Err(_) => return None,
            _ => {}
        }
    }
}


fn spawn_suspended(request: &LaunchRequest) -> Result<Child, LaunchReply> {
    request
        .child_command()
        .creation_flags(CREATE_SUSPENDED.0)
        .spawn()
        .map_err(|error| match error.raw_os_error() {
            Some(2 | 3) => LaunchReply::EntryStale,
            _ => LaunchReply::Failed { message: format!("Client process creation failed: {error}") },
        })
}

pub(super) fn spawn_suspended_child(request: &LaunchRequest, validation_us: u64, helper_has_console: bool) -> io::Result<()> {
    let Some(job_name) = request.suspended_job.as_deref().filter(|name| name.starts_with("Local\\Codex1Strict-")) else {
        return request.reply(LaunchReply::Failed { message: "Expected a strict candidate job".into() });
    };
    let mut child = match spawn_suspended(request) {
        Ok(child) => child,
        Err(reply) => return request.reply(reply),
    };
    if let Err(message) = assign_candidate_job(&child, job_name) {
        stop_child(&mut child);
        return request.reply(LaunchReply::Failed { message });
    }
    let result = request.reply(LaunchReply::Suspended { pid: child.id(), validation_us, helper_has_console });
    if result.is_err() {
        stop_child(&mut child);
    }
    result
}

pub(super) fn spawn_claimed_child(request: &LaunchRequest, validation_us: u64, helper_has_console: bool) -> io::Result<()> {
    if request.suspended_job.is_some() {
        return request.reply(LaunchReply::Failed { message: "An owned launch cannot use a candidate job".into() });
    }
    let claim = LaunchClaim::open(request)?;
    let mut child = match spawn_suspended(request) {
        Ok(child) => child,
        Err(reply) => return request.reply(reply),
    };
    claim.run(request, &mut child, validation_us, helper_has_console)
}

pub(super) struct LaunchClaim {
    cancelled: OwnedHandle,
    accepted: OwnedHandle,
    completed: OwnedHandle,
    gate: OwnedHandle,
    owner: OwnedHandle,
}

impl LaunchClaim {
    pub(super) fn open(request: &LaunchRequest) -> io::Result<Self> {
        // The caller creates these before invoking the helper. A helper
        // dispatched after cancellation cannot create a process.
        let cancelled = claim_event(request, "Cancel", false)?;
        let accepted = claim_event(request, "Accept", false)?;
        let completed = claim_event(request, "Complete", true)?;
        let gate_name = claim_name(request, "Gate")?;
        let gate = unsafe {
            OpenMutexW(SYNCHRONIZATION_SYNCHRONIZE | MUTEX_MODIFY_STATE, false, PCWSTR(gate_name.as_ptr()))
        }?;
        let gate = unsafe { OwnedHandle::from_raw_handle(gate.0) };
        let owner_pid = request.launch_owner_pid.ok_or_else(|| io::Error::other("Launch owner is missing"))?;
        let owner = unsafe { OpenProcess(PROCESS_SYNCHRONIZE, false, owner_pid) }?;
        let owner = unsafe { OwnedHandle::from_raw_handle(owner.0) };
        let claim = Self { cancelled, accepted, completed, gate, owner };
        if unsafe { WaitForMultipleObjects(&claim.directed(), false, 0) } != WAIT_TIMEOUT {
            return Err(io::Error::other("Launch claim is no longer pending"));
        }
        Ok(claim)
    }

    fn directed(&self) -> [HANDLE; 3] {
        [raw_handle(&self.cancelled), raw_handle(&self.owner), raw_handle(&self.accepted)]
    }

    fn run(&self, request: &LaunchRequest, child: &mut Child, validation_us: u64, helper_has_console: bool) -> io::Result<()> {
        let result = self.resume_confirmed_child(request, child, validation_us, helper_has_console);
        if result.is_err() {
            stop_child(child);
        }
        result
    }

    fn resume_confirmed_child(&self, request: &LaunchRequest, child: &Child, validation_us: u64, helper_has_console: bool) -> io::Result<()> {
        let thread = suspended_thread(child.id())?;
        request.reply(LaunchReply::AwaitingClaim {
            pid: child.id(), validation_us, helper_has_console,
        })?;
        let directed = self.directed();
        if unsafe { WaitForMultipleObjects(&directed, false, 10_000) } != WAIT_EVENT(WAIT_OBJECT_0.0 + 2) {
            return Err(io::Error::other("Launch receipt was not accepted"));
        }
        // Timeout and resumption serialize against this mutex. The parent
        // accepts an already-completed handoff even at the deadline.
        let gate = raw_handle(&self.gate);
        if unsafe { WaitForSingleObject(gate, 10_000) } != WAIT_OBJECT_0 {
            return Err(io::Error::other("Launch claim gate became unavailable"));
        }
        let resumption = (|| {
            if unsafe { WaitForMultipleObjects(&directed[..2], false, 0) } != WAIT_TIMEOUT {
                return Err(io::Error::other("Launch was cancelled"));
            }
            if unsafe { ResumeThread(raw_handle(&thread)) } != 1 {
                return Err(io::Error::other("Could not resume the confirmed child process"));
            }
            unsafe { SetEvent(raw_handle(&self.completed)) }?;
            Ok(())
        })();
        let _ = unsafe { ReleaseMutex(gate) };
        resumption
    }
}

fn stop_child(child: &mut Child) {
    let _ = child.kill();
    let _ = child.wait();
}

fn claim_name(request: &LaunchRequest, suffix: &str) -> io::Result<Vec<u16>> {
    if !matches!(request.nonce.len(), 32 | 36)
        || !request.nonce.bytes().all(|byte| byte.is_ascii_hexdigit() || byte == b'-')
    {
        return Err(io::Error::other("Invalid launch nonce"));
    }
    Ok(format!("Local\\SeerCodexLaunch-{}-{suffix}", request.nonce)
        .encode_utf16().chain(Some(0)).collect())
}

fn claim_event(request: &LaunchRequest, suffix: &str, signal: bool) -> io::Result<OwnedHandle> {
    let name = claim_name(request, suffix)?;
    let access = if signal { EVENT_MODIFY_STATE } else { SYNCHRONIZATION_SYNCHRONIZE };
    let handle = unsafe { OpenEventW(access, false, PCWSTR(name.as_ptr())) }?;
    Ok(unsafe { OwnedHandle::from_raw_handle(handle.0) })
}

fn raw_handle(handle: &OwnedHandle) -> HANDLE {
    HANDLE(handle.as_raw_handle())
}

fn suspended_thread(pid: u32) -> io::Result<OwnedHandle> {
    let snapshot = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0) }?;
    let snapshot = unsafe { OwnedHandle::from_raw_handle(snapshot.0) };
    let mut entry = THREADENTRY32 { dwSize: std::mem::size_of::<THREADENTRY32>() as u32, ..Default::default() };
    unsafe { Thread32First(raw_handle(&snapshot), &mut entry) }?;
    loop {
        if entry.th32OwnerProcessID == pid {
            let thread = unsafe {
                OpenThread(THREAD_SUSPEND_RESUME | THREAD_QUERY_LIMITED_INFORMATION, false, entry.th32ThreadID)
            }?;
            let thread = unsafe { OwnedHandle::from_raw_handle(thread.0) };
            if unsafe { GetProcessIdOfThread(raw_handle(&thread)) } == pid {
                return Ok(thread);
            }
            return Err(io::Error::other("Suspended primary thread owner changed"));
        }
        entry.dwSize = std::mem::size_of::<THREADENTRY32>() as u32;
        unsafe { Thread32Next(raw_handle(&snapshot), &mut entry) }?;
    }
}

fn assign_candidate_job(child: &Child, name: &str) -> Result<(), String> {
    use std::ffi::c_void;
    type Handle = *mut c_void;
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn OpenJobObjectW(access: u32, inherit: i32, name: *const u16) -> Handle;
        fn AssignProcessToJobObject(job: Handle, process: Handle) -> i32;
        fn CloseHandle(handle: Handle) -> i32;
    }
    let name: Vec<u16> = name.encode_utf16().chain(Some(0)).collect();
    let job = unsafe { OpenJobObjectW(0x0001, 0, name.as_ptr()) };
    if job.is_null() { return Err(format!("Cannot open candidate job: {}", std::io::Error::last_os_error())); }
    let assigned = unsafe { AssignProcessToJobObject(job, child.as_raw_handle()) };
    let error = io::Error::last_os_error();
    unsafe { CloseHandle(job); }
    if assigned != 0 { Ok(()) } else { Err(format!("Cannot assign candidate job: {error}")) }
}


#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        ffi::OsStr, path::PathBuf, thread,
        time::{Duration, Instant, SystemTime, UNIX_EPOCH},
    };

    fn fixture() -> (PathBuf, String) {
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let nonce = format!("{:08x}{stamp:024x}", std::process::id());
        let root = std::env::temp_dir().join(format!("codex-claim-fixture-{nonce}"));
        std::fs::create_dir(&root).unwrap();
        (root, nonce)
    }

    fn claim_fixture() -> (PathBuf, LaunchRequest, [OwnedHandle; 4]) {
        use windows::Win32::System::Threading::{CreateEventW, CreateMutexW};
        let (root, nonce) = fixture();
        let mut request = request(std::env::var("ComSpec").unwrap());
        request.args = vec!["/d".into(), "/c".into(), "exit".into(), "17".into()];
        request.nonce = nonce;
        request.result_path = root.join("receipt.json");
        request.launch_owner_pid = Some(std::process::id());
        let signals = ["Cancel", "Accept", "Complete", "Gate"].map(|suffix| {
            let name = claim_name(&request, suffix).unwrap();
            let handle = unsafe {
                if suffix == "Gate" {
                    CreateMutexW(None, false, PCWSTR(name.as_ptr()))
                } else {
                    CreateEventW(None, true, false, PCWSTR(name.as_ptr()))
                }
            }.unwrap();
            unsafe { OwnedHandle::from_raw_handle(handle.0) }
        });
        (root, request, signals)
    }

    #[test]
    fn missing_receipt_reaps_exact_child() {
        let (root, request, _signals) = claim_fixture();
        let claim = LaunchClaim::open(&request).unwrap();
        // An existing directory at the final path prevents the atomic rename.
        std::fs::create_dir(&request.result_path).unwrap();
        let mut child = spawn_suspended(&request).unwrap();
        assert!(claim.run(&request, &mut child, 0, false).is_err());
        assert_ne!(child.try_wait().unwrap().unwrap().code(), Some(17));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn cancelled_receipt_never_runs_child() {
        let (root, request, [cancel, _accept, completed, _gate]) = claim_fixture();
        let claim = LaunchClaim::open(&request).unwrap();
        let mut child = spawn_suspended(&request).unwrap();
        unsafe { SetEvent(raw_handle(&cancel)) }.unwrap();
        assert!(claim.run(&request, &mut child, 0, false).is_err());
        assert_ne!(child.try_wait().unwrap().unwrap().code(), Some(17));
        assert_eq!(unsafe { WaitForSingleObject(raw_handle(&completed), 0) }, WAIT_TIMEOUT);
        assert!(LaunchClaim::open(&request).is_err());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn accepted_receipt_resumes_child_and_signals_completion() {
        let (root, request, [_cancel, accept, completed, _gate]) = claim_fixture();
        let claim = LaunchClaim::open(&request).unwrap();
        let mut child = spawn_suspended(&request).unwrap();
        thread::scope(|scope| {
            let worker = scope.spawn(|| claim.run(&request, &mut child, 0, false));
            let deadline = Instant::now() + Duration::from_secs(2);
            while !request.result_path.is_file() && Instant::now() < deadline {
                thread::sleep(Duration::from_millis(10));
            }
            assert!(request.result_path.is_file());
            assert_eq!(unsafe { WaitForSingleObject(raw_handle(&completed), 0) }, WAIT_TIMEOUT);
            unsafe { SetEvent(raw_handle(&accept)) }.unwrap();
            assert_eq!(unsafe { WaitForSingleObject(raw_handle(&completed), 2_000) }, WAIT_OBJECT_0);
            worker.join().unwrap().unwrap();
        });
        assert_eq!(child.wait().unwrap().code(), Some(17));
        std::fs::remove_dir_all(root).unwrap();
    }

    fn request(executable: String) -> LaunchRequest {
        LaunchRequest {
            family_name: "fixture".into(), app_id: "App".into(), executable,
            args: vec![], env: vec![], codex_home: Some("isolated-home".into()),
            app_user_data_dir: Some("isolated-desktop".into()),
            result_path: std::env::temp_dir().join("unused-receipt"), nonce: "fixture".into(),
            verify_only: true, suspended_job: None, launch_owner_pid: None,
        }
    }

    #[test]
    fn manifest_accepts_only_one_registered_executable() {
        let token = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let root = std::env::temp_dir().join(format!("codex-package-fixture-{}-{token}", std::process::id()));
        let app = root.join("app");
        std::fs::create_dir_all(&app).unwrap();
        let executable = app.join("ChatGPT.exe");
        std::fs::write(&executable, b"fixture").unwrap();
        let request = request(executable.to_string_lossy().into_owned());
        let entry = r#"<Application Id="App" Executable="app\ChatGPT.exe"/>"#;
        let valid = format!("<Package>{entry}</Package>");
        assert!(crate::cockpit_package_launcher::matches_package_entry(&request, "fixture", &root, &valid));
        assert!(!crate::cockpit_package_launcher::matches_package_entry(&request, "other-family", &root, &valid));
        assert!(codex_manifest_app_id(&root, &executable, &format!("<Package>{entry}{entry}</Package>")).is_none());
        assert!(codex_manifest_app_id(&root, &executable, r#"<Package><Application Id="App" Executable="app\..\app\ChatGPT.exe"/></Package>"#).is_none());
        assert!(codex_manifest_app_id(&app, &executable, r#"<Package><Application Id="App" Executable="..\app\ChatGPT.exe"/></Package>"#).is_none());
        std::fs::remove_file(executable).unwrap();
        std::fs::remove_dir(app).unwrap();
        std::fs::remove_dir(root).unwrap();
    }

    #[test]
    fn child_uses_requested_profile_and_clears_payload() {
        let mut request = request("unused.exe".into());
        request.env = vec![
            ("CODEX_HOME".into(), "stale".into()),
            ("CODEX_ELECTRON_USER_DATA_PATH".into(), "stale".into()),
            ("COCKPIT_CODEX_PACKAGE_LAUNCH_PAYLOAD".into(), "stale".into()),
        ];
        let command = request.child_command();
        let values: std::collections::HashMap<_, _> = command.get_envs().collect();
        assert_eq!(values[OsStr::new("CODEX_HOME")], Some(OsStr::new("isolated-home")));
        assert_eq!(values[OsStr::new("CODEX_ELECTRON_USER_DATA_PATH")], Some(OsStr::new("isolated-desktop")));
        assert_eq!(values[OsStr::new("COCKPIT_CODEX_PACKAGE_LAUNCH_PAYLOAD")], None);
        request.codex_home = None;
        request.app_user_data_dir = None;
        let command = request.child_command();
        let values: std::collections::HashMap<_, _> = command.get_envs().collect();
        assert_eq!(values[OsStr::new("CODEX_HOME")], None);
        assert_eq!(values[OsStr::new("CODEX_ELECTRON_USER_DATA_PATH")], None);
    }

    #[test]
    fn unexpected_candidate_job_is_rejected_before_process_creation() {
        let mut request = request("unused.exe".into());
        request.suspended_job = Some("untrusted-job".into());
        let root = fixture().0;
        request.result_path = root.join("receipt.json");
        spawn_suspended_child(&request, 0, false).unwrap();
        let receipt: crate::cockpit_package_launcher::Receipt =
            serde_json::from_slice(&std::fs::read(&request.result_path).unwrap()).unwrap();
        assert!(matches!(receipt.reply, LaunchReply::Failed { .. }));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn child_removes_inherited_cli_and_keeps_explicit_cli() {
        let cli_key = OsStr::new("CODEX_CLI_PATH");
        let mut request = request("unused.exe".into());
        let command = request.child_command();
        assert_eq!(command.get_envs().find(|(key, _)| *key == cli_key), Some((cli_key, None)));

        request.env.push(("CODEX_CLI_PATH".into(), "enhanced-cli.exe".into()));
        let command = request.child_command();
        assert_eq!(
            command.get_envs().find(|(key, _)| *key == cli_key),
            Some((cli_key, Some(OsStr::new("enhanced-cli.exe")))),
        );
    }
}
