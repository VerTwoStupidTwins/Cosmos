"""Local administrator console. The socket checks the caller's kernel credentials."""
import argparse
import json
import socket

parser = argparse.ArgumentParser()
parser.add_argument("action", choices=["history", "list", "approve", "deny"])
parser.add_argument("ticket", nargs="?")
args = parser.parse_args()
if bool(args.ticket) != (args.action not in ("list", "history")):
    parser.error("Supply a ticket only with approve or deny")
with socket.socket(socket.AF_UNIX) as client:
    client.settimeout(6)
    client.connect("/run/hermes-diagnostics.sock")
    client.sendall(json.dumps({k: v for k, v in vars(args).items() if v}).encode() + b"\n")
    answer = json.loads(client.makefile("rb").readline(16384))
    print(json.dumps(answer, indent=2))
    if "pending" not in answer and answer.get("status") != {"approve": "approved", "deny": "denied"}.get(args.action):
        raise SystemExit(1)
