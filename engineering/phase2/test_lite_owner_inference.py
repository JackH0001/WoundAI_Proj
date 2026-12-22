"""Owner execution evidence through the real SDK. Only an in-memory transport."""
import base64
from copy import deepcopy
from email import policy
from email.parser import BytesParser
from functools import partial
from hashlib import sha256
import json
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, unquote, urlsplit

import google_crc32c
from google.auth.credentials import AnonymousCredentials
from google.auth.transport.requests import AuthorizedSession
from google.cloud.storage import Client
import requests

import lite_native_startup as startup
from lite_attest_http import InternalOwner
from lite_attest_state import StateUnavailable
from lite_owner_execution_check import read_counts
from lite_owner_inference import FIELD, observe
from lite_usage_ledger import digest
import test_lite_native_inference as nets
import test_lite_service_retention as retention


def crc(raw):
    return base64.b64encode(google_crc32c.value(raw).to_bytes(4, 'big')).decode('ascii')


class Wire(requests.adapters.BaseAdapter):
    """Exercise multipart serialization and NativeStateStore.load, offline."""
    bucket = 'synthetic-operations'
    lose_result = False
    reject_result = False

    def __init__(self):
        self.live = {}
        self.writes = []
        self.reads = 0
        self.bucket_reads = 0

    def close(self):
        pass

    def send(self, request, **kwargs):
        url = urlsplit(request.url)
        def respond(code, data=b'', headers=None):
            response = requests.Response()
            response.status_code = code
            response.request, response.url = request, request.url
            response._content, response._content_consumed = data, True
            response.headers.update(headers or {})
            return response

        if request.method == 'GET':
            # The SDK may populate its background bucket cache. This request
            # is separate from object reads; model it even with no bucket IAM.
            if url.path == '/storage/v1/b/' + self.bucket:
                self.bucket_reads += 1
                return respond(403, b'{"error":{"code":403,"message":"synthetic"}}',
                               {'Content-Type': 'application/json'})
            if not url.path.startswith('/download/storage/v1/b/' + self.bucket + '/o/'):
                raise AssertionError('unexpected storage read')
            self.reads += 1
            name = unquote(url.path.split('/o/')[1])
            if name not in self.live:
                return respond(404)
            obj, raw = self.live[name]
            return respond(200, raw, {'x-goog-hash': 'crc32c=' + obj['crc32c'],
                                      'x-goog-generation': obj['generation']})
        if request.method != 'POST' or parse_qs(url.query)['uploadType'] != ['multipart']:
            raise AssertionError('unexpected storage operation')
        content_type = request.headers['Content-Type']
        if isinstance(content_type, str):
            content_type = content_type.encode()
        message = BytesParser(policy=policy.default).parsebytes(
            b'Content-Type: ' + content_type + b'\r\n\r\n' + request.body)
        meta, raw = (part.get_payload(decode=True) for part in message.iter_parts())
        obj = json.loads(meta)
        name = obj['name']
        previous = self.live[name][0]['generation'] if name in self.live else '0'
        if parse_qs(url.query)['ifGenerationMatch'] != [previous] or obj['crc32c'] != crc(raw):
            raise AssertionError('generation or wire checksum mismatch')
        marked = FIELD in obj.get('metadata', {})
        if marked and self.reject_result:
            raise requests.Timeout('synthetic loss before persistence')
        obj.update(bucket=self.bucket, size=str(len(raw)), generation=str(int(previous) + 1),
                   metageneration='1')
        self.live[name] = (obj, raw)
        self.writes.append((obj, raw))
        if marked and self.lose_result:
            raise requests.Timeout('synthetic loss after persistence')
        return respond(200, json.dumps(obj).encode(), {'Content-Type': 'application/json'})


def attach(h, model, *, enabled=True, installation=None):
    wire = Wire()
    session = AuthorizedSession(AnonymousCredentials())
    session.trust_env = False
    session.adapters.clear()
    session.mount('https://', wire)
    h.addCleanup(session.close)
    client = Client(project='synthetic-native', credentials=AnonymousCredentials(), _http=session)
    h.ops.store = startup.NativeStateStore(client.bucket(wire.bucket),
        prefix='lite-native/test/operations', session=session)
    h.ops.inference, h.ops.model_version = model.raster, model.version
    if enabled:
        owner = InternalOwner('native', sha256((installation or h.h.owner).encode()).hexdigest(), digest(h.subject))
        h.ops.observe_inference = partial(observe, owner=owner)
    return wire


