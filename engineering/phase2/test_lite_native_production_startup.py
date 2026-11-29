"""Both trusted startup profiles, an isolated Apple test root, SQLite and no network."""
from copy import deepcopy
from dataclasses import replace
from functools import partial
import socket
import unittest
from unittest.mock import patch

from appstoreserverlibrary.models.Environment import Environment
from appstoreserverlibrary.signed_data_verifier import SignedDataVerifier
from cryptography.hazmat.primitives.serialization import Encoding
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
import lite_native_startup as startup
from lite_native_schema import PRODUCTION_AUDIENCE, PRODUCTION_NAMESPACE
from lite_research_issuer import LinkSigner
from lite_subscription_authority import AppleSubscriptionAuthority, SubscriptionRejected
import test_lite_native_backend as native
from test_lite_native_startup import encoded, sha
from test_lite_shared_runtime import SharedNativeFixture
import test_lite_subscription_authority as apple


def production_fixture(host):
    original_setup = apple.AuthorityTests.setUp

    def configure_authority(case):
        original_setup(case)
        policy = replace(case.a.policy, environment='Production')
        case.payload['environment'] = policy.environment
        case.verifier = SignedDataVerifier([case.certs[0].public_bytes(Encoding.DER)], False,
                                          Environment.PRODUCTION, policy.bundle, policy.app_id)

        def fetch(original):
            response = case.fetch(original)
            response.environment = Environment.PRODUCTION
            return response

        case.client.get_all_subscription_statuses = fetch
        case.a = AppleSubscriptionAuthority(policy=policy, verifier=case.verifier, client=case.client,
                                            proof_store=case.store, clock=lambda: case.now)

    release = partial(native.ReleaseFixture, usage_namespace=PRODUCTION_NAMESPACE, release_namespace=PRODUCTION_NAMESPACE)
    with patch.object(apple.AuthorityTests, 'setUp', configure_authority), patch.object(native, 'ReleaseFixture', release):
        fixture = SharedNativeFixture(host)
    config = fixture.config
    config.update(schema='lite-native-startup/4', namespace=PRODUCTION_NAMESPACE)
    config['apple']['environment'] = 'Production'
    config['app']['attest_audience'] = PRODUCTION_AUDIENCE
    for role, location in config['stores'].items():
        location['prefix'] = f'lite-native-production/{PRODUCTION_NAMESPACE}/{role}'
    return fixture


class NativeProductionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        native.NativeBackendTests.setUpClass()

    def setUp(self):
        network = patch.object(socket.socket, 'connect', side_effect=AssertionError('network forbidden'))
        network.start()
        self.addCleanup(network.stop)
        self.sandbox = SharedNativeFixture(self)
        self.production = production_fixture(self)

    def test_gunicorn_factory_uses_pinned_profile_and_cannot_select_env_over_http(self):
        for mode, fixture in [('Sandbox', self.sandbox), ('Production', self.production)]:
            with self.subTest(mode=mode):
                config = fixture.config
                raw = encoded(config)
                path = fixture.secret_dir.parent / 'startup.json'
                path.write_bytes(raw)
                deployment = config['deployment']
                env = dict(LITE_NATIVE_CONFIG=str(path), LITE_NATIVE_CONFIG_SHA256=sha(raw),
                           LITE_NATIVE_SOURCE=deployment['source'], LITE_NATIVE_IMAGE_SHA256=deployment['image'],
                           LITE_NATIVE_SECRET_DIR=str(fixture.secret_dir))
                if mode == 'Production':
                    env['LITE_NATIVE_IAP_ENVIRONMENT'] = mode
                with patch.object(startup, 'CloudProviders', return_value=fixture.providers), patch.object(startup.time, 'time', fixture.clock):
                    app = startup.application(env).test_client()
                self.assertEqual(app.get('/startupz').status_code, 204)
                self.assertEqual(app.post('/api/v1/lite/purchase/confirm', json={'environment':mode}).status_code, 401)

    def test_sdk_server_api_and_online_verifier_use_the_same_apple_environment(self):
        for mode, fixture, origin in [('Sandbox', self.sandbox, 'https://api.storekit-sandbox.apple.com'),
                                      ('Production', self.production, 'https://api.storekit.apple.com')]:
            args = fixture.arguments()
            for key in ('package', 'providers'):
                args.pop(key)
            config, policy, _, _, blobs, roots = startup.preflight(**args, iap_environment=mode)
            verifier, client = startup.CloudProviders().apple(policy, roots, blobs['api'], config)
            self.assertEqual(client._base_url, origin)
            self.assertEqual(verifier._environment, Environment(mode))
            self.assertTrue(verifier._enable_online_checks)

    def test_production_and_sandbox_cannot_boot_each_others_profile(self):
        with self.assertRaises(ValueError):
            startup.build_native_runtime(**self.production.arguments())
        with self.assertRaises(ValueError):
            startup.build_native_runtime(**self.sandbox.arguments(), iap_environment='Production')
        self.assertEqual(self.production.providers.calls + self.sandbox.providers.calls, [])

    def test_attestation_receipts_and_usage_are_isolated_with_equal_apple_ids(self):
        paid = startup.build_native_runtime(**self.production.arguments(), iap_environment='Production')
        sandbox = startup.build_native_runtime(**self.sandbox.arguments())
        self.assertEqual(paid.security.admission.environment, 'production')
        self.assertEqual(sandbox.security.admission.environment, 'production')
        self.assertNotEqual(paid.security.admission.audience, sandbox.security.admission.audience)
        self.assertNotEqual(paid.identity.events.identity('one-user'), sandbox.identity.events.identity('one-user'))
        installation, login_operation = 'a' * 32, '1' * 32
        contexts = []
        for backend, fixture in ((paid, self.production), (sandbox, self.sandbox)):
            challenge = backend.identity.challenge(installation, login_operation)
            identity = fixture.identity.token(challenge, sub='one-user')
            fixture.grant.token = identity
            backend.identity.confirm(installation, login_operation, identity,
                                     challenge['state'], 'synthetic-code-' + login_operation)
            context = backend.purchases.context(installation, 'd' * 32)
            member = fixture.release.n.a
            member.payload.update(appAccountToken=context['app_account_token'],
                                  expiresDate=(fixture.clock() + 1000) * 1000,
                                  signedDate=fixture.clock() * 1000)
            contexts.append((backend, context, member))
        self.assertNotEqual(contexts[0][1]['app_account_token'], contexts[1][1]['app_account_token'])
        for i, (backend, context, member) in enumerate(contexts):
            other = contexts[1 - i][2]
            with self.assertRaises(SubscriptionRejected):
                backend.purchases.confirm(installation, context['operation'], other.sign())
            receipt = backend.purchases.confirm(installation, context['operation'], member.sign())
            self.assertEqual(receipt['environment'], member.a.policy.environment)
            self.assertEqual(backend.purchases.confirm(installation, context['operation'], member.sign()), receipt)
            account = backend.operations.accounts.resolve(installation)
            grant = backend.operations.accounts.grant(account, member.now)
            self.assertEqual(grant.limit, 10)
            ledger = backend.operations.ledger
            subject, day = account['subject'], member.now // 86400
            self.assertEqual(ledger.snapshot(subject, day, grant)['used'], 0)
            if backend is paid:
                worker = '5' * 32
                ticket = ledger.reserve(subject, day, '2' * 32, '3' * 64, grant)
                self.assertTrue(ledger.claim(ticket, worker))
                settled = ledger.settle(ticket, worker, 'succeeded', '4' * 64)
                self.assertEqual(ledger.settle(ticket, worker, 'succeeded', '4' * 64), settled)
                self.assertEqual(ledger.snapshot(subject, day, grant)['used'], 1)

    def test_production_research_issuer_must_match_its_own_account_lifecycle(self):
        production = startup.build_native_runtime(**self.production.arguments(), iap_environment='Production')
        sandbox = startup.build_native_runtime(**self.sandbox.arguments())
        native_key = Ed25519PrivateKey.generate()
        research_key = Ed25519PrivateKey.generate()
        def signer(scope):
            return LinkSigner(role='native', scope=scope, bucket='synthetic-research', private_key=native_key.private_bytes_raw(),
                              native_key=native_key.public_key().public_bytes_raw(),
                              research_key=research_key.public_key().public_bytes_raw())
        with self.assertRaises(ValueError):
            production.create_app(link_signer=signer(sandbox.deletion.scope), research_source_enabled=True)
        app = production.create_app(link_signer=signer(production.deletion.scope), research_source_enabled=True)
        self.assertEqual(app.test_client().get('/startupz').status_code, 204)

    def test_production_rejects_candidate_mixed_or_swapped_lanes_before_providers(self):
        for field in ('apple', 'audience', 'account', 'release', 'usage', 'swap', 'mounts'):
            c = deepcopy(self.production.config)
            if field == 'apple':
                c['apple']['environment'] = 'Sandbox'
            elif field == 'audience':
                c['app']['attest_audience'] = 'woundlite-native-sandbox-v1'
            elif field == 'account':
                c['namespace'] = 'native-sandbox-candidate'
            elif field == 'mounts':
                del c['grant_keys']
            elif field == 'swap':
                c['stores']['accounts'], c['stores']['identity'] = c['stores']['identity'], c['stores']['accounts']
            else:
                c['controls'][field]['namespace'] = 'candidate'
            with self.subTest(field=field), self.assertRaises(ValueError):
                startup.build_native_runtime(**self.production.arguments(c), iap_environment='Production')
        for role, candidate in self.sandbox.config['stores'].items():
            c = deepcopy(self.production.config)
            c['stores'][role] = candidate
            with self.subTest(role=role), self.assertRaises(ValueError):
                startup.build_native_runtime(**self.production.arguments(c), iap_environment='Production')
        self.assertEqual(self.production.providers.calls, [])
