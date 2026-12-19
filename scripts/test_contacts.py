#!/usr/bin/env python3
# Checks that A's source metadata is stripped on write, and that group memberships map by name.
# Run: python3 scripts/test_contacts.py
import importlib.machinery
import importlib.util
import os
import sqlite3
import sys
import types
import unittest
from unittest.mock import MagicMock, patch

try:
    import google.oauth2.credentials  # noqa: F401
    import googleapiclient.discovery  # noqa: F401
    import googleapiclient.errors  # noqa: F401
except ModuleNotFoundError:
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
path = os.path.join(root, 'rootfs', 'usr', 'libexec', 'oracle-os', 'contacts-mirror')
loader = importlib.machinery.SourceFileLoader('contacts_mirror', path)
spec = importlib.util.spec_from_loader('contacts_mirror', loader)
cm = importlib.util.module_from_spec(spec)
loader.exec_module(cm)


class StripMetadataTest(unittest.TestCase):
    def test_removes_metadata_at_every_depth(self):
        person = {
            'metadata': {'sources': [{'id': 'x', 'type': 'CONTACT'}]},
            'names': [{'givenName': 'A', 'metadata': {'primary': True}}],
            'phoneNumbers': [{'value': '123', 'metadata': {}}],
            'emailAddresses': [{'value': 'a@b.c', 'metadata': {'contactGroupMembership': 1}}],
        }
        out = cm.strip_metadata(person)
        self.assertEqual(out, {
            'names': [{'givenName': 'A'}],
            'phoneNumbers': [{'value': '123'}],
            'emailAddresses': [{'value': 'a@b.c'}],
        })

    def test_keeps_values_that_merely_look_like_metadata(self):
        out = cm.strip_metadata({'biographies': [{'value': 'metadata'}], 'note': ['metadata']})
        self.assertEqual(out, {'biographies': [{'value': 'metadata'}], 'note': ['metadata']})

    def test_scalars_pass_through(self):
        self.assertEqual(cm.strip_metadata('x'), 'x')
        self.assertEqual(cm.strip_metadata(5), 5)


class GroupMapTest(unittest.TestCase):
    def setUp(self):
        self.mirror = cm.Mirror(None, None, sqlite3.connect(':memory:'), dry_run=True)
        self.mirror.group_map = {'people/groupA': 'contactGroups/B'}

    def test_user_groups_map_and_system_groups_are_skipped(self):
        person = {'memberships': [
            {'contactGroupMembership': {'contactGroupResourceName': 'people/groupA'}},
            {'contactGroupMembership': {'contactGroupResourceName': 'people/groupGone'}},
            {'contactGroupMembership': {'contactGroupResourceName': 'contactGroups/friends'}},
        ]}
        self.assertEqual(self.mirror.user_groups_of(person), ['people/groupA'])

    def test_body_maps_memberships_and_drops_a_only_fields(self):
        person = {
            'resourceName': 'people/1', 'etag': 'e1', 'photos': [{'url': 'http://x'}],
            'names': [{'givenName': 'A', 'metadata': {'primary': True}}],
            'memberships': [
                {'contactGroupMembership': {'contactGroupResourceName': 'people/groupA'}},
            ],
        }
        body = self.mirror.body_for(person)
        self.assertEqual(body, {
            'names': [{'givenName': 'A'}],
            'memberships': [{'contactGroupMembership':
                             {'contactGroupResourceName': 'contactGroups/B'}}],
        })

    def test_body_keeps_my_contacts_membership(self):
        person = {
            'resourceName': 'people/1', 'etag': 'e1',
            'names': [{'givenName': 'A'}],
            'memberships': [
                {'contactGroupMembership': {'contactGroupResourceName': 'contactGroups/myContacts'}},
                {'contactGroupMembership': {'contactGroupResourceName': 'contactGroups/friends'}},
            ],
        }
        body = self.mirror.body_for(person)
        self.assertEqual(body, {
            'names': [{'givenName': 'A'}],
            'memberships': [{'contactGroupMembership':
                             {'contactGroupResourceName': 'contactGroups/myContacts'}}],
        })


