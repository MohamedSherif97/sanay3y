"""SANAY3Y data access.

Postgres (Supabase) is the single source of truth. This module is a client of
it: it holds no schema of its own. The previous SQLite mirror of the same
tables is gone on purpose, so the two definitions cannot drift.

Env: SANAY3Y_DATABASE_URL  (postgres://user:pass@host:port/db?sslmode=require)
"""
import os
import contextlib

import psycopg2
import psycopg2.extras


def get_connection(url: str | None = None):
    dsn = url or os.environ.get("SANAY3Y_DATABASE_URL")
    if not dsn:
        raise RuntimeError("SANAY3Y_DATABASE_URL is not set")
    conn = psycopg2.connect(dsn, connect_timeout=15, sslmode=os.environ.get("SANAY3Y_SSLMODE", "require"))
    conn.autocommit = False
    return conn


@contextlib.contextmanager
def transaction(url: str | None = None):
    """Commit on success, roll back on any exception."""
    conn = get_connection(url)
    try:
        yield conn
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def fetch_one(conn, sql, params=None):
    with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        cur.execute(sql, params or ())
        return cur.fetchone()


def fetch_all(conn, sql, params=None):
    with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        cur.execute(sql, params or ())
        return cur.fetchall()


def execute(conn, sql, params=None):
    with conn.cursor() as cur:
        cur.execute(sql, params or ())
        return cur.rowcount
