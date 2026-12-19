#!/usr/bin/env python3
# Checks the retry table, the label mapping, and the full-pass decision. Run: python3 scripts/test_retry.py
import importlib.machinery
import importlib.util
import json
import os
import sqlite3
import sys
import types
import unittest
from unittest.mock import MagicMock, patch

from google.auth.exceptions import TransportError as AuthTransportError

try:
    import google.oauth2.credentials  # noqa: F401
    import googleapiclient.discovery  # noqa: F401
    import googleapiclient.errors  # noqa: F401
except ModuleNotFoundError:
    # Allow unit tests to run locally on hosts without google-api-python-client installed.
    class _HttpError(Exception):
        def __init__(self, resp, content):
            self.resp = resp
            self.content = content

    google = types.ModuleType('google')
    google_oauth2 = types.ModuleType('google.oauth2')
    google_oauth2_creds = types.ModuleType('google.oauth2.credentials')
    google_oauth2_creds.Credentials = MagicMock()
    googleapiclient = types.ModuleType('googleapiclient')
    googleapiclient_disc = types.ModuleType('googleapiclient.discovery')
    googleapiclient_disc.build = MagicMock()
    googleapiclient_err = types.ModuleType('googleapiclient.errors')
    googleapiclient_err.HttpError = _HttpError

    class _TransportError(Exception):
        pass

    googleapiclient_err.TransportError = _TransportError
    sys.modules.update({
        'google': google,
        'google.oauth2': google_oauth2,
        'google.oauth2.credentials': google_oauth2_creds,
        'googleapiclient': googleapiclient,
        'googleapiclient.discovery': googleapiclient_disc,
        'googleapiclient.errors': googleapiclient_err,
    })

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
path = os.path.join(root, 'rootfs', 'usr', 'libexec', 'oracle-os', 'gmail-mirror')
loader = importlib.machinery.SourceFileLoader('gmail_mirror', path)
spec = importlib.util.spec_from_loader('gmail_mirror', loader)
gm = importlib.util.module_from_spec(spec)
loader.exec_module(gm)


def failed_ids(db):
    return [a_id for (a_id,) in db.execute('SELECT a_id FROM failed')]


