"""Exercise the observer's write budget at the GCS upload boundary."""
import unittest
from unittest.mock import patch

from google.api_core.exceptions import TooManyRequests

from lite_attest_state import GCSStateStore, StateUnavailable
from test_lite_attest_state import FakeBucket
import test_lite_bootstrap_observations as observations


class ObserverGCSWriteTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        observations.BootstrapObservationTests.setUpClass()

    def setUp(self):
        self.fixture = observations.BootstrapObservationTests()
        self.addCleanup(self.fixture.doCleanups)
        self.fixture.setUp()
        self.publisher = self.fixture.publisher
        self.pair = self.fixture.capture()
        self.buckets = {lane: FakeBucket() for lane in observations.LANES}

    def factory(self, lane, location):
        return GCSStateStore(self.buckets[lane], prefix=location['prefix'])

    def uploads(self, lane):
        return [options for action, _, options in self.buckets[lane].calls if action == 'upload']

    def test_first_lane_throttled_issues_one_request_and_stops_before_second_lane(self):
        self.buckets['observer'].fail_upload = TooManyRequests('synthetic throttle')
        with patch('lite_attest_state.time.sleep') as sleep, self.assertRaises(StateUnavailable):
            self.publisher.publish(self.pair, self.factory)
        sleep.assert_not_called()
        first = self.uploads('observer')
        self.assertEqual(len(first), 1)
        self.assertEqual(first[0]['if_generation_match'], 0)
        self.assertIsNone(first[0]['retry'])
        self.assertEqual(self.uploads('bootstrap_observer'), [])
        self.assertEqual(self.publisher.inspect(self.pair, self.factory)['status'], 'unpublished')

    def test_second_lane_throttled_can_resume_explicitly_without_rewriting_first(self):
        self.buckets['bootstrap_observer'].fail_upload = TooManyRequests('synthetic throttle')
        with patch('lite_attest_state.time.sleep') as sleep, self.assertRaises(StateUnavailable):
            self.publisher.publish(self.pair, self.factory)
        sleep.assert_not_called()
        partial = self.publisher.inspect(self.pair, self.factory)
        self.assertEqual(partial['status'], 'partial')
        self.assertEqual(partial['matched'], {'observer': True, 'bootstrap_observer': False})
        self.assertEqual([len(self.uploads(n)) for n in observations.LANES], [1, 1])

        self.buckets['bootstrap_observer'].fail_upload = None
        result = self.publisher.publish(self.pair, self.factory)
        self.assertEqual(result['status'], 'confirmed')
        self.assertEqual([len(self.uploads(n)) for n in observations.LANES], [1, 2])
        self.assertEqual(result['generations']['observer'], partial['generations']['observer'])

    def test_commit_with_lost_response_is_reconciled_without_another_upload(self):
        self.buckets['bootstrap_observer'].lose_response = True
        with self.assertRaises(StateUnavailable):
            self.publisher.publish(self.pair, self.factory)
        confirmed = self.publisher.inspect(self.pair, self.factory)
        self.assertEqual(confirmed['status'], 'confirmed')
        self.assertEqual(self.publisher.publish(self.pair, self.factory), confirmed)
        self.assertEqual([len(self.uploads(n)) for n in observations.LANES], [1, 1])

    def test_ordinary_store_caller_can_still_retry_throttle_with_original_generation(self):
        store = self.factory('observer', self.publisher.locations['observer'])
        bucket = self.buckets['observer']
        bucket.fail_upload = TooManyRequests('synthetic throttle')
        with patch('lite_attest_state.time.sleep', side_effect=lambda _: setattr(bucket, 'fail_upload', None)) as sleep:
            self.assertTrue(store.compare_exchange(self.publisher.keys['observer'], 0, self.pair['observer']))
        sleep.assert_called_once_with(1.1)
        self.assertEqual([call['if_generation_match'] for call in self.uploads('observer')], [0, 0])
        self.assertTrue(all(call['retry'] is None for call in self.uploads('observer')))
