"""Build a private-data-free, relocatable Windows runtime from an explicit allowlist."""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import shutil
import uuid
import zipfile

ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / '.runtime' / 'portable-build'
NAME = '雪花Codex助手_便携版'


def copy(source: str, target: Path, destination: str | None = None) -> None:
    origin = ROOT / source
    if not origin.is_file() or origin.is_symlink():
        raise RuntimeError(f'Expected a regular source file: {source}')
    output = target / (destination or source)
    output.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(origin, output)


def ps_edit(path: Path, before: str, after: str, count: int = 1) -> None:
    text = path.read_text(encoding='utf-8-sig')
    if before not in text:
        raise RuntimeError(f'Portable patch no longer matches {path.name}')
    path.write_bytes(b'\xef\xbb\xbf' + text.replace(before, after, count).replace('\n', '\r\n').encode('utf-8'))


def populate_stage(stage: Path) -> None:
    app = stage / 'app'
    app.mkdir(parents=True)
    for name in ('desktop-start.ps1', 'launcher-core.ps1', 'launcher-ui.ps1', 'start-codex1.ps1', 'codex1-icon.ico'):
        copy(name, app)
    # User profiles, .runtime, source checkouts, tests and local documents are never inputs.
    for folder in ('ui', 'instances', 'proxy', 'clash', 'vpn365', 'diagnostics', 'maintenance', 'modeltrace', 'chat-bridge', 'repair'):
        for source in sorted((ROOT / folder).rglob('*')):
            relative = source.relative_to(ROOT)
            if any(p in {'__pycache__', '.git', 'node_modules', '.runtime'} for p in relative.parts):
                continue
            if source.is_file() and not source.name.startswith('test') and source.suffix in {'.ps1', '.py', '.mjs', '.json', '.xaml'}:
                copy(relative.as_posix(), app)
    for name in ('adapter/sandbox-runtime.ps1', 'strict-network/winjob.py', 'standalone-helper/package-launcher.ps1',
                 'third_party/ModelTrace/fingerprint.py', 'third_party/ModelTrace/data/unified_bank.json',
                 'third_party/ModelTrace/LICENSE', 'third_party/webcodex/LICENSE',
                 'third_party/webcodex/runtime/release.json'):
        copy(name, app)
    for name in ('webcodex.exe', 'webcodex-server.exe', 'webcodex-runner.exe'):
        copy('third_party/webcodex/runtime/' + name, app)
    copy('distribution/portable-core.ps1', app, 'portable-core.ps1')
    copy('distribution/portable-state.py', app, 'portable-state.py')
    copy('distribution/portable-settings.json', app, 'portable-settings.json')
    # No original subscriptions, preset names, country/IP history or routing customizations.
    (app / 'clash/presets.json').write_text('{"environments": []}\n', encoding='utf-8')
    policy = {'schema_version': 1, 'version': 'portable-1', 'rules': [
        'DOMAIN,localhost,DIRECT', 'IP-CIDR,127.0.0.0/8,DIRECT,no-resolve',
        'IP-CIDR,10.0.0.0/8,DIRECT,no-resolve', 'IP-CIDR,172.16.0.0/12,DIRECT,no-resolve',
        'IP-CIDR,192.168.0.0/16,DIRECT,no-resolve', 'GEOIP,CN,DIRECT', 'MATCH,PROXY']}
    (app / 'proxy/routing-rules.json').write_text(json.dumps(policy, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    for source in app.rglob('*'):
        if source.suffix in {'.ps1', '.py', '.json', '.mjs', '.xaml'}:
            bom = source.read_bytes().startswith(b'\xef\xbb\xbf')
            text = source.read_text(encoding='utf-8-sig').replace('ea-us', 'custom-1').replace('ytoo-us-02', 'custom-2')
            source.write_bytes((b'\xef\xbb\xbf' if bom else b'') + text.encode('utf-8'))
    with (app / 'launcher-core.ps1').open('a', encoding='utf-8') as stream:
        stream.write("\n. (Join-Path $PSScriptRoot 'portable-core.ps1')\n")
    ps_edit(app / 'proxy/ui.ps1', "    if ($Candidate.Source -eq '365vpn')",
            "    if ($Candidate.Source -eq 'system') { return 'system' }\n    if ($Candidate.Source -eq '365vpn')")
    ps_edit(app / 'proxy/ui.ps1',
            "$sourcePicker.ItemsSource = @([pscustomobject]@{Id='clash';Label='Clash 线路'}, [pscustomobject]@{Id='365vpn';Label='365VPN'})",
            "$sourcePicker.ItemsSource = @([pscustomobject]@{Id='system';Label='现有网络 / 自定义代理'},[pscustomobject]@{Id='clash';Label='我的 Clash 线路'},[pscustomobject]@{Id='365vpn';Label='我的 365VPN'})")
    ps_edit(app / 'proxy/ui.ps1', "$resolved.StatusText = '已关联时区'",
            "$resolved.StatusText = if($Context.EnvironmentId -eq 'portable-native'){'使用系统时区'}else{'已关联时区'}")
    ps_edit(app / 'proxy/ui.ps1', "$candidateCountText.Text = if ($state.Source -eq '365vpn')",
            "$candidateCountText.Text = if($state.Source -eq 'system'){'官方后端 · 当前网络'}elseif ($state.Source -eq '365vpn')")
    ps_edit(app / 'proxy/ui.ps1', "Set-LauncherStatus -Title '套装已载入' -Detail '启动时会核验线路出口并匹配时区。'",
            "if($state.Source -eq 'system'){Set-LauncherStatus -Title '可以直接启动' -Detail '使用本机官方 Codex、当前账号与网络设置。'}else{Set-LauncherStatus -Title '套装已载入' -Detail '启动时会核验线路出口并匹配时区。'}")
    ps_edit(app / 'instances/tasks-ui.ps1', "$detail=if($data.LaunchMode -eq 'basic')",
            "$detail=if($data.LaunchMode -eq 'portable'){'使用官方后端，账号和网络由本机配置。'}elseif($data.LaunchMode -eq 'basic')")
    ps_edit(app / 'ui/pages/launch.xaml', '时区随线路匹配。',
            '现有网络使用系统时区，独立线路按出口匹配。')
    ps_edit(app / 'ui/theme.xaml', 'Text="代理 "', 'Text="网络 "')
    ps_edit(app / 'ui/workspace.ps1', '启动时核对版本和沙盒兼容性。', '便携版默认使用本机官方后端。')
    ps_edit(app / 'ui/pages/repair.xaml', '<CheckBox x:Name="BuildAdapterCheck"',
            '<CheckBox x:Name="BuildAdapterCheck" Visibility="Collapsed"')
    python = app / 'runtime/python'
    python.mkdir(parents=True)
    archive = WORK / 'downloads/python-3.13.17-embed-amd64.zip'
    if hashlib.file_digest(archive.open('rb'), 'sha256').hexdigest() != '9e35319bffedab8b36ad44d8f377cb4f1733bcec257a0b6d04d94f01486ddb38':
        raise RuntimeError('Official Python archive integrity check failed')
    with zipfile.ZipFile(archive) as source:
        source.extractall(python)
    site = python / 'Lib/site-packages'
    site.mkdir(parents=True)
    wheels = sorted((WORK / 'wheels').glob('*.whl'))
    if len(wheels) != 5:
        raise RuntimeError('Expected five pinned runtime wheels')
    for wheel in wheels:
        with zipfile.ZipFile(wheel) as source:
            source.extractall(site)
    (python / 'python313._pth').write_text('python313.zip\n.\nLib/site-packages\n../..\nimport site\n', encoding='utf-8')
    binaries = WORK / 'rust/release'
    helper = app / 'standalone-helper/package-launchers/portable/codex-instance-helper.exe'
    helper.parent.mkdir(parents=True)
    shutil.copyfile(binaries / 'codex-instance-helper.exe', helper)
    activation = {'schema_version': 1, 'relative_path': 'package-launchers/portable/codex-instance-helper.exe',
                  'sha256': hashlib.file_digest(helper.open('rb'), 'sha256').hexdigest()}
    (app / 'standalone-helper/package-launcher-active.json').write_text(json.dumps(activation, indent=2) + '\n', encoding='utf-8')
    shutil.copyfile(binaries / 'seer-portable.exe', stage / '雪花Codex助手.exe')
    for filename in ('使用说明.md', '第三方组件与许可.md'):
        copy('distribution/' + filename, stage, filename)
    # Keep the modified launcher sources and upstream notices beside their license.
    for name in ('Cargo.toml', 'Cargo.lock', 'src/main.rs', 'src/cockpit_package_launcher.rs',
                 'src/instance_launch.rs', 'src/bin/seer-portable.rs', 'cockpit-upstream/README.upstream.md'):
        copy('standalone-helper/' + name, stage, 'licenses/Cockpit-Tools/' + name)
    cc = WORK / 'downloads/CC-BY-NC-SA-4.0.txt'
    if not cc.is_file():
        raise RuntimeError('Cockpit license text is missing')
    shutil.copyfile(cc, stage / 'licenses/Cockpit-Tools/CC-BY-NC-SA-4.0.txt')
    # New PowerShell files with Chinese UI text must use a BOM under Windows PowerShell 5.1.
    for path in app.rglob('*.ps1'):
        text = path.read_text(encoding='utf-8-sig')
        path.write_bytes(b'\xef\xbb\xbf' + text.replace('\r\n', '\n').replace('\n', '\r\n').encode('utf-8'))


def make_stage() -> Path:
    work = WORK.resolve()
    if not work.is_relative_to((ROOT / '.runtime').resolve()) or work == (ROOT / '.runtime').resolve():
        raise RuntimeError('Portable staging root is outside the project runtime')
    identifier = uuid.uuid4().hex
    holder = work / ('stage-' + identifier)
    stage = holder / NAME
    pending = work / ('.stage-path-' + identifier + '.tmp')
    work.mkdir(parents=True, exist_ok=True)
    holder.mkdir()
    try:
        populate_stage(stage)
        with pending.open('x', encoding='utf-8') as stream:
            stream.write(str(stage))
        pending.replace(work / 'stage-path.txt')
    except BaseException as error:
        try:
            pending.unlink(missing_ok=True)
            if holder.resolve() == holder and not holder.is_symlink() and not holder.is_junction():
                shutil.rmtree(holder)
        except OSError as cleanup_error:
            error.add_note(f'Could not remove this build staging directory: {cleanup_error}')
        raise
    return stage


if __name__ == '__main__':
    print(make_stage())
