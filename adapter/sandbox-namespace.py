"""Give one Codex profile independent elevated-sandbox resources.

Resource identities are per profile. The upstream ACL, token, ownership and
provisioning checks remain intact. An account-scoped WFP sublayer enforces the
offline network policy even when Windows Firewall profiles are disabled.
"""
from __future__ import annotations
import argparse
import hashlib
import json
from pathlib import Path
import re
import uuid

REVISION = 2
UUID_NAMESPACE = uuid.UUID('540d0e65-8ea8-448f-91a3-76150912d637')


def describe(profile: Path) -> dict:
    canonical = str(profile.resolve()).rstrip('\\/').casefold()
    key = hashlib.sha256(canonical.encode('utf-8')).hexdigest()[:10]
    return {'revision': REVISION, 'profile': canonical, 'namespace': key,
            'offline_account': 'SCA' + key + 'Off',
            'online_account': 'SCA' + key + 'On',
            'group': 'SCASandbox' + key}


def guid(key: str, identity: str) -> str:
    value = uuid.uuid5(UUID_NAMESPACE, key + ':' + identity).hex
    return '0x' + '_'.join((value[:8], value[8:12], value[12:16], value[16:20], value[20:]))


def apply(source: Path, profile: Path) -> dict:
    info = describe(profile)
    key = info['namespace']
    base = source / 'codex-rs/windows-sandbox-rs/src'
    marker = source / '.seer-sandbox-namespace.json'
    if not base.is_dir():
        raise ValueError('The source checkout has no supported Windows sandbox crate.')
    template_path = Path(__file__).with_name('sandbox-offline-network.rs')
    template = template_path.read_text(encoding='utf-8')
    template_hash = hashlib.sha256(template_path.read_bytes()).hexdigest()
    if marker.exists():
        previous = json.loads(marker.read_text(encoding='utf-8'))
        if previous.get('profile') != info['profile'] or previous.get('revision') != REVISION or previous.get('network_template_sha256') != template_hash:
            raise ValueError('This source checkout belongs to a different sandbox profile or patch revision.')
        for relative, expected in previous['files'].items():
            if hashlib.sha256((base / relative).read_bytes()).hexdigest() != expected:
                raise ValueError('The sandbox source changed after namespacing: ' + relative)
        return previous
    texts = {path: path.read_text(encoding='utf-8') for path in base.rglob('*.rs')}
    replacements = {
        'CodexSandboxOffline': info['offline_account'],
        'CodexSandboxOnline': info['online_account'],
        'CodexSandboxUsers': info['group'],
        'SOFTWARE\\OpenAI\\Codex\\WindowsSandboxService':
            'SOFTWARE\\Synsure\\CodexAssistant\\WindowsSandbox\\' + key,
        'OpenAI.CodexSandbox': 'Synsure.CodexSandbox.' + key,
        'CodexSandboxService': 'SeerCodexSandbox.' + key,
        'codex_sandbox_offline_': 'seer_' + key + '_offline_',
        'codex_wfp_': 'seer_' + key + '_wfp_',
        'Codex Windows Sandbox WFP': 'Seer Codex Sandbox ' + key + ' WFP',
        'sandbox_users.json': 'sandbox_users_' + key + '.json',
        'setup_marker.json': 'setup_marker_' + key + '.json',
    }
    critical = {
        'setup.rs': ('pub const OFFLINE_USERNAME: &str = "CodexSandboxOffline";',
                     'pub const ONLINE_USERNAME: &str = "CodexSandboxOnline";'),
        'winutil.rs': ('pub const SANDBOX_USERS_GROUP: &str = "CodexSandboxUsers";',),
        'runtime_ownership.rs': ('SOFTWARE\\OpenAI\\Codex\\WindowsSandboxService\\RegisteredCore',),
        'installation_record.rs': ('SOFTWARE\\OpenAI\\Codex\\WindowsSandboxService',),
        'setup_provisioning.rs': ('registered Core owns these sandbox accounts; helper provisioning is not permitted',),
    }
    for relative, anchors in critical.items():
        text = texts.get(base / relative, '')
        for anchor in anchors:
            if text.count(anchor) != 1:
                raise ValueError('Unsupported sandbox source contract: ' + relative + ' / ' + anchor)
    joined = '\n'.join(texts.values())
    for old in replacements:
        if old not in joined:
            raise ValueError('Missing sandbox resource identity: ' + old)
    planned = {}
    for path, original in texts.items():
        updated = original
        for old, new in replacements.items():
            updated = updated.replace(old, new)
        if path == base / 'wfp.rs':
            for name in ('PROVIDER_KEY', 'SUBLAYER_KEY'):
                pattern = r'(const ' + name + r': GUID = GUID::from_u128\()(0x[0-9a-f_]+)(\);)'
                updated, count = re.subn(pattern, lambda m: m[1] + guid(key, name) + m[3], updated)
                if count != 1:
                    raise ValueError('Unsupported WFP identity: ' + name)
        elif path == base / 'wfp/filter_specs.rs':
            pattern = r'(key: GUID::from_u128\()(0x[0-9a-f_]+)(\),\s*name: "([^"]+)")'
            updated, count = re.subn(pattern, lambda m: m[1] + guid(key, m[4]) + m[3], updated)
            if count != 12:
                raise ValueError('The upstream WFP filter set changed; review its resource identities before building.')
        if path == base / 'wfp.rs':
            hook = 'mod filter_specs;'
            if updated.count(hook) != 1:
                raise ValueError('Unsupported WFP module declaration.')
            updated = updated.replace(hook, hook + '\nmod offline_network;\npub(crate) use offline_network::install as install_offline_network_filters;')
            hook = '    let mut transaction = engine.begin_transaction()?;\n    for spec in FILTER_SPECS {'
            if updated.count(hook) != 1:
                raise ValueError('Unsupported WFP cleanup lifecycle.')
            updated = updated.replace(hook, '    let mut transaction = engine.begin_transaction()?;\n    offline_network::remove(engine.handle)?;\n    for spec in FILTER_SPECS {')
        elif path == base / 'setup_provisioning.rs':
            hook = '    let proxy_allowlist_result = firewall::ensure_offline_proxy_allowlist('
            if updated.count(hook) != 1:
                raise ValueError('Unsupported offline firewall provisioning lifecycle.')
            replacement = """    crate::wfp::install_offline_network_filters(
        &payload.offline_username, &payload.proxy_ports, payload.allow_local_binding,
    ).map_err(|err| anyhow::Error::new(SetupFailure::new(
        SetupErrorCode::HelperFirewallRuleCreateOrAddFailed,
        format!("install offline WFP restrictions failed: {err}"),
    )))?;
""" + hook
            updated = updated.replace(hook, replacement)
        elif path == base / 'setup.rs':
            pattern = r'(pub const SETUP_VERSION: u32 = )(\d+)(;)'
            updated, count = re.subn(pattern, lambda m: m[1] + str(int(m[2]) * 1000 + REVISION) + m[3], updated)
            if count != 1:
                raise ValueError('Unsupported sandbox setup version.')
        if updated != original:
            planned[path] = updated
    network_path = base / 'wfp/offline_network.rs'
    if network_path.exists():
        raise ValueError('The source already has an untracked offline network module.')
    planned[network_path] = (template.replace('@NAMESPACE@', key)
                            .replace('@SUBLAYER_GUID@', guid(key, 'OFFLINE_SUBLAYER'))
                            .replace('@FILTER_BASE@', guid(key, 'OFFLINE_FILTER_BASE')))
    # Preflight the full transformation before writing any source file.
    combined = '\n'.join(planned.get(path, original) for path, original in texts.items())
    for old in replacements:
        if old in combined:
            raise ValueError('A shared resource identity remains: ' + old)
    for path, updated in planned.items():
        path.write_text(updated, encoding='utf-8', newline='\n')
    info['network_template_sha256'] = template_hash
    info['files'] = {str(path.relative_to(base)).replace('\\', '/'):
                     hashlib.sha256(path.read_bytes()).hexdigest() for path in planned}
    marker.write_text(json.dumps(info, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    return info


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument('--profile', required=True, type=Path)
    parser.add_argument('--source', type=Path)
    args = parser.parse_args()
    result = apply(args.source.resolve(), args.profile) if args.source else describe(args.profile)
    print(json.dumps(result, ensure_ascii=False))


if __name__ == '__main__':
    main()
