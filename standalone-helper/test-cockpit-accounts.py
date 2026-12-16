"""Exercise the account component with synthetic data. Optionally check the installed Codex parser."""

import argparse
import base64
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import time


def write_json(path, data):
    path.write_text(json.dumps(data), encoding="utf-8")


def fixture(prefix, plan, now, expires, *, same_user=None):
    user = same_user or prefix
    email = f"{user}.fixture@example.test"
    identity = {
        "chatgpt_user_id": f"user-{user}",
        "chatgpt_plan_type": plan,
        "chatgpt_account_id": f"workspace-{prefix}",
    }
    if not same_user:
        identity["account_id"] = identity["chatgpt_account_id"]
    claims = {"email": email, "exp": expires, "https://api.openai.com/auth": identity}
    payload = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
    token = f"e30.{payload}.fixture"
    return {
        "id": prefix,
        "email": email,
        "plan_type": plan,
        "created_at": now,
        "last_used": now,
        "token_updated_at": now,
        "tokens": {"id_token": token, "access_token": token, "refresh_token": "fixture-refresh"},
    }


def write_active_index(path, accounts):
    # Cockpit 1.6.2 keeps the legacy JSON after switching to the SQLite index.
    state = {"source": 1, "stamp": None, "offset": 0, "position": len(accounts),
             "version": "1.0", "detail_schema": 2, "revision": 1, "current_id": accounts[0]["id"],
             "in_accounts": False, "next_item": False, "saw_accounts": True, "complete": True}
    connection = sqlite3.connect(path)
    try:
        connection.executescript("""
            PRAGMA user_version = 4;
            CREATE TABLE account_index_state(singleton INTEGER PRIMARY KEY, state TEXT NOT NULL);
            CREATE TABLE summaries(source INTEGER, position INTEGER, account_id TEXT, email TEXT,
                name TEXT, created_at INTEGER, last_used INTEGER, plan_type TEXT, subscription_active_until TEXT,
                provider_login TEXT, provider_user_id TEXT, payload TEXT, PRIMARY KEY(source,position));
        """)
        connection.execute("INSERT INTO account_index_state VALUES(1, ?)", (json.dumps(state),))
        for position, account in enumerate(accounts):
            connection.execute("INSERT INTO summaries(source, position, account_id, email, created_at, last_used, plan_type) "
                               "VALUES (1, ?, ?, ?, ?, ?, ?)", (position, account["id"], account["email"],
                               account["created_at"], account["last_used"], account["plan_type"]))
        connection.commit()
    finally:
        connection.close()


