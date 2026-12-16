import base64
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import types
import unittest
from unittest.mock import patch
import uuid

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from vpn365 import sdk, worker


class SdkBoundaryTests(unittest.TestCase):
    def setUp(self):
        self.owner=sdk.PROJECT/'.runtime/vpn365-unit-tests'
        self.root=self.owner/uuid.uuid4().hex
        self.root.mkdir(parents=True)
        self.addCleanup(self.cleanup)
        self.global_root=self.root/'programdata/365VPN'
        self.global_root.mkdir(parents=True)

    def cleanup(self):
        if self.root.resolve().parent!=self.owner.resolve():raise ValueError('Fixture cleanup escaped its owner.')
        shutil.rmtree(self.root)

    def test_job_owned_worker_leaves_port_watch_with_supervisor(self):
        port = 45001
        listener = types.SimpleNamespace(laddr=types.SimpleNamespace(ip='127.0.0.1', port=port),
                                         status=worker.psutil.CONN_LISTEN)
        for supervised in (True, False):
            with self.subTest(supervised=supervised), patch.object(worker, 'NativeCore') as native, \
                    patch.object(worker, 'Event') as event, patch.object(worker.psutil, 'Process') as process:
                args = ['worker', '--data-dir', str(self.root)]
                if supervised:
                    args.append('--job-supervised')
                packet = json.dumps({'tag': 'fixture', 'port': port}).encode()
                process.return_value.net_connections.return_value = [listener]
                native.return_value.check_reserved_port.side_effect = ValueError('fixture port conflict')
                with patch.object(sys, 'argv', args), patch.object(sys, 'stdin', types.SimpleNamespace(buffer=io.BytesIO(packet))):
                    self.assertEqual(worker.main(), 0 if supervised else 1)
                native.return_value.connect.assert_called_once_with('fixture', port)
                if supervised:
                    event.return_value.wait.assert_called_once_with()
                    native.return_value.check_reserved_port.assert_not_called()
                else:
                    event.assert_not_called()
                    native.return_value.check_reserved_port.assert_called_once_with()
                native.return_value.close.assert_called_once_with()

    def test_global_helper_ports_are_excluded_and_bad_record_is_rejected(self):
        self.assertEqual(sdk.reserved_ports(self.global_root),{57777})
        (self.global_root/'port').write_text('60123\n')
        self.assertEqual(sdk.reserved_ports(self.global_root),{57777,60123})
        (self.global_root/'port').write_text('not-a-port')
        with self.assertRaisesRegex(ValueError,'全局服务端口'):sdk.reserved_ports(self.global_root)

    def test_worker_accepts_only_the_expected_loopback_listeners(self):
        port=45001
        cases=(
            ([('127.0.0.1',port)],True),
            ([('::1',port),('127.0.0.1',port)],True),
            ([],False),
            ([('::1',port)],False),
            ([('0.0.0.0',port)],False),
            ([('127.0.0.1',port),('::',port)],False),
            ([('127.0.0.1',port),('192.168.1.2',port)],False),
            ([('127.0.0.1',port),('::1',port+1)],False),
            ([('127.0.0.1',port+1)],False),
        )
        for listeners,accepted in cases:
            with self.subTest(listeners=listeners), patch.object(worker,'NativeCore') as native, \
                    patch.object(worker,'Event') as event, patch.object(worker.psutil,'Process') as process:
                process.return_value.net_connections.return_value=[
                    types.SimpleNamespace(laddr=types.SimpleNamespace(ip=ip,port=value),status=worker.psutil.CONN_LISTEN)
                    for ip,value in listeners]
                packet=json.dumps({'tag':'fixture','port':port}).encode()
                with patch.object(sys,'argv',['worker','--data-dir',str(self.root),'--job-supervised']), \
                        patch.object(sys,'stdin',types.SimpleNamespace(buffer=io.BytesIO(packet))):
                    self.assertEqual(worker.main(),0 if accepted else 1)
                self.assertEqual(event.return_value.wait.call_count,int(accepted))
                native.return_value.close.assert_called_once_with()

    def test_port_watch_reads_only_when_the_record_changes(self):
        path = self.global_root / "port"
        path.write_text("60123")
        watch = sdk.ReservedPortWatch(self.global_root)
        with patch.object(Path, "read_text", autospec=True, side_effect=Path.read_text) as read:
            for _ in range(100):
                self.assertEqual(watch.ports(), {57777, 60123})
            self.assertEqual(read.call_count, 1)
            replacement = self.global_root / "port.tmp"
            replacement.write_text("60124")
            replacement.replace(path)
            self.assertEqual(watch.ports(), {57777, 60124})
            self.assertEqual(read.call_count, 2)
            path.write_text("invalid")
            with self.assertRaisesRegex(ValueError, "全局服务端口"):
                watch.ports()
            path.unlink()
            self.assertEqual(watch.ports(), {57777})

    def test_each_verified_core_uses_its_own_startup_version(self):
        program=self.root/'programs/365VPN'
        program.mkdir(parents=True)
        dll=program/'core.dll'
        data_by_version = {'26.11.9': b'previous verified core', '26.11.23': b'current verified core'}
        versions = {hashlib.sha256(data).hexdigest().upper(): version for version, data in data_by_version.items()}
        expected = dict(sdk.COMPATIBILITY, app_version_by_core_sha256=versions)
        with patch.dict(os.environ,{'ProgramW6432':str(program.parent)}), patch.object(sdk,'COMPATIBILITY',expected), \
                patch.object(sdk.NativeCore,'_configure_environment'), patch.object(sdk.ctypes,'CDLL') as load:
            for digest, version in versions.items():
                dll.write_bytes(data_by_version[version])
                packet = {'core_sha256': digest, 'global_data_root': str(self.global_root),
                          'cache_b64': base64.b64encode(b'fixture').decode('ascii')}
                native = sdk.NativeCore(self.root, packet)
                try:
                    load.assert_called_with(str(dll))
                    encoded = load.return_value.Startup.call_args.args[1]
                    self.assertEqual(json.loads(base64.b64decode(encoded[::-1]))['appVersion'], version)
                finally:
                    native.close()
            previous = hashlib.sha256(data_by_version['26.11.9']).hexdigest().upper()
            with self.assertRaisesRegex(ValueError,'准备线路时已更新'):
                sdk.installed_core(previous)
            dll.write_bytes(b'changed native ABI')
            with self.assertRaisesRegex(ValueError,'版本已变化'):sdk.installed_core()

    def test_proxy_bridge_is_preferred_and_has_its_own_verified_exports(self):
        program = self.root / 'programs/365VPN'
        program.mkdir(parents=True)
        legacy = program / 'core.dll'
        bridge = program / '365vpn.dll'
        legacy_data = b'verified legacy core'
        bridge_data = b'verified proxy bridge'
        legacy.write_bytes(legacy_data)
        bridge.write_bytes(bridge_data)
        legacy_digest = hashlib.sha256(legacy_data).hexdigest().upper()
        bridge_digest = hashlib.sha256(bridge_data).hexdigest().upper()
        expected = dict(sdk.COMPATIBILITY,
                        app_version_by_core_sha256={legacy_digest:'26.11.23'},
                        app_version_by_bridge_sha256={bridge_digest:'26.11.27'})
        with patch.dict(os.environ,{'ProgramW6432':str(program.parent)}), patch.object(sdk,'COMPATIBILITY',expected), \
                patch.object(sdk.NativeCore,'_configure_environment'), patch.object(sdk.ctypes,'CDLL') as load:
            packet = {'core_sha256':bridge_digest,'global_data_root':str(self.global_root),
                      'cache_b64':base64.b64encode(b'fixture').decode('ascii')}
            native = sdk.NativeCore(self.root,packet)
            try:
                load.assert_called_once_with(str(bridge))
                library = load.return_value
                library.v365_SetAppDirectory.assert_called_once_with(str(self.root.resolve()).encode())
                (encoded,) = library.v365_Startup.call_args.args
                self.assertEqual(json.loads(base64.b64decode(encoded[::-1]))['appVersion'],'26.11.27')
                self.assertIs(native.core.Connect,library.v365_StartProxy)
                self.assertIs(native.core.GetState,library.v365_GetProxyState)
                library.v365_SetProxyAllowLAN.assert_called_once_with(False)
                library.v365_SetProxyAllowIPv6.assert_called_once_with(False)
                library.v365_StopProxy.return_value = None
                native.port = 41234
            finally:
                native.close()
            library.v365_StopProxy.assert_called_once()
            bridge.write_bytes(legacy_data)
            with self.assertRaisesRegex(ValueError,'版本已变化'):
                sdk.installed_core()
            bridge.unlink()
            self.assertEqual(sdk.installed_core(legacy_digest),legacy)

    def test_bootstrap_stays_out_of_worker_arguments_and_rejects_shared_port(self):
        appdata=self.root/'appdata/365VPN'
        appdata.mkdir(parents=True)
        private=b'fixture-encrypted-account-cache'
        (appdata/'.config.dat').write_bytes(private)
        digest = hashlib.sha256(b'fixture core').hexdigest().upper()
        with patch.dict(os.environ,{'APPDATA':str(appdata.parent),'PROGRAMDATA':str(self.global_root.parent)}),patch.object(sdk,'_verified_core',return_value=(self.root/'core.dll',digest)):
            with self.assertRaisesRegex(ValueError,'全局服务冲突'):sdk.prepare_worker('backend-us',57777)
            packet=sdk.prepare_worker('backend-us',41234)
        self.assertEqual(base64.b64decode(packet['cache_b64']),private)
        self.assertEqual(packet['core_sha256'],digest)
        arguments=sdk.worker_command(self.root)
        self.assertNotIn(packet['cache_b64'],' '.join(arguments))
        self.assertNotIn(private.decode(),' '.join(arguments))

    def test_public_regions_preserve_native_tags_without_account_fields(self):
        native=sdk.NativeCore.__new__(sdk.NativeCore)
        data={'access_token':'fixture-token-not-for-output','user':{'email':'fixture@example.test'},
              'servers':{'backend-us':{'name':'美国','iso_code':'US'},'backend-jp':{'name':'日本','iso_code':'JP'}}}
        native.core=types.SimpleNamespace(GetCachedAppData=lambda:json.dumps(data).encode())
        native._take_string=lambda value:value
        rows=native.regions()
        self.assertEqual(rows[0],{'Tag':'backend-us','Label':'美国','Country':'US'})
        self.assertNotIn('fixture-token',json.dumps(rows))
        self.assertNotIn('fixture@example',json.dumps(rows))
        data['user']['is_expired']=True
        with self.assertRaisesRegex(ValueError,'账号线路可用'):native.regions()

    def test_connect_uses_native_tag_global_mode_and_private_port(self):
        native=sdk.NativeCore.__new__(sdk.NativeCore)
        native.global_root=self.global_root
        native._port_watch=sdk.ReservedPortWatch(native.global_root)
        native.port=None
        native.regions=lambda:[{'Tag':'backend-us','Label':'美国','Country':'US'}]
        calls=[]
        native.core=types.SimpleNamespace(Connect=lambda *arguments:calls.append(arguments) or b'',
            GetState=lambda:json.dumps({'connected':True,'selectTag':'backend-us','mode':'global'}).encode())
        native._take_string=lambda value:value
        with self.assertRaisesRegex(ValueError,'地区已变化'):native.connect('美国',42345)
        with self.assertRaisesRegex(ValueError,'全局服务冲突'):native.connect('backend-us',57777)
        self.assertEqual(calls,[])
        native.connect('backend-us',42345)
        self.assertEqual(calls,[(b'backend-us',b'global',42345)])
        self.assertEqual(native.port,42345)

    def test_catalog_output_ignores_native_noise_and_removes_its_private_cache(self):
        rows=[{'Tag':'backend-us','Label':'美国','Country':'US'}]
        def completed(arguments,**options):
            root=Path(options['cwd'])
            (root/'.config.dat').write_bytes(b'fixture-encrypted-cache')
            self.assertIn(b'cache_b64',options['input'])
            reply=sdk.RESULT_PREFIX+json.dumps({'Status':'ok','Regions':rows})
            return types.SimpleNamespace(returncode=0,stdout=('native private fixture noise\n'+reply+'\n').encode())
        with patch.object(sdk,'PROJECT',self.root),patch.object(sdk,'_bootstrap',return_value={'cache_b64':'Zml4dHVyZQ=='}),patch.object(sdk.subprocess,'run',side_effect=completed):
            self.assertEqual(sdk.read_regions(),rows)
        self.assertEqual(list((self.root/'.runtime/vpn365-query').iterdir()),[])

    def test_terminated_worker_cannot_leave_its_encrypted_input_cache(self):
        path=self.root/'.config.dat'
        ready=self.root/'cache-ready'
        code='from pathlib import Path; import sys,time; from vpn365.sdk import _CredentialCache; cache=_CredentialCache(Path(sys.argv[1]),b"fixture-encrypted-login-cache"); Path(sys.argv[2]).write_text("ready"); time.sleep(60)'
        process=subprocess.Popen([sys.executable,'-B','-c',code,str(path),str(ready)],cwd=sdk.PROJECT,creationflags=subprocess.CREATE_NO_WINDOW)
        try:
            deadline=time.monotonic()+5
            while not ready.exists() and time.monotonic()<deadline:
                if process.poll() is not None:break
                time.sleep(0.02)
            self.assertTrue(ready.exists())
            self.assertTrue(path.exists())
            process.terminate()
            process.wait(timeout=5)
            self.assertFalse(path.exists())
        finally:
            if process.poll() is None:process.terminate();process.wait(timeout=5)


if __name__=='__main__':unittest.main()
