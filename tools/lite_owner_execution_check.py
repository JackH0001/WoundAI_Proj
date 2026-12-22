"""Offline owner-only readback. No HTTP client, listing or credential handling.

Caller supplies the authenticated deployment, exact operation identity and a
validated (generation, work) from the original success observation. Verify the
daily ledger, settlement, account and phone evidence separately. Never infer
an execution count from the route, balance or number of HTTP responses.
"""
import base64
import google_crc32c
from lite_attest_state import _encode, StateUnavailable
from lite_result_contract import validate_result
from lite_owner_inference import FIELD
from lite_usage_ledger import digest
from model_preprocessing import STUDENT_OUTPUT_CONTRACT


def _require(value):
    if not value:
        raise ValueError('owner execution evidence unavailable')


def read_counts(properties, *, bucket, object_name, verified_work):
    """Validate one GCS metadata projection against an independently saved row.

    Only an initial metadata version is eligible. The body alone, an old image
    without measurement or an interrupted save cannot provide a count.
    """
    try:
        generation, work = verified_work
        _require(type(generation) is int and generation > 0)
        _require(type(bucket) is str and bucket and type(object_name) is str and object_name)
        _require(type(properties) is dict and properties['bucket'] == bucket
                 and properties['name'] == object_name and properties['generation'] == str(generation)
                 and properties['metageneration'] == '1')
        raw = _encode(work)
        crc = base64.b64encode(google_crc32c.value(raw).to_bytes(4, 'big')).decode('ascii')
        _require(properties['crc32c'] == crc and properties['size'] == str(len(raw)))
        metadata = properties.get('metadata', {})
        _require(type(metadata) is dict)
        if FIELD not in metadata:
            return None
        result = validate_result(work['result'])
        _require(type(work['v']) is int and work['v'] == 1 and type(result) is dict
                 and result.get('student_output_contract') == STUDENT_OUTPUT_CONTRACT
                 and result.get('wound_polygons') and work['result_sha256'] == digest(result))
        counts = metadata[FIELD]
        _require(counts in ('v1:1,1,1,0,0', 'v1:1,1,1,1,1'))
        auxiliary = int(counts == 'v1:1,1,1,1,1')
        # An evaluated ensemble can be discarded in favour of the student.
        _require((result['route'] == 'student' and auxiliary == int(result['confidence'] < 0.01)) or
                 (result['route'] == 'cloud_escalated(AU)' and auxiliary == 1))
        return dict(executions=1, completed=1, student=1, a_unet=auxiliary, unetpp=auxiliary)
    except (StateUnavailable, AttributeError, KeyError, TypeError, IndexError, OverflowError, ValueError):
        raise ValueError('owner execution evidence unavailable') from None
