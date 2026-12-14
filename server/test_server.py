"""Self-check: python server/test_server.py"""

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

PORT = 8861
BASE = f"http://127.0.0.1:{PORT}"
USER = "me@example.com"


def call(method, route, body=None, user=USER):
    req = urllib.request.Request(BASE + route, data=body, method=method)
    if user:
        req.add_header("Tailscale-User-Login", user)
    try:
        with urllib.request.urlopen(req) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        return e.code, None


def put(name, body, month="202603", sha=None, mtime=1000000000):
    q = urllib.parse.urlencode(
        {"name": name, "month": month, "sha256": sha or hashlib.sha256(body).hexdigest(), "mtime": mtime}
    )
    return call("PUT", f"/file?{q}", body)


def wait_for(check, what):
    for _ in range(100):
        if check():
            return
        time.sleep(0.1)
    raise AssertionError(f"timed out: {what}")


def held(root):
    return [p for p in (root / "holding").rglob("*") if p.is_file()]


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp) / "laptop"
    dest = Path(tmp) / "desktop"
    root.mkdir()
    (root / "allowed_user.txt").write_text(USER)
    (root / "destination.txt").write_text(str(dest))
    proc = subprocess.Popen(
        [sys.executable, "-m", "uvicorn", "server:app", "--port", str(PORT), "--log-level", "warning"],
        cwd=Path(__file__).parent,
        env={**os.environ, "PHOTODROP_ROOT": str(root), "PHOTODROP_MOVE_INTERVAL": "0.2"},
    )
    try:
        for _ in range(50):
            try:
                call("GET", "/manifest")
                break
            except urllib.error.URLError:
                time.sleep(0.2)

        assert call("GET", "/manifest", user=None)[0] == 403
        assert call("GET", "/manifest", user="other@example.com")[0] == 403

        # Desktop offline: the file waits on the laptop.
        data = os.urandom(3_000_000)
        key = f"img_1.heic|{len(data)}"
        status, reply = put("IMG_1.HEIC", data)
        assert status == 200 and reply["state"] == "holding"
        time.sleep(0.6)
        m = call("GET", "/manifest")[1]
        assert m["holding"] == [key] and not m["desktop_online"] and m["verified"] == []
        assert len(held(root)) == 1 and held(root)[0].read_bytes() == data

        # A bad checksum leaves nothing behind.
        assert put("IMG_2.HEIC", b"x", sha="0" * 64)[0] == 422
        assert len(held(root)) == 1

        # Sending it again doesn't make a second copy.
        assert put("IMG_1.HEIC", data)[1]["state"] == "holding"
        assert len(held(root)) == 1

        # Desktop back: copied into the existing year folder, then the laptop copy goes.
        (dest / "F. 2026").mkdir(parents=True)
        wait_for(lambda: not held(root), "holding copy removed")
        final = dest / "F. 2026/202603_a/IMG_1.HEIC"
        assert final.read_bytes() == data and final.stat().st_mtime == 1000000000
        assert call("GET", "/manifest")[1]["verified"] == [key]

        # Same name, different contents: both kept, the archive copy untouched.
        other = os.urandom(1000)
        assert put("IMG_1.HEIC", other)[1]["state"] == "holding"
        wait_for(lambda: not held(root), "second file moved")
        assert final.read_bytes() == data
        assert len(list(final.parent.iterdir())) == 2

        # A copy that can't be written stays on the laptop.
        blocker = dest / "F. 2026/202604_a"
        blocker.write_text("a file where the month folder should be")
        third = os.urandom(500)
        assert put("IMG_3.HEIC", third, month="202604")[1]["state"] == "holding"
        time.sleep(0.6)
        assert len(held(root)) == 1 and held(root)[0].read_bytes() == third
        assert call("GET", "/manifest")[1]["move_error"]
        blocker.unlink()
        wait_for(lambda: not held(root), "moved after the problem cleared")

        # History records where each file ended up.
        rows = call("GET", "/history")[1]
        assert any(r["name"] == "IMG_3.HEIC" and r["state"] == "verified" and "202604_a" in r["dest_path"] for r in rows)
        assert call("GET", "/history", user=None)[0] == 403

        # History can open a file wherever it now is, for the right user only.
        media_url = BASE + "/media?" + urllib.parse.urlencode({"key": f"img_3.heic|{len(third)}"})
        req = urllib.request.Request(media_url, headers={"Tailscale-User-Login": USER})
        with urllib.request.urlopen(req) as r:
            assert r.read() == third
        for headers, code in (({}, 403), ({"Tailscale-User-Login": USER, "X": "1"}, None)):
            if code:
                try:
                    urllib.request.urlopen(urllib.request.Request(media_url, headers=headers))
                    raise AssertionError("expected refusal")
                except urllib.error.HTTPError as e:
                    assert e.code == code
        assert call("GET", "/media?key=missing")[0] == 404

        # Delete confirmation: only verified files still on the desktop, and only for the right user.
        third_key = f"img_3.heic|{len(third)}"
        ask = lambda keys, user=USER: call("POST", "/still-there", json.dumps(keys).encode(), user=user)
        assert ask([third_key, "missing|1"])[1] == [third_key]
        assert ask([third_key], user=None)[0] == 403
        (dest / "F. 2026/202604_a/IMG_3.HEIC").rename(dest / "F. 2026/202604_a/moved.HEIC")
        assert ask([third_key])[1] == []
        (dest / "F. 2026/202604_a/moved.HEIC").rename(dest / "F. 2026/202604_a/IMG_3.HEIC")

        # Changing the folder re-checks it and sends new files there.
        new_dest = Path(tmp) / "elsewhere"
        new_dest.mkdir()
        (new_dest / "IMG_OLD.HEIC").write_bytes(b"12345")
        q = urllib.parse.urlencode({"path": str(new_dest)})
        assert call("POST", f"/destination?{q}", user=None)[0] == 403
        assert call("POST", f"/destination?{q}")[0] == 200
        assert (root / "destination.txt").read_text() == str(new_dest)
        wait_for(lambda: call("GET", "/manifest")[1]["archive_indexed"], "new folder indexed")
        assert call("GET", "/manifest")[1]["archive"] == ["img_old.heic|5"]
        assert put("IMG_OLD.HEIC", b"12345")[1]["state"] == "archive"
        assert put("IMG_NEW.HEIC", b"new")[1]["state"] == "holding"
        wait_for(lambda: (new_dest / "2026/202603_a/IMG_NEW.HEIC").exists(), "moved to new folder")
        assert call("POST", "/destination?path=relative/folder")[0] == 400

        # An older backup matched by name and size becomes verified once its checksum matches the phone's.
        old = {"key": "img_old.heic|5", "sha256": hashlib.sha256(b"12345").hexdigest()}
        confirm = lambda items, user=USER: call("POST", "/confirm-archive", json.dumps(items).encode(), user=user)
        assert confirm([old], user=None)[0] == 403
        assert confirm([{**old, "sha256": "0" * 64}])[1] == {"confirmed": [], "different": ["img_old.heic|5"], "unreadable": [], "waiting": []}
        assert call("GET", "/manifest")[1]["verified"].count("img_old.heic|5") == 0
        assert confirm([old, {"key": "missing|1", "sha256": "0" * 64}])[1] == {"confirmed": ["img_old.heic|5"], "different": [], "unreadable": ["missing|1"], "waiting": []}
        assert "img_old.heic|5" in call("GET", "/manifest")[1]["verified"]
        assert call("POST", "/still-there", json.dumps(["img_old.heic|5"]).encode())[1] == ["img_old.heic|5"]

        # Bad destination names never reach the disk.
        for bad in ("../evil.txt", "a/b.txt", "a\\b.txt", "C:evil.txt", "x.part", ".hidden", "con.txt", "trail."):
            assert put(bad, b"x")[0] == 400, bad
        assert put("ok.txt", b"x", month="../..")[0] == 400
        assert put("ok.txt", b"x", month="202613")[0] == 400

        # Pairing: the page is for the laptop itself, a code works once, and an unpaired phone is shut out.
        def page(headers={}):
            with urllib.request.urlopen(urllib.request.Request(BASE + "/pair", headers=headers)) as r:
                return r.read().decode()
        try:
            page({"Tailscale-User-Login": USER})
            raise AssertionError("tailnet must not reach the pairing page")
        except urllib.error.HTTPError as e:
            assert e.code == 403
        code = page().split("class=code>")[1][:6]
        pair = lambda c: call("POST", "/pair", json.dumps({"code": c, "name": "Test phone"}).encode(), user=None)
        assert pair("000000" if code != "000000" else "111111")[0] == 403
        status, reply = pair(code)
        assert status == 200
        assert pair(code)[0] == 403  # used up
        token = reply["token"]
        with_token = lambda: urllib.request.urlopen(urllib.request.Request(BASE + "/manifest", headers={"X-PhotoDrop-Token": token})).status
        assert with_token() == 200
        assert "Test phone" in page()
        import sqlite3
        conn = sqlite3.connect(root / "photodrop.db")
        th = conn.execute("SELECT token_hash FROM devices").fetchone()[0]
        conn.close()
        urllib.request.urlopen(urllib.request.Request(BASE + f"/rename?token_hash={th}&name=Mum%27s%20phone", method="POST"))
        assert "Mum&#x27;s phone" in page()
        import sqlite3
        conn = sqlite3.connect(root / "photodrop.db")
        th = conn.execute("SELECT token_hash FROM devices").fetchone()[0]
        conn.close()
        urllib.request.urlopen(urllib.request.Request(BASE + "/unpair?token_hash=" + th, method="POST"))
        try:
            with_token()
            raise AssertionError("unpaired phone still allowed")
        except urllib.error.HTTPError as e:
            assert e.code == 403
        # Five wrong guesses kill the code.
        code = page().split("class=code>")[1][:6]
        wrong = "000000" if code != "000000" else "111111"
        for _ in range(5):
            pair(wrong)
        assert pair(code)[0] == 403
        print("ok")
    finally:
        proc.terminate()
        proc.wait()
        time.sleep(0.5)
    shutil.rmtree(tmp, ignore_errors=True)
