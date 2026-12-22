"""Opt-in service-only HTTP coordinator dependencies; no startup activation.

Dedicated stores and a verified installation->service account registry are
injected by trusted startup. No research store, credential discovery, public
registration, migration/reset, cloud client, or cleanup is provided here.
"""
import hashlib
import io
import json
import math
import re
import secrets
import threading
import time
from lite_usage_ledger import UsageLedger, UsageConflict, Ticket, free_grant, digest, _subject, _hex
from lite_subscription_authority import ServiceBinding
from lite_attest_state import StateUnavailable, CAS_ATTEMPTS, _encode

MAX_IMAGE=8*1024*1024
RESULT_TTL=86400


class OperationExpired(UsageConflict): pass
class OperationUnknown(UsageConflict): pass
class ImageRejected(UsageConflict): pass
class ResultTooComplex(UsageConflict): pass


def complexity_marker(v):
    """Small durable evidence for a known post-claim failure; contains no geometry."""
    return dict(failure='lite_result_too_complex', operation=v['operation'],
                request_digest=v['digest'], worker=v['worker'])


def saved_outcome(v):
    if v['result'] == complexity_marker(v): return 'failed'
    return 'succeeded' if v['result']['wound_polygons'] else 'empty'


def validate_retained_receipt(v,now):
    """v2 stores a terminal identity/receipt, never a still-readable payload.

    No implicit migration. Only the separately invoked retention executor writes
    this shape after expiry and verified ledger settlement/cancellation.
    """
    t=v['retention']
    if (v['result'] is not None or type(t) is not dict
            or set(t)!={'plan_sha256','compacted_at','receipt'}
            or type(t['compacted_at']) is not int or not v['expires']<=t['compacted_at']<=now):
        raise ValueError('invalid retention terminal')
    _hex(t['plan_sha256']);r=t['receipt']
    if (type(r) is not dict or set(r)!={'day','operation','request_digest','outcome','result_sha256','grant_sha256','admitted_limit'}
            or type(r['day']) is not int or r['day']!=v['day'] or r['operation']!=v['operation']
            or r['request_digest']!=v['digest'] or r['outcome'] not in ('succeeded','empty','cancelled','failed')
            or type(r['admitted_limit']) is not int or r['admitted_limit'] not in (2,10)):
        raise ValueError('invalid terminal receipt')
    _hex(r['result_sha256']);_hex(r['grant_sha256'])
    if r['outcome']=='cancelled':
        if v['result_sha256'] is not None:raise ValueError('cancelled operation has inference result')
    elif _hex(v['result_sha256'])!=r['result_sha256']:
        raise ValueError('result hash differs from terminal receipt')
    if r['outcome']=='failed' and r['result_sha256']!=digest(complexity_marker(v)):
        raise ValueError('unverified failure receipt')


