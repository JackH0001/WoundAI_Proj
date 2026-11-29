"""Pinned private disposition factory; no model, HMAC, login or API purchase key.

Startup verifies existing native bindings and accepted closures. New private
component configuration markers may be create-only initialized; startup never
executes a command, revokes a token, destroys a key or removes media.
"""
import base64
import hashlib
import os
from pathlib import Path
import re
import time
from cryptography.hazmat.primitives import serialization
from audit_chain_contract import loads_json_object_strict
from lite_account_deletion import AccountDeletion
from lite_account_lifecycle import AccountLifecycle
from lite_account_research_closure import AccountResearchClosure
from lite_apple_oauth import AppleClientSecret, AppleOAuthProvider, REVOKE_URL, post_apple_form
from lite_attest_state import GCSStateStore, StateUnavailable
import lite_disposition_bootstrap as bootstrap
from lite_disposition_context import (ClosedAccountContext, GrantRevocationContext,
    RegistryReadContext, ResultReadContext, existing)
from lite_disposition_executor import DispositionExecutor, validate_manifest
from lite_disposition_progress import DispositionProgress, CATALOG, SHARED_CATALOG
from lite_disposition_worker import AccountDispositionWorker
from lite_fenced_store import FencedPrivacy
from lite_grant_key_custody import AccountGrantCipher, GoogleGrantKeyProvider
from lite_native_schema import ALL_STORES as NATIVE_STORES, PRODUCTION_NAMESPACE, validate_native_prefix
from lite_rotating_grant_keys import RotatingGrantCipher, RotatingGrantKeyProvider, shared_settings, shared_mode
from lite_reconsent import Reconsent
from lite_research_media_disposition import ResearchMediaDisposition
from lite_research_association import ResearchAssociations
from lite_stored_research_associations import StoredResearchAssociations
from lite_research_history import ResearchMediaHistory
from lite_service_disposition import ServiceResultDisposition
from lite_service_history import ServiceResultHistory
from lite_store_locations import LimitedStateStore, location, overlaps
from lite_subscription_executor import key
from lite_usage_ledger import digest, _hex, _subject
from lite_provider_budget import ProviderBudget, validate_policy
from lite_provider_transport import BudgetedSession, apple_revoker

READ = ('lifecycle', 'lifecycle_audit', 'identity', 'identity_audit', 'accounts', 'quota')
WRITE = ('keys', 'grants', 'deletion', 'results', 'progress', 'research', 'research_closure',
         'research_media', 'service_history', 'research_history', 'worker', 'executor')
AUDIT = tuple(n+'_audit' for n in WRITE if n != 'research')
STORES = READ + WRITE + AUDIT + ('operations', 'provider_budget', 'provider_budget_audit')
NATIVE_ROLES = tuple(role for role in STORES if role in NATIVE_STORES)


def native_origin(stores, binding, deployment, grant_keys):
    return digest(['lite-disposition-native-origin/1', deployment['project'], deployment['project_number'],
                   binding, grant_keys['crypto_key'], {name: stores[name] for name in NATIVE_ROLES}])


def native_writer_origin(raw, expected_config):
    """Derive the independent worker pin from the reviewed native configuration alone."""
    if not 1 <= len(raw) <= 256 * 1024 or hashlib.sha256(raw).hexdigest() != expected_config:
        raise ValueError('native writer configuration pin differs')
    c = loads_json_object_strict(raw.decode())
    if (c['schema'] != 'lite-native-startup/4' or c['enabled'] is not True or c['namespace'] != PRODUCTION_NAMESPACE
            or c['apple']['environment'] != 'Production'):
        raise ValueError('expected production native writer')
    for name in NATIVE_ROLES:
        validate_native_prefix('Production', name, c['stores'][name]['prefix'])
    binding = dict(namespace=c['namespace'], issuer='https://appleid.apple.com', audience=c['app']['bundle'],
                   identity_key_sha256=c['secrets']['identity']['sha256'])
    return native_origin(c['stores'], binding, c['deployment'], c['grant_keys'])


def exact(v, fields):
    if type(v) is not dict or set(v) != set(fields.split()): raise ValueError('disposition configuration fields differ')
    return v


def text(v, pattern):
    if type(v) is not str or re.fullmatch(pattern, v) is None: raise ValueError('invalid pinned configuration')
    return v