class RetryTest(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.db.executescript(gm.SCHEMA)
        self.mirror = gm.Mirror(None, None, self.db, dry_run=False)

    def test_failed_message_is_retried_and_cleared(self):
        attempts = []

        def reconcile(a_id):
            attempts.append(a_id)
            if len(attempts) == 1:
                raise RuntimeError('timeout')

        self.mirror.reconcile = reconcile
        self.mirror.safe_reconcile('x')
        self.assertEqual(failed_ids(self.db), ['x'])
        self.mirror.retry_failed()
        self.assertEqual(failed_ids(self.db), [])
        self.assertEqual(attempts, ['x', 'x'])

    def test_message_that_keeps_failing_stays_recorded(self):
        def reconcile(a_id):
            raise RuntimeError('quota')

        self.mirror.reconcile = reconcile
        self.mirror.safe_reconcile('x')
        self.mirror.retry_failed()
        self.assertEqual(failed_ids(self.db), ['x'])


class LabelMapTest(unittest.TestCase):
    def setUp(self):
        self.mirror = gm.Mirror(None, None, sqlite3.connect(':memory:'), dry_run=False)
        self.mirror.user_labels = {'L1a': 'L1b', 'L2a': 'L2b'}

    def test_system_labels_pass_through_and_user_labels_map(self):
        out = self.mirror.to_b(['INBOX', 'UNREAD', 'SENT', 'L1a'])
        self.assertEqual(out, {'INBOX', 'UNREAD', 'SENT', 'L1b'})

    def test_unknown_labels_are_dropped(self):
        self.assertEqual(self.mirror.to_b(['TRASH', 'SPAM', 'DRAFT', 'CATEGORY_SOCIAL', 'LX']), set())


class FullModeTest(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.db.executescript(gm.SCHEMA)
        self.mirror = gm.Mirror(None, None, self.db, dry_run=False)

    def test_no_state_means_full_pass(self):
        self.assertTrue(self.mirror.full_mode())

    def test_saved_point_means_incremental(self):
        self.mirror.set_meta('history', '12345')
        self.assertFalse(self.mirror.full_mode())

    def test_pass_in_progress_means_full_pass(self):
        self.mirror.set_meta('history', '12345')
        self.mirror.set_meta('full_history', '12340')
        self.assertTrue(self.mirror.full_mode())

    def test_empty_string_marker_still_means_full_pass(self):
        self.mirror.set_meta('history', '12345')
        self.mirror.set_meta('full_history', '')
        self.assertTrue(self.mirror.full_mode())

    # Marker teardown after a completed pass is covered by PassTest.test_full_pass_*, which
    # drives a real run and asserts full_history is gone.


class PassTest(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.db.executescript(gm.SCHEMA)

    def _services(self, messages, history_id='h1'):
        a = MagicMock()
        a.users().labels().list().execute.return_value = {'labels': []}
        a.users().getProfile().execute.return_value = {'historyId': history_id}
        a.users().messages().list().execute.return_value = {
            'messages': [{'id': m_id} for m_id in messages],
        }
        a.users().messages().get.side_effect = lambda userId, id, format: MagicMock(
            execute=MagicMock(return_value={
                'id': id,
                'labelIds': ['INBOX'],
                'raw': 'cmF3',
            })
        )
        b = MagicMock()
        b.users().labels().list().execute.return_value = {'labels': []}
        b.users().messages().insert.side_effect = lambda **kw: MagicMock(
            execute=MagicMock(return_value={'id': 'b-' + str(b.users().messages().insert.call_count)})
        )
        b.users().messages().get.side_effect = lambda **kw: MagicMock(
            execute=MagicMock(return_value={'labelIds': ['INBOX']})
        )
        return a, b

    def test_full_pass_imports_messages_trashes_gone_and_saves_history(self):
        self.db.execute("INSERT INTO msg VALUES ('gone1', 'b-gone1')")
        self.db.commit()
        a, b = self._services(['m1', 'm2'], history_id='999')
        mirror = gm.Mirror(a, b, self.db, dry_run=False)

        ok = mirror.run()
        self.assertTrue(ok)
        rows = dict(self.db.execute('SELECT a_id, b_id FROM msg').fetchall())
        self.assertEqual(set(rows), {'m1', 'm2', 'gone1'})
        b.users().messages().trash.assert_called_once_with(userId='me', id='b-gone1')
        self.assertEqual(mirror.meta('history'), '999')
        self.assertIsNone(mirror.meta('full_history'))

    def test_full_pass_sweep_limit_aborts_without_advancing_history(self):
        self.db.executemany(
            'INSERT INTO msg VALUES (?, ?)',
            [(f'gone{i}', f'b-gone{i}') for i in range(gm.MAX_SWEEP_TRASH + 1)],
        )
        self.db.commit()
        a, b = self._services([], history_id='500')
        mirror = gm.Mirror(a, b, self.db, dry_run=False)

        ok = mirror.run()
        self.assertFalse(ok)
        b.users().messages().trash.assert_not_called()
        self.assertIsNone(mirror.meta('history'))
        self.assertIsNone(mirror.meta('full_history'))

    def test_dry_run_preserves_failed_retry_queue(self):
        self.db.execute("INSERT INTO failed VALUES ('m1')")
        self.db.commit()
        a, b = self._services(['m1'], history_id='100')
        self.db.execute("INSERT OR REPLACE INTO meta VALUES ('history', '90')")
        self.db.commit()
        mirror = gm.Mirror(a, b, self.db, dry_run=True)
        a.users().history().list().execute.return_value = {'history': [], 'historyId': '90'}

        ok = mirror.run()
        self.assertTrue(ok)
        self.assertEqual(failed_ids(self.db), ['m1'])

    def test_import_falls_back_to_received_time_on_400(self):
        a, b = self._services(['m1'])
        calls = []

        def insert_side_effect(**kw):
            calls.append(kw['internalDateSource'])
            if kw['internalDateSource'] == 'dateHeader':
                raise gm.HttpError(
                    type('Resp', (dict,), {'status': 400, 'reason': 'Bad Request'})(),
                    b'{}',
                )
            return MagicMock(execute=MagicMock(return_value={'id': 'b-fallback'}))

        b.users().messages().insert.side_effect = insert_side_effect
        mirror = gm.Mirror(a, b, self.db, dry_run=False)
        mirror.import_b('m1', {'INBOX'})
        self.assertEqual(calls, ['dateHeader', 'receivedTime'])
        self.assertEqual(mirror.b_id_for('m1'), 'b-fallback')


class LabelMirrorTest(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.db.executescript(gm.SCHEMA)
        self.mirror = gm.Mirror(MagicMock(), MagicMock(), self.db, dry_run=False)

    def _labels(self, a_labels, b_labels):
        self.mirror.a.users().labels().list().execute.return_value = {'labels': a_labels}
        self.mirror.b.users().labels().list().execute.return_value = {'labels': b_labels}

    def test_rename_updates_the_b_label_in_place(self):
        self.db.execute("INSERT INTO label_map VALUES ('L1', 'B1', 'Old')")
        self._labels([{'id': 'L1', 'name': 'New', 'type': 'user'}],
                     [{'id': 'B1', 'name': 'Old', 'type': 'user'}])
        self.mirror.refresh_labels()
        kwargs = self.mirror.b.users().labels().update.call_args.kwargs
        self.assertEqual(kwargs['id'], 'B1')
        self.assertEqual(kwargs['body']['name'], 'New')
        self.assertEqual(self.mirror.user_labels, {'L1': 'B1'})
        self.assertEqual(self.db.execute("SELECT a_name FROM label_map WHERE a_id = 'L1'").fetchone()[0], 'New')

    def test_orphaned_labels_are_deleted(self):
        self.db.execute("INSERT INTO label_map VALUES ('L1', 'B1', 'Gone')")
        self._labels([],  # A has no user labels at all
                     [{'id': 'B1', 'name': 'Gone', 'type': 'user'},
                      {'id': 'B2', 'name': 'Untracked', 'type': 'user'}])
        self.mirror.refresh_labels()
        deleted = [c.kwargs['id'] for c in self.mirror.b.users().labels().delete.call_args_list]
        self.assertEqual(deleted, ['B1', 'B2'])
        self.assertEqual([r[0] for r in self.db.execute('SELECT a_id FROM label_map')], [])

    def test_mass_label_deletion_refuses(self):
        for i in range(gm.MAX_SWEEP_LABELS + 1):
            self.db.execute("INSERT INTO label_map VALUES (?, ?, ?)", (f'L{i}', f'B{i}', f'Gone{i}'))
        b_labels = [{'id': f'B{i}', 'name': f'Gone{i}', 'type': 'user'}
                    for i in range(gm.MAX_SWEEP_LABELS + 1)]
        self._labels([], b_labels)
        with self.assertRaises(RuntimeError):
            self.mirror.refresh_labels()
        self.mirror.b.users().labels().delete.assert_not_called()


class PendingAdoptionTest(unittest.TestCase):
    def _adopt(self, b_messages):
        db = sqlite3.connect(':memory:')
        db.executescript(gm.SCHEMA)
        a, b = MagicMock(), MagicMock()
        a.users().messages().get.return_value.execute.return_value = {
            'id': 'm1',
            'payload': {'headers': [{'name': 'Message-ID', 'value': '<x@example.com>'}]},
        }
        b.users().messages().list.return_value.execute.return_value = b_messages
        mirror = gm.Mirror(a, b, db, dry_run=False)
        db.execute("INSERT INTO pending VALUES ('m1')")
        mirror.reconcile_pending()
        return mirror, db

    def test_lost_mapping_is_adopted_by_message_id(self):
        mirror, db = self._adopt({'messages': [{'id': 'b1'}]})
        self.assertEqual(mirror.b_id_for('m1'), 'b1')
        self.assertEqual([r[0] for r in db.execute('SELECT a_id FROM pending')], [])

    def test_no_b_copy_leaves_the_message_to_import_normally(self):
        mirror, db = self._adopt({})
        self.assertIsNone(mirror.b_id_for('m1'))
        self.assertEqual([r[0] for r in db.execute('SELECT a_id FROM pending')], [])


class CallRetryTest(unittest.TestCase):
    def _http_err(self, status, content=b'{}'):
        return gm.HttpError(type('Resp', (dict,), {'status': status, 'reason': 'err'})(), content)

    def test_retries_transient_errors_and_succeeds(self):
        attempts = [self._http_err(429), self._http_err(503), 'ok']

        def req():
            val = attempts.pop(0)
            if isinstance(val, Exception):
                raise val
            return val

        with patch('mirror_lib.time.sleep') as sleep:
            self.assertEqual(gm.call(lambda: MagicMock(execute=req)), 'ok')
        self.assertEqual(sleep.call_count, 2)

    def test_does_not_retry_non_transient_404(self):
        with patch('mirror_lib.time.sleep') as sleep:
            with self.assertRaises(gm.HttpError):
                gm.call(lambda: MagicMock(execute=MagicMock(side_effect=self._http_err(404))))
        sleep.assert_not_called()

    def test_rate_limit_errors_exhaust_after_five_backoffs(self):
        with patch('mirror_lib.time.sleep') as sleep:
            with patch('mirror_lib.random.random', return_value=0):
                with self.assertRaises(gm.HttpError):
                    gm.call(lambda: MagicMock(execute=MagicMock(side_effect=self._http_err(429))))
        self.assertEqual([c.args[0] for c in sleep.call_args_list], [1, 2, 4, 8, 16])

    def test_403_rate_limit_is_retried(self):
        content = json.dumps({'error': {'errors': [{'reason': 'rateLimitExceeded'}]}}).encode()
        attempts = [self._http_err(403, content), 'ok']

        def req():
            val = attempts.pop(0)
            if isinstance(val, Exception):
                raise val
            return val

        with patch('mirror_lib.time.sleep'), patch('mirror_lib.random.random', return_value=0):
            self.assertEqual(gm.call(lambda: MagicMock(execute=req)), 'ok')

    def test_403_permission_error_is_not_retried(self):
        content = json.dumps({'error': {'errors': [{'reason': 'forbidden'}]}}).encode()
        with patch('mirror_lib.time.sleep') as sleep:
            with self.assertRaises(gm.HttpError):
                gm.call(lambda: MagicMock(execute=MagicMock(side_effect=self._http_err(403, content))))
        sleep.assert_not_called()

    def test_transport_errors_are_retried(self):
        attempts = [AuthTransportError('connection reset'), 'ok']

        def req():
            val = attempts.pop(0)
            if isinstance(val, Exception):
                raise val
            return val

        with patch('mirror_lib.time.sleep'), patch('mirror_lib.random.random', return_value=0):
            self.assertEqual(gm.call(lambda: MagicMock(execute=req)), 'ok')


class IncrementalTrashCapTest(unittest.TestCase):
    def _make_services(self, changed_ids, a_labels_by_id, b_labels_by_id):
        a = MagicMock()
        a.users().labels().list.return_value.execute.return_value = {'labels': []}
        a.users().history().list.return_value.execute.return_value = {
            'history': [{'messagesDeleted': [{'message': {'id': i}} for i in changed_ids]}],
            'historyId': 'h2',
        }

        def a_get(userId, id, format):
            return MagicMock(execute=MagicMock(return_value={'labelIds': a_labels_by_id[id]}))

        a.users().messages().get.side_effect = a_get

        b = MagicMock()
        b.users().labels().list.return_value.execute.return_value = {'labels': []}

        def b_get(userId, id, format):
            return MagicMock(execute=MagicMock(return_value={'labelIds': b_labels_by_id[id]}))

        b.users().messages().get.side_effect = b_get
        return a, b

    def _make_db(self, pairs):
        db = sqlite3.connect(':memory:')
        db.executescript(gm.SCHEMA)
        db.execute("INSERT INTO meta VALUES ('history', 'h1')")
        db.executemany('INSERT INTO msg VALUES (?, ?)', pairs)
        db.commit()
        return db

    def test_incremental_aborts_over_cap_without_trashing_or_advancing_history(self):
        a, b = self._make_services(
            ['a1', 'a2', 'a3'],
            {'a1': ['TRASH'], 'a2': ['TRASH'], 'a3': ['TRASH']},
            {'b1': ['INBOX'], 'b2': ['INBOX'], 'b3': ['INBOX']},
        )
        db = self._make_db([('a1', 'b1'), ('a2', 'b2'), ('a3', 'b3')])
        mirror = gm.Mirror(a, b, db, dry_run=False)
        with patch.object(gm, 'MAX_SWEEP_TRASH', 2):
            ok = mirror.run()
        self.assertFalse(ok)
        self.assertTrue(mirror.aborted)
        b.users().messages().trash.assert_not_called()
        self.assertEqual(mirror.meta('history'), 'h1')

    def test_incremental_skips_already_trashed_and_trashes_within_cap(self):
        a, b = self._make_services(
            ['a1', 'a2', 'a3'],
            {'a1': ['TRASH'], 'a2': ['TRASH'], 'a3': ['TRASH']},
            {'b1': ['INBOX'], 'b2': ['INBOX'], 'b3': ['TRASH']},
        )
        db = self._make_db([('a1', 'b1'), ('a2', 'b2'), ('a3', 'b3')])
        mirror = gm.Mirror(a, b, db, dry_run=False)
        with patch.object(gm, 'MAX_SWEEP_TRASH', 2):
            ok = mirror.run()
        self.assertTrue(ok)
        self.assertEqual(b.users().messages().trash.call_count, 2)
        self.assertEqual(mirror.meta('history'), 'h2')


if __name__ == '__main__':
    unittest.main()
