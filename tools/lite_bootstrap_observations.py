"""Observer side of first installation. Not packaged in a service or HTTP route.

The trusted collector must read the real closed route, frozen writers, drains
and stable reader. A directory inventory, a caller's JSON or bootstrap's own
inspect receipt is not a collector. The published records are understood by the
existing bootstrap and subscription readers. Only the independent operator
subsequently decides whether to advance.
"""
import base64
import copy
import time

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from lite_attest_state import StateUnavailable
from lite_fresh_bootstrap_runner import checked, preflight
from lite_subscription_executor import SignedEvidence, canonical, key
from lite_usage_ledger import digest, _hex

LANES = ('observer', 'bootstrap_observer')
KIND = 'lite-migration-observation/1'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def same_record(row, envelope):
    return row is not None and canonical(row[1]) == canonical(envelope)


def integer(value):
    return type(value) is int and 0 <= value < 2**53


class BootstrapObservations:
    def __init__(self, raw, native_raw, *, expected_config, expected_native,
                 expected_source, expected_image, clock=lambda: int(time.time())):
        self.clock = clock
        config = checked(raw, expected_config, 256 * 1024)
        native = checked(native_raw, expected_native, 256 * 1024)
        plan = config['plan']
        self.identity = digest(plan)
        inspect = dict(schema='lite-bootstrap-request/1', plan=self.identity,
                       mode='inspect', command=None, inner=None)
        # Validate immutable inputs at the *configured* time so that local receipts
        # remain inspectable after expiry. Freshness is enforced before each write.
        self.start = config['provider_budget']['not_before']
        self.end = config['provider_budget']['expires_at']
        preflight(raw, native_raw, canonical(inspect), expected_config=expected_config,
                  expected_native=expected_native, expected_request=digest(inspect),
                  expected_source=expected_source, expected_image=expected_image,
                  clock=lambda: self.start)
        self.day = plan['usage']['day']
        self.locations = {name: config['locations'][name] for name in LANES}
        sub = plan['subscription']
        self.scope = dict(plan=self.identity, inventory=digest(plan['inventory']), fence=sub['fence'],
                          source=sub['source'], image=sub['image'], writers=config['writers'])
        custody_environment = 'production' if native['apple']['environment'] == 'Production' else 'owner-sandbox'
        self.custody_scope = dict(project=native['deployment']['project'], environment=custody_environment,
                                  namespace=native['namespace'], audience=native['app']['bundle'],
                                  issuer='https://appleid.apple.com')
        controls = native['controls']
        self.public_keys = [{name: base64.b64decode(v, validate=True) for name, v in controls[field].items()}
                            for field in ('operator_keys', 'observer_keys')]
        self.origins = {
            'observer': dict(namespace=sub['namespace'], manifest=digest(sub), source=sub['source'],
                             image=sub['image'], inventory=sub['inventory'], fence=sub['fence']),
            'bootstrap_observer': dict(namespace=plan['namespace'], manifest=self.identity,
                                       inventory=self.scope['inventory'], writer_fence=sub['fence'])
        }
        self.keys = {'observer': key('observation', sub['namespace']),
                     'bootstrap_observer': key('bootstrap-observation', plan['namespace'])}

    def _payloads(self, sample):
        require(type(sample) is dict and set(sample) == {
            'scope', 'observed_from', 'observed_until', 'receipt_sha256', 'route_closed',
            'stable_reader', 'writers', 'migration_inflight', 'bootstrap_inflight'
        }, 'complete measured observation required')
        require(sample['scope'] == self.scope, 'source, writers or frozen cutover differs')
        _hex(sample['receipt_sha256'])
        first, last = sample['observed_from'], sample['observed_until']
        require(integer(first) and integer(last) and self.start <= first <= last and
                first // 86400 == self.day, 'observation time outside cutover')
        end = min(first + 30, self.end, (self.day + 1) * 86400)
        require(last < end, 'observations do not share a live window')
        writers = sample['writers']
        require(type(writers) is dict and set(writers) == set(self.scope['writers']),
                'incomplete writer coverage')
        disabled, inflight = True, 0
        for writer in writers.values():
            require(type(writer) is dict and set(writer) == {'disabled', 'inflight'} and
                    type(writer['disabled']) is bool and integer(writer['inflight']),
                    'unknown writer state')
            disabled = disabled and writer['disabled']
            inflight += writer['inflight']
        require(integer(inflight) and integer(sample['migration_inflight']) and integer(sample['bootstrap_inflight'])
                and type(sample['route_closed']) is bool and type(sample['stable_reader']) is bool,
                'unknown route, reader or in-flight count')
        common = dict(kind=KIND, issued_at=first, expires_at=end, legacy_disabled=disabled, legacy_inflight=inflight)
        return {
            'observer': dict(self.origins['observer'], **common, stable_reader=sample['stable_reader'],
                             migration_inflight=sample['migration_inflight']),
            'bootstrap_observer': dict(self.origins['bootstrap_observer'], **common,
                                       route_closed=sample['route_closed'], bootstrap_inflight=sample['bootstrap_inflight'])
        }

    def _live(self, sample, expires):
        now = self.clock()
        require(integer(now) and sample['observed_until'] <= now < expires,
                'new independent observation required')

    def _attestation(self, sample, payloads, envelopes):
        return dict(kind=KIND, schema='lite-bootstrap-observation-pair/1', plan=self.identity,
                    sample_sha256=digest(sample), records={n: digest(envelopes[n]) for n in LANES},
                    issued_at=sample['observed_from'], expires_at=payloads['observer']['expires_at'])

    def capture(self, collect, *, material, expected_manifest, key_id):
        """Create both observations from one independent collection while the fence holds."""
        material.validate()
        require(set(material.keys) == {'observer'} and digest(material.manifest()) == expected_manifest,
                'pinned observer custody required')
        require(all(material.scope.get(k) == v for k, v in self.custody_scope.items()),
                'observer custody scope differs')
        signer = Ed25519PrivateKey.from_private_bytes(material.keys['observer'])
        public = signer.public_key().public_bytes_raw()
        require(self.public_keys[1].get(key_id) == public and public not in self.public_keys[0].values(),
                'distinct trusted observer required')
        require(callable(collect), 'independent collector required')
        now = self.clock()
        require(integer(now) and self.start <= now < self.end and now // 86400 == self.day, 'cutover window closed')
        sample = copy.deepcopy(collect(copy.deepcopy(self.scope)))
        payloads = self._payloads(sample)

        def signed(payload):
            self._live(sample, payload['expires_at'])
            return dict(key_id=key_id, payload=payload,
                        signature=base64.b64encode(signer.sign(canonical(payload))).decode('ascii'))

        records = {'observer': signed(payloads['observer'])}
        payloads['bootstrap_observer']['subscription_observation_sha256'] = digest(records['observer'])
        records['bootstrap_observer'] = signed(payloads['bootstrap_observer'])
        return dict(records, sample=sample, attestation=signed(self._attestation(sample, payloads, records)))

    def _verify(self, pair, *, fresh):
        require(type(pair) is dict and set(pair) == {'sample', 'attestation', *LANES}, 'exact signed pair required')
        sample = pair['sample']
        payloads = self._payloads(sample)
        payloads['bootstrap_observer']['subscription_observation_sha256'] = digest(pair['observer'])
        expected = dict(payloads, attestation=self._attestation(sample, payloads, pair))
        # Historical reconciliation authenticates the envelope at its original
        # time. A later call cannot renew either signed expiry.
        verifier = SignedEvidence(*self.public_keys, clock=lambda: sample['observed_from'])
        for name, payload in expected.items():
            verified = verifier.verify(pair[name], 'observation')
            require(canonical(verified) == canonical(payload) and
                    pair[name]['key_id'] == pair['attestation']['key_id'], 'signed pair or evidence differs')
        if fresh:
            self._live(sample, payloads['observer']['expires_at'])
        return payloads

    def _stores(self, factory):
        return {name: factory(name, copy.deepcopy(self.locations[name])) for name in LANES}

    def _read(self, stores):
        return {name: stores[name].load(self.keys[name]) for name in LANES}

    def _result(self, pair, rows):
        matched = {name: same_record(rows[name], pair[name]) for name in LANES}
        if all(matched.values()):
            status = 'confirmed'
        elif any(matched.values()):
            status = 'partial'
        elif all(row is None for row in rows.values()):
            status = 'unpublished'
        else:
            status = 'different'
        observed, bootstrap = (pair[name]['payload'] for name in LANES)
        now = self.clock()
        require(integer(now), 'invalid receipt clock')
        drained = observed['legacy_disabled'] and observed['legacy_inflight'] == 0
        return dict(status=status, matched=matched, plan=self.identity, checked_at=now,
                    observed_from=observed['issued_at'], expires_at=observed['expires_at'],
                    sample_current=pair['sample']['observed_until'] <= now < observed['expires_at'],
                    measured_clear=dict(observer=drained and observed['stable_reader'] and observed['migration_inflight'] == 0,
                                        bootstrap_observer=drained and bootstrap['route_closed'] and bootstrap['bootstrap_inflight'] == 0),
                    generations={name: row[0] if row is not None else None for name, row in rows.items()},
                    sample_sha256=digest(pair['sample']), attestation_sha256=digest(pair['attestation']))

    def inspect(self, pair, store_factory):
        """Read twice to reject a moving pair, including after its expiry."""
        self._verify(pair, fresh=False)
        stores = self._stores(store_factory)
        rows = self._read(stores)
        if canonical(rows) != canonical(self._read(stores)):
            raise StateUnavailable('observer records changed during inspection')
        return self._result(pair, rows)

    def _replaceable(self, name, old, pair):
        if old is None or same_record(old, pair[name]):
            return
        envelope = old[1]
        issued = envelope['payload']['issued_at']
        require(integer(issued), 'invalid prior observation')
        previous = SignedEvidence(*self.public_keys, clock=lambda: issued).verify(envelope, 'observation')
        expected = pair[name]['payload']
        previous_fields = set(previous)
        # Earlier bootstrap records carry no subscription reference.
        if name == 'bootstrap_observer' and 'subscription_observation_sha256' not in previous:
            previous_fields.add('subscription_observation_sha256')
        require(previous_fields == set(expected) and
                all(previous[k] == v for k, v in self.origins[name].items()) and
                issued < expected['issued_at'], 'foreign, concurrent or newer observation; inspect first')

    def publish(self, pair, store_factory):
        """Single attempt, at most one generation-conditioned write per exact lane."""
        payloads = self._verify(pair, fresh=True)
        stores = self._stores(store_factory)
        rows = self._read(stores)
        for name in LANES:
            self._replaceable(name, rows[name], pair)
        # Publish an explicitly adverse measurement to its applicable consumer
        # first. When both are clear, publish the bootstrap gate last.
        bootstrap = payloads['bootstrap_observer']
        order = LANES if bootstrap['route_closed'] and not bootstrap['bootstrap_inflight'] else tuple(reversed(LANES))
        for name in order:
            row = rows[name]
            self._live(pair['sample'], payloads[name]['expires_at'])
            if not same_record(row, pair[name]):
                store = stores[name]
                # GCS normally retries throttled uploads. Local stores already perform a single CAS.
                write_once = getattr(store, 'compare_exchange_once', store.compare_exchange)
                if not write_once(self.keys[name], row[0] if row else 0, pair[name]):
                    raise StateUnavailable('concurrent observation; inspect both records')
                confirmed = stores[name].load(self.keys[name])
                if not same_record(confirmed, pair[name]):
                    raise StateUnavailable('observer write unconfirmed; inspect both records')
        rows = self._read(stores)
        result = self._result(pair, rows)
        if result['status'] != 'confirmed' or canonical(rows) != canonical(self._read(stores)):
            raise StateUnavailable('observer pair changed; inspect both records')
        self._live(pair['sample'], bootstrap['expires_at'])
        return result