class OwnerMeterTests(unittest.TestCase):
    def setUp(self):
        self.f = nets.ModelTests()
        self.f.setUp()
        self.addCleanup(self.f.doCleanups)
        self.model = self.f.make()
        self.model.raster.face_check = lambda _: (False, None)
        self.f.sessions['student_fp16.onnx'].output[:, :, 20:160, 30:180] = 0.9
        self.h = retention.RetentionTests()
        self.h.setUp()
        self.addCleanup(self.h.doCleanups)
        self.wire = attach(self.h, self.model)
        self.ops = self.h.ops
        self.key = self.ops.store._name(self.ops.key(self.h.subject, self.h.op))

    def counts(self, props=None, row=None):
        return read_counts(self.wire.live[self.key][0] if props is None else props,
            bucket=self.wire.bucket, object_name=self.key, verified_work=row or self.h.row())

    def replay(self):
        a, op = self.h.h.owner, self.h.op
        prior = self.h.receipt()
        self.ops.status(a, op)
        self.ops.run(a, op, self.h.h.f.jpeg)
        self.assertEqual(self.h.receipt(), prior)
        self.assertEqual(prior['outcome'], 'succeeded')
        self.assertEqual(len(self.f.sessions['student_fp16.onnx'].calls), 1)
        self.assertEqual(len(self.wire.writes), 2)

    def test_conditional_result_only_and_replay(self):
        self.h.complete()
        self.assertNotIn('metadata', self.wire.writes[0][0])
        props, raw = self.wire.writes[1]
        self.assertEqual(props['metadata'], {FIELD: 'v1:1,1,1,0,0'})
        self.assertNotIn(FIELD.encode(), raw)
        self.assertEqual(self.counts(), dict(executions=1, completed=1, student=1, a_unet=0, unetpp=0))
        self.ops.observe_inference = None
        self.replay()

    def test_default_off(self):
        self.ops.observe_inference = None
        self.h.complete()
        self.assertTrue(all('metadata' not in obj for obj, _ in self.wire.writes))
        self.assertIsNone(self.counts())
        self.replay()

    def test_auxiliary_sessions_are_not_two_more_billable_operations(self):
        self.f.sessions['student_fp16.onnx'].output.fill(-10)
        for name in ('a_unet.onnx', 'unetpp.onnx'):
            self.f.sessions[name].output[:, 20:150, 50:210, :] = 0.95
        self.h.complete()
        self.assertEqual(self.h.row()[1]['result']['route'], 'cloud_escalated(AU)')
        self.assertEqual(self.counts(), dict(executions=1, completed=1, student=1, a_unet=1, unetpp=1))
        self.replay()
        self.assertTrue(all(len(s.calls) == 1 for s in self.f.sessions.values()))
        props = deepcopy(self.wire.writes[-1][0])
        props['metadata'][FIELD] = 'v1:1,1,1,0,0'
        with self.assertRaises(ValueError):
            self.counts(props)

    def test_dropped_response_preserves_evidence(self):
        self.wire.lose_result = True
        with self.assertRaises(StateUnavailable):
            self.h.complete()
        self.assertEqual(self.counts()['executions'], 1)
        self.ops.status(self.h.h.owner, self.h.op)
        self.replay()

    def test_missing_save_is_unknown(self):
        self.wire.reject_result = True
        with self.assertRaises(StateUnavailable):
            self.h.complete()
        self.assertIsNone(self.counts())
        self.assertEqual(self.h.receipt()['outcome'], 'running')
        self.assertEqual(len(self.f.sessions['student_fp16.onnx'].calls), 1)

    def test_compaction_removes_live_marker(self):
        self.h.complete()
        before = self.wire.live[self.key][0]
        self.h.expire()
        self.h.job.execute(self.h.plan())
        self.assertEqual(self.h.row()[1]['v'], 2)
        self.assertIsNone(self.counts())
        with self.assertRaises(ValueError):
            self.counts(before)

    def test_mismatched_or_ambiguous_evidence_rejected(self):
        self.h.complete()
        props = self.wire.writes[-1][0]
        for change in (dict(name='another'), dict(bucket='wrong'), dict(generation=2),
                       dict(generation='3'), dict(metageneration='2'), dict(size='0'),
                       dict(crc32c='wrong'), dict(metadata=None)):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.counts({**props, **change})
        for count in ('v1:2,1,1,0,0', 'v1:1,0,1,0,0', 'v1:1,1,1,1,1',
                      'v1:1,1,2,0,0', 'v1:1,1,1,1,0', 'v2:1,1,1,0,0', None):
            with self.subTest(count=count), self.assertRaises(ValueError):
                self.counts(dict(props, metadata={FIELD: count}))
        self.assertIsNone(self.counts(dict(props, metadata={})))

    def test_cross_account_or_different_model_fails_before_claim(self):
        hook = self.ops.observe_inference
        for installation, subject in (('different', self.h.subject), (self.h.h.owner, 'other')):
            with self.assertRaises(StateUnavailable):
                hook(self.ops, installation, subject)
        self.ops.model_version = 'b' * 64
        with self.assertRaises(StateUnavailable):
            self.h.complete()
        self.assertFalse(self.f.sessions['student_fp16.onnx'].calls)
        self.assertEqual(len(self.wire.writes), 1)

    def test_independent_attempts_do_not_reuse_session_counters(self):
        self.h.complete()
        self.h.op = f'{2:032x}'
        self.h.complete()
        self.assertEqual([p['metadata'][FIELD] for p, _ in self.wire.writes if 'metadata' in p],
                         ['v1:1,1,1,0,0'] * 2)
        self.assertEqual(len(self.f.sessions['student_fp16.onnx'].calls), 2)

    def test_owner_startup_opt_in_is_explicit(self):
        config = self.f.base / 'config.json'
        config.write_bytes(b'{}')
        params = dict(LITE_NATIVE_CONFIG=str(config), LITE_NATIVE_CONFIG_SHA256='b'*64,
                      LITE_NATIVE_SOURCE='d'*40, LITE_NATIVE_IMAGE_SHA256='e'*64,
                      LITE_NATIVE_SECRET_DIR=str(self.f.base))
        def boot(**extra):
            ops = SimpleNamespace(observe_inference=None)
            fake = SimpleNamespace(operations=ops, create_app=lambda **_: ops)
            with patch.object(startup, 'build_native_runtime', return_value=fake):
                return startup.application({**params, **extra}).observe_inference

        owner = dict(LITE_INTERNAL_OWNER_MODE='owner-only',
                     LITE_INTERNAL_INSTALLATION_SHA256='c'*64,
                     LITE_INTERNAL_ACCOUNT_SHA256='d'*64)
        self.assertIsNone(boot())
        self.assertIsNone(boot(**owner))
        self.assertTrue(callable(boot(**owner, LITE_INTERNAL_OBSERVE_INFERENCE='1')))
        for settings in ({}, dict(LITE_INTERNAL_OWNER_MODE='owner-enrollment'),
                         dict(LITE_INTERNAL_OWNER_MODE='owner-review'),
                         dict(LITE_NATIVE_IAP_ENVIRONMENT='Production'), owner | dict(
                             LITE_NATIVE_IAP_ENVIRONMENT='Production')):
            with self.subTest(settings=settings), self.assertRaises(ValueError):
                boot(**settings, LITE_INTERNAL_OBSERVE_INFERENCE='1')
        with self.assertRaises(ValueError):
            boot(**owner, LITE_INTERNAL_OBSERVE_INFERENCE='yes')

    def test_result_suppressed_before_inference(self):
        self.model.raster.face_check = lambda _: (True, None)
        self.h.prepare()
        from lite_service_operations import ImageRejected
        with self.assertRaises(ImageRejected):
            self.ops.run(self.h.h.owner, self.h.op, self.h.h.f.jpeg)
        self.assertFalse(self.f.sessions['student_fp16.onnx'].calls)
        self.assertIsNone(self.counts())

    def test_non_success_cannot_prove_a_completed_mask(self):
        self.f.sessions['student_fp16.onnx'].output.fill(-10)
        self.h.complete()
        self.assertEqual(self.h.receipt()['outcome'], 'empty')
        with self.assertRaises(ValueError):
            self.counts()

    def test_closure_removes_live_marker_but_not_a_historical_erasure_proof(self):
        import test_lite_service_disposition as disposition
        case = disposition.ServiceDispositionTests()
        case.setUpClass()
        self.addCleanup(case.tearDownClass)
        self.addCleanup(case.doCleanups)
        case.setUp()
        wire = attach(case, self.model, installation='device-one')
        case.complete()
        self.assertEqual(wire.writes[-1][0]['metadata'][FIELD], 'v1:1,1,1,0,0')
        case.close()
        report = case.advance()
        self.assertEqual(case.row()[1]['v'], 3)
        self.assertNotIn('metadata', wire.writes[-1][0])
        self.assertFalse(report['historical_versions_erased'])
        self.assertFalse(report['physical_backups_erased'])
