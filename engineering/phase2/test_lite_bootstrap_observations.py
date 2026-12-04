"""Offline observer publication against the real runner, using only synthetic state."""
import copy
import unittest
from base64 import b64encode
from contextlib import ExitStack
from unittest.mock import patch

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

import test_lite_bootstrap_commands as operator_fixture
from lite_attest_state import SQLiteStateStore, StateUnavailable
from lite_bootstrap_observations import BootstrapObservations
from lite_role_custody import RoleMaterial
from lite_subscription_executor import StoredObservation, canonical, key
from lite_usage_ledger import digest


LANES = ('observer', 'bootstrap_observer')
REJECTION = (ValueError, StateUnavailable)


class BootstrapObservationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        operator_fixture.CommandTests.setUpClass()

    def setUp(self):
        self.runner = operator_fixture.CommandTests()
        self.addCleanup(self.runner.doCleanups)
        self.runner.setUp()
        self.fixture = self.runner.f
        self.clock = self.fixture.h.clock
        self.advance(1)  # The fixture's original two observations predate our own.
        self.material = self.runner.material
        self.observer = self.role('observer')
        self.runner.material = self.role('operator')
        self.settings = self.runner.runner
        self.publisher = self.build()
        self.keys = {
            'observer': key('observation', self.fixture.sub['namespace']),
            'bootstrap_observer': key('bootstrap-observation', self.fixture.plan['namespace']),
        }

    def build(self, **overrides):
        pins = dict(expected_config=digest(self.settings), expected_native=digest(self.runner.config),
                    expected_source=self.settings['deployment']['source'],
                    expected_image=self.settings['deployment']['image'], clock=self.clock)
        pins.update(overrides)
        return BootstrapObservations(canonical(self.settings), canonical(self.runner.config), **pins)

    def role(self, name):
        return RoleMaterial(self.material.manifest(), name, self.material.keys[name])

    def advance(self, seconds):
        # Fixture.tick() would also create and install two unrelated signed rows.
        self.fixture.h.release.n.a.now += seconds
        self.fixture.h.e.now = self.clock()

    def sample(self, scope):
        self.assertEqual(scope, dict(plan=digest(self.fixture.plan), inventory=digest(self.fixture.inventory),
                                     fence=self.fixture.sub['fence'], source=self.fixture.sub['source'],
                                     image=self.fixture.sub['image'], writers=self.fixture.writers))
        return dict(scope=copy.deepcopy(scope), observed_from=self.clock(), observed_until=self.clock(),
                    receipt_sha256=digest(['synthetic-provider-read', scope, self.clock()]),
                    writers={w: dict(disabled=True, inflight=0) for w in self.fixture.writers},
                    route_closed=True, stable_reader=True, migration_inflight=0, bootstrap_inflight=0)

    def capture(self, collect=None, **overrides):
        options = dict(material=self.observer, expected_manifest=self.runner.pin, key_id='observer')
        options.update(overrides)
        return self.publisher.capture(self.sample if collect is None else collect, **options)

    def factory(self, name, location):
        self.assertIn(name, LANES)
        self.assertEqual(location, self.runner.locations[name])
        return self.runner.states[name]

    def stored(self):
        return {n: self.runner.states[n].load(self.keys[n]) for n in LANES}

    def test_two_new_observations_authorize_real_runner_without_fixture_refresh(self):
        before = self.stored()
        pair = self.capture()
        self.assertEqual(self.stored(), before)
        self.assertTrue({'observer', 'bootstrap_observer', 'attestation', 'sample'} <= set(pair))
        self.assertEqual(self.publisher.publish(pair, self.factory)['status'], 'confirmed')
        for lane, (generation, envelope) in self.stored().items():
            self.assertNotEqual(generation, before[lane][0])
            self.assertEqual(envelope, pair[lane])
            self.assertGreater(envelope['payload']['issued_at'], before[lane][1]['payload']['issued_at'])
        self.assertEqual(self.publisher.inspect(pair, self.factory)['matched'], dict.fromkeys(LANES, True))
        preserved = self.fixture.untouched()
        for stage in ('subscription', 'quota', 'release'):
            self.assertEqual(self.runner.step(stage)['result']['stage'], stage)
        self.assertEqual(self.fixture.reader.require_active()['phase'], 'active')
        self.assertEqual(self.fixture.untouched(), preserved)

    def test_mixed_observation_windows_stop_before_the_first_bootstrap_claim(self):
        new_pair = self.capture()
        lane = 'observer'
        row = self.stored()[lane]
        self.assertTrue(self.runner.states[lane].compare_exchange(self.keys[lane], row[0], new_pair[lane]))
        before = self.fixture.untouched()
        with self.assertRaises(StateUnavailable):
            self.runner.step('subscription')
        self.assertIsNone(self.fixture.x.inspect())
        self.assertEqual(before, self.fixture.untouched())

    def test_quota_cannot_advance_after_only_subscription_records_a_busy_writer(self):
        self.runner.step('subscription')
        def busy(scope):
            sample = self.sample(scope)
            sample['writers'][self.fixture.writers[0]]['inflight'] = 1
            return sample
        new_pair = self.capture(busy)
        lane = 'observer'
        row = self.stored()[lane]
        self.assertTrue(self.runner.states[lane].compare_exchange(self.keys[lane], row[0], new_pair[lane]))
        with self.assertRaises(StateUnavailable):
            self.runner.step('quota')
        self.assertEqual(self.fixture.x.inspect()['stage'], 'subscription')
        self.assertIsNone(self.fixture.rollout._read())

    def test_initialization_stops_if_bootstrap_observation_changes_during_second_read(self):
        self.publisher.publish(self.capture(), self.factory)
        bootstrap = self.fixture.x.observer
        original = bootstrap.load
        def read_then_replace(key_id):
            row = original(key_id)
            # Move the generation even though the public payload remains identical.
            self.assertTrue(bootstrap.compare_exchange(key_id, row[0], row[1]))
            return row
        with patch.object(bootstrap, 'load', side_effect=read_then_replace):
            with self.assertRaisesRegex(StateUnavailable, 'changed during subscription check'):
                self.fixture.x._observation()

    def test_initialization_rechecks_expiry_after_both_storage_reads(self):
        self.publisher.publish(self.capture(), self.factory)
        observations = self.fixture.x.runtime.observations
        load = observations.load
        def slow_read(key_id):
            row = load(key_id)
            self.advance(31)
            return row
        with patch.object(observations, 'load', side_effect=slow_read), self.assertRaises(StateUnavailable):
            self.fixture.x._observation()

    def test_inspection_of_empty_slots_does_not_publish(self):
        root = self.fixture.h.release.n.f.root
        empty = {n: SQLiteStateStore(root / ('absent-' + n + '.db')) for n in LANES}
        def factory(name, location):
            self.assertEqual(location, self.runner.locations[name])
            return empty[name]
        result = self.publisher.inspect(self.capture(), factory)
        self.assertEqual(result['status'], 'unpublished')
        self.assertEqual(result['matched'], dict.fromkeys(LANES, False))
        self.assertTrue(all(store.load(self.keys[n]) is None for n, store in empty.items()))

    def test_lost_connection_before_second_write_requires_explicit_resume(self):
        self.check_interruption(landed=False)

    def test_lost_response_after_second_write_reconciles_without_repeating_it(self):
        self.check_interruption(landed=True)

    def check_interruption(self, *, landed):
        pair = self.capture()
        attempted = []

        def fail_at_second(name, location):
            store = self.factory(name, location)
            def compare_exchange(*args):
                attempted.append(name)
                if len(attempted) == 2 and not landed:
                    raise StateUnavailable('simulated connection loss before write')
                result = store.compare_exchange(*args)
                if len(attempted) == 2:
                    raise StateUnavailable('simulated response loss after write')
                return result
            class FaultingStore:
                pass
            wrapper = FaultingStore()
            wrapper.load = store.load
            wrapper.compare_exchange = compare_exchange
            return wrapper

        with self.assertRaises(REJECTION):
            self.publisher.publish(pair, fail_at_second)
        self.assertCountEqual(attempted, LANES)
        saved = self.stored()
        check = self.publisher.inspect(pair, self.factory)
        self.assertEqual(check['status'], 'confirmed' if landed else 'partial')
        self.assertEqual(check['matched'], {attempted[0]: True, attempted[1]: landed})
        self.assertEqual(saved, self.stored())
        result = self.publisher.publish(pair, self.factory)
        self.assertEqual(result['status'], 'confirmed')
        self.assertEqual(saved[attempted[0]], self.stored()[attempted[0]])
        if landed:
            self.assertEqual(saved, self.stored())

    def test_cas_conflict_does_not_retry_or_change_either_slot(self):
        pair = self.capture()
        before = self.stored()
        with ExitStack() as stack:
            cas = [stack.enter_context(patch.object(self.runner.states[n], 'compare_exchange',
                                                    return_value=False)) for n in LANES]
            with self.assertRaises(REJECTION):
                self.publisher.publish(pair, self.factory)
            self.assertEqual(sum(mock.call_count for mock in cas), 1)
        self.assertEqual(before, self.stored())

    def test_expired_publication_can_still_be_reconciled_read_only(self):
        pair = self.capture()
        self.publisher.publish(pair, self.factory)
        before = self.stored()
        self.advance(31)
        receipt = self.publisher.inspect(pair, self.factory)
        self.assertEqual(receipt['status'], 'confirmed')
        self.assertFalse(receipt['sample_current'])
        self.assertGreaterEqual(receipt['checked_at'], receipt['expires_at'])
        self.assertEqual(receipt['generations'], {lane: before[lane][0] for lane in LANES})
        with self.assertRaises(REJECTION):
            self.publisher.publish(pair, self.factory)
        self.assertEqual(before, self.stored())

    def test_stale_pair_cannot_overwrite_newer_evidence(self):
        old = self.capture()
        self.advance(1)
        new = self.capture()
        self.publisher.publish(new, self.factory)
        before = self.stored()
        self.assertEqual(self.publisher.inspect(old, self.factory)['status'], 'different')
        with self.assertRaises(REJECTION):
            self.publisher.publish(old, self.factory)
        self.assertEqual(self.stored(), before)

    def test_valid_same_second_conflicting_observation_is_preserved(self):
        pair = self.capture()
        for lane in LANES:
            row = self.stored()[lane]
            payload = dict(pair[lane]['payload'])
            # Expires earlier but is still valid and signed by the correct observer.
            payload['expires_at'] -= 1
            competing = self.fixture.sign(payload, 'observer')
            self.assertTrue(self.runner.states[lane].compare_exchange(self.keys[lane], row[0], competing))
        before = self.stored()
        with self.assertRaises(REJECTION):
            self.publisher.publish(pair, self.factory)
        self.assertEqual(before, self.stored())

    def test_missing_unknown_or_wrongly_scoped_provider_facts_do_not_produce_a_pair(self):
        writer = self.fixture.writers[0]
        bad = {
            'missing_writer': lambda s: s['writers'].pop(writer),
            'extra_writer': lambda s: s['writers'].update(unreviewed=dict(disabled=True, inflight=0)),
            'writer_unknown': lambda s: s['writers'][writer].update(disabled=None),
            'unknown_inflight': lambda s: s['writers'][writer].update(inflight=None),
            'boolean_inflight': lambda s: s['writers'][writer].update(inflight=False),
            'reader_unknown': lambda s: s.update(stable_reader=None),
            'receipt_absent': lambda s: s.pop('receipt_sha256'),
            'unexpected_scope': lambda s: s['scope'].update(plan='a' * 64),
            'old_observation': lambda s: s.update(observed_from=self.clock()-40, observed_until=self.clock()-40),
            'future_observation': lambda s: s.update(observed_until=self.clock()+1),
        }
        before = self.stored()
        for label, change in bad.items():
            def collect(scope):
                result = self.sample(scope)
                change(result)
                return result
            with self.subTest(label=label), self.assertRaises(REJECTION):
                self.capture(collect)
        self.assertEqual(before, self.stored())

    def test_measured_open_route_or_active_work_is_preserved_and_refused_by_its_consumer(self):
        sub = StoredObservation(self.runner.states['observer'], self.fixture.evidence, self.fixture.sub['namespace'])
        def subscription_check():
            return sub.observe(self.fixture.sub, drained=True)
        bootstrap_check = self.fixture.x._observation
        writer = self.fixture.writers[0]
        cases = (
            ('route_open', lambda s: s.update(route_closed=False), bootstrap_check),
            ('bootstrap_inflight', lambda s: s.update(bootstrap_inflight=1), bootstrap_check),
            ('legacy_may_write', lambda s: s['writers'][writer].update(disabled=False), bootstrap_check),
            ('legacy_inflight', lambda s: s['writers'][writer].update(inflight=2), subscription_check),
            ('migration_inflight', lambda s: s.update(migration_inflight=1), subscription_check),
            ('reader_legacy', lambda s: s.update(stable_reader=False), subscription_check),
        )
        for label, change, check in cases:
            with self.subTest(label=label):
                self.advance(1)
                def collect(scope):
                    result = self.sample(scope)
                    change(result)
                    return result
                pair = self.capture(collect)
                receipt = self.publisher.publish(pair, self.factory)
                self.assertEqual(receipt['status'], 'confirmed')
                self.assertTrue(receipt['sample_current'])
                self.assertIn(False, receipt['measured_clear'].values())
                with self.assertRaises(StateUnavailable):
                    check()

    def test_custody_attestation_binds_the_provider_receipt_even_if_both_reader_records_match(self):
        pair = self.capture()
        self.publisher.publish(pair, self.factory)
        pair['sample']['receipt_sha256'] = 'a' * 64
        with self.assertRaises(REJECTION):
            self.publisher.inspect(pair, self.factory)

    def test_signed_result_cannot_replace_a_corrupt_prior_observation(self):
        pair = self.capture()
        store = self.runner.states['bootstrap_observer']
        k = self.keys['bootstrap_observer']
        revision, original = store.load(k)
        altered = copy.deepcopy(original)
        altered['payload']['route_closed'] = False
        self.assertTrue(store.compare_exchange(k, revision, altered))
        before = self.stored()
        with self.assertRaises(REJECTION):
            self.publisher.publish(pair, self.factory)
        self.assertEqual(before, self.stored())

    def test_readback_distinguishes_boolean_from_integer_with_an_unmodified_signature(self):
        pair = self.capture()
        self.publisher.publish(pair, self.factory)
        store = self.runner.states['bootstrap_observer']
        k = self.keys['bootstrap_observer']
        revision, original = store.load(k)
        altered = copy.deepcopy(original)
        altered['payload']['route_closed'] = 1
        self.assertNotEqual(canonical(original), canonical(altered))
        self.assertTrue(store.compare_exchange(k, revision, altered))
        before = self.stored()
        result = self.publisher.inspect(pair, self.factory)
        self.assertEqual(result['status'], 'partial')
        self.assertEqual(result['matched'], {'observer': True, 'bootstrap_observer': False})
        with self.assertRaises(REJECTION):
            self.publisher.publish(pair, self.factory)
        self.assertEqual(before, self.stored())

    def test_slow_collection_cannot_extend_the_evidence_window(self):
        def slow(scope):
            result = self.sample(scope)
            self.advance(31)
            return result
        with self.assertRaises(REJECTION):
            self.capture(slow)

    def test_observer_role_authority_and_manifest_must_match(self):
        before = self.stored()
        for options in ({'material': self.role('operator')}, {'key_id': 'operator'},
                        {'expected_manifest': 'a' * 64}):
            with self.subTest(options=tuple(options)), self.assertRaises(REJECTION):
                self.capture(**options)
        self.assertEqual(before, self.stored())

    def test_observer_capture_rejects_the_combined_seven_role_backup(self):
        self.assertIn('observer', self.material.keys)
        self.assertIn('operator', self.material.keys)
        with self.assertRaises(ValueError):
            self.capture(material=self.material)

    def test_same_window_legacy_records_require_one_trusted_observer_at_key_rotation(self):
        store = self.runner.states['observer']
        lookup = self.keys['observer']
        revision, original = store.load(lookup)
        legacy_gate = self.stored()['bootstrap_observer'][1]
        self.assertNotIn('subscription_observation_sha256', legacy_gate['payload'])
        self.assertEqual(self.fixture.x._observation(), legacy_gate)
        rotation_key = Ed25519PrivateKey.generate()
        rotated = dict(key_id='observer-next', payload=original['payload'],
                       signature=b64encode(rotation_key.sign(canonical(original['payload']))).decode('ascii'))
        with patch.dict(self.fixture.evidence.observers, {rotated['key_id']: rotation_key.public_key().public_bytes_raw()}):
            self.assertEqual(self.fixture.evidence.verify(rotated, 'observation'), original['payload'])
            self.assertTrue(store.compare_exchange(lookup, revision, rotated))
            with self.assertRaises(StateUnavailable):
                self.fixture.step('subscription')
            self.assertIsNone(self.fixture.x.inspect())
            self.assertTrue(store.compare_exchange(lookup, store.load(lookup)[0], original))
            self.assertEqual(self.fixture.step('subscription')[2]['status'], 'complete')

    def test_same_signer_same_window_bootstrap_is_bound_to_the_exact_subscription_envelope(self):
        def old_reader(scope):
            sample = self.sample(scope)
            sample.update(stable_reader=False, receipt_sha256=digest(['synthetic-legacy-reader', scope]))
            return sample
        clear = self.capture()
        other = self.capture(old_reader)
        self.assertEqual(clear['observer']['key_id'], other['observer']['key_id'])
        for key_name in ('issued_at', 'expires_at'):
            self.assertEqual(clear['observer']['payload'][key_name], other['observer']['payload'][key_name])
        self.assertNotEqual(digest(clear['observer']), digest(other['observer']))
        self.publisher.publish(clear, self.factory)
        k = self.keys['bootstrap_observer']
        store = self.runner.states['bootstrap_observer']
        # Each signature is genuine: the subscription row says its reader is ready,
        # while the bootstrap row comes from the other independent observation.
        self.assertTrue(store.compare_exchange(k, store.load(k)[0], other['bootstrap_observer']))
        with self.assertRaises(StateUnavailable):
            self.fixture.step('subscription')
        self.assertIsNone(self.fixture.x.inspect())
        for pair in (clear, other):
            self.assertEqual(pair['bootstrap_observer']['payload']['subscription_observation_sha256'],
                             digest(pair['observer']))
        self.assertTrue(store.compare_exchange(k, store.load(k)[0], clear['bootstrap_observer']))
        self.assertEqual(self.fixture.step('subscription')[2]['status'], 'complete')

    def test_observer_cannot_be_constructed_against_a_different_source_or_native_input(self):
        pins = dict(expected_source=self.settings['deployment']['source'],
                    expected_image=self.settings['deployment']['image'],
                    expected_native=digest(self.runner.config), expected_config=digest(self.settings))
        for name, correct in pins.items():
            incorrect = ('0' if correct[0] != '0' else '1') + correct[1:]
            with self.subTest(pin=name), self.assertRaises(REJECTION):
                self.build(**{name: incorrect})

    def test_modified_signed_envelope_cannot_be_published(self):
        pair = self.capture()
        before = self.stored()
        pair['bootstrap_observer']['payload']['bootstrap_inflight'] = 7
        with self.assertRaises(REJECTION):
            self.publisher.publish(pair, self.factory)
        self.assertEqual(self.stored(), before)


if __name__ == '__main__':
    unittest.main()
