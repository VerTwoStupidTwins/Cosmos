"""Exercise Roam's HTTPS host and origin handling against a disposable Pi."""

import base64
import json
import os
import re
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, HTTPServer
from threading import Thread
from pathlib import Path
from urllib.parse import urlsplit

host = "hermes.gatica.one"
headers = {"Host": host, "Origin": "https://" + host}
link = re.search(r"http://127\.0\.0\.1:18799/\S+", Path("owner-url.txt").read_text())
assert link
url = urlsplit(link[0])
assert url.fragment and not url.query
for expected in [200, 403]:
    connection = HTTPConnection("127.0.0.1", 18799, timeout=5)
    connection.request(
        "POST",
        url.path,
        json.dumps({"token": url.fragment}),
        {**headers, "Content-Type": "application/json"},
    )
    response = connection.getresponse()
    assert response.status == expected, response.status
    if expected == 200:
        token = json.load(response)["token"]
        assert token
    connection.close()

for expected, protocols in [(401, "pi-roam"), (101, f"pi-roam, pi.token.{token}")]:
    connection = HTTPConnection("127.0.0.1", 18799, timeout=5)
    connection.request("GET", "/chord", headers={
        **headers,
        "Connection": "Upgrade",
        "Upgrade": "websocket",
        "Sec-WebSocket-Version": "13",
        "Sec-WebSocket-Protocol": protocols,
        "Sec-WebSocket-Key": base64.b64encode(os.urandom(16)).decode(),
    })
    response = connection.getresponse()
    assert response.status == expected, response.status
    if expected == 101:
        assert response.getheader("Sec-WebSocket-Protocol") == "pi-roam"
    connection.close()

conn = HTTPConnection("127.0.0.1", 18799, timeout=5)
conn.request("GET", "/", headers=headers)
assert b"/_pi-roam/sign-in/pocketid/?prompt" in conn.getresponse().read()
conn.request("GET", "/_pi-roam/sign-in/pocketid/", headers=headers)
page = conn.getresponse()
assert page.status == 200 and b"Link this account" in page.read()
conn.request("GET", "/whoami", headers=headers)
page = conn.getresponse()
assert page.status == 200 and b"Hermes identity" in page.read()
conn.request("GET", "/profile", headers=headers)
page = conn.getresponse()
assert page.status == 200 and b"Save profile" in page.read()
conn.close()

# The smoke build points only its private copy of the plugin at this verifier.


class Verifier(BaseHTTPRequestHandler):
    def do_GET(self):
        assert self.path == "/oauth2/auth?allowed_groups=cosmos"
        who = self.headers.get("cookie")
        if who not in ("account=a", "account=b", "renamed=a", "invalid=id"):
            self.send_error(401)
            return
        self.send_response(202)
        subject = "00000000-0000-4000-8000-00000000000" + who[-1]
        self.send_header("X-Auth-Request-User", "invalid" if who == "invalid=id" else subject)
        self.send_header("X-Auth-Request-Preferred-Username", who.split("=")[0])
        self.end_headers()


def pocket(cookie, bearer=None, link=None, expected=200, origin=headers["Origin"]):
    conn = HTTPConnection("127.0.0.1", 18799, timeout=10)
    request_headers = {
        **headers, "Origin": origin, "Cookie": cookie, "Content-Type": "application/json",
        "X-Auth-Request-User": "00000000-0000-4000-8000-00000000000a",
    }
    if bearer:
        request_headers["Authorization"] = "Bearer " + bearer
    conn.request("POST", "/_pi-roam/sign-in/pocketid/", json.dumps({"link": link}), request_headers)
    reply = conn.getresponse()
    assert reply.status == expected, reply.status
    data = json.load(reply) if expected == 200 else {}
    conn.close()
    return data


def whoami(cookie, bearer=None, expected=200, origin=headers["Origin"]):
    conn = HTTPConnection("127.0.0.1", 18799, timeout=10)
    auth = {"Authorization": "Bearer " + bearer} if bearer else {}
    conn.request("POST", "/whoami", headers={**headers, **auth, "Origin": origin, "Cookie": cookie})
    reply = conn.getresponse()
    assert reply.status == expected, reply.status
    if expected == 200:
        assert "no-store" in reply.getheader("Cache-Control", "")
    data = json.load(reply) if expected == 200 else None
    conn.close()
    return data


def profile(action, bearer, expected=200, cookie="account=a", path="/profile", **kwargs):
    conn = HTTPConnection("127.0.0.1", 18799, timeout=10)
    conn.request("POST", path, json.dumps({"action": action, **kwargs}), {
        **headers, "Cookie": cookie, "Content-Type": "application/json",
        "Authorization": "Bearer " + bearer,
    })
    reply = conn.getresponse()
    assert reply.status == expected, (action, reply.status)
    if expected == 200:
        assert "no-store" in reply.getheader("Cache-Control", "")
    result = json.load(reply) if expected == 200 else None
    conn.close()
    return result


