// Extension to the pinned Cockpit core. Account contents never leave this module.
fn seer_codex_account_index(root: &Path) -> Result<CodexAccountIndex, &'static str> {
    match CodexIndexStore::new(root.to_path_buf()).load() {
        Ok(CodexIndexRead::Active(index) | CodexIndexRead::Legacy(index)) => Ok(index),
        Ok(CodexIndexRead::Missing) => Ok(CodexAccountIndex::new()),
        _ => Err("index_unavailable"),
    }
}

pub fn seer_list_codex_profile_accounts() -> Result<serde_json::Value, &'static str> {
    let root = crate::modules::data_paths::resolve_data_dir().map_err(|_| "index_unavailable")?;
    let entries: Vec<_> = seer_codex_account_index(&root)?
        .accounts
        .iter()
        .filter(|entry| seer_valid_profile_account_id(&entry.id))
        .map(|entry| serde_json::json!({
            "id": entry.id,
            "label": seer_mask_email(&entry.email),
            "plan": entry.plan_type,
        }))
        .collect();
    Ok(serde_json::json!({ "status": "ok", "accounts": entries }))
}

fn seer_valid_profile_account_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 200
        && id.bytes().all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, b'_' | b'-'))
}

fn seer_mask_email(email: &str) -> String {
    fn mask(part: &str) -> String {
        let mut letters = part.chars().filter(|ch| ch.is_alphanumeric());
        let prefix: String = letters.by_ref().take(2).collect();
        let suffix = letters.last().map(|ch| ch.to_string()).unwrap_or_default();
        format!("{prefix}***{suffix}")
    }
    let Some((user, domain)) = email.split_once('@') else { return "Cockpit 账号".into() };
    let (site, suffix) = domain.rsplit_once('.').unwrap_or((domain, ""));
    let suffix: String = suffix.chars().filter(|ch| ch.is_ascii_alphanumeric()).take(10).collect();
    let domain_end = if suffix.is_empty() { String::new() } else { format!(".{suffix}") };
    format!("{}@{}{domain_end}", mask(user), mask(site))
}

fn seer_validate_profile_auth_file(path: &Path) -> Result<(), &'static str> {
    match fs::symlink_metadata(path) {
        Ok(metadata) => {
            #[cfg(windows)]
            {
                use std::os::windows::fs::MetadataExt;
                if metadata.file_attributes() & 0x400 != 0 { return Err("unsafe_profile"); }
            }
            if !metadata.file_type().is_file() { return Err("unsafe_profile"); }
            Ok(())
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(_) => Err("unsafe_profile"),
    }
}

// Cockpit's typed ID-token parser returns account_id. Newer claims can use
// chatgpt_account_id, which its generic JWT helper also understands.
fn seer_workspace(id_token: &str, access_token: &str, stored: Option<&str>) -> Result<Option<String>, &'static str> {
    let (_, _, _, legacy, _) = extract_user_info(id_token).map_err(|_| "account_unavailable")?;
    let id = extract_chatgpt_account_id_from_access_token(id_token);
    let access = extract_chatgpt_account_id_from_access_token(access_token);
    let mut claims = [legacy, id, access].into_iter().flatten();
    let first = claims.next();
    if claims.any(|value| Some(&value) != first.as_ref()) {
        return Err("account_unavailable");
    }
    Ok(first.or_else(|| stored.map(str::to_owned)))
}

pub fn seer_apply_codex_profile_account(profile: &Path, id: &str) -> Result<(), &'static str> {
    if !profile.is_absolute() || !profile.is_dir() || !seer_valid_profile_account_id(id) {
        return Err("invalid_request");
    }
    let root = crate::modules::data_paths::resolve_data_dir().map_err(|_| "index_unavailable")?;
    if !seer_codex_account_index(&root)?.accounts.iter().any(|entry| entry.id == id) {
        return Err("account_missing");
    }
    let source = root.join("codex_accounts").join(format!("{id}.json"));
    seer_validate_profile_auth_file(&source).map_err(|_| "account_unavailable")?;
    let mut account: CodexAccount = crate::modules::secure_account_storage::read_at(&root, &source)
        .map_err(|_| "account_unavailable")?;
    if account.id != id || account.is_api_key_auth() || account.is_agent_identity_auth() {
        return Err("unsupported_account");
    }
    if account.requires_reauth || !account_has_refresh_token(&account)
        || codex_oauth::is_token_expired(&account.tokens.access_token)
        || codex_oauth::is_id_token_expired(&account.tokens.id_token)
    {
        return Err("account_expired");
    }
    let workspace = seer_workspace(&account.tokens.id_token, &account.tokens.access_token,
                                   account.account_id.as_deref())?;
    sync_identity_from_tokens(&mut account);
    account.account_id = workspace;

    let config_path = profile.join("config.toml");
    let auth_path = profile.join("auth.json");
    seer_validate_profile_auth_file(&config_path)?;
    seer_validate_profile_auth_file(&auth_path)?;
    let config = match fs::read_to_string(config_path) {
        Ok(text) => text.trim_start_matches('\u{feff}').parse::<toml_edit::Document>()
            .map_err(|_| "profile_config")?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => toml_edit::Document::new(),
        Err(_) => return Err("profile_config"),
    };
    if config.get("cli_auth_credentials_store").is_some_and(|item| item.as_str() != Some("file"))
        || config.get("forced_login_method").is_some_and(|item| item.as_str() != Some("chatgpt"))
    {
        return Err("profile_auth_mode");
    }
    let next = build_merged_auth_file_value(profile, &account).map_err(|_| "account_unavailable")?;
    if let Ok(current) = fs::read_to_string(&auth_path) {
        let current = current.trim_start_matches('\u{feff}');
        if let Ok(existing) = serde_json::from_str::<serde_json::Value>(current) {
            if existing == next { return Ok(()); }
            // Retain a newer grant already rotated by this instance for the same identity.
            let identity = |value: &serde_json::Value| {
                let token = value.pointer("/tokens/id_token")?.as_str()?;
                let (email, user_id, _, _, _) = extract_user_info(token).ok()?;
                let access = value.pointer("/tokens/access_token")?.as_str()?;
                let stored = value.pointer("/tokens/account_id").and_then(|v| v.as_str());
                let workspace = seer_workspace(token, access, stored).ok()?;
                Some((user_id.unwrap_or(email), workspace))
            };
            let freshness = |value: &serde_json::Value| {
                chrono::DateTime::parse_from_rfc3339(value.get("last_refresh")?.as_str()?).ok()
            };
            let previous = identity(&existing);
            if previous.is_some() && previous == identity(&next)
                && matches!((freshness(&existing), freshness(&next)), (Some(old), Some(new)) if old > new)
                && existing.pointer("/tokens/access_token").and_then(|v| v.as_str())
                    .is_some_and(|token| !codex_oauth::is_token_expired(token))
            {
                return Ok(());
            }
        }
    }
    let document = serde_json::to_string_pretty(&next).map_err(|_| "account_unavailable")?;
    write_string_atomic(&auth_path, &document).map_err(|_| "write_failed")
}
