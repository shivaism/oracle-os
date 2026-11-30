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
from unittest.mock import MagicMock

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


if __name__ == '__main__':
    unittest.main()
