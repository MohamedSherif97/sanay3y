"""Money: quote arithmetic, the payment ledger, and PSP signature checks.

All arithmetic and ledger writes run inside Postgres (sanay3y_quote_math,
svc_submit_quote, svc_record_payment). Python never recomputes the split, so a
change to the commission rules is one migration, not two code paths.
"""
import hashlib
import hmac

from db import fetch_one


class FinancialError(Exception):
    pass


def quote_math(conn, labor_egp: float, materials_egp: float, inspection_fee_egp: float, commission_rate: float = 0.15) -> dict:
    if labor_egp < 0 or materials_egp < 0 or inspection_fee_egp < 0:
        raise FinancialError("Amounts cannot be negative")
    row = fetch_one(
        conn,
        "select public.sanay3y_quote_math(%s, %s, %s, %s) as m",
        (labor_egp, materials_egp, inspection_fee_egp, commission_rate),
    )
    return row["m"]


def submit_quote(conn, booking_id: str, labor_egp: float, materials_egp: float, commission_rate: float, professional_id: str) -> dict:
    row = fetch_one(
        conn,
        "select public.svc_submit_quote(%s::uuid, %s, %s, %s, %s::uuid) as r",
        (booking_id, labor_egp, materials_egp, commission_rate, professional_id),
    )
    return row["r"]


def record_payment_and_ledger(conn, booking_id: str, professional_id: str, method: str,
                              amount_egp: float, commission_egp: float,
                              idempotency_key: str, psp_ref: str = None, actor_id: str = None) -> dict:
    """The amounts are ignored on purpose: the database derives them from the
    approved quote. They stay in the signature so callers that passed them keep
    working and see the real numbers in the response."""
    row = fetch_one(
        conn,
        "select public.svc_record_payment(%s::uuid, %s::public.payment_method, %s, %s::uuid) as r",
        (booking_id, method, idempotency_key, actor_id),
    )
    return row["r"]


def verify_psp_signature(payload_bytes: bytes, signature_hex: str, webhook_secret: str) -> bool:
    expected = hmac.new(webhook_secret.encode("utf-8"), payload_bytes, hashlib.sha256).hexdigest()
    return hmac.compare_digest(expected, signature_hex)
