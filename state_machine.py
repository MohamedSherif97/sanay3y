"""Order state machine.

The transitions live in the database (public.state_transitions) and are applied
by public._transition(). This module holds no second copy of the rules: it only
calls the engine, so the Python core and the app can never disagree about what
is legal.
"""
from db import fetch_one


class StateTransitionError(Exception):
    pass


def transition_order(conn, request_id: str, target_state: str, actor_role: str, actor_id: str, reason: str = "") -> str:
    row = fetch_one(
        conn,
        "select public._transition(%s::uuid, %s, %s::uuid, %s, %s) as new_state",
        (request_id, target_state, actor_id, actor_role, reason),
    )
    return row["new_state"] if row else None


def legal_targets(conn, current_state: str):
    from db import fetch_all
    rows = fetch_all(
        conn,
        "select to_state, allowed_actors from public.state_transitions where from_state = %s order by to_state",
        (current_state,),
    )
    return [(r["to_state"], r["allowed_actors"]) for r in rows]
