"""Exercise Roam's HTTPS host and origin handling against a disposable Pi."""

import base64
import json
import os
import re
from http.client import HTTPConnection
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