def association_keys(spec):
    stored = isinstance(spec, dict) and 'source' in spec
    exact(spec, 'native_key research_key source' if stored else 'native_key research_key proofs')
    if stored and spec['source'] != 'issuer-records/1':
        raise ValueError('unknown research proof source')
    try:
        keys = tuple(base64.b64decode(spec[k], validate=True) for k in ('native_key', 'research_key'))
        if any(base64.b64encode(k).decode() != spec[name] for name, k in zip(('native_key', 'research_key'), keys)):
            raise ValueError('noncanonical proof key')
        return keys
    except (ValueError, TypeError) as exc:
        raise ValueError('invalid pinned cross-service association keys') from exc


def research_associations(spec, *, native_audit=None, research_state=None):
    keys = association_keys(spec)
    if 'source' in spec:
        if native_audit is None or research_state is None:
            raise ValueError('both pinned issuer stores are required')
        return StoredResearchAssociations(*keys, native_audit=native_audit, research_state=research_state)
    return ResearchAssociations(*keys, spec['proofs'])


def preflight(raw, *, expected_config, expected_source, expected_image, expected_research_origin, secrets, clock,
              account_environment='Sandbox', expected_native_origin=None):
    _hex(expected_config); _hex(expected_source, 40); _hex(expected_image)
    if (type(raw) is not bytes or not 1 <= len(raw) <= 65536
            or hashlib.sha256(raw).hexdigest() != expected_config): raise ValueError('bounded pinned configuration required')
    c = loads_json_object_strict(raw.decode())
    expected = 'schema enabled deployment binding buckets stores media policies manifest manifest_sha256 provider_budget bootstrap_budget signers apple'
    has_associations = 'research_associations' in c
    exact(c, expected + (' research_associations' if has_associations else '')
          + (' grant_keys' if 'grant_keys' in c else ''))
    production = c['schema'] == 'lite-disposition-startup/4'
    if c['schema'] not in ('lite-disposition-startup/2','lite-disposition-startup/3','lite-disposition-startup/4') or c['enabled'] is not True:
        raise ValueError('explicit private disposition enablement required')
    if account_environment != ('Production' if production else 'Sandbox'):
        raise ValueError('private worker schema differs from reviewed account environment')
    d = exact(c['deployment'], 'source image project project_number service_account keyring')
    if d['source'] != expected_source or d['image'] != expected_image: raise ValueError('source/image pins differ')
    text(d['project'], r'[a-z][a-z0-9-]{4,28}[a-z0-9]'); text(d['project_number'], r'[1-9][0-9]{5,19}')
    text(d['service_account'], r'[a-z][a-z0-9-]{4,28}[a-z0-9]@'+re.escape(d['project'])+r'\.iam\.gserviceaccount\.com')
    text(d['keyring'], r'projects/'+re.escape(d['project'])+r'/locations/asia-east1/keyRings/[A-Za-z0-9_-]+')
    shared = c['schema'] in ('lite-disposition-startup/3', 'lite-disposition-startup/4')
    if shared != ('grant_keys' in c): raise ValueError('shared keys require a shared-key worker profile')
    if shared: shared_settings(c['grant_keys'], d['keyring'])
    b = exact(c['binding'], 'namespace issuer audience identity_key_sha256')
    _subject(b['namespace']); _hex(b['identity_key_sha256'])
    if (b['namespace'] == PRODUCTION_NAMESPACE) != production:
        raise ValueError('private worker and native account namespaces differ')
    if b['issuer'] != 'https://appleid.apple.com' or b['audience'] != 'com.woundai.lite': raise ValueError('Lite binding required')
    validate_manifest(c['manifest'], expected_manifest=c['manifest_sha256'], expected_source=expected_source, expected_image=expected_image)
    limits = validate_policy(c['provider_budget'], digest(c['provider_budget']))
    if (limits['manifest'] != c['manifest_sha256'] or limits['source'] != expected_source
            or limits['image'] != expected_image or limits['not_before'] != c['manifest']['not_before']
            or limits['expires_at'] < c['manifest']['expires_at']):
        raise ValueError('provider budget must bind the same reviewed source and execution window')
    bootstrap.validate_limits(c['bootstrap_budget'])
    signers = exact(c['signers'], 'operator drain'); decoded = []
    for role in ('operator', 'drain'):
        value = signers[role]
        if type(value) is not dict or not 1 <= len(value) <= 4: raise ValueError('bounded signing key sets required')
        keys = {}
        for name, data in value.items():
            _subject(name); keys[name] = base64.b64decode(data, validate=True)
            if len(keys[name]) != 32: raise ValueError('Ed25519 public key required')
        decoded.append(keys)
    if set(decoded[0].values()) & set(decoded[1].values()): raise ValueError('independent recovery signer required')
    if has_associations:
        spec = c['research_associations']
        keys = association_keys(spec)
        # Reject malformed anchors and fixed proofs before any provider access.
        ResearchAssociations(*keys, spec.get('proofs', []))
        issuers = set(keys)
        if issuers & (set(decoded[0].values()) | set(decoded[1].values())):
            raise ValueError('research authorizations must use keys separate from operation signers')
    if type(c['buckets']) is not dict or not 3 <= len(c['buckets']) <= 4: raise ValueError('isolated explicit bucket inventory required')
    for name, meta in c['buckets'].items():
        text(name, r'[a-z0-9][a-z0-9-]{1,61}[a-z0-9]'); exact(meta, 'metadata_sha256'); _hex(meta['metadata_sha256'])
    if type(c['stores']) is not dict or set(c['stores']) != set(STORES): raise ValueError('complete named store map required')
    media = exact(c['media'], 'bucket')
    research = exact(c['stores']['research'], 'bucket prefix')
    # An independently reviewed pin from the research writer also binds the
    # audience and physical namespace. A valid-looking empty prefix is unsafe.
    text(research['prefix'], r'lite_security/v1/[a-z0-9-]{1,64}/privacy-fenced')
    origin = ['lite-research-origin/1', d['project'], d['project_number'],
              media['bucket'], research['bucket'], research['prefix']]
    if digest(origin) != expected_research_origin:
        raise ValueError('research origin differs from writer deployment')
    locations = []
    for name, loc in c['stores'].items():
        exact(loc, 'bucket prefix')
        if loc['bucket'] not in c['buckets']: raise ValueError('unlisted state bucket')
        if name != 'research':
            if loc['bucket'] == research['bucket']:
                raise ValueError('research security bucket must be dedicated')
            if not production:
                text(loc['prefix'], r'lite-(?:native|disposition|research)/[a-z0-9_-]{1,64}/[a-z0-9_-]{1,64}')
            elif name in NATIVE_ROLES:
                validate_native_prefix(account_environment, name, loc['prefix'])
            elif loc['prefix'] != f'lite-disposition-production/{PRODUCTION_NAMESPACE}/{name}':
                raise ValueError('production disposition prefix differs from its reviewed role')
        locations.append(('gcs', loc['bucket'], loc['prefix']))
    if production:
        if native_origin(c['stores'], b, d, c['grant_keys']) != expected_native_origin:
            raise ValueError('private worker and production native writer origins differ')
    elif expected_native_origin is not None:
        raise ValueError('production writer pin requires the production worker')
    if media['bucket'] not in c['buckets'] or media['bucket'] in {x[1] for x in locations}:
        raise ValueError('separate research media bucket required')
    if {x[1] for x in locations} | {media['bucket']} != set(c['buckets']): raise ValueError('unused bucket')
    if any(overlaps(a,b) for i,a in enumerate(locations) for b in locations[i+1:]): raise ValueError('state overlap')
    policies = exact(c['policies'], 'service research')
    svc = exact(policies['service'], 'v id bucket prefix'); res = exact(policies['research'], 'v id bucket prefixes')
    for p in (svc, res):
        if type(p['v']) is not int or p['v'] != 1: raise ValueError('history policy version')
        text(p['id'], r'[a-z0-9_-]{1,80}')
    if (svc['bucket'] != c['stores']['operations']['bucket'] or svc['prefix'] != c['stores']['operations']['prefix']
            or res['bucket'] != media['bucket'] or res['prefixes'] != ['lite_fenced/v1/', 'lite_epochs/v1/']):
        raise ValueError('history policy scope differs')
    a = exact(c['apple'], 'team key_id file sha256')
    for name in ('team','key_id'): text(a[name], r'[A-Z0-9]{10}')
    text(a['file'], r'[A-Za-z0-9][A-Za-z0-9_.-]{0,127}'); _hex(a['sha256'])
    path = Path(secrets).resolve()/a['file']
    if path.is_symlink() or not path.is_file() or not 1 <= path.stat().st_size <= 16384: raise ValueError('bounded mounted OAuth key required')
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != a['sha256']: raise ValueError('OAuth key pin differs')
    secret = AppleClientSecret(team=a['team'], key_id=a['key_id'], client_id=b['audience'],
        private_key=serialization.load_pem_private_key(data, password=None), clock=clock)
    if not callable(clock) or type(clock()) is not int or clock() < 0: raise ValueError('trusted clock required')
    return c, decoded, secret


