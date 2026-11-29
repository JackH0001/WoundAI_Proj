"""Shared configuration vocabulary; imports no HTTP app, models or credentials."""
import re

STORE_NAMES = tuple(name for lane in ('events', 'lifecycle', 'keys', 'grants',
    'identity', 'purchases', 'deletion', 'results', 'progress') for name in (lane, lane+'_audit')) + (
    'operations', 'recovery')
PEER_NAMES = ('security','budget','privacy','accounts','links','links_audit',
    'subscription','subscription_audit','observer','release','release_audit',
    'quota','rollout','rollout_audit','cutover','apple_proofs')
ALL_STORES = PEER_NAMES + STORE_NAMES
PRODUCTION_NAMESPACE = 'native-production'
PRODUCTION_AUDIENCE = 'woundlite-native-production-v1'


def validate_commerce_scope(environment, namespace, attest_audience):
    if environment == 'Production':
        if namespace != PRODUCTION_NAMESPACE or attest_audience != PRODUCTION_AUDIENCE:
            raise ValueError('dedicated production account namespace and assertion audience required')
    elif environment != 'Sandbox' or namespace == PRODUCTION_NAMESPACE or attest_audience == PRODUCTION_AUDIENCE:
        raise ValueError('invalid Sandbox account namespace or assertion audience')


def validate_native_prefix(environment, role, prefix):
    if environment == 'Production':
        if role not in ALL_STORES or prefix != f'lite-native-production/{PRODUCTION_NAMESPACE}/{role}':
            raise ValueError('production storage lane differs from its reviewed role')
    elif environment == 'Sandbox':
        text(prefix, r'lite-native/[a-z0-9_-]{1,64}/[a-z0-9_-]{1,64}')
    else:
        raise ValueError('unknown subscription environment')


def validate_control_namespace(environment, namespace):
    if environment not in ('Sandbox', 'Production') or (namespace == PRODUCTION_NAMESPACE) != (environment == 'Production'):
        raise ValueError('release and usage namespaces must match the subscription deployment')


def exact(value, fields):
    if type(value) is not dict or set(value) != set(fields.split()):
        raise ValueError('native configuration fields differ')
    return value


def text(value, pattern):
    if type(value) is not str or re.fullmatch(pattern, value) is None:
        raise ValueError('native configuration value invalid')
    return value