class SyncPassTest(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.db.executescript(cm.SCHEMA)

    def test_upsert_updates_with_my_contacts_and_404_delete_clears_row(self):
        self.db.execute("INSERT INTO contact VALUES ('people/a1', 'people/b1', 'etag0')")
        self.db.execute("INSERT INTO contact VALUES ('people/a2', 'people/b2', 'etag0')")
        self.db.execute("INSERT INTO meta VALUES ('sync_token', 'tok1')")
        self.db.commit()

        a = MagicMock()
        a.contactGroups().list().execute.return_value = {'contactGroups': []}
        a.people().connections().list().execute.return_value = {
            'connections': [
                {
                    'resourceName': 'people/a1',
                    'etag': 'etag1',
                    'names': [{'givenName': 'Updated'}],
                    'memberships': [{'contactGroupMembership': {
                        'contactGroupResourceName': 'contactGroups/myContacts'}}],
                },
                {
                    'resourceName': 'people/a2',
                    'metadata': {'deleted': True},
                },
            ],
            'nextSyncToken': 'tok2',
        }
        b = MagicMock()
        b.contactGroups().list().execute.return_value = {'contactGroups': []}
        b.people().get().execute.return_value = {'etag': 'b-etag'}
        b.people().deleteContact.side_effect = cm.HttpError(
            type('Resp', (dict,), {'status': 404, 'reason': 'Not Found'})(),
            b'{}',
        )

        mirror = cm.Mirror(a, b, self.db, dry_run=False)
        ok = mirror.run()
        self.assertTrue(ok)
        update_call = b.people().updateContact.call_args.kwargs
        self.assertEqual(update_call['resourceName'], 'people/b1')
        self.assertEqual(update_call['body']['etag'], 'b-etag')
        self.assertEqual(update_call['body']['memberships'], [
            {'contactGroupMembership': {'contactGroupResourceName': 'contactGroups/myContacts'}}
        ])
        self.assertIsNone(mirror.row('people/a2'))
        self.assertEqual(mirror.meta('sync_token'), 'tok2')


class GroupMirrorTest(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.db.executescript(cm.SCHEMA)
        self.mirror = cm.Mirror(MagicMock(), MagicMock(), self.db, dry_run=False)

    def _groups(self, a_groups, b_groups):
        self.mirror.a.contactGroups().list().execute.return_value = {'contactGroups': a_groups}
        self.mirror.b.contactGroups().list().execute.return_value = {'contactGroups': b_groups}

    def test_rename_updates_the_b_group_in_place(self):
        self.db.execute("INSERT INTO group_map VALUES ('aG1', 'bG1', 'Old')")
        self._groups([{'resourceName': 'aG1', 'name': 'New', 'groupType': 'USER_CONTACT_GROUP'}],
                     [{'resourceName': 'bG1', 'name': 'Old', 'groupType': 'USER_CONTACT_GROUP'}])
        self.mirror.refresh_groups()
        kwargs = self.mirror.b.contactGroups().update.call_args.kwargs
        self.assertEqual(kwargs['resourceName'], 'bG1')
        self.assertEqual(kwargs['body']['contactGroup']['name'], 'New')
        self.assertEqual(self.mirror.group_map, {'aG1': 'bG1'})

    def test_orphaned_groups_are_deleted(self):
        self.db.execute("INSERT INTO group_map VALUES ('aG1', 'bG1', 'Gone')")
        self._groups([],  # A has no user groups at all
                     [{'resourceName': 'bG1', 'name': 'Gone', 'groupType': 'USER_CONTACT_GROUP'}])
        self.mirror.refresh_groups()
        self.mirror.b.contactGroups().delete.assert_called_once()
        self.assertEqual([r[0] for r in self.db.execute('SELECT a_res FROM group_map')], [])

    def test_mass_group_deletion_refuses(self):
        for i in range(cm.MAX_SWEEP_GROUPS + 1):
            self.db.execute("INSERT INTO group_map VALUES (?, ?, ?)", (f'a{i}', f'b{i}', f'Gone{i}'))
        b_groups = [{'resourceName': f'b{i}', 'name': f'Gone{i}', 'groupType': 'USER_CONTACT_GROUP'}
                    for i in range(cm.MAX_SWEEP_GROUPS + 1)]
        self._groups([], b_groups)
        with self.assertRaises(RuntimeError):
            self.mirror.refresh_groups()
        self.mirror.b.contactGroups().delete.assert_not_called()


class PendingAdoptionTest(unittest.TestCase):
    def _adopt(self, results):
        db = sqlite3.connect(':memory:')
        db.executescript(cm.SCHEMA)
        a, b = MagicMock(), MagicMock()
        a.people().get.return_value.execute.return_value = {
            'resourceName': 'people/a1', 'etag': 'eA',
            'emailAddresses': [{'value': 'x@example.com'}],
        }
        b.people().searchContacts.return_value.execute.return_value = {'results': results}
        mirror = cm.Mirror(a, b, db, dry_run=False)
        db.execute("INSERT INTO pending VALUES ('people/a1')")
        mirror.reconcile_pending()
        return mirror, db

    def test_lost_mapping_is_adopted_by_exact_email(self):
        mirror, db = self._adopt([
            {'person': {'resourceName': 'people/b1',
                        'emailAddresses': [{'value': 'x@example.com'}]}},
        ])
        self.assertEqual(mirror.row('people/a1'), ('people/b1', 'eA'))
        self.assertEqual([r[0] for r in db.execute('SELECT a_res FROM pending')], [])

    def test_ambiguous_matches_are_left_for_a_human(self):
        mirror, db = self._adopt([
            {'person': {'resourceName': 'people/b1',
                        'emailAddresses': [{'value': 'x@example.com'}]}},
            {'person': {'resourceName': 'people/b2',
                        'emailAddresses': [{'value': 'x@example.com'}]}},
        ])
        self.assertIsNone(mirror.row('people/a1'))
        self.assertEqual(mirror.stats['errors'], 1)
        self.assertEqual([r[0] for r in db.execute('SELECT a_res FROM pending')], [])


class SafetyTest(unittest.TestCase):
    """Deletion-aware listing, sweep guards, and the failed-contact retry queue."""

    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.db.executescript(cm.SCHEMA)

    def _services(self, connections, next_sync_token='tok2'):
        a = MagicMock()
        a.contactGroups().list().execute.return_value = {'contactGroups': []}
        a.people().connections().list().execute.return_value = {
            'connections': connections, 'nextSyncToken': next_sync_token,
        }
        b = MagicMock()
        b.contactGroups().list().execute.return_value = {'contactGroups': []}
        return a, b

    def test_field_mask_requests_metadata_for_deletion_detection(self):
        a, b = self._services([])
        cm.Mirror(a, b, self.db, dry_run=True).full()
        fields = a.people().connections().list.call_args.kwargs['personFields']
        self.assertIn('metadata', fields.split(','))

    def test_token_advances_and_failures_are_recorded(self):
        a, b = self._services([
            {'resourceName': 'people/ok', 'etag': 'e1', 'names': [{'givenName': 'Ok'}]},
            {'resourceName': 'people/bad', 'etag': 'e2', 'names': [{'givenName': 'Bad'}]},
        ])
        b.people().createContact.side_effect = [
            MagicMock(execute=MagicMock(return_value={'resourceName': 'people/b-ok'})),
            cm.HttpError(type('Resp', (dict,), {'status': 400, 'reason': 'Bad Request'})(), b'{}'),
        ]
        # The in-run retry of the failed contact must also fail, so the row survives the run.
        a.people().get.side_effect = cm.HttpError(
            type('Resp', (dict,), {'status': 500, 'reason': 'Backend Error'})(), b'{}')
        mirror = cm.Mirror(a, b, self.db, dry_run=False)
        ok = mirror.run()
        self.assertFalse(ok)
        # The token advances despite the failure: the contact is retried from the failed table.
        self.assertEqual(mirror.meta('sync_token'), 'tok2')
        self.assertEqual([r[0] for r in self.db.execute('SELECT a_res FROM failed')],
                         ['people/bad'])

    def test_failed_contact_is_retried_next_run(self):
        self.db.execute("INSERT INTO failed VALUES ('people/bad')")
        self.db.commit()
        a, b = self._services([], next_sync_token=None)
        a.people().get.return_value.execute.return_value = {
            'resourceName': 'people/bad', 'etag': 'e9', 'names': [{'givenName': 'Bad'}],
        }
        b.people().createContact.return_value.execute.return_value = {'resourceName': 'people/b-bad'}
        mirror = cm.Mirror(a, b, self.db, dry_run=False)
        ok = mirror.run()
        self.assertTrue(ok)
        self.assertEqual([r[0] for r in self.db.execute('SELECT a_res FROM failed')], [])
        self.assertEqual(mirror.row('people/bad'), ('people/b-bad', 'e9'))

    def test_sweep_refuses_to_delete_everything_when_a_lists_nothing(self):
        self.db.execute("INSERT INTO contact VALUES ('people/a1', 'people/b1', 'etag0')")
        self.db.commit()
        a, b = self._services([], next_sync_token='tok-fresh')
        mirror = cm.Mirror(a, b, self.db, dry_run=False)
        with self.assertRaises(RuntimeError):
            mirror.run()
        self.assertIsNotNone(mirror.row('people/a1'))
        b.people().deleteContact.assert_not_called()
        self.assertIsNone(mirror.meta('sync_token'))

    def test_incremental_refuses_deletions_over_cap_without_advancing_token(self):
        self.db.execute("INSERT INTO meta VALUES ('sync_token', 'tok1')")
        self.db.executemany(
            'INSERT INTO contact VALUES (?, ?, ?)',
            [(f'people/a{i}', f'people/b{i}', 'etag0') for i in range(3)],
        )
        self.db.commit()
        a, b = self._services([
            {'resourceName': 'people/a0', 'etag': 'e0', 'metadata': {'deleted': True}},
            {'resourceName': 'people/a1', 'etag': 'e1', 'metadata': {'deleted': True}},
            {'resourceName': 'people/a2', 'etag': 'e2', 'metadata': {'deleted': True}},
            {'resourceName': 'people/new', 'etag': 'en', 'names': [{'givenName': 'New'}]},
        ], next_sync_token='tok2')
        mirror = cm.Mirror(a, b, self.db, dry_run=False)
        with patch.object(cm, 'MAX_SWEEP_CONTACTS', 2):
            with self.assertRaises(RuntimeError):
                mirror.run()
        b.people().deleteContact.assert_not_called()
        b.people().createContact.assert_not_called()
        self.assertEqual(mirror.meta('sync_token'), 'tok1')
        self.assertIsNotNone(mirror.row('people/a0'))

    def test_incremental_ignores_unmirrored_deletions_and_allows_deletions_within_cap(self):
        self.db.execute("INSERT INTO meta VALUES ('sync_token', 'tok1')")
        self.db.executemany(
            'INSERT INTO contact VALUES (?, ?, ?)',
            [(f'people/a{i}', f'people/b{i}', 'etag0') for i in range(2)],
        )
        self.db.commit()
        a, b = self._services([
            {'resourceName': 'people/a0', 'etag': 'e0', 'metadata': {'deleted': True}},
            {'resourceName': 'people/a1', 'etag': 'e1', 'metadata': {'deleted': True}},
            {'resourceName': 'people/unknown1', 'etag': 'eu1', 'metadata': {'deleted': True}},
            {'resourceName': 'people/unknown2', 'etag': 'eu2', 'metadata': {'deleted': True}},
        ], next_sync_token='tok2')
        mirror = cm.Mirror(a, b, self.db, dry_run=False)
        with patch.object(cm, 'MAX_SWEEP_CONTACTS', 2):
            self.assertTrue(mirror.run())
        self.assertEqual(b.people().deleteContact.call_count, 2)
        self.assertEqual(mirror.meta('sync_token'), 'tok2')
        self.assertIsNone(mirror.row('people/a0'))
        self.assertIsNone(mirror.row('people/a1'))


if __name__ == '__main__':
    unittest.main()
