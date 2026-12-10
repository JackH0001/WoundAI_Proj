"""Production private worker, real signed dispatch and generated provider/Apple fixtures."""
import hashlib
from functools import partial
from unittest import TestCase
from unittest.mock import patch

import lite_disposition_startup as worker
import lite_native_startup as native
from lite_attest_state import GCSStateStore
from lite_disposition_executor import PATH
from lite_native_schema import PRODUCTION_NAMESPACE
from lite_usage_ledger import digest
from test_lite_account_identity import IdentityFixture
from test_lite_disposition_executor import signed
import test_lite_disposition_startup as disposition
from test_lite_native_production_startup import production_fixture
from test_lite_shared_runtime import SharedDispositionFixture


class WorkerFixture(SharedDispositionFixture):
    operation_prefix = f'lite-native-production/{PRODUCTION_NAMESPACE}/operations'

    def __init__(self, host):
        with patch('test_lite_apple_grants.IdentityFixture', partial(IdentityFixture, namespace=PRODUCTION_NAMESPACE)):
            super().__init__(host)
        self.c['schema'] = 'lite-disposition-startup/4'
        for role, loc in self.c['stores'].items():
            if role != 'research':
                root = 'lite-native-production' if role in worker.NATIVE_ROLES else 'lite-disposition-production'
                loc['prefix'] = f'{root}/{PRODUCTION_NAMESPACE}/{role}'