class ServiceAccounts:
    """Create-only trusted provisioning, never exposed as a user API.

    Only independently verified registration/restore may supply this mapping.
    An App Attest installation is authenticated, but alone is not a human account.
    Optional subscription links apply across verified installations of the SAME
    service account. Human login, recovery and unlinking still require rollout.
    """
    def __init__(self,store,authority=None,subscription_links=None,admission_guard=None,bootstrap=None):
        if subscription_links is not None:
            if authority is not None and authority is not subscription_links.authority:
                raise ValueError('subscription binding and quota must use the same authority')
            authority=subscription_links.authority
        self.store,self.authority,self.subscription_links=store,authority,subscription_links
        if admission_guard is not None and not callable(admission_guard):
            raise ValueError('trusted admission guard required')
        self.admission_guard=admission_guard
        if bootstrap is not None and not callable(bootstrap):raise ValueError('trusted bootstrap required')
        self.bootstrap=bootstrap
        self.lifecycle=None

    def attach_lifecycle(self,lifecycle):
        """Trusted startup composition; missing component fails closed thereafter."""
        from lite_account_lifecycle import AccountLifecycle
        if not isinstance(lifecycle,AccountLifecycle):raise ValueError('trusted account lifecycle required')
        k=hashlib.sha256(b'lite/service-accounts/lifecycle/1').digest()
        expected=dict(v=1,binding=lifecycle.binding)
        if lifecycle.service_catalog: expected.update(v=2,service_catalog='linked-operations/1')
        # Reuse a verified binding on restart. Only a missing binding needs a
        # create-only write. A concurrent creator must pass the same readback.
        AccountLifecycle.immutable(self.store, k, expected)
        self.lifecycle=lifecycle

    def require_active(self,account):
        if self.lifecycle is None:
            if self.store.load(hashlib.sha256(b'lite/service-accounts/lifecycle/1').digest()) is not None:
                raise StateUnavailable('service account lifecycle required')
            return
        subject=account['subject']
        if not subject.startswith('apple-'):raise StateUnavailable('verified Apple lifecycle account required')
        self.lifecycle.require_active(subject[6:])

    @staticmethod
    def key(installation):return hashlib.sha256(('lite/service-account/1\0'+_subject(installation)).encode()).digest()

    def provision(self,installation,subject,token,original_transaction,proof_sha256):
        _subject(subject);_hex(proof_sha256)
        ServiceBinding(subject,token,original_transaction if original_transaction is not None else '0').validate()
        value=dict(v=1,installation_hash=digest(installation),subject=subject,token=token,
                   original_transaction=original_transaction,proof=proof_sha256)
        self.require_active(value)
        self.store.compare_exchange(self.key(installation),0,value)
        readback=self.store.load(self.key(installation))
        if readback is None:raise StateUnavailable('account provisioning unconfirmed')
        if readback[1]!=value:
            raise UsageConflict('service account cannot be silently replaced')
        if self.bootstrap is not None:self.bootstrap(installation)
        self.require_active(value)

    def registration(self,installation,*,required=True):
        """Immutable trusted installation mapping, without a subscription overlay."""
        row=self.store.load(self.key(installation))
        if row is None:
            if required:raise StateUnavailable('verified service account not provisioned')
            return None
        v=row[1]
        try:
            if (type(v) is not dict or set(v)!={'v','installation_hash','subject','token','original_transaction','proof'}
                    or type(v['v']) is not int or v['v']!=1 or v['installation_hash']!=digest(installation)):
                raise ValueError()
            _hex(v['proof']);_subject(v['subject'])
            original=v['original_transaction']
            if original is not None and (type(original) is not str or not original):raise ValueError()
            ServiceBinding(v['subject'],v['token'],original if original is not None else '0').validate()
        except (KeyError,ValueError,TypeError) as e:raise StateUnavailable('invalid service account') from e
        return v.copy()

    def resolve(self,installation):
        account=self.registration(installation)
        self.require_active(account)
        if self.subscription_links is not None:
            original=self.subscription_links.lookup(account['subject'],account['token'])
            if original is not None:
                if account['original_transaction'] not in (None,original):
                    raise UsageConflict('legacy paid binding differs; explicit reconciliation required')
                account['original_transaction']=original
        return account

    def grant(self,account,now):
        self.require_active(account)
        if self.admission_guard is not None and self.admission_guard(account) is not True:
            raise StateUnavailable('subscription cutover admission paused or unconfirmed')
        if account['original_transaction'] is None:return free_grant(account['subject'],now)
        if self.authority is None:raise StateUnavailable('paid verification unavailable')
        return self.authority.grant(ServiceBinding(account['subject'],account['token'],account['original_transaction']))


from lite_result_contract import RasterResultTooComplex, validate_result


class RasterInference:
    """Same RGB model and contour extraction as Lite, no storage or rate appends."""
    def __init__(self,model,face_check):
        if not callable(model) or not callable(face_check):raise ValueError('model and privacy check required')
        self.model,self.face_check=model,face_check

    def decode(self,raw):
        from PIL import Image
        import cv2,numpy as np
        if type(raw) is not bytes or not 1<=len(raw)<=MAX_IMAGE:raise ImageRejected('bounded JPEG required')
        try:
            with Image.open(io.BytesIO(raw)) as im:
                if (im.format!='JPEG' or min(im.size)<1 or max(im.size)>8192 or im.width*im.height>16000000
                        or im.getexif().get(274,1)!=1):raise ValueError()
                im.verify()
            bgr=cv2.imdecode(np.frombuffer(raw,np.uint8),cv2.IMREAD_COLOR)
            if bgr is None:raise ValueError()
        except Exception as e:raise ImageRejected('invalid or unnormalized image') from e
        found,_=self.face_check(bgr)
        if found is True:raise ImageRejected('face_detected')
        if found is not False:raise StateUnavailable('privacy check unavailable')
        return cv2.cvtColor(bgr,cv2.COLOR_BGR2RGB)

    def infer(self,rgb):
        import numpy as np
        from lite_raster_tools import _polygons_from_mask
        output=self.model(rgb);mask,info=output if isinstance(output,tuple) else (output,{})
        h,w=rgb.shape[:2]
        if mask is None:polys=[];confidence=0.
        else:
            a=np.asarray(mask)
            if a.shape!=(h,w) or not np.isfinite(a).all() or not np.isin(a,[0,1]).all():
                raise StateUnavailable('model mask contract')
            polys=_polygons_from_mask(a);confidence=float(a.mean()) if polys else 0.
        result = dict(image_w=w, image_h=h, wound_polygons=polys, confidence=confidence,
                      route=info.get('route') or 'student')
        if info.get('student_output_contract') is not None:
            result['student_output_contract'] = info['student_output_contract']
        return validate_result(result, fresh_raster=True)


