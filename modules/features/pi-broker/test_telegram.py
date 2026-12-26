import sqlite3
import unittest
from unittest.mock import Mock, patch

import broker
import telegram_bridge as bridge


class Telegram(unittest.TestCase):
    def setUp(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        self.now = 100
        self.request = {"host": "nabu", "action": "overview"}

        def call(uid, request):
            return broker.decide(db, uid, 10, request, self.now, approver=20, hosts=("nabu", "nisaba"), pid=7)

        self.call = call
        self.ticket = call(10, self.request)["ticket"]

        def relay(action, ticket=None):
            return call(20, {"action": action, **({"ticket": ticket} if ticket else {})})

        for name, replacement in [("broker", relay), ("save", Mock())]:
            p = patch.object(bridge, name, replacement)
            p.start()
            self.addCleanup(p.stop)
        self.api = Mock(return_value={"message_id": 3})
        self.cards = {}
        bridge.sync(self.cards, -2, self.api)
        self.assertNotIn(self.ticket, str(self.api.call_args))
        self.buttons = self.api.call_args.kwargs["reply_markup"]["inline_keyboard"][0]

    def press(self, button=0, owner=1, chat=-2, message=3, data=None):
        query = {"from": {"id": owner}, "message": {"chat": {"id": chat}, "message_id": message},
                 "data": data or self.buttons[button]["callback_data"]}
        return bridge.decide(query, self.cards, 1, -2)

    def test_bound_callback(self):
        for args in [dict(owner=2), dict(chat=-3), dict(message=4), dict(data="approve:" + self.ticket),
                     dict(data="run:overview")]:
            self.press(**args)
            self.assertTrue(bridge.broker("list")["pending"])
        bridge.sync(self.cards, -2, self.api)
        self.assertEqual(self.api.call_count, 1)
        self.assertEqual(self.call(20, self.request), broker.DENIED)
        self.assertTrue(self.press().startswith("Approved"))
        self.assertEqual(self.press(), "Inactive request.")
        resume = dict(self.request, ticket=self.ticket)
        self.assertEqual(self.call(10, resume)["status"], "dispatch")
        self.assertEqual(self.call(10, resume), broker.DENIED)
        bridge.sync(self.cards, -2, self.api)
        self.assertFalse(self.cards)
        self.assertEqual(self.api.call_args.args[0], "editMessageText")

    def test_deny(self):
        self.assertEqual(self.press(1), "Denied.")
        self.assertEqual(self.call(10, dict(self.request, ticket=self.ticket)), broker.DENIED)

    def test_expired(self):
        self.now += broker.TTL
        self.assertEqual(self.press(), "Closed or expired.")

    def test_local_decision_wins(self):
        self.call(0, {"action": "deny", "ticket": self.ticket})
        self.assertEqual(self.press(), "Closed or expired.")

    def test_service_card(self):
        req = dict(host="nisaba", action="stop", unit="seerr.service", binding="a"*64)
        ticket = self.call(10, req)["ticket"]
        bridge.sync(self.cards, -2, self.api)
        text = self.api.call_args.kwargs["text"]
        self.assertIn("nisaba", text)
        self.assertIn("STOP seerr.service", text)
        self.assertNotIn(ticket, text)
        self.assertNotIn(req["binding"], text)
