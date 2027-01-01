package nativeissuer

import (
    "context"
    "crypto/ed25519"
    "crypto/sha256"
    "encoding/binary"
    "sync"
    "sync/atomic"
    "time"

    "winbot/nativeissuer/internal/jobguard"
)

// BrokerScope is fixed at trusted local enrollment. The session value in a
// request is a consistency check only. No path, command or callback is a
// request parameter. Use a distinct operation ID for each intended effect.
type BrokerScope struct {
    Caller [32]byte
    Kind PrincipalKind
    Operation [32]byte
    Session uint32
}

type BrokerStatus struct {
    State Snapshot
    Pending, Attempted, Stopped bool
    Denials, Starts uint64
}

// A Broker owns one exclusive history handle and one bounded workload.
// It is local to the authenticated host. It does not expose a network listener.
type Broker struct {
    mu sync.Mutex
    closeMu sync.Mutex
    rc *reservedController
    scope BrokerScope
    owner [32]byte
    logon string
    pending *GrantRequest
    attempted, stopped, closed bool
    denials, starts atomic.Uint64
}

func scopedMeasurement(d desktop, measured [32]byte) [32]byte {
    data:=binary.BigEndian.AppendUint32([]byte("broker/local/1\x00"),d.session)
    data=append(data,measured[:]...)
    return sha256.Sum256(append(data,d.logon...))
}

// OpenBroker is for protected startup. The supplied preparation function
// must measure pinned local inputs and return only a newly suspended worker.
func OpenBroker(ctx context.Context, history string, owner [32]byte, scope BrokerScope, workload [32]byte,
    prepare func()(*jobguard.Worker,[32]byte,error)) (*Broker,error) {
    if scope.Caller==[32]byte{} || scope.Caller==owner || workload==[32]byte{} ||
        (scope.Kind!=Agent && scope.Kind!=Automation) || prepare==nil {return nil,ErrDenied}
    d,err:=controllerDesktop()
    if err!=nil || d.session!=scope.Session {return nil,ErrDenied}
    r,err:=openReservedController(ctx,history,owner,scope.Operation,scopedMeasurement(d,workload),
        func()(*jobguard.Worker,[32]byte,error){
            current,e:=controllerDesktop()
            if e!=nil || current.session!=d.session || current.logon!=d.logon {return nil,[32]byte{},ErrDenied}
            w,actual,e:=prepare()
            return w,scopedMeasurement(current,actual),e
        })
    if err!=nil {return nil,err}
    return &Broker{rc:r,scope:scope,owner:owner,logon:d.logon},nil
}

// Challenge returns only the two signing messages. The request remains local.
// Only the exact enrolled action is recognized. Do not normalize aliases.
func (b *Broker) Challenge(action string, scope BrokerScope, ttl time.Duration) ([]byte,[]byte,error) {
    b.mu.Lock()
    defer b.mu.Unlock()
    refuse:=func()([]byte,[]byte,error){b.denials.Add(1);return nil,nil,ErrDenied}
    if b.rc==nil || b.stopped || b.attempted || action!="run-enrolled" || scope!=b.scope {return refuse()}
    d,err:=controllerDesktop()
    if err!=nil || d.session!=scope.Session || d.logon!=b.logon {b.rc.controller.StopNow();b.pending=nil;return refuse()}
    r,err:=b.rc.controller.Request(scope.Caller,scope.Kind,ttl)
    if err!=nil {return refuse()}
    b.pending=&r
    return r.OwnerMessage(),r.CallerMessage(),nil
}

// Dispatch authenticates before consuming the local intent. Do not hold the
// broker mutex across preparation. STOP must remain available during that call.
// Successful admission means the worker started. Verify its effect separately.
func (b *Broker) Dispatch(action string, scope BrokerScope, ownerProof, callerProof []byte) error {
    b.mu.Lock()
    r:=b.pending
    if b.rc==nil || b.stopped || b.attempted || action!="run-enrolled" || scope!=b.scope || r==nil {
        b.mu.Unlock();b.denials.Add(1);return ErrDenied
    }
    c:=b.rc.controller
    if !ed25519.Verify(b.owner[:],r.OwnerMessage(),ownerProof) ||
        !ed25519.Verify(scope.Caller[:],r.CallerMessage(),callerProof) {
        b.mu.Unlock();b.denials.Add(1);return ErrDenied
    }
    b.pending=nil
    b.attempted=true
    b.mu.Unlock()
    err:=c.Admit(*r,ownerProof,callerProof)
    if err!=nil {b.denials.Add(1);return err}
    b.starts.Add(1)
    return nil
}

// Stop is terminal for this enrollment. It cannot grant or resume control.
func (b *Broker) Stop() error {
    b.mu.Lock()
    b.stopped=true
    b.pending=nil
    r:=b.rc
    b.mu.Unlock()
    if r==nil {return ErrDenied}
    r.controller.StopNow()
    if s:=r.controller.Snapshot();s.Preparing || s.DrainUnknown {return ErrOutcomeUnknown}
    return nil
}

func (b *Broker) Status() BrokerStatus {
    b.mu.Lock()
    defer b.mu.Unlock()
    s:=BrokerStatus{Attempted:b.attempted,Stopped:b.stopped,Denials:b.denials.Load(),Starts:b.starts.Load()}
    if b.rc!=nil {
        s.State=b.rc.controller.Snapshot()
        s.Pending=b.pending!=nil && !b.stopped && !s.State.MonitorEnded &&
            b.pending.grant.epoch==s.State.Epoch && time.Now().Before(b.pending.grant.expires)
    }
    return s
}

// Close retains history custody when a callback has not drained. Retry Close
// after observing its terminal state. Never retry the operation on uncertainty.
func (b *Broker) Close() error {
    b.closeMu.Lock()
    defer b.closeMu.Unlock()
    if b.closed {return nil}
    if e:=b.Stop();e!=nil {return e}
    if e:=b.rc.close();e!=nil {return e}
    b.closed=true
    return nil
}
