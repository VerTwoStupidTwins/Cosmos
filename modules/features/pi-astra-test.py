"""Run the socket handler with an inert planner and no account or network."""
import json
import socket
import subprocess
import sys

for payload, accepted in [
    ({"brief": "Plan a parser", "retry": False}, True),
    ({"brief": "Plan a parser", "retry": True}, True),
    ({"brief": "Plan a parser\nlocal details", "retry": False}, False),
    ({"brief": "Plan a parser", "retry": False, "source": "details"}, False),
    ({"brief": "x"*2001, "retry": False}, False),
    ({"brief": "Plan a parser", "retry": "false"}, False),
]:
    client, server = socket.socketpair()
    with client, server:
        client.sendall(json.dumps(payload).encode() + b"\n")
        subprocess.run([sys.executable, "-I", sys.argv[1], sys.argv[2]],
                       stdin=server, timeout=10, check=True)
        server.close()
        data = client.recv(4096)
        if accepted:
            answer = json.loads(json.loads(data)["plan"])
            assert answer["images"] == []
            assert answer["prompt"].endswith(payload["brief"])
            assert ("alternative" in answer["prompt"]) == payload["retry"]
        else:
            assert not data
