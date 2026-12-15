"""Anti-bypass: keep the customer and the technician talking inside the platform.

Phone detection has to survive the ways people actually type a number in Egypt:
Arabic-Indic digits, spaces and dashes, a +20 or 0020 prefix, dots, and digits
spelled out. Detection is advisory (the message still sends) but it must not
miss the obvious cases.
"""
import re

_ARABIC_INDIC = str.maketrans("٠١٢٣٤٥٦٧٨٩", "0123456789")
_EXTENDED_ARABIC_INDIC = str.maketrans("۰۱۲۳۴۵۶۷۸۹", "0123456789")

# any run of digits with separators between them, or Arabic-Indic digits
_DIGIT_RUN = re.compile(r"[0-9٠-٩۰-۹][0-9٠-٩۰-۹\s\-\.\_\(\)]{6,}[0-9٠-٩۰-۹]")
# Egyptian mobile: 010/011/012/015 + 8 digits, optional country prefix
_EG_MOBILE = re.compile(r"^(?:\+?20|0020)?0?1[0125]\d{8}$")


def normalize_digits(text: str) -> str:
    return text.translate(_ARABIC_INDIC).translate(_EXTENDED_ARABIC_INDIC)


def extract_phone_candidates(text: str):
    """Every digit run long enough to be a phone number, separators removed."""
    out = []
    for m in _DIGIT_RUN.finditer(normalize_digits(text or "")):
        digits = re.sub(r"[^0-9]", "", m.group(0))
        if len(digits) >= 8:
            out.append(digits)
    return out


def contains_phone_number(text: str) -> bool:
    for digits in extract_phone_candidates(text):
        if _EG_MOBILE.match(digits) or _EG_MOBILE.match("0" + digits) or _EG_MOBILE.match("20" + digits):
            return True
        # a bare 8-digit local number after the leading zero was dropped
        if len(digits) == 9 and digits[0] in "10125":
            return True
    return False


def mask_request_for_professional(req_row: dict, pii_unlocked: bool) -> dict:
    data = dict(req_row)
    if not pii_unlocked:
        data["full_address"] = f"{data['governorate']} - {data['district']} (يُكشف العنوان التفصيلي بعد الحجز)"
        data.pop("customer_phone", None)
    return data


def inspect_chat_message(text: str, pii_unlocked: bool) -> dict:
    if not pii_unlocked and contains_phone_number(text):
        return {
            "allow_send": True,
            "policy_warning": "تنبيه: لحماية حقك وضمان الخدمة، يرجى إتمام الحجز داخل المنصة قبل تبادل أرقام الهاتف.",
            "flagged_signal": "pii_in_chat",
        }
    return {"allow_send": True, "policy_warning": None, "flagged_signal": None}


def record_fraud_signal(conn, user_id: str, booking_id: str, signal_type: str, risk_score: int, evidence: dict) -> str:
    import json
    from db import fetch_one
    row = fetch_one(
        conn,
        """insert into public.fraud_signals (user_id, booking_id, signal_type, risk_score, evidence)
           values (%s::uuid, %s::uuid, %s, %s, %s::jsonb) returning id""",
        (user_id, booking_id, signal_type, risk_score, json.dumps(evidence, ensure_ascii=False)),
    )
    return str(row["id"])