def run_tests(helper, codex, scratch):
    with TemporaryDirectory(prefix="Cockpit accounts ", dir=scratch) as directory:
        root = Path(directory)
        store, target, sibling = [root / name for name in ("cockpit", "中文 实例", "other profile")]
        details = store / "codex_accounts"
        for path in (details, target, sibling):
            path.mkdir(parents=True)
        now = int(time.time())
        active = fixture("valid", "plus", now, now + 72 * 3600)
        expired = fixture("expired", "free", now, now - 3600)
        accounts = (active, expired)
        for account in accounts:
            write_json(details / f'{account["id"]}.json', account)
        index = store / "codex_accounts.json"
        write_json(index, {
            "version": "1.0",
            "detail_schema_version": 2,
            "current_account_id": "expired",
            "accounts": [{key: entry[key] for key in ("id", "email", "plan_type", "created_at", "last_used")}
                         for entry in accounts],
        })
        source = {path: path.read_bytes() for path in [index, *details.iterdir()]}
        config = target / "config.toml"
        config.write_bytes(b'model = "gpt-5.5"\n')
        sibling_auth = sibling / "auth.json"
        sibling_auth.write_bytes(b"untouched-sibling")
        auth_path = target / "auth.json"
        env = dict(os.environ, COCKPIT_TOOLS_DATA_DIR=str(store))

        def invoke(*args):
            result = subprocess.run([helper, *args], env=env, capture_output=True, check=True, timeout=10)
            assert not result.stderr
            assert all(entry["email"].encode() not in result.stdout for entry in accounts)
            assert b"fixture-refresh" not in result.stdout
            return json.loads(result.stdout)

        assert len(invoke("list")["accounts"]) == 2 and not auth_path.exists()
        assert invoke("apply", target, "../expired") == {"status": "invalid_request"}
        assert invoke("apply", target, "missing") == {"status": "account_missing"}
        assert invoke("apply", target, "expired") == {"status": "account_expired"}
        assert not auth_path.exists()
        assert invoke("apply", target, "valid") == {"status": "ok"}
        applied = auth_path.read_bytes()
        assert json.loads(applied)["tokens"]["refresh_token"] == active["tokens"]["refresh_token"]
        assert invoke("apply", target, "expired") == {"status": "account_expired"}
        assert auth_path.read_bytes() == applied and sibling_auth.read_bytes() == b"untouched-sibling"
        assert config.read_bytes() == b'model = "gpt-5.5"\n'
        config.write_bytes(b'cli_auth_credentials_store = "keyring"\n')
        assert invoke("apply", target, "valid") == {"status": "profile_auth_mode"}
        assert auth_path.read_bytes() == applied
        config.write_bytes(b'cli_auth_credentials_store = "file"\n')
        if codex:
            result = subprocess.run(
                [codex, "login", "status"], env=dict(os.environ, CODEX_HOME=str(target),
                                                    CODEX_SQLITE_HOME=str(target)),
                capture_output=True, check=True, timeout=20,
            )
            assert b"ChatGPT" in result.stdout + result.stderr
        accounts = (fixture("one", "team", now, now + 86400, same_user="member"),
                    fixture("two", "team", now - 120, now + 86400, same_user="member"))
        for account in accounts:
            path = details / f'{account["id"]}.json'
            write_json(path, account)
            source[path] = path.read_bytes()
        database = store / "codex_accounts.sqlite"
        write_active_index(database, accounts)
        original_index = database.read_bytes()
        assert [entry["id"] for entry in invoke("list")["accounts"]] == ["one", "two"]
        assert invoke("apply", target, "valid") == {"status": "account_missing"}
        assert auth_path.read_bytes() == applied
        for selected in ("one", "two"):
            assert invoke("apply", target, selected) == {"status": "ok"}
            assert json.loads(auth_path.read_bytes())["tokens"]["account_id"] == f"workspace-{selected}"
        rotated = json.loads(auth_path.read_bytes())
        rotated["last_refresh"] = datetime.fromtimestamp(now + 60, timezone.utc).isoformat()
        rotated["tokens"]["refresh_token"] = "rotated-fixture"
        write_json(auth_path, rotated)
        assert invoke("apply", target, "two") == {"status": "ok"}
        assert json.loads(auth_path.read_bytes()) == rotated
        conflict = dict(accounts[0], tokens=dict(accounts[0]["tokens"], access_token=accounts[1]["tokens"]["access_token"]))
        write_json(details / "one.json", conflict)
        assert invoke("apply", target, "one") == {"status": "account_unavailable"}
        assert json.loads(auth_path.read_bytes()) == rotated
        write_json(details / "one.json", accounts[0])
        assert database.read_bytes() == original_index
        database.write_bytes(b"invalid SQLite index")
        assert invoke("list") == {"status": "index_unavailable"}
        assert database.read_bytes() == b"invalid SQLite index"
        assert all(path.read_bytes() == data for path, data in source.items())
        assert sibling_auth.read_bytes() == b"untouched-sibling"
        print("PASS: masked list, exact profile, expired and missing account, SQLite and legacy index, workspace identity, source integrity"
              + (", installed Codex credential parser" if codex else ""))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helper", required=True, type=Path)
    parser.add_argument("--codex", type=Path)
    parser.add_argument("--scratch", required=True, type=Path)
    args = parser.parse_args()
    run_tests(args.helper.resolve(), args.codex, args.scratch)
