"""Real SDK sessions in temporary profiles; no Codex GUI is opened or stopped."""

import argparse
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import sys
import time
import uuid
import winreg

import psutil

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from proxy import runtime
from clash.catalog import clash_root
from vpn365.sdk import global_data_root,reserved_ports


def snapshot():
    settings={}
    with winreg.OpenKey(winreg.HKEY_CURRENT_USER,r'Software\Microsoft\Windows\CurrentVersion\Internet Settings') as key:
        for name in ('ProxyEnable','ProxyServer','ProxyOverride','AutoConfigURL'):
            try:settings[name]=winreg.QueryValueEx(key,name)[0]
            except FileNotFoundError:settings[name]=None
    with winreg.OpenKey(winreg.HKEY_CURRENT_USER,r'Software\Microsoft\Windows\CurrentVersion\Internet Settings\Connections') as key:
        for name in ('DefaultConnectionSettings','SavedLegacySettings'):
            try:settings[name+'Flags']=int.from_bytes(winreg.QueryValueEx(key,name)[0][8:12],'little')
            except FileNotFoundError:settings[name+'Flags']=None
    appdata=Path(os.environ['APPDATA'])/'365VPN'
    shared=global_data_root()
    return {'proxy':settings,'vpn':json.loads((appdata/'config.json').read_text()),
            'tun_disabled':(shared/'disabledTun').exists(),
            'helper_port':(shared/'port').read_text().strip() if (shared/'port').exists() else None,
            'interfaces':{name:(item.isup,item.mtu) for name,item in psutil.net_if_stats().items() if any(word in name.lower() for word in ('365','tun','vpn'))}}


def wait_stopped(session):
    deadline=time.monotonic()+8
    while time.monotonic()<deadline:
        if not any(psutil.pid_exists(pid) for pid in session.get('EnginePids',[session['EnginePid']])) and not psutil.pid_exists(session['SupervisorPid']):return
        time.sleep(0.05)
    raise AssertionError('A private session survived cleanup.')


def direct_egress(port=None):
    env={key:value for key,value in os.environ.items() if key.upper() not in {'HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY'}}
    # Resolve IPv4 locally on both legs. A SOCKS-side lookup can choose AAAA despite curl's --ipv4.
    route=['--noproxy','*'] if port is None else ['--noproxy','','--socks5',f'127.0.0.1:{port}']
    result=subprocess.run(['curl.exe',*route,'--ipv4','--max-time','12','--silent','--show-error','https://myip.ipip.net/'],
                          env=env,capture_output=True,timeout=15)
    assert result.returncode==0,result.stderr.decode(errors='replace')
    match=re.search(rb'\b\d{1,3}(?:\.\d{1,3}){3}\b',result.stdout)
    assert match,'The direct egress check did not return an IPv4 address.'
    return match.group()


def main():
    owner=Path(__file__).resolve().parents[1]/'.runtime/vpn365-live-tests'
    root=owner/uuid.uuid4().hex
    root.mkdir(parents=True)
    before=snapshot()
    baseline_egress=direct_egress()
    sessions=[]
    synthetic_owner=None
    try:
        for profile,environment in (('profile-a','365vpn-us'),('profile-b','365vpn-jp')):
            args=argparse.Namespace(environment=environment,state_root=root/profile/'clash-runtime',clash_root=clash_root(),owner_pid=os.getpid())
            session=runtime.start(args)
            sessions.append((args,session))
            assert session['Source']=='365vpn' and session['Port'] not in reserved_ports()
            assert (args.state_root/'sessions'/session['SessionId']/'.config.dat').is_file()
            assert snapshot()==before
        assert sessions[0][1]['Port']!=sessions[1][1]['Port']
        assert sessions[0][1]['RoutingSha256']==sessions[1][1]['RoutingSha256']
        geos=[]
        for args,session in sessions:
            env={key:value for key,value in os.environ.items() if key.upper() not in {'HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY'}}
            result=subprocess.run(['curl.exe','--max-time','15','--silent','--show-error','--socks5-hostname',f'127.0.0.1:{session["Port"]}','https://ipinfo.io/json'],env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=20)
            assert result.returncode==0
            value=json.loads(result.stdout)
            assert direct_egress(session['Port'])==baseline_egress
            geos.append({'environment':args.environment,'country':value.get('country'),'timezone':value.get('timezone'),'port':session['Port']})
        assert [item['country'] for item in geos]==['US','JP']
        wrong=argparse.Namespace(state_root=sessions[1][0].state_root,session=sessions[0][1]['SessionId'])
        runtime.stop(wrong)
        assert all(psutil.pid_exists(session['EnginePid']) for _,session in sessions)
        # Only a transparent child created by this test stands in for an instance owner.
        synthetic_owner=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)'],creationflags=subprocess.CREATE_NO_WINDOW)
        args,session=sessions[1]
        runtime.attach(argparse.Namespace(state_root=args.state_root,session=session['SessionId'],owner_pid=synthetic_owner.pid))
        synthetic_owner.terminate()
        synthetic_owner.wait(timeout=5)
        wait_stopped(session)
        assert psutil.pid_exists(sessions[0][1]['EnginePid'])
        assert not (args.state_root/'sessions'/session['SessionId']).exists()
        args,session=sessions[0]
        runtime.stop(argparse.Namespace(state_root=args.state_root,session=session['SessionId']))
        wait_stopped(session)
        assert not (args.state_root/'sessions'/session['SessionId']).exists()
        assert snapshot()==before
        print(json.dumps({'status':'passed','private_sessions':geos,'direct_egress_matches_host':True,'same_routing_policy':True,'wrong_profile_stop_ignored':True,'owner_exit_cleaned_one_session':True,'global_settings_unchanged':True},ensure_ascii=False))
    finally:
        if synthetic_owner is not None and synthetic_owner.poll() is None:
            synthetic_owner.terminate();synthetic_owner.wait(timeout=5)
        for args,session in sessions:
            runtime.stop(argparse.Namespace(state_root=args.state_root,session=session['SessionId']))
        assert snapshot()==before
        if root.resolve().parent!=owner.resolve():raise ValueError('Live test cleanup escaped its owner.')
        shutil.rmtree(root)


if __name__=='__main__':main()
