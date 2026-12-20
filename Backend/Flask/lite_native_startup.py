"""Pinned native startup for a single subscription environment.

Configuration and mounted keys are fully checked before cloud clients exist.
Production uses only the named Cloud Run identity, GCS and fixed Apple endpoints;
test providers replace transports/trust roots, never account or quota decisions.
"""
import base64
from urllib.parse import quote
import google_crc32c
from google.auth.transport.requests import AuthorizedSession
from dataclasses import asdict
import hashlib
from pathlib import Path
import re
import time
from cryptography import x509
from cryptography.hazmat.primitives import serialization
from audit_chain_contract import loads_json_object_strict
from lite_native_backend import compose_native_backend, STORE_NAMES, overlaps
from lite_native_inference import LiteNativeInference
from lite_attest_assertion import AssertionPolicy
from lite_attest_enrollment import RegistrationService
from lite_attest_state import GCSStateStore, MAX_STATE, StateUnavailable, _decode
from lite_attest_budget import RequestBudget
from lite_bucket_policy import validate_bucket_policy
from lite_run_identity import verify_attached_identity
from lite_privacy_state import PrivacyState
from lite_apple_identity_provider import RefreshingAppleIdentityVerifier
from lite_apple_oauth import AppleClientSecret, AppleOAuthProvider
from lite_grant_key_custody import GoogleGrantKeyProvider
from lite_rotating_grant_keys import RotatingGrantKeyProvider, shared_settings
from lite_key_readiness import KeyReadinessClient
from lite_subscription_authority import ApplePolicy, AppleSubscriptionAuthority, apple_verifier
from lite_subscription_migration import StableSubscriptionLinks, scope
from lite_subscription_executor import SignedEvidence
from lite_subscription_runtime import SubscriptionRuntime
from lite_service_operations import ServiceAccounts
from lite_usage_ledger import UsageLedger, digest, _hex, _subject
from lite_usage_cutover import validate as validate_usage
from lite_usage_rollout import UsageRollout, validate_baselines
from lite_service_release import ServiceReleaseReader, _validate as validate_release

from lite_native_schema import (PEER_NAMES, ALL_STORES, exact, text, validate_commerce_scope,
                                validate_control_namespace, validate_native_prefix)
BUNDLE='com.woundai.lite'


def pinned_file(root, reference, maximum, *, mount=None):
    exact(reference,'file sha256');_hex(reference['sha256'])
    name=text(reference['file'],r'[A-Za-z0-9][A-Za-z0-9_.-]{0,127}')
    base = Path(root).resolve()
    if mount is not None:
        # Role names come from the schema. Each is a separate read-only volume.
        base = base / mount
        if not base.is_dir() or base.is_symlink() or base.resolve() != base:
            raise ValueError('separate secret mount required')
    p = base / name
    if p.is_symlink() or p.resolve() != p or not p.is_file() or p.stat().st_size > maximum:
        raise ValueError('bounded regular mounted file required')
    with p.open('rb') as source:
        raw = source.read(maximum + 1)
    if not 0<len(raw)<=maximum or hashlib.sha256(raw).hexdigest()!=reference['sha256']:
        raise ValueError('mounted file digest mismatch')
    return raw


