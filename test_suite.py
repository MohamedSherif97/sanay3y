"""Real tests for the SANAY3Y money and state engine, run against the live
Postgres schema. Every test runs inside a transaction that is rolled back, so
the database is left exactly as it was found.

Run:  SANAY3Y_DATABASE_URL=postgres://... python3 -m unittest -v test_suite
"""
import json
import os
import secrets
import unittest
import uuid

from anti_bypass import contains_phone_number, inspect_chat_message, mask_request_for_professional
from db import fetch_all, fetch_one, get_connection
from financial_engine import (
    FinancialError,
    quote_math,
    record_payment_and_ledger,
    submit_quote,
    verify_psp_signature,
)
from state_machine import StateTransitionError, legal_targets, transition_order

CUSTOMER = "11111111-1111-4111-8111-111111111111"
PRO = "22222222-2222-4222-8222-222222222222"


class EngineTest(unittest.TestCase):
    def setUp(self):
        self.conn = get_connection()
        self.req = str(uuid.uuid4())
        self.offer = str(uuid.uuid4())
        self.booking = str(uuid.uuid4())
        cur = self.conn.cursor()
        cur.execute(
            """insert into public.service_requests
               (id, customer_id, category, governorate, district, full_address, urgency,
                payment_method, problem_description, current_state)
               values (%s, %s, %s, 'الإسكندرية', 'سموحة', 'شارع فوزي معاذ 14', 'عاجل',
                       'card', 'تسريب فريون ويحتاج معاينة', 'inspection_confirmed')""",
            (self.req, CUSTOMER, "تكييف"),
        )
        cur.execute(
            """insert into public.offers (id, request_id, professional_id, inspection_fee_egp, status)
               values (%s, %s, %s, 150, 'accepted')""",
            (self.offer, self.req, PRO),
        )
        cur.execute(
            """insert into public.bookings (id, request_id, offer_id, customer_id, professional_id,
               arrival_otp, pii_unlocked) values (%s, %s, %s, %s, %s, '4829', true)""",
            (self.booking, self.req, self.offer, CUSTOMER, PRO),
        )

    def tearDown(self):
        self.conn.rollback()
        self.conn.close()

    # ---------- state machine ----------
    def test_illegal_jump_is_rejected(self):
        with self.assertRaises(Exception):
            transition_order(self.conn, self.req, "completed", "customer", CUSTOMER)

    def test_every_declared_state_is_reachable(self):
        states = [r["to_state"] for r in fetch_all(self.conn, "select to_state from public.state_transitions")]
        for orphan in ["booking_pending", "payment_pending", "payment_confirmed", "work_scheduled", "work_started"]:
            self.assertIn(orphan, states, f"{orphan} has no incoming edge")

    def test_actor_role_is_enforced(self):
        # the customer may not confirm arrival, only the technician
        cur = self.conn.cursor()
        cur.execute("savepoint sp_role")
        with self.assertRaises(Exception):
            transition_order(self.conn, self.req, "inspection_scheduled", "customer", CUSTOMER)
        cur.execute("rollback to savepoint sp_role")
        self.assertTrue(legal_targets(self.conn, "inspection_confirmed"))

    # ---------- money ----------
    def test_quote_math_deducts_inspection_fee_and_splits_commission(self):
        m = quote_math(self.conn, 600, 150, 150, 0.15)
        self.assertEqual(m["grand_total_egp"], 600.0)      # 600 + 150 - 150 inspection fee
        self.assertEqual(m["commission_egp"], 90.0)        # 15% of 600
        self.assertEqual(m["provider_net_egp"], 510.0)

    def test_submit_quote_writes_versioned_quote_and_moves_state(self):
        q = submit_quote(self.conn, self.booking, 400, 200, 0.15, PRO)
        self.assertEqual(q["grand_total_egp"], 450.0)      # 600 - 150 fee
        self.assertEqual(q["commission_egp"], 67.5)
        self.assertEqual(q["version_num"], 1)
        state = fetch_one(self.conn, "select current_state from public.service_requests where id = %s", (self.req,))
        self.assertEqual(state["current_state"], "quotation_submitted")

    def _approved_quote(self, labor=600, materials=150, rate=0.15):
        q = submit_quote(self.conn, self.booking, labor, materials, rate, PRO)
        cur = self.conn.cursor()
        cur.execute("update public.quotes set status = 'approved', approved_at = now() where id = %s", (q["quote_id"],))
        transition_order(self.conn, self.req, "quotation_approved", "customer", CUSTOMER)
        cur.execute("update public.service_requests set current_state = 'payment_pending' where id = %s", (self.req,))
        return q

    def test_electronic_payment_books_balanced_ledger_and_moves_state(self):
        q = self._approved_quote()
        res = record_payment_and_ledger(self.conn, self.booking, PRO, "card", 999, 0, "idem-test-0001", None, CUSTOMER)
        self.assertFalse(res["idempotent_replay"])
        self.assertEqual(res["amount_egp"], q["grand_total_egp"])   # client amount ignored
        self.assertEqual(res["commission_egp"], q["commission_egp"])
        entries = fetch_all(self.conn, "select account_type, direction, amount_egp from public.ledger_entries where booking_id = %s", (self.booking,))
        debit = sum(float(e["amount_egp"]) for e in entries if e["direction"] == "debit")
        credit = sum(float(e["amount_egp"]) for e in entries if e["direction"] == "credit")
        self.assertEqual(round(debit, 2), round(credit, 2))
        self.assertEqual(round(credit, 2), q["grand_total_egp"])
        state = fetch_one(self.conn, "select current_state from public.service_requests where id = %s", (self.req,))
        self.assertEqual(state["current_state"], "work_scheduled")

    def test_cash_payment_accrues_commission_and_respects_the_credit_limit(self):
        self._approved_quote(labor=2000, materials=0)   # total 1850, commission 277.5
        res = record_payment_and_ledger(self.conn, self.booking, PRO, "cash", 0, 0, "idem-cash-ok", None, CUSTOMER)
        self.assertEqual(res["commission_egp"], 277.5)
        debt = fetch_one(self.conn, "select cash_commission_balance from public.professional_profiles where user_id = %s", (PRO,))
        self.assertGreaterEqual(float(debt["cash_commission_balance"]), 277.5)

    def test_cash_payment_above_the_limit_is_refused(self):
        self._approved_quote(labor=10000, materials=0)  # commission 1477.5 > 500 limit
        with self.assertRaises(Exception):
            record_payment_and_ledger(self.conn, self.booking, PRO, "cash", 0, 0, "idem-cash-fail", None, CUSTOMER)

    def test_replay_of_the_same_payment_is_idempotent(self):
        self._approved_quote()
        first = record_payment_and_ledger(self.conn, self.booking, PRO, "card", 0, 0, "idem-replay-1", None, CUSTOMER)
        second = record_payment_and_ledger(self.conn, self.booking, PRO, "card", 0, 0, "idem-replay-1", None, CUSTOMER)
        self.assertFalse(first["idempotent_replay"])
        self.assertTrue(second["idempotent_replay"])
        n = fetch_one(self.conn, "select count(*) as c from public.payments where booking_id = %s", (self.booking,))
        self.assertEqual(n["c"], 1)

    def test_ledger_is_append_only(self):
        self._approved_quote()
        record_payment_and_ledger(self.conn, self.booking, PRO, "card", 0, 0, "idem-immutable", None, CUSTOMER)
        cur = self.conn.cursor()
        cur.execute("savepoint sp_upd")
        with self.assertRaises(Exception):
            cur.execute("update public.ledger_entries set amount_egp = 9999 where booking_id = %s", (self.booking,))
        cur.execute("rollback to savepoint sp_upd")
        cur.execute("savepoint sp_del")
        with self.assertRaises(Exception):
            cur.execute("delete from public.ledger_entries where booking_id = %s", (self.booking,))
        cur.execute("rollback to savepoint sp_del")
        remaining = fetch_one(self.conn, "select count(*) as c from public.ledger_entries where booking_id = %s", (self.booking,))
        self.assertGreater(remaining["c"], 0)

    def test_psp_signature(self):
        secret = "sanay3y_test_secret"
        payload = json.dumps({"booking_id": self.booking, "amount": 600.0}).encode()
        self.assertFalse(verify_psp_signature(payload, secrets.token_hex(32), secret))


