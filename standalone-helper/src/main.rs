// Cockpit package launcher with local instance and process adapters.
// Upstream: jlcodes99/cockpit-tools, CC BY-NC-SA 4.0; see README.md.
#![windows_subsystem = "windows"]

mod cockpit_package_launcher;
mod instance_launch;
use instance_launch::{codex_manifest_app_id, spawn_claimed_child, spawn_suspended_child};

fn main() {
    std::process::exit(cockpit_package_launcher::try_run().unwrap_or(2));
}