def preflight(raw, *, expected_config, expected_source, expected_image, secrets, clock, iap_environment='Sandbox'):
    _hex(expected_config);_hex(expected_source,40);_hex(expected_image)
    if type(raw) is not bytes or not 1<=len(raw)<=256*1024 or hashlib.sha256(raw).hexdigest()!=expected_config:
        raise ValueError('pinned bounded native configuration required')
    c=loads_json_object_strict(raw.decode('utf-8'))
    exact(c,'schema enabled namespace deployment app apple budgets buckets stores controls secrets model'
          + (' key_preparation' if 'key_preparation' in c else '')
          + (' grant_keys' if 'grant_keys' in c else ''))
    production = c['schema'] == 'lite-native-startup/4'
    if c['schema'] not in ('lite-native-startup/1', 'lite-native-startup/2', 'lite-native-startup/3', 'lite-native-startup/4') or c['enabled'] is not True:
        raise ValueError('explicit native enablement required')
    if iap_environment != ('Production' if production else 'Sandbox'):
        raise ValueError('native schema differs from trusted subscription deployment')
    _subject(c['namespace'])
    d=exact(c['deployment'],'source image project project_number service_account keyring')
    if d['source']!=expected_source or d['image']!=expected_image:
        raise ValueError('reviewed source/image differ')
    text(d['project'],r'[a-z][a-z0-9-]{4,28}[a-z0-9]')
    text(d['project_number'],r'[1-9][0-9]{5,19}')
    text(d['service_account'],r'[a-z][a-z0-9-]{4,28}[a-z0-9]@'+re.escape(d['project'])+r'\.iam\.gserviceaccount\.com')
    text(d['keyring'],r'projects/'+re.escape(d['project'])+r'/locations/asia-east1/keyRings/[A-Za-z0-9_-]+')
    shared = c['schema'] in ('lite-native-startup/3', 'lite-native-startup/4')
    if shared != ('grant_keys' in c) or (shared and 'key_preparation' in c):
        raise ValueError('shared keys require separate shared-key mounts and no per-account preparation')
    if shared: shared_settings(c['grant_keys'], d['keyring'])
    if 'key_preparation' in c:
        prep=exact(c['key_preparation'],'origin')
        text(prep['origin'],r'https://[a-z0-9][a-z0-9-]+\.a\.run\.app')
    a=exact(c['app'],'bundle app_id team version attest_audience')
    if a['bundle']!=BUNDLE or type(a['app_id']) is not int or a['app_id']<=0:
        raise ValueError('explicit Lite app required')
    text(a['team'],r'[A-Z0-9]{10}');text(a['version'],r'[1-9][0-9]{0,9}')
    text(a['attest_audience'],r'[a-z0-9-]{1,64}')
    validate_commerce_scope(iap_environment, c['namespace'], a['attest_audience'])
    apple=exact(c['apple'],'environment product oauth_key_id api_key_id issuer_id roots')
    if apple['environment'] != iap_environment:
        raise ValueError('mounted Apple policy differs from trusted subscription deployment')
    policy=ApplePolicy(BUNDLE,a['app_id'],apple['product'],iap_environment);policy.validate()
    for k in ('oauth_key_id','api_key_id'):text(apple[k],r'[A-Z0-9]{10}')
    if apple['oauth_key_id'] == apple['api_key_id']:
        raise ValueError('separate Apple signing key IDs required')
    text(apple['issuer_id'],r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}')
    if type(apple['roots']) is not list or not 1<=len(apple['roots'])<=4:
        raise ValueError('bounded pinned Apple roots required')
    budget=exact(c['budgets'],'minute day')
    if (any(type(budget[k]) is not int for k in budget)
            or not 1<=budget['minute']<=budget['day']<=10000000):raise ValueError('bounded budgets required')
    if type(c['buckets']) is not dict or not 1<=len(c['buckets'])<=4:
        raise ValueError('explicit isolated native bucket inventory required')
    for bucket,meta in c['buckets'].items():
        text(bucket,r'[a-z0-9][a-z0-9-]{1,61}[a-z0-9]');exact(meta,'metageneration')
        text(meta['metageneration'],r'[1-9][0-9]*')
    if type(c['stores']) is not dict or set(c['stores'])!=set(ALL_STORES):
        raise ValueError('complete explicit native state locations required')
    locations=[]
    for role, loc in c['stores'].items():
        exact(loc,'bucket prefix')
        if loc['bucket'] not in c['buckets']:raise ValueError('unlisted bucket')
        validate_native_prefix(iap_environment, role, loc['prefix'])
        locations.append(('gcs',loc['bucket'],loc['prefix']))
    if set(x[1] for x in locations)!=set(c['buckets']):raise ValueError('unused bucket')
    if any(overlaps(x,y) for i,x in enumerate(locations) for y in locations[i+1:]):
        raise ValueError('state prefixes overlap')
    control=exact(c['controls'],'operator_keys observer_keys release usage baselines')
    keys=[]
    for field in ('operator_keys','observer_keys'):
        if type(control[field]) is not dict:raise ValueError('explicit public key maps required')
        keys.append({k:base64.b64decode(v,validate=True) for k,v in control[field].items()})
    evidence=SignedEvidence(*keys,clock=clock)
    release=validate_release(control['release']);usage=validate_usage(control['usage'])
    for namespace in (release['namespace'], usage['namespace']):
        validate_control_namespace(iap_environment, namespace)
    baselines=validate_baselines(control['baselines'],usage)
    active=digest(asdict(policy))
    if (release['source']!=expected_source or release['image']!=expected_image
            or release['scope']!=digest(scope(policy)) or release['active_policy']!=active
            or set(release['policies'])!={active} or release['usage_plan']!=digest(usage)
            or release['usage_namespace']!=usage['namespace'] or release['fence']!=usage['writer_fence_sha256']):
        raise ValueError('subscription/release/usage pins differ')
    secret_refs=exact(c['secrets'],'identity oauth api')
    separate_mounts = c['schema'] != 'lite-native-startup/1'
    blobs = {role: pinned_file(secrets, ref, 16384, mount=role if separate_mounts else None)
             for role, ref in secret_refs.items()}
    if len(blobs['identity']) != 32 or (not separate_mounts and len({v['file'] for v in secret_refs.values()}) != 3):
        raise ValueError('three explicit secret mounts and 32-byte identity key required')
    oauth_key=serialization.load_pem_private_key(blobs['oauth'],password=None)
    api_key=serialization.load_pem_private_key(blobs['api'],password=None)
    # Validate both key roles with the existing P-256 policy before any provider.
    secret=AppleClientSecret(team=a['team'],key_id=apple['oauth_key_id'],client_id=BUNDLE,private_key=oauth_key,clock=clock)
    AppleClientSecret(team=a['team'],key_id=apple['api_key_id'],client_id=BUNDLE,private_key=api_key,clock=clock)
    if oauth_key.public_key().public_numbers() == api_key.public_key().public_numbers():
        raise ValueError('separate Apple signing keys required')
    roots = []
    for index, ref in enumerate(apple['roots'], start=1):
        raw_root = pinned_file(secrets, ref, 32768, mount=f'root-{index}' if separate_mounts else None)
        roots.append(x509.load_pem_x509_certificate(raw_root).public_bytes(serialization.Encoding.DER))
    if len({hashlib.sha256(r).digest() for r in roots})!=len(roots):raise ValueError('duplicate Apple root')
    exact(c['model'],'preprocessing_sha256');_hex(c['model']['preprocessing_sha256'])
    return c,policy,evidence,secret,blobs,roots


