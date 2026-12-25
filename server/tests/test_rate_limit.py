import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

from cryptography.fernet import Fernet
from fastapi import HTTPException
from fastapi.testclient import TestClient
from uvicorn.middleware.proxy_headers import ProxyHeadersMiddleware

from server.app import Config, create_app
from server.rate_limit import RateLimits, source
from server.tests.test_api import Authenticator


LOGIN = "/v1/auth/login/options"


class BudgetTest(unittest.TestCase):
    def test_source_normalization(self):
        self.assertEqual(source(None), "unknown")
        self.assertEqual(source("not-an-address"), "unknown")
        self.assertEqual(source("::ffff:192.0.2.1"), source("192.0.2.1"))
        self.assertEqual(source("2001:0db8::1"), source("2001:db8::ffff"))
        self.assertNotEqual(source("2001:db8::1"), source("2001:db8:0:1::1"))

    def test_parallel_attempts_are_atomic_and_rotation_has_a_ceiling(self):
        limits = RateLimits()

        def attempt(peer):
            try:
                limits.public(peer, LOGIN)
                return 200
            except HTTPException as error:
                return error.status_code

        with ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(attempt, ["192.0.2.1"] * 100))
        self.assertEqual(results.count(200), 30)
        self.assertEqual(results.count(429), 70)
        for i in range(90):
            self.assertEqual(attempt(f"198.51.100.{i}"), 200)
        self.assertEqual(attempt("203.0.113.1"), 429)
        limits.public("203.0.113.1", "/v1/auth/register/options")

    def test_session_and_account_limits_are_atomic(self):
        limits = RateLimits()
        phone = dict(id="phone", account="one")
        tablet = dict(id="tablet", account="one")
        for _ in range(600):
            limits.member(phone, False)
        for _ in range(5):
            with self.assertRaises(HTTPException):
                limits.member(phone, False)
        for _ in range(600):
            limits.member(tablet, False)
        with self.assertRaises(HTTPException) as limited:
            limits.member(dict(id="new", account="one"), False)
        self.assertEqual(limited.exception.status_code, 429)
        limits.member(phone, True)
        limits.member(dict(id="different", account="two"), False)


class RequestTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.now = 10.0
        self.limits = RateLimits(clock=lambda: self.now)
        config = Config(Path(temp.name), "sync.example.test",
                        ("https://sync.example.test",), Fernet.generate_key())
        with patch("server.app.RateLimits", return_value=self.limits):
            self.app = create_app(config)
        self.store = self.app.state.store

    def client(self, peer="192.0.2.1", trusted=""):
        api = ProxyHeadersMiddleware(self.app, trusted_hosts=trusted)
        client = TestClient(api, client=(peer, 1234))
        self.addCleanup(client.close)
        return client

    def register(self, client):
        auth = Authenticator()
        options = client.post("/v1/auth/register/options").json()
        result = client.post("/v1/auth/register/verify", json={
            "challengeId": options["challengeId"],
            "credential": auth.registration(options["options"]),
        })
        self.assertEqual(result.status_code, 200)
        return result.json()

    def assert_limited(self, response, retry=60):
        self.assertEqual(response.status_code, 429)
        self.assertEqual(response.json(), {"detail": "try_later"})
        self.assertEqual(response.headers["retry-after"], str(retry))
        self.assertEqual(response.headers["cache-control"], "no-store")

    def test_untrusted_headers_peer_change_and_expiry(self):
        for trusted in ("", "192.0.2.99"):
            client = self.client(trusted=trusted)
            for i in range(30):
                headers = {"X-Forwarded-For": f"198.51.100.{i}, 203.0.113.{i}",
                           "X-Real-IP": f"198.51.100.{i}", "Forwarded": f"for=203.0.113.{i}",
                           "X-Forwarded-Proto": "https", "X-Device-ID": str(i),
                           "Authorization": f"Bearer unverified{i}"}
                self.assertEqual(client.post(LOGIN, headers=headers).status_code, 200)
            self.now += 52.3
            self.assert_limited(client.post(LOGIN), 8)
            self.assert_limited(client.post("/v1/auth/login/verify", json={}), 8)
            self.assertEqual(self.client("192.0.2.2").post(LOGIN).status_code, 200)
            self.assertEqual(client.post("/v1/auth/register/options").status_code, 200)
            self.assertEqual(client.get("/healthz").status_code, 200)
            self.now += 7.7
            self.assertEqual(client.post(LOGIN).status_code, 200)
            self.now += 60

    def test_only_explicit_transport_peer_can_supply_a_forwarded_address(self):
        proxy = "192.0.2.10"
        allowed = self.client(proxy, proxy)
        direct = self.client("192.0.2.11", proxy)
        forwarded = {"X-Forwarded-For": "2001:db8::1"}
        for _ in range(30):
            self.assertEqual(allowed.post(LOGIN, headers=forwarded).status_code, 200)
        self.assert_limited(allowed.post(LOGIN, headers={"X-Forwarded-For": "2001:db8::2"}))
        self.assertEqual(allowed.post(LOGIN, headers={"X-Forwarded-For": "2001:db8:1::1"}).status_code, 200)
        self.assertEqual(direct.post(LOGIN, headers=forwarded).status_code, 200)

    def test_shared_peer_distinct_accounts_sessions_and_operations(self):
        client = self.client()
        first = self.register(client)
        second = self.register(client)
        headers = {"Authorization": "Bearer " + first["token"]}
        with self.store.connect() as db:
            tablet = self.store.session(db, first["accountId"])
        session = {"id": first["sessionId"], "account": first["accountId"]}
        for _ in range(599):
            self.limits.member(session, False)
        self.assertEqual(client.get("/v1/account", headers=headers).status_code, 200)
        self.assert_limited(client.post("/v1/sync", json={"records": []}, headers=headers))
        self.assert_limited(self.client("192.0.2.42").get("/v1/account", headers=headers))
        for other in (tablet, second):
            other_headers = {"Authorization": "Bearer " + other["token"]}
            self.assertEqual(client.get("/v1/account", headers=other_headers).status_code, 200)
        self.assertEqual(client.get("/v1/audio/no-file", headers=headers).status_code, 403)
        for _ in range(59):
            self.limits.member(session, True)
        self.assert_limited(client.put("/v1/audio/no-file", headers=headers, content=b"test"))
        self.assertEqual(client.post(LOGIN).status_code, 200)

    def test_invalid_bearer_cannot_mint_budgets_or_spend_valid_session(self):
        client = self.client()
        identity = self.register(client)
        for _ in range(599):
            self.limits.public("192.0.2.1", "/v1/account")
        self.assertEqual(client.get("/v1/account", headers={"Authorization": "Bearer bad"}).status_code, 401)
        self.assert_limited(client.get("/v1/account", headers={"Authorization": "Bearer new"}))
        self.assert_limited(client.get("/v1/audio/missing"))
        headers = {"Authorization": "Bearer " + identity["token"]}
        self.assertEqual(client.get("/v1/changes", headers=headers).status_code, 200)
        self.assertEqual(client.get("/.well-known/assetlinks.json").status_code, 200)

    def test_health_and_quota_checks_never_take_sqlite_writer(self):
        client = self.client()
        identity = self.register(client)
        headers = {"Authorization": "Bearer " + identity["token"]}
        with self.store.connect() as db:
            db.execute("INSERT INTO limits VALUES('legacy',1,1)")
        with self.store.connect() as db:
            version = db.execute("PRAGMA data_version").fetchone()[0]
            db.execute("BEGIN IMMEDIATE")
            with patch.object(self.store, "connect", side_effect=AssertionError("health opened SQLite")):
                self.assertEqual(client.get("/healthz").json(), {"ok": True})
            self.assertEqual(client.get("/v1/account", headers=headers).status_code, 200)
            self.assertEqual(client.get("/v1/changes", headers=headers).status_code, 200)
            db.rollback()
            self.assertEqual(db.execute("PRAGMA data_version").fetchone()[0], version)
            self.assertEqual([tuple(r) for r in db.execute("SELECT * FROM limits")], [("legacy", 1, 1)])