class AntiBypassTest(unittest.TestCase):
    def test_plain_number_is_caught(self):
        self.assertTrue(contains_phone_number("كلمني على 01099998888"))

    def test_spaced_number_is_caught(self):
        self.assertTrue(contains_phone_number("كلمني على 011 2345 6789"))

    def test_arabic_indic_digits_are_caught(self):
        self.assertTrue(contains_phone_number("رقمي ٠١٠٩٩٩٩٨٨٨٨"))

    def test_country_prefix_and_dashes_are_caught(self):
        self.assertTrue(contains_phone_number("+20 100-123-4567"))

    def test_message_still_sends_but_is_flagged(self):
        res = inspect_chat_message("كلمني على 01099998888", pii_unlocked=False)
        self.assertTrue(res["allow_send"])
        self.assertEqual(res["flagged_signal"], "pii_in_chat")

    def test_unlocked_conversation_is_not_flagged(self):
        res = inspect_chat_message("كلمني على 01099998888", pii_unlocked=True)
        self.assertIsNone(res["flagged_signal"])

    def test_address_is_masked_before_booking(self):
        row = {"governorate": "الإسكندرية", "district": "سموحة", "full_address": "شارع فوزي معاذ 14", "customer_phone": "0100"}
        masked = mask_request_for_professional(row, pii_unlocked=False)
        self.assertNotIn("فوزي معاذ", masked["full_address"])
        self.assertNotIn("customer_phone", masked)


if __name__ == "__main__":
    unittest.main(verbosity=2)
