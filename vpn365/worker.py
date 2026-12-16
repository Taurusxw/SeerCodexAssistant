"""A private, job-owned 365VPN SDK process. Account bootstrap arrives over stdin."""

import argparse
import json
import os
from pathlib import Path
import re
import sys
from threading import Event
import time

import psutil

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from vpn365.sdk import NativeCore,RESULT_PREFIX,PROJECT,remove_query


def main() -> int:
    parser=argparse.ArgumentParser()
    parser.add_argument('--data-dir',type=Path,required=True)
    parser.add_argument('--catalog',action='store_true')
    parser.add_argument('--job-supervised',action='store_true')
    args=parser.parse_args()
    core=None
    catalog_root=None
    try:
        if args.catalog:
            catalog_root=args.data_dir.resolve()
            if catalog_root.parent!=(PROJECT/'.runtime/vpn365-query').resolve() or not re.fullmatch(r'[0-9a-f]{32}',catalog_root.name):
                catalog_root=None
                raise ValueError('365VPN 地区查询目录无效。')
        packet=json.loads(sys.stdin.buffer.read(12*1024*1024))
        core=NativeCore(args.data_dir,packet)
        if args.catalog:
            print(RESULT_PREFIX+json.dumps({'Status':'ok','Regions':core.regions()},ensure_ascii=False),flush=True)
            return 0
        core.connect(packet['tag'],packet['port'])
        listeners={(item.laddr.ip,item.laddr.port) for item in psutil.Process().net_connections(kind='tcp') if item.status==psutil.CONN_LISTEN}
        required=('127.0.0.1',packet['port'])
        if required not in listeners or not listeners<={required,('::1',packet['port'])}:
            raise ValueError('365VPN 独立代理监听范围不正确，已停止启动。')
        if args.job_supervised:
            # The supervisor assigns the Job before sending bootstrap and watches both ports.
            Event().wait()
            return 0
        while True:
            core.check_reserved_port()
            time.sleep(0.2)
    except (ValueError,OSError,KeyError,TypeError):
        if args.catalog:
            print(RESULT_PREFIX+json.dumps({'Status':'failed','Message':'365VPN 地区读取失败，请在原客户端登录并刷新线路后重试。'},ensure_ascii=False),flush=True)
        return 1
    finally:
        if core is not None:core.close()
        if catalog_root is not None:
            os.chdir(PROJECT)
            try:
                remove_query(catalog_root)
            except OSError as error:
                if getattr(error, "winerror", None) != 32:
                    raise
                # The caller removes the directory after the SDK process exits.


if __name__=='__main__':raise SystemExit(main())