class RuntimeRolloutProvider:
    """The web process has no operational writer-fence or activation capability."""
    def observe(self,manifest):raise StateUnavailable('external operational observer required')
    def freeze_legacy(self,manifest):raise StateUnavailable('operational executor unavailable in web runtime')
    enable_new=freeze_legacy
    disable_new=freeze_legacy


class RuntimeKMSSession:
    def __init__(self,session):self.session=session
    def request(self,method,url,**kw):
        if method!='GET' and not (method=='POST' and url.endswith((':encrypt',':decrypt'))):
            raise StateUnavailable('web runtime cannot destroy or provision keys')
        return self.session.request(method,url,**kw)


class _StateReadSession(AuthorizedSession):
    # requests prepares Response.next even with allow_redirects=False, which
    # can consume an unbounded redirect body before our stream check.
    def resolve_redirects(self, *args, **kwargs):
        return iter(())


class NativeStateStore(GCSStateStore):
    """Read current bytes and their CAS generation from one full GCS response.

    No cache or second read. The inherited conditional writer still uses the
    bucket client, and other services retain their own transport and budgets.
    """
    def __init__(self, bucket, *, prefix, session):
        super().__init__(bucket, prefix=prefix)
        name = text(bucket.name, r'[a-z0-9][a-z0-9-]{1,61}[a-z0-9]')
        self._endpoint = 'https://storage.googleapis.com/download/storage/v1/b/' + name + '/o/'
        self._reads = session

    @staticmethod
    def _body(response, limit):
        headers = response.headers
        if ('Content-Range' in headers or 'Location' in headers
                or headers.get('Content-Encoding', 'identity').lower() != 'identity'
                or headers.get('x-goog-stored-content-encoding', 'identity').lower() != 'identity'):
            raise ValueError()
        lengths = [headers[k] for k in ('Content-Length', 'x-goog-stored-content-length') if k in headers]
        if any(not re.fullmatch(r'0|[1-9][0-9]{0,4}', n) or int(n) > limit for n in lengths):
            raise ValueError()
        if 'Transfer-Encoding' in headers and (
                headers['Transfer-Encoding'].lower() != 'chunked' or 'Content-Length' in headers):
            raise ValueError()
        data = bytearray()
        for part in response.iter_content(chunk_size=4096):
            if type(part) is not bytes or len(data) + len(part) > limit:
                raise ValueError()
            data.extend(part)
        if any(len(data) != int(n) for n in lengths):
            raise ValueError()
        return bytes(data)

    def _verified_row(self, response):
        headers = response.headers
        generation = headers.get('x-goog-generation', '')
        if not re.fullmatch(r'[1-9][0-9]{0,18}', generation) or int(generation) >= 2**63:
            raise ValueError()
        hashes = (part.strip().partition('=') for part in headers.get('x-goog-hash', '').split(','))
        checks = [value for method, _, value in hashes if method == 'crc32c']
        if len(checks) != 1:
            raise ValueError()
        raw = self._body(response, MAX_STATE)
        if not raw or checks[0] != base64.b64encode(google_crc32c.value(raw).to_bytes(4, 'big')).decode('ascii'):
            raise ValueError()
        return int(generation), _decode(raw)

    def load(self, key_id):
        url = self._endpoint + quote(self._name(key_id), safe='')
        try:
            with self._reads.request('GET', url, params={'alt': 'media'},
                    headers={'Accept-Encoding': 'identity', 'Cache-Control': 'no-cache'},
                    timeout=10, stream=True, allow_redirects=False) as response:
                if response.status_code == 404:
                    if any(h in response.headers for h in (
                            'x-goog-generation', 'x-goog-metageneration', 'x-goog-hash',
                            'x-goog-stored-content-length', 'x-goog-stored-content-encoding')):
                        raise ValueError()
                    # A missing row is common on first login. Finish the small
                    # error response so the TLS connection can be reused.
                    self._body(response, 4096)
                    return None
                if response.status_code == 200:
                    return self._verified_row(response)
        except Exception:
            pass
        raise StateUnavailable('native security state read failed')