class DispositionKMSSession:
    """Legacy account describe/decrypt/destroy; shared describe/decrypt only."""
    def __init__(self, session, keyring, scope, persons, *, shared_keys=None):
        self.session = session
        self.shared = shared_keys is not None
        if self.shared:
            settings = shared_settings(shared_keys,keyring)
            self.versions = {'https://cloudkms.googleapis.com/v1/'+v for v in settings['read_versions']}
        else:
            provider = GoogleGrantKeyProvider(session=session, keyring=keyring)
            self.versions = {'https://cloudkms.googleapis.com/v1/'+provider.version(scope, person) for person in persons}
        self.keys = {v.rsplit('/cryptoKeyVersions/',1)[0] for v in self.versions}

    def request(self, method, url, **kw):
        allowed = method == 'GET' and url in self.versions
        allowed |= method == 'POST' and ((not self.shared and url in {v+':destroy' for v in self.versions}) or url in {k+':decrypt' for k in self.keys})
        if not allowed: raise StateUnavailable('disposition KMS method outside reviewed accounts')
        return self.session.request(method, url, **kw)


def revoke_transport(url, fields):
    if url != REVOKE_URL: raise StateUnavailable('disposition cannot exchange or refresh Apple tokens')
    return post_apple_form(url, fields)


class CloudProviders:
    def connect(self, c, *, clock=time.time):
        if getattr(self, '_started', False):
            raise StateUnavailable('bootstrap attempt already consumed')
        self._started = True
        if os.environ.get('DISABLE_GCS_PYTHON_CLIENT_OTEL_BUCKET_METADATA') != 'true':
            raise ValueError('private worker must disable background bucket metadata requests')
        from google.cloud.storage import Client
        self.config = c
        self.credentials, self.bootstrap_allocation = bootstrap.acquire(c, clock=clock)
        self.control = BudgetedSession(bootstrap.google_session(self.credentials), self.bootstrap_allocation,
                                      provider='gcs', authorized=True)
        self.client = Client(project=c['deployment']['project'], credentials=self.credentials, _http=self.control)
        self.allocation = None
    def end_bootstrap(self):
        if getattr(self, 'control', None) is not None:
            self.control.close()
    def identity_checked(self, c):
        if self.credentials.service_account_email != c['deployment']['service_account']: raise ValueError('runtime identity differs')
    def bucket(self, name): return self.client.bucket(name)
    def state(self, bucket, prefix): return GCSStateStore(bucket, prefix=prefix)
    def activate_budget(self, allocation):
        if os.environ.get('DISABLE_GCS_PYTHON_CLIENT_OTEL_BUCKET_METADATA') != 'true':
            raise ValueError('private worker metadata policy changed')
        from google.cloud.storage import Client
        c = self.config; self.allocation = allocation
        storage = bootstrap.google_session(self.credentials)
        kms = bootstrap.google_session(self.credentials)
        self.client = Client(project=c['deployment']['project'],credentials=self.credentials,
            _http=BudgetedSession(storage,allocation,provider='gcs',authorized=True))
        self.kms = DispositionKMSSession(BudgetedSession(kms,allocation,provider='kms',response_limit=32768,authorized=True),
            c['deployment']['keyring'],digest(c['binding']),[a['person'] for a in c['manifest']['accounts']], shared_keys=c.get('grant_keys'))
    def oauth(self, secret):
        if self.allocation is None: raise StateUnavailable('provider allocation required before Apple access')
        return AppleOAuthProvider(client_id='com.woundai.lite',client_secret=secret,post=apple_revoker(self.allocation))


