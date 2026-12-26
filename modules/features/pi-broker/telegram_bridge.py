"""Relay pending host decisions. Never accept chat commands or dispatch a check."""
import json
import os
from pathlib import Path
import re
import secrets
import socket
import time
import urllib.request

STATE = Path("/run/hermes-telegram/cards.json")
WAKE = "/run/hermes-telegram/wake"


def broker(action, ticket=None):
    request = {"action": action}
    if ticket:
        request["ticket"] = ticket
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(6)
        client.connect("/run/hermes-diagnostics.sock")
        client.sendall(json.dumps(request).encode() + b"\n")
        return json.loads(client.makefile("rb").readline(16384))


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def telegram(token):
    opener = urllib.request.build_opener(NoRedirect)

    def call(method, **args):
        request = urllib.request.Request("https://api.telegram.org/bot" + token + "/" + method,
                                         data=json.dumps(args).encode(), headers={"Content-Type": "application/json"})
        with opener.open(request, timeout=12) as response:
            reply = json.load(response)
        if not reply["ok"]:
            raise ValueError("Telegram rejected request")
        return reply["result"]
    return call


def save(cards):
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps(cards))
    tmp.replace(STATE)


def sync(cards, chat, api):
    pending = {item["ticket"]: item for item in broker("list")["pending"]
               if item["check"] in ("overview", "start", "stop", "restart")}
    for ticket, card in list(cards.items()):
        if ticket in pending and card["chat"] == chat:
            continue
        try:
            api("editMessageText", chat_id=card["chat"], message_id=card["message"],
                text=card["label"] + "\n" + card.get("outcome", "Closed or expired."),
                reply_markup={"inline_keyboard": []})
        except Exception:
            print("Could not clear closed Telegram buttons", flush=True)
        del cards[ticket]
        save(cards)
    for ticket, item in pending.items():
        if ticket in cards:
            continue
        nonce = secrets.token_hex(16)
        label = "Hermes · " + item["host"] + " · " + ticket[:8] + "\nRead failed services, load, memory and disk usage once."
        if item["check"] != "overview":
            label = (f"Hermes · {item['host']} · {ticket[:8]}\n{item['check'].upper()} {item['unit']} once. "
                     "This changes service state and may interrupt users.")
        buttons = [{"text": action.title(), "callback_data": action + ":" + nonce}
                   for action in ("approve", "deny")]
        sent = api("sendMessage", chat_id=chat, text=label + f"\n{item['seconds']} seconds left when sent.",
                   reply_markup={"inline_keyboard": [buttons]})
        cards[ticket] = dict(chat=chat, message=sent["message_id"], nonce=nonce, label=label)
        save(cards)


def decide(query, cards, owner, chat):
    msg = query.get("message", {})
    if query.get("from", {}).get("id") != owner or msg.get("chat", {}).get("id") != chat:
        return "Unauthorized."
    match = re.fullmatch(r"(approve|deny):([a-f0-9]{32})", query.get("data", ""))
    if match:
        action, nonce = match.groups()
        for ticket, card in cards.items():
            if (card["chat"] == chat and card["message"] == msg.get("message_id")
                    and card["nonce"] == nonce and "outcome" not in card):
                status = broker(action, ticket)["status"]
                card["outcome"] = {"approved": "Approved. An active Hermes request will continue automatically.",
                                   "denied": "Denied."}.get(status, "Closed or expired.")
                save(cards)
                return card["outcome"]
    return "Inactive request."


def main():
    def credential(name):
        return (Path(os.environ["CREDENTIALS_DIRECTORY"]) / name).read_text().strip()

    api = telegram(credential("token"))
    owner = int(credential("owner"))
    chat = json.loads(credential("chat"))["chat"]
    if owner <= 0 or type(chat) is not int or not chat:
        raise ValueError("Invalid Telegram configuration")
    cards = json.loads(STATE.read_text()) if STATE.exists() else {}
    offset = 0
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as wake:
        Path(WAKE).unlink(missing_ok=True)
        wake.bind(WAKE)
        os.chmod(WAKE, 0o620)
        wake.settimeout(60)
        while True:
            try:
                sync(cards, chat, api)
                if not cards and not offset:
                    try:
                        wake.recv(1)
                    except TimeoutError:
                        pass
                    continue
                # Confirm the final callback before sleeping, even after the card closes.
                updates = api("getUpdates", offset=offset, timeout=4 if cards else 0, allowed_updates=["callback_query"])
                if not updates:
                    offset = 0
                for update in updates:
                    query = update.get("callback_query")
                    if query and query.get("data", "").startswith(("approve:", "deny:")):
                        answer = decide(query, cards, owner, chat)
                        try:
                            api("answerCallbackQuery", callback_query_id=query["id"], text=answer)
                        except Exception:
                            print("Could not acknowledge Telegram button", flush=True)
                    offset = update["update_id"] + 1
            except Exception as error:
                # Network exceptions may include the bot token in the URL.
                print("Approval relay unavailable", type(error).__name__, flush=True)
                time.sleep(5)


if __name__ == "__main__":
    main()