class ProductionWorkerTests(TestCase):
    @classmethod
    def setUpClass(cls):
        disposition.StartupTests.setUpClass()

    def setUp(self):
        self.f = WorkerFixture(self)
        # Build a complete native schema/4 with its own credentials, stores and
        # provider, using the writer settings established by the closure fixture.
        writer = production_fixture(self)
        bucket = self.f.f.service_bucket.name
        writer.config['buckets'] = {bucket: dict(metageneration='1')}
        writer.providers.metadata['name'] = bucket
        for loc in writer.config['stores'].values():
            loc['bucket'] = bucket
        identity_bytes = self.f.f.f.f.b.secret
        (writer.secret_dir / 'identity' / 'value').write_bytes(identity_bytes)
        writer.config['secrets']['identity']['sha256'] = hashlib.sha256(identity_bytes).hexdigest()
        args = writer.arguments()
        runtime = native.build_native_runtime(**args, iap_environment='Production')
        self.assertEqual(runtime.deletion.scope, digest(self.f.c['binding']))
        self.writer_raw = args['raw']
        self.writer_hash = args['expected_config']
        self.origin = worker.native_writer_origin(self.writer_raw, self.writer_hash)
        clock = patch.object(worker.time, 'time', side_effect=lambda: self.f.now)
        clock.start()
        self.addCleanup(clock.stop)

    def factory(self, **changes):
        f = self.f
        config = disposition.raw(f.c)
        path = f.root / 'worker.json'
        path.write_bytes(config)
        env = dict(LITE_DISPOSITION_CONFIG=str(path), LITE_DISPOSITION_CONFIG_SHA256=hashlib.sha256(config).hexdigest(),
                   LITE_DISPOSITION_SOURCE=f.c['deployment']['source'], LITE_DISPOSITION_IMAGE_SHA256=f.c['deployment']['image'],
                   LITE_DISPOSITION_SECRETS=str(f.root), LITE_DISPOSITION_RESEARCH_ORIGIN_SHA256=f.research_origin,
                   LITE_DISPOSITION_ACCOUNT_ENVIRONMENT='Production', LITE_DISPOSITION_NATIVE_ORIGIN_SHA256=self.origin)
        env.update(changes)
        create_app = worker.DispositionExecutor.create_app
        def capture(executor):
            f.e = executor
            return create_app(executor)
        with patch.object(worker, 'CloudProviders', return_value=f.providers), patch.object(worker.DispositionExecutor, 'create_app', capture):
            return worker.application(env).test_client()

    def test_actual_factory_interrupted_after_worker_progress_resumes_with_independent_drain(self):
        f = self.f
        client = self.factory()
        original = f.f.f.preserved()
        capture = bytes(f.f.f.capture)
        first = f.command()
        run = f.e.w.run
        def lose_reply(*args, **kwargs):
            run(*args, **dict(kwargs, max_steps=1))
            raise OSError('simulated lost response after one durable dispatch')
        with patch.object(f.e.w, 'run', side_effect=lose_reply):
            response = client.post(PATH, json=dict(command=first, drain=None))
        self.assertEqual(response.status_code, 503)
        self.assertFalse(response.json['retry_automatically'])
        old = first['payload']['command']
        client = self.factory()
        self.assertEqual(f.e.inspect(f.person)['commands'][old], 'uncertain')
        self.assertGreater(f.e.w.status(f.person)['revision'], 0)
        self.assertEqual(client.post(PATH, json=dict(command=first, drain=None)).status_code, 503)
        replacement = f.command('resume')['payload']
        replacement['replaces'] = old
        command = signed(f.operator, replacement, 'operator')
        drain = signed(f.drainer, dict(kind='lite-disposition-drain/1', manifest=digest(f.c['manifest']), command=old,
            expected_state=replacement['expected_state'], issued_at=f.now, expires_at=f.now + 30, drained=True), 'observer')
        self.assertEqual(client.post(PATH, json=dict(command=command, drain=None)).status_code, 409)
        result = client.post(PATH, json=dict(command=command, drain=drain))
        self.assertEqual(result.status_code, 200, result.json)
        self.assertEqual(f.e.inspect(f.person)['commands'][old], 'superseded')
        after = f.snap()
        replay = self.factory().post(PATH, json=dict(command=command, drain=drain))
        self.assertEqual((replay.status_code, replay.json), (200, result.json))
        self.assertEqual(after, f.snap())
        for _ in range(6):
            if all(state == 'observed' for state in result.json['worker']['states'].values()):
                break
            client = self.factory()
            result = client.post(PATH, json=dict(command=f.command(), drain=None))
            self.assertEqual(result.status_code, 200)
        self.assertTrue(all(state == 'observed' for state in result.json['worker']['states'].values()))
        self.assertFalse(result.json['account_deleted'])
        self.assertIn('shared_key_retirement', result.json['worker']['pending_lanes'])
        self.assertEqual(f.f.f.preserved(), original)
        self.assertEqual(f.f.f.capture, capture)
        self.assertNotIn('destroy', [action for action, _ in f.f.f.f.kms.calls])

    def test_cross_environment_factory_binding_and_independent_origins_fail_before_connection(self):
        f = self.f
        for env in ({'LITE_DISPOSITION_ACCOUNT_ENVIRONMENT': 'Sandbox'}, {'LITE_DISPOSITION_ACCOUNT_ENVIRONMENT': 'unknown'},
                    {'LITE_DISPOSITION_NATIVE_ORIGIN_SHA256': ''}, {'LITE_DISPOSITION_NATIVE_ORIGIN_SHA256': '0'*64},
                    {'LITE_DISPOSITION_RESEARCH_ORIGIN_SHA256': '0'*64}):
            with self.subTest(env=env), self.assertRaises(RuntimeError):
                self.factory(**env)
        for obj, changes in ((f.c, {'schema':'lite-disposition-startup/3'}), (f.c['binding'], {'namespace':'sandbox-candidate'}),
                              (f.c['stores']['identity'], {'bucket':'synthetic-wrong-state'}),
                              (f.c['stores']['research'], {'prefix':'lite_security/v1/other-writer/privacy-fenced'})):
            with self.subTest(changes=changes), patch.dict(obj, changes), self.assertRaises(RuntimeError):
                self.factory()
        for role, loc in f.c['stores'].items():
            if role != 'research':
                with self.subTest(role=role), patch.dict(loc, prefix=f'lite-native/test/{role}'), self.assertRaises(RuntimeError):
                    self.factory()
        self.assertEqual(f.providers.calls, [])

    def test_rehashed_worker_cannot_move_a_native_lane_into_another_approved_bucket(self):
        f = self.f
        f.c['buckets']['synthetic-alternate'] = dict(metadata_sha256='a' * 64)
        f.c['stores']['operations']['bucket'] = 'synthetic-alternate'
        f.c['policies']['service']['bucket'] = 'synthetic-alternate'
        with self.assertRaises(RuntimeError):
            self.factory()
        self.assertEqual(f.providers.calls, [])

    def test_resolved_production_store_must_match_its_pin_before_budget(self):
        f = self.f
        state = f.providers.state
        def route(bucket, prefix):
            if prefix == f.operation_prefix:
                return GCSStateStore(bucket, prefix='lite-native/test/operations')
            return state(bucket, prefix)
        with patch.object(f.providers, 'state', side_effect=route), self.assertRaises(RuntimeError):
            self.factory()
        self.assertFalse(hasattr(f.providers, 'allocation'))

    def test_research_without_verified_link_waits_and_preserves_original_media(self):
        f = self.f
        f.c['research_associations']['proofs'] = []
        self.factory()
        closure = f.e.w.r.w.c
        before = f.snap()
        self.assertEqual(closure.advance(f.person)['waiting_for'], 'verified_research_link_required')
        owner = f.f.h.m.owner
        self.assertFalse(closure.r.privacy.scoped(closure.r.load(owner)[1]).is_withdrawn(owner))
        self.assertEqual(before, f.snap())

    def test_origin_utility_rejects_sandbox_writer_and_quietly_changed_bytes(self):
        with self.assertRaises(ValueError):
            worker.native_writer_origin(self.writer_raw, '0' * 64)
        sandbox = self.writer_raw.replace(b'lite-native-startup/4', b'lite-native-startup/3')
        with self.assertRaises(ValueError):
            worker.native_writer_origin(sandbox, hashlib.sha256(sandbox).hexdigest())
