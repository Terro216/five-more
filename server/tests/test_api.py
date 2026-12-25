import base64
import hashlib
import json
import tempfile
import unittest
import uuid
from unittest.mock import patch
from dataclasses import replace
from pathlib import Path

import cbor2
from cryptography.fernet import Fernet
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from fastapi.testclient import TestClient

from server.app import Config, create_app, digest


def enc(value):
    return base64.urlsafe_b64encode(value).decode().rstrip('=')


class Authenticator:
    def __init__(self):
        self.key = ec.generate_private_key(ec.SECP256R1())
        self.id = uuid.uuid4().bytes
        self.counter = 0
        self.handle = None

    def registration(self, options, origin='https://sync.example.test', flags=0x45):
        self.handle = options['user']['id']
        pub = self.key.public_key().public_numbers()
        cose = cbor2.dumps({1: 2, 3: -7, -1: 1, -2: pub.x.to_bytes(32, 'big'), -3: pub.y.to_bytes(32, 'big')})
        auth = hashlib.sha256(options['rp']['id'].encode()).digest() + bytes([flags]) + bytes(4) + bytes(16) + len(self.id).to_bytes(2, 'big') + self.id + cose
        client = json.dumps({'type': 'webauthn.create', 'challenge': options['challenge'], 'origin': origin, 'crossOrigin': False}).encode()
        return {'id': enc(self.id), 'rawId': enc(self.id), 'type': 'public-key', 'response': {
            'clientDataJSON': enc(client), 'attestationObject': enc(cbor2.dumps({'fmt': 'none', 'attStmt': {}, 'authData': auth}))}}

    def authentication(self, options, origin='https://sync.example.test', flags=0x05):
        self.counter += 1
        auth = hashlib.sha256(options['rpId'].encode()).digest() + bytes([flags]) + self.counter.to_bytes(4, 'big')
        client = json.dumps({'type': 'webauthn.get', 'challenge': options['challenge'], 'origin': origin, 'crossOrigin': False}).encode()
        signature = self.key.sign(auth + hashlib.sha256(client).digest(), ec.ECDSA(hashes.SHA256()))
        return {'id': enc(self.id), 'rawId': enc(self.id), 'type': 'public-key', 'response': {'clientDataJSON': enc(client), 'authenticatorData': enc(auth), 'signature': enc(signature), 'userHandle': self.handle}}


class ApiTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.config = Config(Path(self.temp.name), 'sync.example.test', ('https://sync.example.test',), Fernet.generate_key())
        self.app = create_app(self.config)
        self.client = TestClient(self.app)
        self.auth = Authenticator()
        self.identity = self.register(self.auth)
        self.headers = {'Authorization': 'Bearer ' + self.identity['token']}

    def tearDown(self):
        self.client.close()
        self.temp.cleanup()

    def register(self, authenticator):
        options = self.client.post('/v1/auth/register/options').json()
        response = self.client.post('/v1/auth/register/verify', json={'challengeId': options['challengeId'], 'credential': authenticator.registration(options['options'])})
        self.assertEqual(response.status_code, 200, response.text)
        return response.json()

    def event(self, index=1, at=1793200000000, kind='snoozed'):
        identifier = f'e-{index}'
        return {'kind': 'event', 'id': identifier, 'revision': 0, 'deleted': False, 'data': {'eventId': identifier, 'id': 'alarm', 'occurrenceId': f'occ-{index}', 'at': at, 'type': kind, 'snoozesUsed': 1, 'snoozedMinutes': 5}}

    def sync(self, records, headers=None):
        return self.client.post('/v1/sync', headers=headers or self.headers, json={'records': records})

    def prepare(self, **options):
        return self.client.post('/v1/auth/recover/prepare',
                                json={'recoveryKey': self.identity['recoveryKey'], **options})

    def confirm(self, attempt):
        return self.client.post('/v1/auth/recover/confirm', json=attempt)

    def enable_audio(self):
        self.client.close()
        self.app = create_app(replace(self.config, audio_account_id=self.identity['accountId']))
        self.client = TestClient(self.app)

    def test_android_association_supports_both_provider_checks_without_broadening_identity(self):
        fingerprints = (':'.join(['AB'] * 32), ':'.join(['CD'] * 32))
        app = create_app(replace(self.config, android_fingerprints=fingerprints))
        with TestClient(app) as client:
            response = client.get('/.well-known/assetlinks.json', follow_redirects=False)
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.headers['content-type'], 'application/json')
        self.assertEqual(response.json(), [{
            'relation': [
                'delegate_permission/common.get_login_creds',
                'delegate_permission/common.handle_all_urls',
            ],
            'target': {
                'namespace': 'android_app',
                'package_name': 'dev.ilyamedve.fivemore',
                'sha256_cert_fingerprints': list(fingerprints),
            },
        }])

    def test_recovery_cannot_be_undone_by_an_inflight_add_passkey(self):
        from server.app import verify_registration_response
        options = self.client.post('/v1/auth/register/options', headers=self.headers).json()
        authenticator = Authenticator()
        fresh = {}
        def verify_then_recover(**kwargs):
            verified = verify_registration_response(**kwargs)
            response = self.confirm(self.prepare().json())
            self.assertEqual(response.status_code, 200)
            fresh.update(response.json())
            return verified
        with patch('server.app.verify_registration_response', side_effect=verify_then_recover):
            result = self.client.post('/v1/auth/register/verify', headers=self.headers, json={'challengeId': options['challengeId'], 'credential': authenticator.registration(options['options'])})
        self.assertEqual(result.status_code, 401)
        with self.app.state.store.connect() as db:
            self.assertEqual(db.execute('SELECT COUNT(*) FROM credentials WHERE account = ?', (fresh['accountId'],)).fetchone()[0], 0)

    def test_wrong_encryption_key_fails_startup(self):
        from cryptography.fernet import InvalidToken
        self.assertEqual(self.sync([self.event()]).status_code, 200)
        with self.assertRaises(InvalidToken):
            create_app(replace(self.config, data_key=Fernet.generate_key()))

    def test_recovery_of_a_different_bound_account_does_not_revoke_access(self):
        response = self.prepare(expectedAccountId='different-account')
        self.assertEqual(response.status_code, 403)
        self.assertEqual(self.client.get('/v1/account', headers=self.headers).status_code, 200)
        result = self.confirm(self.prepare(expectedAccountId=self.identity['accountId']).json())
        self.assertEqual(result.status_code, 200)

    def test_day_buckets_use_timezone_rules_across_dst(self):
        from datetime import datetime
        # Berlin midnight is UTC+2 before the autumn transition, UTC+1 after.
        before = int(datetime.fromisoformat('2026-10-24T22:30:00+00:00').timestamp() * 1000)
        after = int(datetime.fromisoformat('2026-10-25T22:30:00+00:00').timestamp() * 1000)
        self.assertEqual(self.sync([self.event(1, before), self.event(2, after)]).status_code, 200)
        result = self.client.get('/v1/summary?time_zone=Europe%2FBerlin', headers=self.headers)
        self.assertEqual(result.status_code, 200)
        self.assertEqual(result.json()['snoozeDays'], [{'day': '2026-10-25', 'value': 2}])
        self.assertEqual(self.client.get('/v1/summary?time_zone=invalid', headers=self.headers).status_code, 422)

    def test_real_passkey_login_and_replay(self):
        options = self.client.post('/v1/auth/login/options').json()
        body = {'challengeId': options['challengeId'], 'credential': self.auth.authentication(options['options'])}
        result = self.client.post('/v1/auth/login/verify', json=body)
        self.assertEqual(result.status_code, 200, result.text)
        self.assertEqual(result.json()['accountId'], self.identity['accountId'])
        self.assertEqual(self.client.post('/v1/auth/login/verify', json=body).status_code, 400)

    def test_wrong_origin_missing_user_verification_and_handle(self):
        for origin, flags, bad_handle in [('https://phishing.example.test', 5, False), ('https://sync.example.test', 1, False), ('https://sync.example.test', 5, True)]:
            options = self.client.post('/v1/auth/login/options').json()
            credential = self.auth.authentication(options['options'], origin, flags)
            if bad_handle:
                credential['response']['userHandle'] = enc(b'another-account')
            result = self.client.post('/v1/auth/login/verify', json={'challengeId': options['challengeId'], 'credential': credential})
            self.assertEqual(result.status_code, 400)

    def test_challenge_expires(self):
        options = self.client.post('/v1/auth/login/options').json()
        with self.app.state.store.connect() as db:
            db.execute('UPDATE challenges SET expires=0')
        result = self.client.post('/v1/auth/login/verify', json={'challengeId': options['challengeId'], 'credential': self.auth.authentication(options['options'])})
        self.assertEqual(result.status_code, 400)

    def test_recovery_rotates_secret_and_revokes_old_access(self):
        attempt = self.prepare().json()
        result = self.confirm(attempt)
        self.assertEqual(result.status_code, 200)
        self.assertTrue(attempt['recoveryKey'] != self.identity['recoveryKey'])
        self.assertEqual(self.client.get('/v1/account', headers=self.headers).status_code, 401)
        self.assertEqual(self.prepare().status_code, 401)
        self.assertEqual(self.prepare(recoveryKey=attempt['recoveryKey']).status_code, 200)
        with self.app.state.store.connect() as db:
            self.assertEqual(db.execute('SELECT COUNT(*) FROM credentials').fetchone()[0], 0)
            self.assertTrue(db.execute('SELECT recovery FROM accounts').fetchone()[0] == digest(attempt['recoveryKey']))

    def test_prepare_only_and_legacy_recovery_never_revoke_credentials(self):
        self.assertEqual(self.client.post('/v1/auth/recover', json={'recoveryKey': self.identity['recoveryKey']}).status_code, 409)
        attempt = self.prepare().json()
        with self.app.state.store.connect() as db:
            row = db.execute("SELECT id, challenge FROM challenges WHERE mode='recover'").fetchone()
            self.assertTrue(attempt['token'] not in row['id'] and attempt['recoveryKey'] not in row['challenge'])
            db.execute("UPDATE challenges SET expires=0 WHERE mode='recover'")
        self.assertEqual(self.confirm(attempt).status_code, 410)
        self.assertEqual(self.client.get('/v1/account', headers=self.headers).status_code, 200)
        self.assertEqual(self.prepare().status_code, 200)

    def test_lost_prepare_and_confirm_responses_survive_restarts(self):
        def reopen():
            self.client.close()
            self.app = create_app(self.config)
            self.client = TestClient(self.app)

        # Drop the entire first prepare payload. Neither access method changed.
        self.assertEqual(self.prepare().status_code, 200)
        reopen()
        self.assertEqual(self.client.get('/v1/account', headers=self.headers).status_code, 200)
        options = self.client.post('/v1/auth/login/options').json()
        login = self.client.post('/v1/auth/login/verify', json={
            'challengeId': options['challengeId'],
            'credential': self.auth.authentication(options['options']),
        })
        self.assertEqual(login.status_code, 200)
        attempt = self.prepare().json()
        replacement = {'Authorization': 'Bearer ' + attempt['token']}
        self.assertEqual(self.client.get('/v1/account', headers=replacement).status_code, 401)

        # Commit, lose the confirmation response, and resume with the staged
        # pair after the service has restarted against the same temporary DB.
        self.assertEqual(self.confirm(attempt).status_code, 200)
        reopen()
        for _ in range(2):
            self.assertEqual(self.confirm(attempt).status_code, 200)
        self.assertEqual(self.client.get('/v1/account', headers=replacement).status_code, 200)
        self.assertEqual(self.client.get('/v1/account', headers=self.headers).status_code, 401)
        with self.app.state.store.connect() as db:
            self.assertEqual(db.execute('SELECT COUNT(*) FROM sessions').fetchone()[0], 1)
            self.assertEqual(db.execute('SELECT COUNT(*) FROM credentials').fetchone()[0], 0)
            self.assertEqual(db.execute("SELECT COUNT(*) FROM challenges WHERE mode='recover'").fetchone()[0], 0)

    def test_failed_confirm_transaction_preserves_existing_access_and_retry(self):
        attempt = self.prepare().json()
        replacement = {'Authorization': 'Bearer ' + attempt['token']}
        # Fail at the last step, after revocation statements but before commit.
        store = self.app.state.store
        with patch.object(store, 'session', side_effect=ValueError('session unavailable')):
            self.assertEqual(self.confirm(attempt).status_code, 400)
        self.assertEqual(self.client.get('/v1/account', headers=self.headers).status_code, 200)
        self.assertEqual(self.client.get('/v1/account', headers=replacement).status_code, 401)
        with store.connect() as db:
            self.assertEqual(db.execute('SELECT COUNT(*) FROM credentials').fetchone()[0], 1)
            self.assertEqual(db.execute("SELECT COUNT(*) FROM challenges WHERE mode='recover'").fetchone()[0], 1)
        self.assertEqual(self.prepare().status_code, 200)
        self.assertEqual(self.confirm(attempt).status_code, 200)
        self.assertEqual(self.client.get('/v1/account', headers=replacement).status_code, 200)

    def test_lost_recovery_reply_and_parallel_attempts_are_safe(self):
        first, second = self.prepare().json(), self.prepare().json()
        self.assertEqual(self.confirm({**first, 'recoveryKey': second['recoveryKey']}).status_code, 410)
        self.assertEqual(self.confirm(first).status_code, 200)  # discard the reply
        self.assertEqual(self.confirm(second).status_code, 410)
        reply = self.confirm(first)
        self.assertEqual(reply.status_code, 200)
        self.assertTrue(reply.json()['token'] == first['token'])
        headers = {'Authorization': 'Bearer ' + first['token']}
        options = self.client.post('/v1/auth/register/options', headers=headers).json()
        result = self.client.post('/v1/auth/register/verify', headers=headers, json={
            'challengeId': options['challengeId'], 'credential': Authenticator().registration(options['options'])})
        self.assertEqual(result.status_code, 200)
        self.assertEqual(self.confirm(first).json()['sessionId'], reply.json()['sessionId'])
        with self.app.state.store.connect() as db:
            self.assertEqual(db.execute('SELECT COUNT(*) FROM credentials').fetchone()[0], 1)
            self.assertEqual(db.execute('SELECT COUNT(*) FROM sessions').fetchone()[0], 1)
        self.client.delete('/v1/sessions/' + reply.json()['sessionId'], headers=headers)
        self.assertEqual(self.confirm(first).status_code, 409)
        self.assertEqual(self.client.get('/v1/account', headers=headers).status_code, 401)

    def test_isolation_and_idempotency(self):
        other = self.register(Authenticator())
        other_headers = {'Authorization': 'Bearer ' + other['token']}
        self.assertEqual(self.sync([self.event()]).status_code, 200)
        self.assertEqual(self.sync([self.event()]).json()['accepted'][0]['revision'], 1)
        self.assertEqual(self.client.get('/v1/bootstrap', headers=other_headers).json()['records'], [])
        self.assertEqual(self.client.get('/v1/history', headers=other_headers).json()['records'], [])
        self.assertEqual(self.client.get('/v1/summary', headers=other_headers).json()['snoozes'], 0)
        result = self.client.get('/v1/account', headers=self.headers)
        foreign_id = self.client.get('/v1/account', headers=other_headers).json()['sessions'][0]['id']
        self.client.delete('/v1/sessions/' + foreign_id, headers=self.headers)
        self.assertEqual(self.client.get('/v1/account', headers=other_headers).status_code, 200)
        self.assertEqual(result.headers['cache-control'], 'no-store')

    def test_events_cannot_be_rewritten(self):
        self.sync([self.event()])
        edited = self.event(kind='dismissed')
        edited['revision'] = 1
        result = self.sync([edited]).json()
        self.assertEqual(len(result['conflicts']), 1)
        self.assertEqual(result['conflicts'][0]['data']['type'], 'snoozed')

    def test_atomic_batch_and_no_preview_uploads(self):
        invalid = self.event(2)
        invalid['data']['id'] = 'preview:test'
        self.assertEqual(self.sync([self.event(), invalid]).status_code, 422)
        self.assertEqual(self.client.get('/v1/bootstrap', headers=self.headers).json()['records'], [])

    def test_multiple_sleep_episodes_keep_duration_and_ratings(self):
        morning = 1793516400000
        evening = morning + 8 * 3600000
        def episode(identifier, wake, hours, rating):
            return {'kind': 'sleep', 'id': identifier, 'revision': 0, 'deleted': False, 'data': {
                'occurrenceId': identifier, 'wokeAt': wake, 'bedAt': wake - hours * 3600000,
                'sleepQuality': rating, 'wakeQuality': rating}}
        self.assertEqual(self.sync([episode("night", morning, 8, 4), episode("nap", evening, 1, 2)]).status_code, 200)
        rows = self.client.get('/v1/summary', headers=self.headers).json()['sleepDays']
        self.assertEqual([r['at'] for r in rows], [morning, evening])
        self.assertEqual(rows[0]['day'], rows[1]['day'])
        self.assertEqual([r['hours'] for r in rows], [8, 1])
        self.assertEqual([r['sleepQuality'] for r in rows], [4, 2])
        self.assertEqual([r['samples'] for r in rows], [1, 1])

    def test_summary_deltas_ignore_minutes_before_period_and_zero_length_observations(self):
        start = 1793516400000
        def step(index, occurrence, minute, kind, count=0, spent=0):
            record = self.event(index, start + minute * 60000, kind)
            record['data'].update(occurrenceId=occurrence, snoozesUsed=count, snoozedMinutes=spent)
            return record
        rows = [step(1, 'a', -10, 'fired'),
                step(2, 'a', -9, 'snoozed', 1, 5),
                step(3, 'a', 1, 'snoozed', 2, 8),
                step(4, 'a', 4, 'dismissed', 2, 8),
                step(5, 'b', 5, 'fired'), step(6, 'b', 7, 'dismissed'),
                step(7, 'c', 8, 'fired'), step(8, 'c', 8, 'dismissed'),
                step(9, 'd', 10, 'fired'), step(10, 'd', 12, 'emergency_dismissed'),
                step(11, 'e', 14, 'fired'), step(12, 'e', 17, 'dismissed')]
        self.assertEqual(self.sync(rows).status_code, 200)
        result = self.client.get('/v1/summary', params={'start': start}, headers=self.headers).json()
        self.assertEqual(result['snoozes'], 1)
        self.assertEqual(result['snoozedMinutes'], 3)
        self.assertEqual(result['medianWakeMinutes'], 3)
        self.assertEqual(result['outcomes'], [4, 1, 0])
        self.assertEqual(result['wakeDays'][0]['samples'], 3)
        self.assertAlmostEqual(result['wakeDays'][0]['value'], 19 / 3)
        full = self.client.get('/v1/summary', headers=self.headers).json()
        self.assertEqual(full['snoozedMinutes'], 8)
        self.assertEqual(self.sync([step(13, 'legacy', 25, 'snoozed')]).status_code, 200)
        self.assertIsNone(self.client.get('/v1/summary', headers=self.headers).json()['snoozedMinutes'])

    def test_summary_chains_cross_days_with_repeated_rings_and_partial_records(self):
        start = 1793516400000

        def step(i, key, minute, kind, n=0, spent=0):
            row = self.event(i, start + minute * 60000, kind)
            row['data'].update(occurrenceId=key, snoozesUsed=n, snoozedMinutes=spent)
            return row

        rows = [step(1, 'a', -3000, 'fired'),
                step(2, 'a', -1600, 'snoozed', 1, 4),
                step(3, 'a', 0, 'fired', 1, 4),
                step(4, 'a', 1, 'snoozed', 2, 11),
                step(5, 'a', 8, 'fired', 2, 11),
                step(6, 'a', 9, 'dismissed', 2, 11),
                step(7, 'b', 60, 'fired'),
                step(8, 'b', 65, 'dismissed'),
                step(9, 'open', 70, 'fired'),
                step(10, 'extra', 90, 'snoozed', 1, 10),
                step(11, 'other', -1500, 'snoozed', 1, 3)]
        self.assertEqual(self.sync(rows[::-1]).status_code, 200)
        params = dict(start=start, end=start + 90 * 60000, time_zone='Europe/Berlin')

        def summary():
            return self.client.get('/v1/summary', params=params, headers=self.headers).json()

        result = summary()
        self.assertEqual(result['summaryVersion'], 2)
        self.assertEqual(result['eventCount'], 7)
        self.assertEqual(result['snoozes'], 1)
        self.assertEqual(result['snoozedMinutes'], 7)
        self.assertEqual(result['unfinished'], 1)
        self.assertEqual(result['outcomes'], [2, 0, 0])
        self.assertEqual(result['medianWakeMinutes'], (3009 + 5) / 2)
        self.assertEqual(sum(r['samples'] for r in result['wakeDays']), 2)
        missing = [step(12, 'gap', 20, 'fired', 1, 5),
                   step(13, 'gap', 24, 'dismissed', 1, 5)]
        self.assertEqual(self.sync(missing).status_code, 200)
        result = summary()
        self.assertEqual(result['outcomes'], [3, 0, 0])
        self.assertIsNone(result['snoozedMinutes'])
        self.assertEqual(result['medianWakeMinutes'], 1507)

    def test_summary_uses_historical_offset_at_midnight(self):
        # Berlin, 00:30 local before and after the spring time change.
        from datetime import datetime
        stamps = [int(datetime.fromisoformat(t).timestamp() * 1000)
                  for t in ('2026-03-28T23:30:00+00:00', '2026-03-29T22:30:00+00:00')]
        self.assertEqual(self.sync([self.event(i, at) for i, at in enumerate(stamps)]).status_code, 200)
        result = self.client.get('/v1/summary?time_zone=Europe%2FBerlin', headers=self.headers).json()
        self.assertEqual(result['snoozeDays'], [{'day': '2026-03-29', 'value': 1},
                                                {'day': '2026-03-30', 'value': 1}])

    def test_summary_cache_respects_identity_period_zone_edits_and_revocation(self):
        store = self.app.state.store
        def summary(**params):
            return self.client.get('/v1/summary', params=params, headers=self.headers).json()
        self.assertEqual(self.sync([self.event()]).status_code, 200)
        with patch.object(store, 'save_summary', wraps=store.save_summary) as save:
            self.assertEqual(summary()['snoozes'], 1)
            self.assertEqual(summary()['snoozes'], 1)
            self.assertEqual(save.call_count, 1)
            self.assertEqual(summary(end=1793200000000)['snoozes'], 0)
            self.assertEqual(summary(time_zone='Europe/Berlin')['snoozes'], 1)
            self.assertEqual(save.call_count, 3)
            other = self.register(Authenticator())
            headers = {'Authorization': 'Bearer ' + other['token']}
            self.assertEqual(self.client.get('/v1/summary', headers=headers).json()['snoozes'], 0)
            self.assertEqual(self.sync([self.event(2)]).status_code, 200)
            self.assertEqual(summary()['snoozes'], 2)
            for i in range(20):
                summary(start=i)
            self.assertLessEqual(len(store._summaries), 16)
            self.assertEqual(self.client.delete('/v1/account', headers=self.headers).status_code, 200)
            self.assertEqual(self.client.get('/v1/summary', headers=self.headers).status_code, 401)
            self.assertFalse(any(k[0] == self.identity['accountId'] for k in store._summaries))

    def test_history_more_than_500_and_complete_summary(self):
        for chunk in range(6):
            self.assertEqual(self.sync([self.event(chunk * 100 + i) for i in range(100)]).status_code, 200)
        bootstrap = self.client.get('/v1/bootstrap', headers=self.headers).json()
        self.assertEqual(len(bootstrap['records']), 500)
        self.assertEqual(self.client.get('/v1/summary', headers=self.headers).json()['snoozes'], 600)
        identifiers, params = set(), {}
        while True:
            page = self.client.get('/v1/history', params=params, headers=self.headers).json()
            identifiers.update(r['id'] for r in page['records'])
            if not page['more']:
                break
            last = page['records'][-1]
            params = {'before_at': last['at'], 'before_id': last['id']}
        self.assertEqual(len(identifiers), 600)

    def test_period_boundary_keeps_original_ring(self):
        start = 1793200000000
        fired = self.event(1, start - 60000, 'fired')
        dismissed = self.event(2, start + 120000, 'dismissed')
        dismissed['data']['occurrenceId'] = fired['data']['occurrenceId']
        # The generic event fixture represents generation one (a re-ring).
        for record in (fired, dismissed):
            record['data'].update(snoozesUsed=0, snoozedMinutes=0)
        self.sync([fired, dismissed])
        result = self.client.get('/v1/summary', params={'start': start, 'end': start + 180000}, headers=self.headers).json()
        self.assertEqual(result['outcomes'], [1, 0, 0])
        self.assertEqual(result['wakeDays'][0]['value'], 3)

    def test_audio_denied_for_every_account_by_default(self):
        identifier = str(uuid.uuid4()) + '.m4a'
        payload = {'kind': 'note', 'id': identifier, 'revision': 0, 'deleted': False, 'data': {'file': identifier, 'at': 1793200000000, 'seconds': 300}}
        self.assertEqual(self.sync([payload]).status_code, 403)
        self.assertEqual(self.client.put('/v1/audio/' + identifier, headers=self.headers, content=b'1234ftypM4A ').status_code, 403)
        self.assertEqual(self.client.get('/v1/audio/' + identifier, headers=self.headers).status_code, 403)

    def test_owner_audio_round_trip_encrypted_and_other_account_denied(self):
        self.enable_audio()
        identifier = str(uuid.uuid4()) + '.m4a'
        payload = {'kind': 'note', 'id': identifier, 'revision': 0, 'deleted': False, 'data': {'file': identifier, 'at': 1793200000000, 'seconds': 300}}
        self.assertEqual(self.sync([payload]).status_code, 200)
        audio = b'1234ftypM4A ' + b'private-voice-data' * 10
        self.assertEqual(self.client.put('/v1/audio/' + identifier, headers=self.headers, content=audio).status_code, 200)
        self.assertNotIn('audioFiles', self.client.get('/v1/account', headers=self.headers).json())
        self.assertEqual(self.client.get('/v1/account?audio=true', headers=self.headers).json()['audioFiles'], [identifier])
        self.assertEqual(self.client.get('/v1/audio/' + identifier, headers=self.headers).content, audio)
        other = self.register(Authenticator())
        headers = {'Authorization': 'Bearer ' + other['token']}
        self.assertEqual(self.client.get('/v1/audio/' + identifier, headers=headers).status_code, 403)
        file = next((Path(self.temp.name) / 'audio').iterdir())
        self.assertNotIn(b'private-voice-data', file.read_bytes())
        with self.app.state.store.connect() as db:
            self.assertNotIn(identifier.encode(), db.execute('SELECT data FROM records').fetchone()[0])
        payload.update(revision=1, deleted=True)
        self.assertEqual(self.sync([payload]).status_code, 200)
        self.assertEqual(self.client.get('/v1/audio/' + identifier, headers=self.headers).status_code, 404)
        self.assertFalse(file.exists())

    def test_sleep_revision_conflicts_and_deletion_cursor(self):
        payload = {'kind': 'sleep', 'id': 'night', 'revision': 0, 'deleted': False, 'data': {'occurrenceId': 'night', 'bedAt': 1793170000000, 'wokeAt': 1793200000000, 'sleepQuality': 3, 'wakeQuality': 4}}
        self.sync([payload])
        cursor = self.client.get('/v1/bootstrap', headers=self.headers).json()['cursor']
        payload['data']['sleepQuality'] = 5
        self.assertEqual(len(self.sync([payload]).json()['conflicts']), 1)
        payload.update(revision=1, deleted=True)
        self.assertEqual(self.sync([payload]).status_code, 200)
        changes = self.client.get('/v1/changes', params={'cursor': cursor}, headers=self.headers).json()
        self.assertTrue(changes['records'][0]['deleted'])
        self.assertGreater(changes['cursor'], cursor)

    def test_private_diary_round_trip_is_independent_of_ratings_and_old_clients(self):
        diary = {'kind': 'journal', 'id': 'night', 'revision': 0, 'deleted': False,
                 'data': {'occurrenceId': 'night', 'at': 1793200000000, 'comment': 'Спал спокойно 🌙',
                          'estimate': {'source': 'habit', 'fallingAsleepMinutes': 20},
                          'timeZone': {'wakeAt': 1793200000000, 'wakeOffsetMinutes': 180}}}
        self.assertTrue(self.client.get('/v1/account', headers=self.headers).json()['journalSupported'])
        self.assertEqual(self.sync([diary]).json()['accepted'][0]['revision'], 1)
        self.assertEqual(self.sync([diary]).json()['accepted'][0]['revision'], 1)
        for path in ('/v1/changes', '/v1/bootstrap'):
            self.assertEqual(self.client.get(path, headers=self.headers).json()['records'], [])
        path = '/v1/changes?journal_only=true'
        page = self.client.get(path, headers=self.headers).json()
        self.assertEqual(page['records'][0]['data'], diary['data'])
        other = self.register(Authenticator())
        self.assertEqual(self.client.get(path, headers={'Authorization': 'Bearer ' + other['token']}).json()['records'], [])
        del diary['data']['comment']
        self.assertEqual(self.sync([diary]).json()['conflicts'][0]['revision'], 1)
        diary['revision'] = 1
        self.assertEqual(self.sync([diary]).json()['accepted'][0]['revision'], 2)
        latest = self.client.get(path + '&cursor=' + str(page['cursor']), headers=self.headers).json()
        self.assertNotIn('comment', latest['records'][0]['data'])
        for field, value in (('comment', {}), ('skipped', 1), ('estimate', {'audio': 'file'}), ('timeZone', {'wakeOffsetMinutes': 9999})):
            invalid = dict(diary, data={**diary['data'], field: value})
            self.assertEqual(self.sync([invalid]).status_code, 422)

    def test_unauthorized_requests_and_large_body(self):
        for path in ('/v1/account', '/v1/bootstrap', '/v1/history', '/v1/summary', '/v1/changes'):
            self.assertEqual(self.client.get(path).status_code, 401)
        response = self.client.post('/v1/sync', headers=self.headers, content=b'a' * 512001)
        self.assertEqual(response.status_code, 413)

    def test_quota_rolls_back_entire_batch(self):
        self.client.close()
        self.app = create_app(replace(self.config, metadata_quota=1))
        self.client = TestClient(self.app)
        self.assertEqual(self.sync([self.event()]).status_code, 413)
        self.assertEqual(self.client.get('/v1/bootstrap', headers=self.headers).json()['records'], [])


if __name__ == '__main__':
    unittest.main()