class ServiceOperations:
    def __init__(self,*,ledger,accounts,store,inference,model_version,clock=time.time,recovery_store=None):
        if not isinstance(ledger,UsageLedger) or not isinstance(accounts,ServiceAccounts) or not isinstance(inference,RasterInference):
            raise ValueError('trusted service components required')
        _hex(model_version)
        self.ledger,self.accounts,self.store,self.inference,self.model_version,self.clock=ledger,accounts,store,inference,model_version,clock
        # The native worker has two HTTP threads. Leave one available for status
        # and account requests while the other decodes an image or runs the model.
        self._model_slot = threading.Lock()
        # Bound only by the internal owner Sandbox startup, never an HTTP flag.
        self.observe_inference = None
        self.recovery=None
        if recovery_store is not None:
            from lite_service_recovery import ServiceRecovery
            self.recovery=ServiceRecovery(self,recovery_store)

    def now(self):
        n=self.clock()
        if type(n) not in (int,float) or not math.isfinite(n) or not 0<=n<2**53:raise StateUnavailable('invalid clock')
        return int(n)

    @staticmethod
    def key(subject,operation):
        return hashlib.sha256(('lite/service-op/1\0'+_subject(subject)+'\0'+_hex(operation,32)).encode()).digest()

    def admit_operation(self,subject,operation):
        """Catalog slot wins the SAME account CAS as closure, before any result write."""
        self.accounts.require_active(dict(subject=subject))
        life=self.accounts.lifecycle
        if life is not None and life.service_catalog:
            life.services.reserve(subject[6:],operation)

    def load(self,subject,operation):
        row=self.store.load(self.key(subject,operation))
        if row is None:return None
        revision,v=row
        if type(v) is dict and type(v.get('v')) is int and v['v']==3:
            from lite_service_disposition import validate_seal
            validate_seal(v,subject,operation)
            return row
        try:
            fields={'v','subject_hash','operation','day','created','expires','image_sha256','model','digest','worker','result','result_sha256'}
            if (type(v) is not dict or type(v.get('v')) is not int or v['v'] not in (1,2)
                    or set(v)!=(fields if v['v']==1 else fields|{'retention'})
                    or v['subject_hash']!=digest(subject) or v['operation']!=operation
                    or any(type(v[k]) is not int or v[k]<0 for k in ('day','created','expires'))
                    or v['day']!=v['created']//86400 or v['expires']!=v['created']+RESULT_TTL
                    or v['created']>self.now()):raise ValueError()
            _hex(v['image_sha256']);_hex(v['model']);_hex(v['digest']);_hex(v['worker'],32)
            if v['digest']!=digest(['service-only/v1',v['image_sha256'],v['model']]):raise ValueError()
            if v['v']==2:
                validate_retained_receipt(v,self.now())
            elif v['result'] is None:
                if v['result_sha256'] is not None:raise ValueError()
            elif v['result']==complexity_marker(v):
                if digest(v['result'])!=_hex(v['result_sha256']):raise ValueError()
            elif digest(validate_result(v['result']))!=_hex(v['result_sha256']):raise ValueError()
            _encode(v)
        except (ValueError,TypeError,KeyError) as e:raise StateUnavailable('operation state invalid; never reset') from e
        return revision,v

    @staticmethod
    def ticket(subject,v):return Ticket(subject,v['day'],v['operation'],v['digest'])

    def _require(self,subject,operation):
        row=self.load(subject,operation)
        if row is None:raise OperationUnknown('unknown operation')
        if row[1]['v'] in (2,3) or self.now()>=row[1]['expires']:raise OperationExpired('result read window expired; do not silently rerun')
        life=self.accounts.lifecycle
        if life is not None and life.service_catalog:
            if not subject.startswith('apple-') or life.services.member(subject[6:],operation) is None:
                raise StateUnavailable('existing service operation lacks verified catalog membership')
        return row

    def current_balance(self, installation, expected_account):
        _hex(expected_account)
        account = self.accounts.resolve(installation)
        subject = account['subject']
        if digest(subject) != expected_account:
            raise UsageConflict('service account differs')
        grant = self.accounts.grant(account, self.now())
        balance = self.ledger.current_balance(subject, grant)
        self.accounts.require_active(account)
        return balance

    def wound_roster(self, installation, expected_account, action, wound=None, version=None):
        """An account owns up to five opaque active IDs. Photos and locations stay local."""
        account = self.accounts.resolve(installation)
        subject = account['subject']
        if digest(subject) != _hex(expected_account) or action not in ('status','open','finish'):
            raise UsageConflict('wrong account or wound action')
        life = self.accounts.lifecycle
        if life is None or not life.service_catalog or not subject.startswith('apple-'):
            raise StateUnavailable('verified account lifecycle required')
        if action != 'status':
            _hex(wound,32)
            if type(version) is not int or not 0 <= version < 2**53: raise UsageConflict('invalid roster revision')
        grant = self.accounts.grant(account,self.now())
        grant.validate(subject,self.now())
        limit = 5 if grant.limit == 10 else 1
        person = subject[6:]
        from lite_attest_state import CAS_ATTEMPTS
        for _ in range(CAS_ATTEMPTS):
            rev, root = life.require_active(person)
            roster = root.get('wounds', {'revision':0,'active':[]})
            active = roster['active']
            snapshot = dict(schema='lite.wounds/1',account_sha256=expected_account,
                            revision=roster['revision'],active=active,limit=limit)
            if action == 'status':
                return snapshot
            if (wound in active) == (action == 'open'):
                if action == 'open' and wound not in active[:limit]:
                    return dict(snapshot,decision='limit')
                return dict(snapshot,decision='confirmed')
            if version != roster['revision']:
                return dict(snapshot,decision='changed')
            if action == 'open' and len(active) >= limit:
                return dict(snapshot,decision='limit')
            updated = active+[wound] if action == 'open' else [w for w in active if w != wound]
            grant.validate(subject,self.now())
            next_roster = dict(revision=version+1,active=updated)
            try:
                won = life.store.compare_exchange(life._key(person),rev,dict(root,wounds=next_roster))
            except StateUnavailable:
                won = False
            if not won: continue
            # Re-read before reporting success, including a concurrent close.
            _, latest = life.require_active(person)
            observed = latest['wounds']
            return dict(snapshot,revision=observed['revision'],active=observed['active'],
                        decision='confirmed' if (wound in observed['active']) == (action=='open') else 'changed')
        raise StateUnavailable('wound roster write unconfirmed')

    def prepare(self,installation,operation,image_sha256):
        _hex(image_sha256);account=self.accounts.resolve(installation);subject=account['subject']
        grant=None
        row=self.load(subject,operation)
        if row is None:
            now=self.now();grant=self.accounts.grant(account,now)
            quota=self.ledger.snapshot(subject,now//86400,grant)
            self.ledger.require_available(quota['used'], quota['pending'], quota['attempts'], grant.limit, now)
            self.admit_operation(subject,operation)
            value=dict(v=1,subject_hash=digest(subject),operation=operation,day=now//86400,created=now,
                expires=now+RESULT_TTL,image_sha256=image_sha256,model=self.model_version,
                digest=digest(['service-only/v1',image_sha256,self.model_version]),worker=secrets.token_hex(16),
                result=None,result_sha256=None)
            self.store.compare_exchange(self.key(subject,operation),0,value)
        _,v=self._require(subject,operation)
        if v['image_sha256']!=image_sha256:raise UsageConflict('operation input changed')
        # Recovery can durably create the operation before its new-day ledger.
        # Initialization still requires the verified account and pinned cutover;
        # existing/corrupt/legacy rows cannot be reset by this retry.
        if v['day']==self.now()//86400:self.ledger._ensure_current_day(subject,v['day'])
        ticket=self.ticket(subject,v)
        try:self.ledger.receipt(ticket)
        except UsageConflict:
            if v['result'] is not None:raise StateUnavailable('saved outcome without its reservation')
            if self.recovery is not None and v['day'] < self.now()//86400:
                return self.status(installation,operation)
            # Reuse only this request's still-valid verified snapshot. A slow
            # preflight must refresh it; a retry must never reuse a stored grant.
            if grant is not None:
                try:grant.validate(subject,self.now())
                except UsageConflict:grant=None
            if grant is None:grant=self.accounts.grant(account,self.now())
            self.ledger.reserve(subject,v['day'],operation,v['digest'],grant)
        return self.status(installation,operation)

    def status(self,installation,operation):
        account=self.accounts.resolve(installation);subject=account['subject'];_,v=self._require(subject,operation)
        ticket=self.ticket(subject,v)
        try:receipt=self.ledger.active_receipt(ticket)
        except UsageConflict:
            if v['result'] is not None:raise StateUnavailable('saved outcome without its reservation')
            if self.recovery is not None and v['day'] < self.now()//86400:
                return self.recovery.offer(subject,v)
            return dict(state='awaiting_reservation',operation=operation,day=v['day'],retry_action='prepare',research_stored=False)
        if v['result'] is None and receipt['outcome'] in ('succeeded','empty','failed'):
            # The worker writes its result before settling the separate usage
            # ledger. Settlement can land between our two reads.
            _,latest=self._require(subject,operation)
            if latest['result'] is None or self.ticket(subject,latest)!=ticket or latest['worker']!=v['worker']:
                raise StateUnavailable('result receipt mismatch')
            v=latest
        if v['result'] is not None:
            outcome=saved_outcome(v)
            receipt=self.ledger.settle(ticket,v['worker'],outcome,v['result_sha256'])
            if outcome=='failed':
                self.accounts.require_active(account)
                raise ResultTooComplex('confirmed result exceeds transport limits')
        state={'reserved':'ready','running':'pending','succeeded':'completed','empty':'completed','cancelled':'cancelled'}[receipt['outcome']]
        reply = dict(state=state,operation=operation,day=v['day'],receipt=receipt,result=v['result'],
                    result_json=None if v['result'] is None else json.dumps(v['result'],sort_keys=True,separators=(',', ':'),allow_nan=False),
                    retry_action='run' if state=='ready' else 'status' if state=='pending' else 'none',
                    research_stored=False,service_result_stored=v['result'] is not None,result_expires=v['expires'])
        if state == 'cancelled':
            reply['cancel_reason'] = ('reservation_expired' if self.ledger.expired_reservation_proof(ticket)
                else 'preflight_rejected' if receipt['result_sha256']==digest(['preflight_rejected',v['image_sha256']])
                else 'cancelled_unknown')
        self.accounts.require_active(account)
        return reply

    def run(self,installation,operation,raw):
        account=self.accounts.resolve(installation);subject=account['subject'];_,v=self._require(subject,operation)
        if type(raw) is not bytes or hashlib.sha256(raw).hexdigest()!=v['image_sha256']:raise UsageConflict('image hash mismatch')
        ticket=self.ticket(subject,v)
        if v['result'] is not None:return self.status(installation,operation)
        try:receipt=self.ledger.active_receipt(ticket)
        except UsageConflict:
            if self.recovery is not None and v['day'] < self.now()//86400:
                return self.status(installation,operation)
            raise
        if receipt['outcome']!='reserved':return self.status(installation,operation)
        if v['model']!=self.model_version:raise UsageConflict('prepared model changed; explicit reconciliation required')
        if not self._model_slot.acquire(blocking=False):
            # A simultaneous copy of this very request may have claimed or
            # completed the ticket since we read it. Return its current state.
            return self.status(installation,operation)
        try:
            try:rgb=self.inference.decode(raw)
            except ImageRejected:
                self.ledger.cancel_unstarted(ticket,digest(['preflight_rejected',v['image_sha256']]))
                raise
            inference, save = self.inference, self.store.compare_exchange
            if self.observe_inference is not None:
                inference, save = self.observe_inference(self, installation, subject)
            if not self.ledger.claim(ticket,v['worker']):return self.status(installation,operation)
            # Unknown execution after a claim stays pending. A validated
            # result over the wire limit follows the same durable write-before-
            # settlement path as a mask, without retaining any partial outline.
            self.accounts.require_active(account)
            try:result=inference.infer(rgb)
            except RasterResultTooComplex:result=complexity_marker(v)
        finally:
            self._model_slot.release()
        result_hash=digest(result)
        self.accounts.require_active(account)
        for _ in range(CAS_ATTEMPTS):
            revision,current=self._require(subject,operation)
            if current['result'] is not None:
                if current['result_sha256']!=result_hash:raise StateUnavailable('result conflict')
                break
            current['result']=result;current['result_sha256']=result_hash
            if save(self.key(subject,operation),revision,current):break
        else:raise StateUnavailable('result commit contention')
        return self.status(installation,operation)
