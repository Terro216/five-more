"""Optional sync service. No alarm scheduling or device control lives here."""
from __future__ import annotations

import base64
import hashlib
import json
import os
import re
import secrets
import sqlite3
import time
import uuid
from collections import OrderedDict
from contextlib import contextmanager
from threading import Lock
from dataclasses import dataclass
from datetime import datetime, timezone
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError
from pathlib import Path
from statistics import median
from typing import Any

from cryptography.fernet import Fernet
from fastapi import FastAPI, HTTPException, Request, Response
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool
from webauthn import (generate_registration_options, generate_authentication_options,
                      verify_registration_response, verify_authentication_response, options_to_json)
from webauthn.helpers.structs import AuthenticatorSelectionCriteria, ResidentKeyRequirement, UserVerificationRequirement

from .rate_limit import RateLimits


@dataclass(frozen=True)
class Config:
    directory: Path
    rp_id: str
    origins: tuple[str, ...]
    data_key: bytes
    audio_account_id: str = ""
    android_fingerprints: tuple[str, ...] = ()
    apple_app_ids: tuple[str, ...] = ()
    metadata_quota: int = 20_000_000
    audio_quota: int = 5_000_000_000
    account_limit: int = 1000

    @classmethod
    def environment(cls):
        rp = os.environ["FIVE_MORE_RP_ID"]
        if not re.fullmatch(r"[a-z0-9.-]+", rp) or "." not in rp:
            raise ValueError("Set a public relying-party domain")
        fingerprints = tuple(filter(None, os.getenv("FIVE_MORE_ANDROID_CERTIFICATES", "").split(",")))
        origins = [f"https://{rp}"]
        for fingerprint in fingerprints:
            raw = bytes.fromhex(fingerprint.replace(":", ""))
            if len(raw) != 32:
                raise ValueError("Invalid signing certificate fingerprint")
            origins.append("android:apk-key-hash:" + base64.urlsafe_b64encode(raw).decode().rstrip("="))
        return cls(Path(os.getenv("FIVE_MORE_DATA_DIR", "/data")), rp, tuple(origins),
                   Path(os.environ["FIVE_MORE_DATA_KEY_FILE"]).read_bytes().strip(),
                   os.getenv("FIVE_MORE_AUDIO_ACCOUNT_ID", ""), fingerprints,
                   tuple(filter(None, os.getenv("FIVE_MORE_APPLE_APP_IDS", "").split(","))))