def build_disposition(raw, *, expected_config, expected_source, expected_image, expected_research_origin, secrets, providers=None,
                      clock=lambda:int(time.time()), account_environment='Sandbox', expected_native_origin=None):
    c, signers, secret = preflight(raw, expected_config=expected_config, expected_source=expected_source,
        expected_image=expected_image, expected_research_origin=expected_research_origin, secrets=secrets, clock=clock,
        account_environment=account_environment, expected_native_origin=expected_native_origin)
    p = CloudProviders() if providers is None else providers
    try:
        p.connect(c, clock=clock)
        p.identity_checked(c)
        buckets = {}
        for name, meta in c['buckets'].items():
            b = p.bucket(name); b.reload(timeout=10, retry=None); v = b._properties
            if (type(v) is not dict or digest(v) != meta['metadata_sha256'] or v.get('kind') != 'storage#bucket'
                    or v.get('name') != name or v.get('projectNumber') != c['deployment']['project_number']
                    or v.get('location') != 'ASIA-EAST1'
                    or v.get('iamConfiguration',{}).get('publicAccessPrevention') != 'enforced'
                    or v.get('iamConfiguration',{}).get('uniformBucketLevelAccess',{}).get('enabled') is not True):
                raise ValueError('reviewed private bucket policy changed')
            buckets[name] = b
        s = {n:p.state(buckets[v['bucket']],v['prefix']) for n,v in c['stores'].items()}
        route = c['stores']['research']
        if location(s['research']) != ('gcs', route['bucket'], route['prefix']):
            raise ValueError('resolved research store differs from reviewed origin')
        if any(location(store)[:2] == ('gcs', route['bucket']) for n, store in s.items() if n != 'research'):
            raise ValueError('resolved auxiliary state shares research security bucket')
        locs = [location(x) for x in s.values()]
        if account_environment == 'Production':
            for role, loc in zip(s, locs):
                pin = c['stores'][role]
                if loc[0] == 'gcs' and loc != ('gcs', pin['bucket'], pin['prefix']):
                    raise ValueError('resolved production store differs from its reviewed role')
        if any(overlaps(a,b) for i,a in enumerate(locs) for b in locs[i+1:]): raise ValueError('resolved storage overlaps')
        if any(loc[0]=='gcs' and loc[1]==c['media']['bucket'] for loc in locs): raise ValueError('resolved state shares research media')
        budget = ProviderBudget(policy=c['provider_budget'],expected=digest(c['provider_budget']),
            store=s['provider_budget'],audit_store=s['provider_budget_audit'],clock=clock)
        allocation = budget.allocate()
    finally:
        p.end_bootstrap()
    p.activate_budget(allocation)
    # All operational stores and media must use the newly bounded transport.
    # Retain the just-verified metadata without issuing an unmetered extra read.
    verified = {n:dict(b._properties) for n,b in buckets.items()}
    buckets = {n:p.bucket(n) for n in buckets}
    for n,b in buckets.items(): b._properties = verified[n]
    s = {n:p.state(buckets[v['bucket']],v['prefix']) for n,v in c['stores'].items()
         if n not in ('provider_budget','provider_budget_audit')}
    operational = [location(x) for x in s.values()]
    if operational != [loc for n,loc in zip(c['stores'],locs) if n not in ('provider_budget','provider_budget_audit')]:
        raise ValueError('provider activation changed store locations')
    for n in READ: s[n] = LimitedStateStore(s[n], mode='read')
    for n in AUDIT: s[n] = LimitedStateStore(s[n], mode='create')
    life = AccountLifecycle(store=s['lifecycle'], audit_store=s['lifecycle_audit'], binding=c['binding'], clock=clock, service_catalog=True)
    scope = life.scope; namespace = c['binding']['namespace']
    # Native baseline must already exist. This factory cannot silently start a
    # fresh account/key/progress history after configuration or evidence loss.
    shared = c['schema'] in ('lite-disposition-startup/3', 'lite-disposition-startup/4')
    mode = (shared_mode(scope,c['deployment']['keyring'],c['grant_keys']) if shared else
        dict(v=1,scheme='account-kms-envelope-1',scope=scope,keyring=c['deployment']['keyring']))
    catalog = SHARED_CATALOG if shared else CATALOG
    existing(s['keys'],key('account-grant-cipher-config',scope),mode)
    existing(s['deletion'],key('account-deletion-config',namespace),dict(v=1,scope=scope,lease_seconds=AccountDeletion.LEASE_SECONDS))
    existing(s['progress'],key('disposition-progress-config',scope),dict(v=1,scope=scope,catalog=catalog))
    existing(s['accounts'],hashlib.sha256(b'lite/service-accounts/lifecycle/1').digest(),dict(v=2,binding=life.binding,service_catalog='linked-operations/1'))
    for a in c['manifest']['accounts']:
        row = life._read(a['person'])
        if row is None or row[1]['phase'] != 'closing': raise ValueError('already accepted account closure required')
        v = row[1]['closure']; life.progress(a['person'],v['requester'],v['operation'])
    provider = (RotatingGrantKeyProvider(session=p.kms,keyring=c['deployment']['keyring'],
        **shared_settings(c['grant_keys'],c['deployment']['keyring'])) if shared else
        GoogleGrantKeyProvider(session=p.kms,keyring=c['deployment']['keyring']))
    cipher_class = RotatingGrantCipher if shared else AccountGrantCipher
    cipher = cipher_class(provider=provider,lifecycle=life,store=s['keys'],audit_store=s['keys_audit'])
    grants = GrantRevocationContext(lifecycle=life,provider=p.oauth(secret),cipher=cipher,store=s['grants'],audit_store=s['grants_audit'])
    registry = RegistryReadContext(s['accounts'],life)
    ctx = ClosedAccountContext(lifecycle=life,grants=grants,store=s['identity'],audit_store=s['identity_audit'],registry=registry)
    deletion = AccountDeletion(bridge=ctx,store=s['deletion'],audit_store=s['deletion_audit'])
    ops = ResultReadContext(store=s['operations'],accounts=registry,ledger=s['quota'],clock=clock)
    results = ServiceResultDisposition(operations=ops,lifecycle=life,store=s['results'],audit_store=s['results_audit'])
    progress = DispositionProgress(deletion=deletion,results=results,cipher=cipher,store=s['progress'],audit_store=s['progress_audit'])
    deletion.attach_disposition(progress)
    research = Reconsent(FencedPrivacy(s['research'],buckets[c['media']['bucket']]),clock=clock)
    bindings = None
    if 'research_associations' in c:
        bindings = research_associations(c['research_associations'], native_audit=s['deletion_audit'],
                                         research_state=s['research'])
    closure = AccountResearchClosure(deletion=deletion,research=research,store=s['research_closure'],
        audit_store=s['research_closure_audit'],associations=bindings)
    media = ResearchMediaDisposition(closure=closure,store=s['research_media'],audit_store=s['research_media_audit'])
    rh = ResearchMediaHistory(media=media,store=s['research_history'],audit_store=s['research_history_audit'],policy=c['policies']['research'])
    sh = ServiceResultHistory(disposition=results,store=s['service_history'],audit_store=s['service_history_audit'],policy=c['policies']['service'])
    worker = AccountDispositionWorker(progress=progress,service_history=sh,research_history=rh,store=s['worker'],audit_store=s['worker_audit'])
    executor = DispositionExecutor(enabled=True,manifest=c['manifest'],expected_manifest=c['manifest_sha256'],
        expected_source=expected_source,expected_image=expected_image,worker=worker,store=s['executor'],audit_store=s['executor_audit'],
        operator_keys=signers[0],drain_keys=signers[1],clock=clock)
    for a in c['manifest']['accounts']: executor.inspect(a['person'])
    executor.provider_allocation = allocation
    return executor


