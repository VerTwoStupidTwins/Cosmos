"""Exercise the packaged MCP server without an API credential."""

import json
import subprocess
import sys


def request(number, method, params):
    return json.dumps({"jsonrpc": "2.0", "id": number, "method": method, "params": params})


def exchange(process, number, method, params):
    print(request(number, method, params), file=process.stdin, flush=True)
    result = json.loads(process.stdout.readline())
    assert result["id"] == number and "result" in result, result.get("error")
    return result["result"]


if __name__ == "__main__":
    with subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True) as process:
        exchange(process, 1, "initialize", {
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": "test", "version": "1"},
        })
        print(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
              file=process.stdin, flush=True)
        tools = exchange(process, 2, "tools/list", {})["tools"]
        assert {t["name"] for t in tools} == {"access", "validate", "plan"}
        result = exchange(process, 3, "tools/call", {"name": "validate", "arguments": {}})
        assert "managed" in result["structuredContent"]
        process.stdin.close()
        assert process.wait(timeout=10) == 0
