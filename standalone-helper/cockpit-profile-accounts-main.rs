use cockpit_core::modules::codex_account::{
    seer_apply_codex_profile_account, seer_list_codex_profile_accounts,
};
use serde_json::json;
use std::{env, path::Path};

fn main() {
    let args: Vec<_> = env::args_os().skip(1).collect();
    let result = match args.as_slice() {
        [command] if command == "list" => seer_list_codex_profile_accounts(),
        [command, profile, account] if command == "apply" => account.to_str().ok_or("invalid_request")
            .and_then(|id| seer_apply_codex_profile_account(Path::new(profile), id))
            .map(|()| json!({ "status": "ok" })),
        _ => Err("invalid_request"),
    };
    match result {
        Ok(reply) => println!("{reply}"),
        Err(code) => println!("{}", json!({ "status": code })),
    }
}
