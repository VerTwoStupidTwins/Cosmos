"""Handle one bounded text-only planning request on the accepted systemd socket."""
import json
import socket
import subprocess
import sys


def prompt(request):
    brief = request["brief"]
    retry = request["retry"]
    if (set(request) != {"brief", "retry"} or type(retry) is not bool
            or not isinstance(brief, str) or not 1 <= len(brief.strip()) <= 2000
            or len(brief.splitlines()) != 1):
        raise ValueError()
    task = ("The local implementation needs another approach. Provide an alternative design, "
            "counterexamples and tests for common failure modes." if retry else
            "Plan the implementation, including edge cases and acceptance tests.")
    return {"prompt": f"You advise a coding agent. {task} Be concise.\nPublic brief: {brief}", "images": []}


def serve(conn, helper):
    conn.settimeout(10)
    try:
        line = conn.makefile("rb").readline(12288)
        if not line.endswith(b"\n"):
            return
        data = prompt(json.loads(line))
        result = subprocess.run([helper], input=json.dumps(data), text=True, capture_output=True,
                                timeout=620, check=True)
        if 0 < len(result.stdout.strip()) <= 30000:
            conn.sendall(json.dumps({"plan": result.stdout}, ensure_ascii=False).encode() + b"\n")
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError):
        # Never forward provider errors, credentials or request text to the journal.
        return


if __name__ == "__main__":
    with socket.socket(fileno=0) as client:
        serve(client, sys.argv[1])