with HTTPServer(("127.0.0.1", 18871), Verifier) as verifier:
    Thread(target=verifier.serve_forever, daemon=True).start()
    pocket("rejected", expected=403)
    pocket("invalid=id", expected=403)
    pocket("account=a", token, expected=403, origin="https://unrelated.invalid")
    assert pocket("account=a") == {"unlinked": True}
    whoami("account=a", expected=401)
    profile("read", token, expected=403)
    before = whoami("account=a", token)
    assert before["person_id"] and not before["linked"] and before["provider"] is None
    confirmation = pocket("account=a", token)["confirm"]
    pocket("account=b", token, confirmation, expected=403)
    assert pocket("account=a", token, confirmation)["current"]
    pocket("account=b", expected=403)
    pocket("account=b", token, expected=403)
    fresh = pocket("renamed=a")["token"]
    assert fresh and fresh != token
    assert pocket("account=a", fresh)["current"]
    mapped = whoami("account=a", token)
    assert mapped == {"person_id": before["person_id"], "authenticated": True,
                      "linked": True, "provider": "pocketid", "profile_id": None}
    assert whoami("renamed=a", fresh) == mapped
    whoami("account=b", fresh, 403)
    whoami("rejected", fresh, 403)
    whoami("account=a", fresh, 403, "https://unrelated.invalid")

    login = "/_pi-roam/sign-in/pocketid/"

    def browser(data, path=login, bearer=None, private=False, expected=200, cookie=""):
        name = host if private else remote
        h = {"Host": name, "Origin": "https://" + name, "Content-Type": "application/json", "Cookie": cookie}
        if bearer:
            h["Authorization"] = "Bearer " + bearer
        conn = HTTPConnection("127.0.0.1", 18799 if private else 18872, timeout=5)
        conn.request("POST", path, json.dumps(data), h)
        response = conn.getresponse()
        assert response.status == expected, (path, response.status)
        result = json.load(response) if expected == 200 else None
        conn.close()
        return result

    domains = ("roam.gatica.one", "cosmos-hermes-test.eu1.netbird.services")
    for remote in domains:
        for name, origin, path, expected in [
            (remote, "https://" + next(name for name in domains if name != remote), "/", 403),
            (host, "", "/", 403), (remote, "https://unrelated.invalid", "/", 403),
            (remote, "", "/approve", 403), (remote, "", login, 200),
        ]:
            conn = HTTPConnection("127.0.0.1", 18872, timeout=5)
            conn.request("GET", path, headers={"Host": name, **({"Origin": origin} if origin else {})})
            response = conn.getresponse()
            assert response.status == expected, (path, response.status)
            if expected == 200:
                assert b"Get browser code" in response.read()
            conn.close()

        ticket = browser({"start": True})
        assert browser(ticket)["pending"]
        code = {"code": ticket["code"]}
        browser(code, "/approve", fresh, True, 403, "account=b")
        browser(code, "/approve", fresh, False, 403, "account=a")
        assert browser(code, "/approve", fresh, True, 200, "account=a")["approved"]
        browser({**code, "secret": "wrong"}, expected=403)
        paired = browser(ticket)["token"]
        browser(ticket, expected=403)
        for status, protocols in [(401, "pi-roam"), (101, f"pi-roam, pi.token.{paired}")]:
            conn = HTTPConnection("127.0.0.1", 18872, timeout=5)
            conn.request("GET", "/chord", headers={
                "Host": remote, "Origin": "https://" + remote,
                "Connection": "Upgrade", "Upgrade": "websocket",
                "Sec-WebSocket-Version": "13", "Sec-WebSocket-Protocol": protocols,
                "Sec-WebSocket-Key": base64.b64encode(os.urandom(16)).decode(),
            })
            response = conn.getresponse()
            assert response.status == status, response.status
            if status == 101:
                link = conn.sock.dup()
            conn.close()
        browser({}, "/whoami", fresh, expected=403)
        assert browser({}, "/whoami", paired) == mapped
        browser({"action": "publish"}, "/knowledge", paired, expected=400)
        assert browser({"action": "read"}, "/profile", paired)["revision"] is None

        def manage(data, expected=200):
            return browser(data, "/approve", fresh, True, expected, "account=a")

        listing = {"action": "list"}
        browser(listing, "/approve", paired, False, 403)
        browser(listing, "/approve", fresh, True, 403, "account=b")
        rows = manage(listing)["sessions"]
        assert len(rows) == 1 and set(rows[0]) == {"id", "created", "last"}
        manage({"action": "revoke", "id": fresh.split(".")[0]}, 403)
        if remote == domains[0]:
            assert manage({"action": "revoke", "id": rows[0]["id"]})["revoked"]
        # The second session expires unattended. No request should be needed
        # to disconnect a browser with an already upgraded connection.
        with link:
            link.settimeout(9)
            while link.recv(4096):
                pass
        assert not manage(listing)["sessions"]
        browser({}, "/whoami", paired, expected=401)
        assert whoami("account=a", fresh) == mapped

    empty = {"profile_id": None, "revision": None, "data": {}}
    assert profile("read", token) == empty
    profile("publish", token, 403, cookie="account=b", path="/knowledge")
    profile("publish", token, 400, path="/knowledge")
    fields = {"nickname": "Example", "preferences": "Purple", "address": "private fixture"}
    profile("save", token, 400, revision=None, data={"person_id": "other"})
    profile("save", token, 400, revision=None, data={"name": "a" * 2001})
    saved = profile("save", token, revision=None, data=fields)
    assert saved["profile_id"] and saved["data"] == fields
    assert profile("read", fresh, cookie="renamed=a") == saved
    assert whoami("account=a", fresh) == {**mapped, "profile_id": saved["profile_id"]}
    profile("save", fresh, 409, revision=None, data=fields)
    for action in ("read", "save", "delete"):
        profile(action, fresh, 403, cookie="account=b", revision=saved["revision"], data=fields)
    changed = profile("save", fresh, revision=saved["revision"], data={"learned": "Short replies"})
    assert changed["profile_id"] == saved["profile_id"]
    assert profile("read", token)["data"] == {"learned": "Short replies"}
    profile("delete", token, 409, revision=saved["revision"])
    assert profile("delete", token, revision=changed["revision"]) == empty
    profile("save", fresh, 409, revision=changed["revision"], data=fields)
    assert whoami("account=a", token) == mapped
