"""Exercise the packaged MCP server without an API credential."""

import json
import os
import socketserver
import subprocess
import tempfile
import threading
import time

from broker import Broker, Handler
from test_manager import Management
import sys


def request(number, method, params):
    return json.dumps({"jsonrpc": "2.0", "id": number, "method": method, "params": params})


def exchange(process, number, method, params):
    print(request(number, method, params), file=process.stdin, flush=True)
    result = json.loads(process.stdout.readline())
    assert result["id"] == number and "result" in result, result.get("error")
    return result["result"]


def exercise(extra, broker=None, fingerprint=None):
    with subprocess.Popen(sys.argv[1:] + extra, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True) as process:
        exchange(process, 1, "initialize", {
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": "test", "version": "1"},
        })
        print(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
              file=process.stdin, flush=True)
        tools = exchange(process, 2, "tools/list", {})["tools"]
        expected = {"access", "validate", "plan"}
        if broker:
            expected.add("request_apply")
        assert {t["name"] for t in tools} == expected
        result = exchange(process, 3, "tools/call", {"name": "validate", "arguments": {}})
        assert "managed" in result["structuredContent"]
        if broker:
            print(request(4, "tools/call", {"name": "request_apply", "arguments": {
                "fingerprint": fingerprint}}), file=process.stdin, flush=True)
            for _ in range(200):
                pending = broker.handle(-1, "poll")
                if pending:
                    break
                time.sleep(0.01)
            assert pending and pending["status"] == "pending"
            broker.handle(-1, "nb-approve:" + pending["id"])
            result = json.loads(process.stdout.readline())
            assert result["result"]["structuredContent"]["status"] == "verified"
        process.stdin.close()
        assert process.wait(timeout=10) == 0


if __name__ == "__main__":
    exercise([])
    # Use the real Unix socket and MCP protocol. Only the NetBird API and Telegram decision are simulated.
    fixture = Management()
    fixture.setUp()
    fixture.client.snapshot.side_effect = [
        fixture.live, fixture.live, dict(fixture.live, policies=[fixture.existing])]
    with tempfile.TemporaryDirectory() as directory:
        path = directory + "/approval.sock"
        with socketserver.ThreadingUnixStreamServer(path, Handler) as server:
            server.broker = Broker(fixture.declared, fixture.client, os.getuid(), -1, timeout=4)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                exercise(["--approval-socket", path], server.broker, fixture.change["fingerprint"])
                fixture.client.request.assert_called_once()
            finally:
                server.shutdown()
