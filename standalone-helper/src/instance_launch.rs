// Local package validation and strict candidate process support.
// Cockpit-derived portions retain CC BY-NC-SA 4.0; see README.md.
use crate::cockpit_package_launcher::{LaunchReply, LaunchRequest};
use quick_xml::{events::Event, Reader};
use std::{path::{Component, Path}, process::Command};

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


pub(super) fn spawn_child(request: &LaunchRequest, validation_us: u64, helper_has_console: bool) -> LaunchReply {
    let mut command: Command = request.child_command();
    if let Some(job_name) = &request.suspended_job {
        if !job_name.starts_with("Local\\Codex1Strict-") {
            return LaunchReply::Failed { message: "Unexpected candidate job name".into() };
        }
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x0000_0004); // CREATE_SUSPENDED
    }
    match command.spawn() {
        Ok(mut child) => {
            if let Some(job_name) = &request.suspended_job {
                if let Err(message) = assign_candidate_job(child.id(), job_name) {
                    let _ = child.kill();
                    let _ = child.wait();
                    return LaunchReply::Failed { message };
                }
                LaunchReply::Suspended { pid: child.id(), validation_us, helper_has_console }
            } else {
                LaunchReply::Spawned { pid: child.id(), validation_us, helper_has_console }
            }
        }
        Err(error) if matches!(error.raw_os_error(), Some(2 | 3)) => LaunchReply::EntryStale,
        Err(error) => LaunchReply::Failed { message: format!("Client process creation failed: {error}") },
    }
}

fn assign_candidate_job(pid: u32, name: &str) -> Result<(), String> {
    use std::ffi::c_void;
    type Handle = *mut c_void;
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn OpenJobObjectW(access: u32, inherit: i32, name: *const u16) -> Handle;
        fn OpenProcess(access: u32, inherit: i32, pid: u32) -> Handle;
        fn AssignProcessToJobObject(job: Handle, process: Handle) -> i32;
        fn CloseHandle(handle: Handle) -> i32;
    }
    let name: Vec<u16> = name.encode_utf16().chain(Some(0)).collect();
    let job = unsafe { OpenJobObjectW(0x0001, 0, name.as_ptr()) };
    if job.is_null() { return Err(format!("Cannot open candidate job: {}", std::io::Error::last_os_error())); }
    let process = unsafe { OpenProcess(0x0100 | 0x0001, 0, pid) };
    let result = if process.is_null() {
        Err(format!("Cannot open suspended candidate process: {}", std::io::Error::last_os_error()))
    } else {
        let assigned = unsafe { AssignProcessToJobObject(job, process) };
        let error = std::io::Error::last_os_error();
        unsafe { CloseHandle(process); }
        if assigned != 0 { Ok(()) } else { Err(format!("Cannot assign candidate job: {error}")) }
    };
    unsafe { CloseHandle(job); }
    result
}


#[cfg(test)]
mod tests {
    use super::*;
    use std::{ffi::OsStr, time::{SystemTime, UNIX_EPOCH}};

    fn request(executable: String) -> LaunchRequest {
        LaunchRequest {
            family_name: "fixture".into(), app_id: "App".into(), executable,
            args: vec![], env: vec![], codex_home: Some("isolated-home".into()),
            app_user_data_dir: Some("isolated-desktop".into()),
            result_path: std::env::temp_dir().join("unused-receipt"), nonce: "fixture".into(),
            verify_only: true, suspended_job: None,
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
        assert!(matches!(spawn_child(&request, 0, false), LaunchReply::Failed { .. }));
    }
}
