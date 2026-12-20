"""Optional observation of a single owner Sandbox inference.

Only the operation's result write receives the counts. No additional keys,
request logs, request identifiers or changes to the result/receipt contract.
A missing write provides no evidence about a worker interrupted in flight.
"""
from copy import copy
from hmac import compare_digest

from lite_attest_state import GCSStateStore, StateUnavailable
from lite_native_inference import LiteNativeInference
from lite_service_operations import RasterInference
from lite_usage_ledger import digest

FIELD = 'lite-owner-calls'
MODELS = ('student_fp16.onnx', 'a_unet.onnx', 'unetpp.onnx')


class _Session:
    def __init__(self, inner):
        self.inner = inner
        self.calls = 0

    def get_inputs(self):
        return self.inner.get_inputs()

    def run(self, *args, **kwargs):
        self.calls += 1
        return self.inner.run(*args, **kwargs)


class _Meter:
    def __init__(self, native):
        # Keep the loaded ONNX sessions, but never share a counter across jobs.
        self.model = copy(native)
        self.model.sessions = {name: _Session(native.sessions[name]) for name in MODELS}
        self.calls = self.completed = 0

    def __call__(self, rgb):
        self.calls += 1
        result = self.model(rgb)
        self.completed += 1
        return result

    def metadata(self):
        counts = [self.calls, self.completed, *(self.model.sessions[n].calls for n in MODELS)]
        # Never break a result save to force a successful measurement. Preserve
        # unexpected counts as anomalous evidence, never coerce them to one.
        return {FIELD: 'v1:' + ','.join(str(min(n, 255)) for n in counts)}


def observe(operations, installation, subject, *, owner):
    """Called before claiming; caller also gates the current installation/session."""
    raster, store = operations.inference, operations.store
    if (owner.role != 'native' or owner.review_only or not owner.permits_installation(installation)
            or not compare_digest(owner.account_sha256, digest(subject))
            or not isinstance(store, GCSStateStore) or type(raster) is not RasterInference
            or type(raster.model) is not LiteNativeInference
            or raster.model.version != operations.model_version
            or set(raster.model.sessions) != set(MODELS)):
        raise StateUnavailable('owner execution observation unavailable')
    meter = _Meter(raster.model)

    def save(key, revision, value):
        return store.compare_exchange(key, revision, value, metadata=meter.metadata())

    return RasterInference(meter, raster.face_check), save