def digest(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()


def fail(status: int, code: str):
    raise HTTPException(status, code)


class Store:
    def __init__(self, config: Config):
        self.config = config
        self.cipher = Fernet(config.data_key)
        self._summaries = OrderedDict()
        self._summary_lock = Lock()
        config.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.audio = config.directory / "audio"
        self.audio.mkdir(mode=0o700, exist_ok=True)
        self.path = config.directory / "sync.sqlite3"
        with self.connect() as db:
            db.executescript("""
                PRAGMA journal_mode=WAL;
                CREATE TABLE IF NOT EXISTS service_metadata(key TEXT PRIMARY KEY, value BLOB NOT NULL);
                CREATE TABLE IF NOT EXISTS accounts(id TEXT PRIMARY KEY, recovery TEXT UNIQUE NOT NULL, created INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS credentials(id TEXT PRIMARY KEY, account TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE, public_key BLOB NOT NULL, counter INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS sessions(hash TEXT PRIMARY KEY, id TEXT UNIQUE NOT NULL, account TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE, created INTEGER NOT NULL, expires INTEGER NOT NULL, name TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS challenges(id TEXT PRIMARY KEY, challenge BLOB NOT NULL, mode TEXT NOT NULL, account TEXT NOT NULL, expires INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS limits(key TEXT PRIMARY KEY, window INTEGER NOT NULL, count INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS records(seq INTEGER PRIMARY KEY AUTOINCREMENT, account TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE, kind TEXT NOT NULL, id TEXT NOT NULL, data BLOB NOT NULL, at INTEGER NOT NULL, revision INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, bytes INTEGER NOT NULL, UNIQUE(account,kind,id));
                CREATE INDEX IF NOT EXISTS records_account_seq ON records(account,seq DESC);
                CREATE INDEX IF NOT EXISTS records_account_time ON records(account,kind,at DESC,id DESC);
                CREATE TABLE IF NOT EXISTS audio(account TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE, id TEXT NOT NULL, file TEXT NOT NULL UNIQUE, bytes INTEGER NOT NULL, sha TEXT NOT NULL, PRIMARY KEY(account,id));
            """)
            check = db.execute("SELECT value FROM service_metadata WHERE key = 'encryption_check'").fetchone()
            if check is None:
                db.execute("INSERT INTO service_metadata VALUES('encryption_check',?)", (self.cipher.encrypt(b"five_more_v1"),))
            elif self.cipher.decrypt(check["value"]) != b"five_more_v1":
                raise ValueError("Invalid storage key")
        os.chmod(self.path, 0o600)

    @contextmanager
    def connect(self):
        db = sqlite3.connect(self.path, timeout=15)
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys=ON")
        try:
            with db:
                yield db
        finally:
            db.close()

    def pack(self, data):
        return self.cipher.encrypt(json.dumps(data, separators=(",", ":"), ensure_ascii=False).encode())

    def cached_summary(self, key):
        with self._summary_lock:
            hit = self._summaries.pop(key, None)
            if hit is None or hit[0] <= time.monotonic():
                return None
            self._summaries[key] = hit
        return json.loads(self.cipher.decrypt(hit[1]))

    def save_summary(self, key, result):
        # Keep the cache small even for unusually long diaries.
        payload = self.pack(result)
        if len(payload) <= 512_000:
            with self._summary_lock:
                self._summaries[key] = (time.monotonic() + 300, payload)
                while len(self._summaries) > 16:
                    self._summaries.popitem(last=False)

    def unpack(self, row):
        return {"kind": row["kind"], "id": row["id"], "at": row["at"], "revision": row["revision"],
                "deleted": bool(row["deleted"]), "data": json.loads(self.cipher.decrypt(row["data"]))}

    def session(self, db, account, name="Телефон", *, token=None):
        token = token or secrets.token_urlsafe(32)
        now = int(time.time())
        session_id = str(uuid.uuid4())
        db.execute("DELETE FROM sessions WHERE expires <= ?", (now,))
        if db.execute("SELECT COUNT(*) FROM sessions WHERE account = ?", (account,)).fetchone()[0] >= 64:
            fail(429, "too_many_sessions")
        db.execute("INSERT INTO sessions VALUES(?,?,?,?,?,?)", (digest(token), session_id, account, now, now + 90 * 86400, str(name)[:60]))
        return {"token": token, "sessionId": session_id, "accountId": account,
                "audioAllowed": account == self.config.audio_account_id, "expiresAt": (now + 90 * 86400) * 1000}

    def authenticated(self, request):
        header = request.headers.get("authorization", "")
        if not header.startswith("Bearer ") or len(header) > 200:
            fail(401, "sign_in_required")
        with self.connect() as db:
            row = db.execute("SELECT * FROM sessions WHERE hash = ? AND expires > ?", (digest(header[7:]), int(time.time()))).fetchone()
        if row is None:
            fail(401, "sign_in_required")
        return row

    def challenge(self, mode, account, challenge):
        identifier = secrets.token_urlsafe(32)
        with self.connect() as db:
            db.execute("DELETE FROM challenges WHERE expires < ?", (int(time.time()),))
            if db.execute("SELECT COUNT(*) FROM challenges").fetchone()[0] >= 10000:
                fail(429, "try_later")
            db.execute("INSERT INTO challenges VALUES(?,?,?,?,?)", (identifier, challenge, mode, account, int(time.time()) + 300))
        return identifier

    def consume(self, identifier, mode):
        if not isinstance(identifier, str):
            fail(400, "invalid_challenge")
        with self.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute("SELECT * FROM challenges WHERE id = ?", (identifier,)).fetchone()
            db.execute("DELETE FROM challenges WHERE id = ?", (identifier,))
        if row is None or row["mode"] != mode or row["expires"] < time.time():
            fail(400, "invalid_challenge")
        return row


def valid_record(raw):
    if not isinstance(raw, dict) or set(raw) != {"kind", "id", "data", "revision", "deleted"}:
        fail(422, "invalid_record")
    kind, identifier, data = raw["kind"], raw["id"], raw["data"]
    if kind not in ("event", "sleep", "note", "journal") or not isinstance(identifier, str) or not re.fullmatch(r"[a-zA-Z0-9:_.-]{1,150}", identifier):
        fail(422, "invalid_record")
    max_json_size = 131072 if kind == "journal" else 8192
    if not isinstance(data, dict) or len(json.dumps(data)) > max_json_size or type(raw["revision"]) is not int or raw["revision"] < 0 or type(raw["deleted"]) is not bool:
        fail(422, "invalid_record")
    allowed = {
        "event": {"eventId", "id", "occurrenceId", "type", "at", "snoozesUsed", "snoozedMinutes", "nextAt"},
        "sleep": {"occurrenceId", "wokeAt", "bedAt", "sleepQuality", "wakeQuality", "occurrences", "bedSource", "wakeSource", "separate"},
        "journal": {"occurrenceId", "at", "comment", "skipped", "estimate", "timeZone"},
        "note": {"file", "at", "seconds"},
    }[kind]
    if set(data) - allowed:
        fail(422, "unexpected_fields")
    id_field = {"event": "eventId", "sleep": "occurrenceId", "journal": "occurrenceId", "note": "file"}[kind]
    if data.get(id_field) != identifier:
        fail(422, "invalid_record_id")
    at = data.get("wokeAt" if kind == "sleep" else "at")
    if type(at) is not int or not 0 <= at <= 4133980800000:
        fail(422, "invalid_time")
    if kind == "event":
        if not isinstance(data.get("id"), str) or not isinstance(data.get("occurrenceId"), str) or data["id"].startswith("preview:"):
            fail(422, "preview_or_invalid_event")
        if data.get("type") not in {"armed", "fired", "ringing", "snoozed", "dismissed", "emergency", "emergency_dismissed", "timed_out", "cancelled", "missed", "schedule_failed"}:
            fail(422, "invalid_event_type")
        for field in ("snoozesUsed", "snoozedMinutes"):
            if type(data.get(field, 0)) is not int or not 0 <= data.get(field, 0) <= 100000:
                fail(422, "invalid_counter")
        if any(len(data[k]) > 150 for k in ("id", "occurrenceId")):
            fail(422, "invalid_record_id")
        if data.get("nextAt") is not None and (type(data["nextAt"]) is not int or not 0 <= data["nextAt"] <= 4133980800000):
            fail(422, "invalid_time")
        if raw["deleted"]:
            fail(422, "events_are_immutable")
    if kind == "sleep":
        if type(data.get("bedAt")) is not int or not 0 < at - data["bedAt"] <= 48 * 3600000:
            fail(422, "invalid_sleep_interval")
        if any(type(data.get(k)) is not int or not 1 <= data[k] <= 5 for k in ("sleepQuality", "wakeQuality")):
            fail(422, "invalid_rating")
        occurrences = data.get("occurrences", [])
        if not isinstance(occurrences, list) or len(occurrences) > 300 or any(not isinstance(o, str) or not re.fullmatch(r"[a-zA-Z0-9:_.-]{1,150}", o) for o in occurrences):
            fail(422, "invalid_sleep_members")
        if data.get("bedSource", "manual") not in {"manual", "habit", "alarm_setup"} or data.get("wakeSource", "alarm") not in {"manual", "alarm"} or type(data.get("separate", False)) is not bool:
            fail(422, "invalid_sleep_provenance")
    if kind == "journal":
        if identifier.startswith("preview:") or not isinstance(data.get("comment", ""), str) or type(data.get("skipped", False)) is not bool:
            fail(422, "invalid_journal")
        fields = {
            "estimate": {"bedtimeCandidate", "fallingAsleepMinutes", "source", "wakeAt"},
            "timeZone": {"bedAt", "bedtimeAt", "wakeAt", "bedOffsetMinutes", "wakeOffsetMinutes"},
        }
        minute_ranges = {"bedOffsetMinutes": (-1440, 1440), "wakeOffsetMinutes": (-1440, 1440),
                         "fallingAsleepMinutes": (0, 120)}
        for name, allowed_fields in fields.items():
            values = data.get(name, {})
            if not isinstance(values, dict) or set(values) - allowed_fields:
                fail(422, "invalid_journal_details")
            for key, value in values.items():
                if key == "source":
                    if value not in ("alarm_setup", "habit", "manual"):
                        fail(422, "invalid_sleep_provenance")
                    continue
                if value is None and key in ("bedtimeCandidate", "bedOffsetMinutes", "wakeOffsetMinutes"):
                    continue
                low, high = minute_ranges.get(key, (0, 4133980800000))
                if type(value) is not int or not low <= value <= high:
                    fail(422, "invalid_journal_details")
    if kind == "note":
        if not re.fullmatch(r"[a-fA-F0-9-]{36}\.m4a", identifier) or type(data.get("seconds")) is not int or not 0 <= data["seconds"] <= 86400:
            fail(422, "invalid_audio")
    return at


def snooze_minutes(group, start):
    """Check generations against ring and terminal counters before summing deltas."""
    steps = sorted(group["steps"])
    total = previous = 0
    finish = group.get("finish")
    for i, (count, spent, at) in enumerate(steps):
        if (count != i + 1 or spent <= previous or
                (i and steps[i - 1][2] > at) or (finish and at > finish[0])):
            return None
        if at >= start:
            total += spent - previous
        previous = spent
    for count, spent, at, terminal in group["checks"]:
        if (count > len(steps) or
                spent != (steps[count - 1][1] if count else 0) or
                (count and steps[count - 1][2] > at) or
                (count < len(steps) and (terminal or steps[count][2] < at))):
            return None
    return total


def create_app(config: Config | None = None):
    config = config or Config.environment()
    store = Store(config)
    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)
    app.state.store = store
    limits = RateLimits()

    async def admit(request, path, audio):
        if request.method == "GET" and path in (
            "/healthz", "/.well-known/assetlinks.json", "/.well-known/apple-app-site-association"
        ):
            return
        host = request.client.host if request.client else None
        if path.startswith("/v1/auth/") or not path.startswith("/v1/"):
            limits.public(host, path)
            return
        try:
            # Never grant a separate budget on the strength of a header alone.
            # Handlers recheck authorization after potentially slow uploads.
            session = await run_in_threadpool(store.authenticated, request)
        except HTTPException:
            limits.public(host, path)
            raise
        limits.member(session, audio)
        if audio and session["account"] != config.audio_account_id:
            fail(403, "audio_not_enabled")

    @app.middleware("http")
    async def boundaries(request, call_next):
        path = request.scope["path"]
        audio = path.startswith("/v1/audio/")
        maximum = 20_000_000 if audio else 512_000
        try:
            if int(request.headers.get("content-length", "0")) > maximum:
                return JSONResponse({"detail": "request_too_large"}, 413)
        except ValueError:
            return JSONResponse({"detail": "invalid_length"}, 400)
        try:
            await admit(request, path, audio)
        except HTTPException as error:
            return JSONResponse({"detail": error.detail}, error.status_code,
                                headers={"Cache-Control": "no-store", **(error.headers or {})})
        # Read a bounded stream, including chunked requests without Content-Length.
        body = bytearray()
        async for chunk in request.stream():
            body.extend(chunk)
            if len(body) > maximum:
                return JSONResponse({"detail": "request_too_large"}, 413)
        request._body = bytes(body)
        try:
            response = await call_next(request)
        except (json.JSONDecodeError, UnicodeDecodeError, KeyError, TypeError, ValueError):
            response = JSONResponse({"detail": "invalid_request"}, 400)
        response.headers["Cache-Control"] = "no-store"
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["Referrer-Policy"] = "no-referrer"
        return response

    @app.get("/healthz")
    def health():
        return {"ok": True}

    @app.get("/.well-known/assetlinks.json")
    def assetlinks():
        # Credential providers differ in the relation they validate. Keep both
        # scoped to this application and the explicitly configured certificates.
        return [{"relation": ["delegate_permission/common.get_login_creds", "delegate_permission/common.handle_all_urls"], "target": {
            "namespace": "android_app", "package_name": "dev.ilyamedve.fivemore", "sha256_cert_fingerprints": list(config.android_fingerprints)}}]

    @app.get("/.well-known/apple-app-site-association")
    def association():
        return {"webcredentials": {"apps": list(config.apple_app_ids)}}

    @app.post("/v1/auth/register/options")
    async def register_options(request: Request):
        account = str(uuid.uuid4())
        mode = "register"
        if request.headers.get("authorization"):
            account = store.authenticated(request)["account"]
            mode = "add"
        options = generate_registration_options(rp_id=config.rp_id, rp_name="Ещё пять", user_id=account.encode(), user_name=f"Ещё пять · {account[:8]}",
            authenticator_selection=AuthenticatorSelectionCriteria(resident_key=ResidentKeyRequirement.REQUIRED, user_verification=UserVerificationRequirement.REQUIRED))
        identifier = store.challenge(mode, account, options.challenge)
        return {"challengeId": identifier, "options": json.loads(options_to_json(options))}

    @app.post("/v1/auth/register/verify")
    async def register_verify(request: Request):
        body = await request.json()
        mode = "add" if request.headers.get("authorization") else "register"
        session = store.authenticated(request) if mode == "add" else None
        challenge = store.consume(body.get("challengeId"), mode)
        if session is not None and session["account"] != challenge["account"]:
            fail(403, "wrong_account")
        try:
            verified = verify_registration_response(credential=body["credential"], expected_challenge=challenge["challenge"], expected_rp_id=config.rp_id,
                expected_origin=list(config.origins), require_user_verification=True)
        except Exception:
            fail(400, "passkey_verification_failed")
        account = challenge["account"]
        recovery = secrets.token_urlsafe(32)
        with store.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            if mode == "add" and db.execute("SELECT 1 FROM sessions WHERE hash = ? AND expires > ?", (session["hash"], int(time.time()))).fetchone() is None:
                fail(401, "sign_in_required")
            if mode == "register":
                if db.execute("SELECT COUNT(*) FROM accounts").fetchone()[0] >= config.account_limit:
                    fail(503, "registration_capacity")
                db.execute("INSERT INTO accounts VALUES(?,?,?)", (account, digest(recovery), int(time.time())))
            if db.execute("SELECT COUNT(*) FROM credentials WHERE account = ?", (account,)).fetchone()[0] >= 10:
                fail(429, "too_many_passkeys")
            credential_id = base64.urlsafe_b64encode(verified.credential_id).decode().rstrip("=")
            try:
                db.execute("INSERT INTO credentials VALUES(?,?,?,?)", (credential_id, account, verified.credential_public_key, verified.sign_count))
            except sqlite3.IntegrityError:
                fail(409, "credential_already_registered")
            if mode == "add":
                return {"ok": True}
            result = store.session(db, account, body.get("deviceName", "Телефон"))
        return {**result, "recoveryKey": recovery}

    @app.post("/v1/auth/login/options")
    def login_options():
        options = generate_authentication_options(rp_id=config.rp_id, user_verification=UserVerificationRequirement.REQUIRED)
        return {"challengeId": store.challenge("login", "", options.challenge), "options": json.loads(options_to_json(options))}

    @app.post("/v1/auth/login/verify")
    async def login_verify(request: Request):
        body = await request.json()
        challenge = store.consume(body.get("challengeId"), "login")
        credential = body["credential"]
        with store.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            stored = db.execute("SELECT * FROM credentials WHERE id = ?", (credential.get("id"),)).fetchone()
            if stored is None:
                fail(400, "passkey_verification_failed")
            try:
                verified = verify_authentication_response(credential=credential, expected_challenge=challenge["challenge"], expected_rp_id=config.rp_id,
                    expected_origin=list(config.origins), credential_public_key=stored["public_key"], credential_current_sign_count=stored["counter"], require_user_verification=True)
                handle = credential.get("response", {}).get("userHandle")
                if handle and base64.urlsafe_b64decode(handle + "=" * (-len(handle) % 4)).decode() != stored["account"]:
                    fail(400, "passkey_verification_failed")
            except Exception:
                fail(400, "passkey_verification_failed")
            if body.get("expectedAccountId") not in (None, stored["account"]):
                fail(403, "wrong_account")
            db.execute("UPDATE credentials SET counter = ? WHERE id = ?", (verified.new_sign_count, stored["id"]))
            return store.session(db, stored["account"], body.get("deviceName", "Телефон"))

    @app.post("/v1/auth/recover")
    def recover_legacy():
        # A legacy client cannot retain the successor before the old key is revoked.
        fail(409, "recovery_upgrade_required")

    @app.post("/v1/auth/recover/prepare")
    async def prepare_recovery(request: Request):
        body = await request.json()
        key = body.get("recoveryKey", "")
        if not isinstance(key, str) or not 40 <= len(key) <= 100:
            fail(401, "invalid_recovery_key")
        next_key, token = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
        with store.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            account = db.execute("SELECT id FROM accounts WHERE recovery = ?", (digest(key),)).fetchone()
            if account is None:
                fail(401, "invalid_recovery_key")
            account = account["id"]
            if body.get("expectedAccountId") not in (None, account):
                fail(403, "wrong_account")
            now = int(time.time())
            db.execute("DELETE FROM challenges WHERE expires < ?", (now,))
            if db.execute("SELECT COUNT(*) FROM challenges").fetchone()[0] >= 10000:
                fail(429, "try_later")
            db.execute("INSERT INTO challenges VALUES(?,?,?,?,?)",
                       ("recovery:" + digest(token), digest(key) + digest(next_key),
                        "recover", account, now + 300))
        # These secrets stay inactive until the phone has stored both of them.
        return {"accountId": account, "recoveryKey": next_key, "token": token}

    @app.post("/v1/auth/recover/confirm")
    async def confirm_recovery(request: Request):
        body = await request.json()
        token, next_key, account = (body.get(k) for k in ("token", "recoveryKey", "accountId"))
        if not all(isinstance(s, str) and re.fullmatch(r"[a-zA-Z0-9_-]{43}", s) for s in (token, next_key)) or not isinstance(account, str):
            fail(400, "invalid_recovery_attempt")
        with store.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            now = int(time.time())
            current = db.execute("SELECT recovery FROM accounts WHERE id=?", (account,)).fetchone()
            if current is None:
                fail(410, "recovery_expired")
            if secrets.compare_digest(current["recovery"], digest(next_key)):
                # The response may have been lost. Only the same active session
                # can resume. Never reissue a revoked token or remove new passkeys.
                active = db.execute("SELECT id,expires FROM sessions WHERE account=? AND hash=? AND expires>?",
                                    (account, digest(token), now)).fetchone()
                if active is None:
                    fail(409, "recovery_session_expired")
                return {"token": token, "sessionId": active["id"], "accountId": account,
                        "expiresAt": active["expires"] * 1000, "audioAllowed": account == config.audio_account_id}
            challenge = db.execute("SELECT challenge FROM challenges WHERE id=? AND mode='recover' AND account=? AND expires>?",
                                   ("recovery:" + digest(token), account, now)).fetchone()
            if challenge is None or not secrets.compare_digest(challenge["challenge"], current["recovery"] + digest(next_key)):
                fail(410, "recovery_expired")
            db.execute("DELETE FROM challenges WHERE account=?", (account,))
            db.execute("UPDATE accounts SET recovery = ? WHERE id = ?", (digest(next_key), account))
            db.execute("DELETE FROM sessions WHERE account = ?", (account,))
            # A lost device may still have a passkey. Recovery revokes all old keys.
            db.execute("DELETE FROM credentials WHERE account = ?", (account,))
            return store.session(db, account, body.get("deviceName", "Телефон"), token=token)

    @app.get("/v1/account")
    def account(request: Request, audio: bool = False):
        session = store.authenticated(request)
        with store.connect() as db:
            sessions = [dict(r) for r in db.execute("SELECT id,name,created,expires FROM sessions WHERE account = ? AND expires > ? ORDER BY created DESC", (session["account"], int(time.time())))]
            generation = db.execute("SELECT value FROM service_metadata WHERE key='restore_generation'").fetchone()
            info = {"accountId": session["account"], "journalSupported": True,
                    "audioAllowed": session["account"] == config.audio_account_id, "sessions": sessions,
                    "restoreGeneration": generation["value"] if generation else ""}
            if audio and info["audioAllowed"]:
                info["audioFiles"] = [r["id"] for r in db.execute("SELECT id FROM audio WHERE account=?", (session["account"],))]
        return info

    @app.delete("/v1/sessions/{identifier}")
    def revoke(identifier: str, request: Request):
        session = store.authenticated(request)
        with store.connect() as db:
            db.execute("DELETE FROM sessions WHERE id = ? AND account = ?", (identifier, session["account"]))
        return {"ok": True}

    @app.post("/v1/sync")
    async def sync(request: Request):
        account = store.authenticated(request)["account"]
        body = await request.json()
        records = body.get("records")
        if not isinstance(records, list) or len(records) > 100:
            fail(422, "invalid_batch")
        validated = [(r, valid_record(r)) for r in records]
        if any(r["kind"] == "note" and not r["deleted"] for r, _ in validated) and account != config.audio_account_id:
            fail(403, "audio_not_enabled")
        accepted, conflicts, remove_audio = [], [], []
        with store.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            generation = db.execute("SELECT value FROM service_metadata WHERE key='restore_generation'").fetchone()
            if generation and body.get("restoreGeneration") != generation["value"]:
                fail(409, "archive_update_required")
            total = db.execute("SELECT COALESCE(SUM(bytes),0) FROM records WHERE account = ?", (account,)).fetchone()[0]
            for raw, at in validated:
                old = db.execute("SELECT * FROM records WHERE account = ? AND kind = ? AND id = ?", (account, raw["kind"], raw["id"])).fetchone()
                if old:
                    existing = store.unpack(old)
                    if existing["data"] == raw["data"] and existing["deleted"] == raw["deleted"]:
                        accepted.append({"kind": raw["kind"], "id": raw["id"], "revision": old["revision"]})
                        continue
                    if raw["kind"] == "event" or old["revision"] != raw["revision"]:
                        conflicts.append(existing)
                        continue
                elif raw["revision"] != 0 and not (generation and raw["kind"] == "note" and raw["deleted"]):
                    fail(409, "missing_base_revision")
                data = store.pack(raw["data"])
                total += len(data) - (old["bytes"] if old else 0)
                if total > config.metadata_quota:
                    fail(413, "storage_quota")
                revision = old["revision"] + 1 if old else 1
                # A fresh sequence on every update makes cursor pagination reliable.
                if old:
                    db.execute("DELETE FROM records WHERE seq = ?", (old["seq"],))
                db.execute("INSERT INTO records(account,kind,id,data,at,revision,deleted,bytes) VALUES(?,?,?,?,?,?,?,?)", (account, raw["kind"], raw["id"], data, at, revision, int(raw["deleted"]), len(data)))
                if raw["kind"] == "note" and raw["deleted"]:
                    audio_row = db.execute("SELECT file FROM audio WHERE account = ? AND id = ?", (account, raw["id"])).fetchone()
                    db.execute("DELETE FROM audio WHERE account = ? AND id = ?", (account, raw["id"]))
                    if audio_row:
                        remove_audio.append(store.audio / audio_row["file"])
                accepted.append({"kind": raw["kind"], "id": raw["id"], "revision": revision})
        for path in remove_audio:
            path.unlink(missing_ok=True)
        return {"accepted": accepted, "conflicts": conflicts}

    @app.get("/v1/changes")
    def changes(request: Request, cursor: int = 0, journal_only: bool = False):
        account = store.authenticated(request)["account"]
        if cursor < 0:
            fail(422, "invalid_cursor")
        with store.connect() as db:
            scope = "kind = 'journal'" if journal_only else "kind != 'journal'"
            rows = db.execute(f"SELECT * FROM records WHERE account = ? AND seq > ? AND {scope} ORDER BY seq LIMIT 201", (account, cursor)).fetchall()
        page = rows[:200]
        return {"records": [store.unpack(r) for r in page], "cursor": page[-1]["seq"] if page else cursor, "more": len(rows) > 200}

    @app.get("/v1/bootstrap")
    def bootstrap(request: Request):
        account = store.authenticated(request)["account"]
        with store.connect() as db:
            db.execute("BEGIN")
            cursor = db.execute("SELECT COALESCE(MAX(seq),0) FROM records WHERE account = ?", (account,)).fetchone()[0]
            rows = db.execute("SELECT * FROM records WHERE account = ? AND kind = 'event' ORDER BY at DESC,id DESC LIMIT 500", (account,)).fetchall()
            rows += db.execute("SELECT * FROM records WHERE account = ? AND kind IN ('sleep','note') ORDER BY at DESC,id DESC", (account,)).fetchall()
        return {"records": [store.unpack(r) for r in rows], "cursor": cursor}

    @app.get("/v1/history")
    def history(request: Request, before_at: int = 4133980800001, before_id: str = "~", start: int = 0, end: int = 4133980800001):
        account = store.authenticated(request)["account"]
        with store.connect() as db:
            rows = db.execute("SELECT * FROM records WHERE account = ? AND kind = 'event' AND deleted = 0 AND at >= ? AND at < ? AND (at < ? OR (at = ? AND id < ?)) ORDER BY at DESC,id DESC LIMIT 101", (account, start, end, before_at, before_at, before_id)).fetchall()
        return {"records": [store.unpack(r) for r in rows[:100]], "more": len(rows) > 100}

    @app.get("/v1/summary")
    def summary(request: Request, start: int = 0, end: int = 4133980800001, offset_minutes: int = 0, time_zone: str = ""):
        account = store.authenticated(request)["account"]
        if not 0 <= start < end <= 4133980800001 or not -840 <= offset_minutes <= 840:
            fail(422, "invalid_period")
        try:
            zone = ZoneInfo(time_zone) if time_zone else None
        except (ZoneInfoNotFoundError, ValueError):
            fail(422, "invalid_time_zone")
        groups, days, sleep, outcomes = {}, {}, [], [0, 0, 0]
        snoozes = 0
        def day(at):
            if zone is not None:
                return datetime.fromtimestamp(at / 1000, timezone.utc).astimezone(zone).strftime("%Y-%m-%d")
            return time.strftime("%Y-%m-%d", time.gmtime((at + offset_minutes * 60000) / 1000))
        with store.connect() as db:
            # One snapshot covers both the version and the records. Every edit,
            # including a deletion, creates a new monotonically increasing seq.
            db.execute("BEGIN")
            latest = db.execute("SELECT COALESCE(MAX(seq),0) FROM records WHERE account=?", (account,)).fetchone()[0]
            summary_key = (account, latest, start, end, time_zone, offset_minutes)
            cached = store.cached_summary(summary_key)
            if cached is not None:
                return cached
            rows = db.execute("SELECT at,data FROM records WHERE account=? AND kind='sleep' "
                              "AND deleted=0 AND at>=? AND at<? ORDER BY at,id", (account, start, end))
            for row in rows:
                at = row["at"]
                data = json.loads(store.cipher.decrypt(row["data"]))
                sleep.append({"day": day(at), "at": at, "samples": 1,
                              "hours": (at - data["bedAt"]) / 3600000,
                              "sleepQuality": data["sleepQuality"], "wakeQuality": data["wakeQuality"]})

            # Occurrence IDs are encrypted. Walk backwards only as far as
            # needed to recover initial rings, even across multi-day alarms.
            pending = set()
            unlinked = 0
            event_count = 0
            first_event = None
            rows = db.execute("SELECT at,data FROM records WHERE account=? AND kind='event' "
                              "AND deleted=0 AND at<? ORDER BY at DESC,id DESC", (account, end))
            for row in rows:
                at = row["at"]
                if at < start and not pending:
                    break
                data = json.loads(store.cipher.decrypt(row["data"]))
                kind = data["type"]
                if data["id"].startswith("preview:"):
                    continue
                event_count += int(at >= start)
                if kind in {"armed", "cancelled", "schedule_failed"}:
                    continue
                key = (data["id"], data["occurrenceId"])
                if not all(key):
                    unlinked += int(at >= start)
                    continue
                if at >= start:
                    first_event = at
                if at < start and key not in pending:
                    continue
                group = groups.setdefault(key, {"steps": [], "checks": []})
                spent, count = data.get("snoozedMinutes", 0), data.get("snoozesUsed", 0)
                if kind in {"fired", "ringing"}:
                    group["checks"].append((count, spent, at, False))
                    if count == 0 and spent == 0:
                        group["begin"] = at
                        pending.discard(key)
                elif kind == "snoozed":
                    group["steps"].append((count, spent, at))
                    if at >= start:
                        date = day(at)
                        days[date] = days.get(date, 0) + 1
                        snoozes += 1
                elif at >= start and "finish" not in group:
                    group["finish"] = (at, kind)
                    group["checks"].append((count, spent, at, True))
                if ("begin" not in group and
                        (kind in {"fired", "ringing", "snoozed", "dismissed"} or count or spent)):
                    pending.add(key)
            rows.close()
        wake = {}
        minutes = 0
        unfinished = 0
        durations = []
        for group in groups.values():
            delta = snooze_minutes(group, start)
            if delta is None:
                minutes = None
            elif minutes is not None:
                minutes += delta
            if "finish" not in group:
                unfinished += 1
                continue
            finish, kind = group["finish"]
            category = 0 if kind == "dismissed" else 1 if kind in {"emergency", "emergency_dismissed"} else 2
            outcomes[category] += 1
            if category == 0 and "begin" in group and group["begin"] < finish:
                duration = (finish - group["begin"]) / 60000
                durations.append(duration)
                wake.setdefault(day(finish), []).append(duration)
        result = {
            "summaryVersion": 2, "eventCount": event_count, "firstEvent": first_event,
            "unfinished": unfinished, "unlinked": unlinked,
            "snoozes": snoozes, "outcomes": outcomes, "snoozedMinutes": minutes,
            "medianWakeMinutes": median(durations) if durations else None,
            "snoozeDays": [{"day": k, "value": v} for k, v in sorted(days.items())],
            "wakeDays": [{"day": k, "value": sum(v) / len(v), "samples": len(v)}
                         for k, v in sorted(wake.items())],
            "sleepDays": sleep,
        }
        store.save_summary(summary_key, result)
        return result

    @app.put("/v1/audio/{identifier}")
    async def upload_audio(identifier: str, request: Request):
        account = store.authenticated(request)["account"]
        if account != config.audio_account_id:
            fail(403, "audio_not_enabled")
        if not re.fullmatch(r"[a-fA-F0-9-]{36}\.m4a", identifier):
            fail(422, "invalid_audio")
        data = await request.body()
        if len(data) < 12 or data[4:8] != b"ftyp":
            fail(422, "invalid_audio")
        sha = hashlib.sha256(data).hexdigest()
        with store.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            note = db.execute("SELECT 1 FROM records WHERE account = ? AND kind = 'note' AND id = ? AND deleted = 0", (account, identifier)).fetchone()
            if note is None:
                fail(404, "note_not_found")
            old = db.execute("SELECT * FROM audio WHERE account = ? AND id = ?", (account, identifier)).fetchone()
            if old:
                if old["sha"] != sha:
                    fail(409, "audio_is_immutable")
                return {"ok": True, "sha256": sha}
            size = db.execute("SELECT COALESCE(SUM(bytes),0) FROM audio WHERE account = ?", (account,)).fetchone()[0]
            if size + len(data) > config.audio_quota:
                fail(413, "audio_quota")
            name = secrets.token_hex(32)
            destination = store.audio / name
            with destination.open("xb") as file:
                os.chmod(destination, 0o600)
                file.write(store.cipher.encrypt(data))
                file.flush()
                os.fsync(file.fileno())
            try:
                db.execute("INSERT INTO audio VALUES(?,?,?,?,?)", (account, identifier, name, len(data), sha))
            except Exception:
                destination.unlink(missing_ok=True)
                raise
        return {"ok": True, "sha256": sha}

    @app.get("/v1/audio/{identifier}")
    def download_audio(identifier: str, request: Request):
        account = store.authenticated(request)["account"]
        if account != config.audio_account_id:
            fail(403, "audio_not_enabled")
        with store.connect() as db:
            row = db.execute("SELECT * FROM audio WHERE account = ? AND id = ?", (account, identifier)).fetchone()
        if row is None:
            fail(404, "audio_not_found")
        return Response(store.cipher.decrypt((store.audio / row["file"]).read_bytes()), media_type="audio/mp4")

    @app.delete("/v1/account")
    def delete_account(request: Request):
        session = store.authenticated(request)
        if session["created"] < time.time() - 300:
            fail(403, "fresh_sign_in_required")
        with store.connect() as db:
            rows = db.execute("SELECT file FROM audio WHERE account = ?", (session["account"],)).fetchall()
            db.execute("DELETE FROM challenges WHERE account = ?", (session["account"],))
            db.execute("DELETE FROM accounts WHERE id = ?", (session["account"],))
        with store._summary_lock:
            for key in list(store._summaries):
                if key[0] == session["account"]:
                    del store._summaries[key]
        for row in rows:
            (store.audio / row["file"]).unlink(missing_ok=True)
        return {"ok": True}

    return app