class CloudProviders:
    """Concrete transport creation; never scans local ADC or service key files."""
    def connect(self,c):
        from google.auth.compute_engine import Credentials
        from google.cloud.storage import Client
        d=c['deployment']
        self.credentials=Credentials(service_account_email=d['service_account'])
        self.client=Client(project=d['project'],credentials=self.credentials)
        self.kms=RuntimeKMSSession(AuthorizedSession(self.credentials))
        self.state_reads = _StateReadSession(self.credentials, max_refresh_attempts=0)
        self.state_reads.trust_env = False
    def bucket(self,name):return self.client.bucket(name)
    def identity_checked(self,c):
        verify_attached_identity(c['deployment'])
    def state(self, bucket, prefix):
        return NativeStateStore(bucket, prefix=prefix, session=self.state_reads)
    def apple(self,policy,roots,raw_key,c):
        from appstoreserverlibrary.api_client import AppStoreServerAPIClient
        from appstoreserverlibrary.models.Environment import Environment
        a=c['apple']
        return apple_verifier(policy,roots),AppStoreServerAPIClient(raw_key,a['api_key_id'],a['issuer_id'],BUNDLE,Environment(policy.environment))
    def identity(self,clock):return RefreshingAppleIdentityVerifier(audience=BUNDLE,clock=clock)
    def oauth(self,secret):return AppleOAuthProvider(client_id=BUNDLE,client_secret=secret)
    def readiness(self,c,scope):
        from google.auth.compute_engine import IDTokenCredentials
        from google.auth.transport.requests import Request,AuthorizedSession
        origin=c['key_preparation']['origin']
        credential=IDTokenCredentials(Request(),target_audience=origin,use_metadata_identity_endpoint=True)
        if credential.service_account_email!=c['deployment']['service_account']:
            raise ValueError('private service caller identity differs')
        return KeyReadinessClient(session=AuthorizedSession(credential),origin=origin,
            scope=scope,keyring=c['deployment']['keyring'])
    def model(self,package,expected):return LiteNativeInference(package=package,preprocessing_sha256=expected)


