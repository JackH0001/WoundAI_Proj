"""Fresh store release through the real operator and observer paths. Offline SQLite only."""
import copy
from dataclasses import asdict, replace
import unittest

from lite_attest_state import SQLiteStateStore, StateUnavailable
from lite_bootstrap_observations import BootstrapObservations
from lite_fresh_bootstrap_factory import OPERATIONS
from lite_native_startup import build_native_runtime
from lite_role_custody import RoleMaterial
from lite_subscription_authority import ApplePolicy
from lite_subscription_executor import canonical
from lite_subscription_migration import scope
from lite_usage_ledger import digest
import test_lite_bootstrap_commands as operator_tests
from test_lite_fresh_bootstrap import rows


class ProductionBootstrapTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        operator_tests.CommandTests.setUpClass()

    def setUp(self):
        host = self.host = operator_tests.CommandTests()
        host.setUp()
        self.addCleanup(host.doCleanups)
        self.db = {}
        host.providers.factory = lambda config: self.store
        self.sandbox = (copy.deepcopy(host.config), copy.deepcopy(host.runner))
        self.sandbox_material = host.material
        self.production = self.production_settings(*copy.deepcopy(self.sandbox))
        self.use(*self.production)

    def store(self, name, location):
        address = (location['bucket'], location['prefix'])
        if address not in self.db:
            root = self.host.f.h.release.n.f.root
            self.db[address] = SQLiteStateStore(root / (digest(list(address)) + '.db'))
        return self.db[address]

    @staticmethod
    def production_settings(native, runner):
        namespace = 'native-production'
        native.update(schema='lite-native-startup/4', namespace=namespace)
        native['app']['attest_audience'] = 'woundlite-native-production-v1'
        native['apple']['environment'] = 'Production'
        storage = native['stores']
        for role, location in storage.items():
            location['prefix'] = f'lite-native-production/{namespace}/{role}'
        prefix = f'lite-bootstrap-production/{namespace}/'
        for role in runner['locations']:
            if role in OPERATIONS:
                runner['locations'][role]['prefix'] = prefix + role
            else:
                runner['locations'][role] = storage[role]
        for role, location in runner['budget_stores'].items():
            location['prefix'] = prefix + 'budget-' + role
        for source in runner['sources']:
            source['location'] = digest(storage[source['role']])
        plan = runner['plan']
        inventory = plan['inventory']
        inventory['sources'] = [dict(source, count=0, snapshot=digest(['synthetic-empty', source]))
                                for source in runner['sources']]
        subscription = dict(plan['subscription'], namespace=namespace, inventory=digest(inventory))
        usage = dict(plan['usage'], namespace=namespace, fresh_inventory_sha256=digest(inventory))
        policy = ApplePolicy(native['app']['bundle'], native['app']['app_id'], native['apple']['product'], 'Production')
        active = digest(asdict(policy))
        release = dict(plan['release'], namespace=namespace, scope=digest(scope(policy)), active_policy=active,
                       policies={active: digest(subscription)}, usage_namespace=namespace, usage_plan=digest(usage))
        native['controls'].update(release=release, usage=usage)
        plan.update(namespace=namespace, config=digest(native), subscription=subscription, usage=usage, release=release)
        runner.update(schema='lite-bootstrap-runner/2', native_config=digest(native))
        runner['provider_budget'].update(namespace=namespace, manifest=digest(plan))
        return native, runner

    def use(self, native, runner):
        h = self.host
        h.config, h.runner, h.f.plan = native, runner, runner['plan']
        environment = 'production' if native['apple']['environment'] == 'Production' else 'owner-sandbox'
        scope = dict(self.sandbox_material.scope, namespace=native['namespace'], environment=environment)
        self.material = replace(self.sandbox_material, scope=scope)
        self.observer = self.role(self.material, 'observer')
        h.material = self.role(self.material, 'operator')
        h.pin = digest(h.material.manifest())

    @staticmethod
    def role(material, name):
        return RoleMaterial(material.manifest(), name, material.keys[name])

    def publisher(self):
        host = self.host
        d = host.runner['deployment']
        return BootstrapObservations(canonical(host.runner), canonical(host.config),
            expected_config=digest(host.runner), expected_native=digest(host.config),
            expected_source=d['source'], expected_image=d['image'], clock=host.f.h.clock)

    def observe(self, observer=None):
        h = self.host
        pub = self.publisher()
        now = h.f.h.clock()
        def collect(scope):
            return dict(scope=scope, observed_from=now, observed_until=now,
                        receipt_sha256=digest(['simulated-drain', scope, now]),
                        writers={writer: dict(disabled=True, inflight=0) for writer in scope['writers']},
                        route_closed=True, stable_reader=True, migration_inflight=0, bootstrap_inflight=0)
        material = self.observer if observer is None else observer
        pair = pub.capture(collect, material=material, expected_manifest=digest(material.manifest()), key_id='observer')
        self.assertEqual(pub.publish(pair, self.store)['status'], 'confirmed')

    def startup(self, native):
        h = self.host.f.h
        h.providers.state = lambda bucket, prefix: self.store(None, dict(bucket=bucket.name, prefix=prefix))
        args = h.arguments(native)
        return build_native_runtime(**args, iap_environment=native['apple']['environment'])

    def inspect(self):
        return self.host.invoke(self.host.request())

    def test_release_starts_closed_then_requires_three_separately_signed_steps(self):
        host = self.host
        with self.assertRaisesRegex(StateUnavailable, 'policy not activated'):
            self.startup(host.config)
        initial = self.inspect()
        self.assertIsNone(initial['inspection']['release'])
        self.assertTrue(all(not rows(store) for store in self.db.values()))
        self.observe()
        for stage in ('subscription', 'quota', 'release'):
            receipt = host.step(stage)
            self.assertEqual(receipt['result']['stage'], stage)
            self.assertEqual(receipt['result']['status'], 'complete')
            self.assertFalse(receipt['customer_ingress_changed'])
            self.assertEqual(self.inspect()['inspection']['release'] is None, stage != 'release')
        self.assertEqual(self.startup(host.config).purchases.runtime.service_release.require_active()['phase'], 'active')
        self.assertEqual(self.inspect()['inspection']['quota']['phase'], 'active')
        production_state = {address: rows(store) for address, store in self.db.items()}
        self.use(*self.sandbox)
        self.assertIsNone(self.inspect()['inspection']['release'])
        with self.assertRaisesRegex(StateUnavailable, 'policy not activated'):
            self.startup(host.config)
        self.observe()
        for stage in ('subscription', 'quota', 'release'):
            self.assertEqual(host.step(stage)['result']['status'], 'complete')
        self.assertEqual(self.startup(host.config).purchases.runtime.service_release.require_active()['phase'], 'active')
        self.assertEqual({address: rows(self.db[address]) for address in production_state}, production_state)

    def test_sandbox_refuses_production_approval_and_storage(self):
        host = self.host
        approval = host.sign(host.prepare('subscription'))
        self.use(*self.sandbox)
        native, runner = copy.deepcopy(self.sandbox)
        before = host.providers.connected
        with self.assertRaises(ValueError):
            host.invoke(approval)
        native['stores']['grants']['prefix'] = self.production[0]['stores']['grants']['prefix']
        runner['native_config'] = runner['plan']['config'] = digest(native)
        runner['provider_budget']['manifest'] = digest(runner['plan'])
        self.use(native, runner)
        with self.assertRaises(ValueError):
            self.inspect()
        self.assertEqual(host.providers.connected, before)
        self.assertTrue(all(not rows(store) for store in self.db.values()))

    def test_environment_conflict_or_renamed_storage_is_rejected_before_connecting(self):
        for lane in ('native_schema', 'runner_schema', 'audience', 'native_store', 'subscription', 'operation', 'budget'):
            with self.subTest(lane=lane):
                native, runner = copy.deepcopy(self.production)
                if lane == 'native_schema': native['schema'] = 'lite-native-startup/3'
                if lane == 'runner_schema': runner['schema'] = 'lite-bootstrap-runner/1'
                if lane == 'audience': native['app']['attest_audience'] = self.sandbox[0]['app']['attest_audience']
                if lane == 'native_store': native['stores']['grants']['prefix'] = self.sandbox[0]['stores']['grants']['prefix']
                if lane == 'subscription':
                    sub = runner['plan']['subscription']
                    sub['namespace'] = self.sandbox[1]['plan']['subscription']['namespace']
                    policies = runner['plan']['release']['policies']
                    policies[runner['plan']['release']['active_policy']] = digest(sub)
                if lane == 'operation': runner['locations']['gate'] = self.sandbox[1]['locations']['gate']
                if lane == 'budget': runner['budget_stores']['control'] = self.sandbox[1]['budget_stores']['control']
                runner['native_config'] = runner['plan']['config'] = digest(native)
                runner['provider_budget']['manifest'] = digest(runner['plan'])
                self.use(native, runner)
                with self.assertRaises(ValueError):
                    self.inspect()
        self.assertEqual(self.host.providers.connected, 0)
        self.assertEqual(self.db, {})

    def test_production_rejects_owner_or_all_roles_and_missing_observations(self):
        host = self.host
        draft = host.prepare('subscription')
        for who in (self.sandbox_material, self.role(self.sandbox_material, 'operator'), self.material, self.observer):
            with self.subTest(roles=tuple(who.keys)), self.assertRaises(ValueError):
                host.sign(draft, material=who, expected_manifest=digest(who.manifest()))
        with self.assertRaises(ValueError):
            self.observe(self.role(self.sandbox_material, 'observer'))
        valid = host.sign(draft)
        with self.assertRaises(StateUnavailable):
            host.invoke(valid)
        self.assertIsNone(self.inspect()['inspection']['release'])