def application(environment=None):
    import os
    env = os.environ if environment is None else environment
    names = ('LITE_DISPOSITION_CONFIG','LITE_DISPOSITION_CONFIG_SHA256','LITE_DISPOSITION_SOURCE',
             'LITE_DISPOSITION_IMAGE_SHA256','LITE_DISPOSITION_SECRETS','LITE_DISPOSITION_RESEARCH_ORIGIN_SHA256')
    if any(type(env.get(n)) is not str or not env[n] for n in names): raise ValueError('explicit private disposition configuration required')
    path = Path(env[names[0]])
    if not path.is_absolute() or path.is_symlink() or not path.is_file() or not 1<=path.stat().st_size<=65536:
        raise ValueError('bounded regular configuration required')
    try:
        return build_disposition(path.read_bytes(),expected_config=env[names[1]],expected_source=env[names[2]],
            expected_image=env[names[3]],secrets=env[names[4]],expected_research_origin=env[names[5]],
            account_environment=env.get('LITE_DISPOSITION_ACCOUNT_ENVIRONMENT', 'Sandbox'),
            expected_native_origin=env.get('LITE_DISPOSITION_NATIVE_ORIGIN_SHA256')).create_app()
    except Exception: raise RuntimeError('private disposition startup refused; preserve evidence') from None


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser(description='Read the independently reviewed native writer settings to derive the worker origin pin.')
    parser.add_argument('--native-config', required=True, type=Path)
    parser.add_argument('--sha256', required=True)
    args = parser.parse_args()
    with args.native_config.open('rb') as source:
        print(native_writer_origin(source.read(256 * 1024 + 1), args.sha256))