def build_native_runtime(raw, *, expected_config, expected_source, expected_image,
                         secrets, package, providers=None, clock=lambda:int(time.time()), iap_environment='Sandbox'):
    """No IAM, activation, migration, observer publication or cleanup on startup.

    Reading the pinned, already-activated policy is required. Missing policy is
    an operator task, never interpreted as approval to start a fresh deployment.
    """
    c,policy,evidence,secret,blobs,roots=preflight(raw,expected_config=expected_config,
        expected_source=expected_source,expected_image=expected_image,secrets=secrets,clock=clock,iap_environment=iap_environment)
    p=CloudProviders() if providers is None else providers
    model=p.model(package,c['model']['preprocessing_sha256'])
    p.identity_checked(c)
    p.connect(c)
    buckets={}
    for name,meta in c['buckets'].items():
        b=p.bucket(name);b.reload(timeout=10,retry=None)
        checked=validate_bucket_policy(b._properties,name=name,project_number=c['deployment']['project_number'],role='security',location='ASIA-EAST1')
        if checked['metageneration']!=meta['metageneration']:raise ValueError('bucket policy changed since review')
        buckets[name]=b
    stores={k:p.state(buckets[v['bucket']],v['prefix']) for k,v in c['stores'].items()}
    verifier,client=p.apple(policy,roots,blobs['api'],c)
    authority=AppleSubscriptionAuthority(policy=policy,verifier=verifier,client=client,proof_store=stores['apple_proofs'],clock=clock)
    links=StableSubscriptionLinks(store=stores['links'],audit_store=stores['links_audit'],authorities=(authority,),
        active_policy=digest(asdict(policy)),legacy_policies=(),authorize=lambda *_:False,writer_fence=lambda _:False,clock=clock)
    accounts=ServiceAccounts(stores['accounts'],subscription_links=links)
    control=c['controls'];reader=ServiceReleaseReader(store=stores['release'],audit_store=stores['release_audit'],manifest=control['release'])
    runtime=SubscriptionRuntime(links=links,registry=accounts,state_store=stores['subscription'],audit_store=stores['subscription_audit'],
        observation_store=stores['observer'],evidence=evidence,expected_source=expected_source,expected_image=expected_image,service_release=reader)
    ledger=UsageLedger(stores['quota'],namespace=control['usage']['namespace'],clock=clock)
    rollout=UsageRollout(store=stores['rollout'],audit_store=stores['rollout_audit'],control_store=stores['cutover'],
        ledger=ledger,provider=RuntimeRolloutProvider(),manifest=control['usage'],baselines=control['baselines'],service_release=reader)
    ledger.cutover=rollout.policy()
    a=c['app'];security=RegistrationService(stores['security'],policy=AssertionPolicy(a['team']+'.'+BUNDLE,
        frozenset({2,4}),frozenset({a['version']})),audience=a['attest_audience'],environment='production',clock=clock)
    budget=RequestBudget(stores['budget'],minute_limit=c['budgets']['minute'],day_limit=c['budgets']['day'],clock=clock)
    account_scope=digest(dict(namespace=c['namespace'],issuer='https://appleid.apple.com',audience=BUNDLE,
        identity_key_sha256=hashlib.sha256(blobs['identity']).hexdigest()))
    readiness=p.readiness(c,account_scope) if 'key_preparation' in c else None
    shared = c['schema'] in ('lite-native-startup/3', 'lite-native-startup/4')
    provider = (RotatingGrantKeyProvider(session=p.kms,keyring=c['deployment']['keyring'],
        **shared_settings(c['grant_keys'],c['deployment']['keyring'])) if shared else
        GoogleGrantKeyProvider(session=p.kms,keyring=c['deployment']['keyring']))
    return compose_native_backend(enabled=True,runtime=runtime,rollout=rollout,security=security,budget=budget,
        privacy=PrivacyState(stores['privacy']),verifier=p.identity(clock),oauth=p.oauth(secret),
        key_provider=provider,
        stores={k:stores[k] for k in STORE_NAMES},namespace=c['namespace'],identity_key=blobs['identity'],
        inference=model.raster,model_version=model.version,key_readiness=readiness,shared_keys=shared,
        iap_environment=iap_environment)


def application(environment=None):
    """Gunicorn factory: missing deployment pins refuse startup; no auto-defaults."""
    import os
    env=os.environ if environment is None else environment
    def mounted(name, maximum):
        path = Path(env.get(name, ''))
        if not path.is_absolute() or path.is_symlink() or not path.is_file():
            raise ValueError('bounded mounted configuration required')
        with path.open('rb') as handle:
            data = handle.read(maximum + 1)
        if not 0 < len(data) <= maximum:
            raise ValueError('bounded mounted configuration required')
        return data

    if not env.get('LITE_NATIVE_CONFIG'):
        raise ValueError('explicit native deployment configuration required')
    raw = mounted('LITE_NATIVE_CONFIG', 256*1024)
    iap_environment = env.get('LITE_NATIVE_IAP_ENVIRONMENT', 'Sandbox')
    if iap_environment not in ('Sandbox', 'Production'):
        raise ValueError('explicit subscription environment required')
    if iap_environment == 'Production' and env.get('LITE_INTERNAL_OWNER_MODE') is not None:
        raise ValueError('the production profile requires the general service entry')
    observation = env.get('LITE_INTERNAL_OBSERVE_INFERENCE', '0')
    if observation not in ('0', '1') or (observation == '1' and (
            env.get('LITE_INTERNAL_OWNER_MODE') != 'owner-only' or iap_environment != 'Sandbox')):
        raise ValueError('execution counts require the internal owner Sandbox')
    if env.get('LITE_INTERNAL_OWNER_MODE') == 'owner-enrollment':
        from lite_owner_enrollment import build
        business_settings = ('LITE_NATIVE_SECRET_DIR', 'LITE_INTERNAL_ACCOUNT_SHA256',
                             'LITE_INTERNAL_INSTALLATION_SHA256', 'LITE_INTERNAL_REVIEW_UNTIL',
                             'LITE_RESEARCH_LINK_FILE', 'LITE_RESEARCH_LINK_SHA256')
        if any(key in env for key in business_settings) or env.get('LITE_RESEARCH_CAPTURE_ENABLED', '0') != '0':
            raise ValueError('enrollment requires a separate revision')
        return build(raw, mounted('LITE_OWNER_ENROLLMENT_PLAN', 4096),
                     plan_sha=env['LITE_OWNER_ENROLLMENT_PLAN_SHA256'], config_sha=env['LITE_NATIVE_CONFIG_SHA256'],
                     source=env['LITE_NATIVE_SOURCE'], image=env['LITE_NATIVE_IMAGE_SHA256'])
    if any(key in env for key in ('LITE_OWNER_ENROLLMENT_PLAN','LITE_OWNER_ENROLLMENT_PLAN_SHA256')):
        raise ValueError('explicit owner enrollment mode required')
    required=('LITE_NATIVE_CONFIG_SHA256','LITE_NATIVE_SOURCE','LITE_NATIVE_IMAGE_SHA256','LITE_NATIVE_SECRET_DIR')
    if any(type(env.get(k)) is not str or not env[k] for k in required):
        raise ValueError('explicit native deployment configuration required')
    try:
        from lite_attest_http import InternalOwner
        from lite_research_issuer import settings as issuer_settings
        internal_owner=InternalOwner.configured(env,'native')
        link_signer=issuer_settings(env,'native')
        research_source = env.get('LITE_RESEARCH_CAPTURE_ENABLED', '0')
        if research_source not in ('0', '1'): raise ValueError('invalid research capture setting')
        backend = build_native_runtime(raw,expected_config=env['LITE_NATIVE_CONFIG_SHA256'],
            expected_source=env['LITE_NATIVE_SOURCE'],expected_image=env['LITE_NATIVE_IMAGE_SHA256'],
            secrets=env['LITE_NATIVE_SECRET_DIR'],package=Path(__file__).parent,
            iap_environment=iap_environment)
        if observation == '1':
            from functools import partial
            from lite_owner_inference import observe
            if internal_owner is None or internal_owner.review_only:
                raise ValueError('owner binding required')
            backend.operations.observe_inference = partial(observe, owner=internal_owner)
        return backend.create_app(link_signer=link_signer, research_source_enabled=research_source=='1',
                                  internal_owner=internal_owner)
    except Exception:
        # Never emit provider response bodies, mounted key bytes or account rows.
        raise RuntimeError('native candidate startup failed; preserve configuration and audit') from None
