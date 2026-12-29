package nativeissuer

import (
    "crypto/ed25519"
    "crypto/rand"
    "encoding/binary"
    "time"
    "sync"
)

// This is an unattended, single-workload policy. Only the trusted host
// supplies the owner key and workload identity. A remote request cannot
// replace either value. There is deliberately no command or path field.
type workloadPolicy struct {
    owner [32]byte
    workload [32]byte
}

type intent struct {
    nonce [32]byte
    epoch uint64
    expires time.Time
    actor [32]byte
    kind PrincipalKind
    workload [32]byte
}

func (i intent) message(role byte) []byte {
    b := append([]byte("local-workload/1\x00"), role, byte(i.kind))
    b = binary.BigEndian.AppendUint64(b, i.epoch)
    b = binary.BigEndian.AppendUint64(b, uint64(i.expires.UnixNano()))
    b = append(b, i.nonce[:]...)
    b = append(b, i.workload[:]...)
    return append(b, i.actor[:]...)
}

// Called at protected startup only. The policy is copied and immutable.
func newPolicyAuthority(p workloadPolicy) (*Authority,error) {
    if p.owner == [32]byte{} || p.workload == [32]byte{} { return nil,ErrDenied }
    a:=New()
    a.policy=p
    return a,nil
}

// A single in-memory challenge binds the signatures to this instance,
// observed desktop generation, principal, workload and maximum duration.
// A new process or a revocation invalidates all outstanding challenges.
func (a *Authority) challenge(actor [32]byte, kind PrincipalKind, ttl time.Duration) (intent,error) {
    a.mu.Lock()
    defer a.mu.Unlock()
    now,err:=a.nowLocked()
    if err!=nil || a.preparing || !a.bound || a.drainUnknown || a.lease!=nil || a.worker!=nil ||
        a.policy.owner==[32]byte{} || actor==[32]byte{} || actor==a.policy.owner ||
        (kind!=Automation && kind!=Agent) || ttl<=0 || ttl>time.Minute ||
        a.epoch==^uint64(0) || (a.pending!=nil && now.Before(a.pending.expires)) {
        return intent{},ErrDenied
    }
    i:=intent{epoch:a.epoch,expires:now.Add(ttl),actor:actor,kind:kind,workload:a.policy.workload}
    if _,err=rand.Read(i.nonce[:]);err!=nil { return intent{},ErrDenied }
    a.pending=&i
    return i,nil
}

// The locally prepared suspended worker consumes the grant directly.
// No reusable lease or general-purpose launch capability leaves this path.
func (a *Authority) admitSigned(i intent, ownerProof, callerProof []byte, prepared [32]byte, w controlledWorker) error {
    if w==nil { return ErrDenied }
    a.mu.Lock()
    defer a.mu.Unlock()
    reject:=func() error {
        if w.Stop()!=nil {
            a.drainUnknown=true
            a.revokeLocked()
            return ErrOutcomeUnknown
        }
        return ErrDenied
    }
    if a.pending==nil || *a.pending!=i {return reject()}
    // Consume this exact challenge even when the prepared workload differs.
    a.pending=nil
    if a.monitorEnded || !a.bound || a.drainUnknown ||
        a.worker!=nil || a.lease!=nil || i.epoch!=a.epoch ||
        i.workload!=a.policy.workload || prepared!=i.workload { return reject() }
    if !ed25519.Verify(a.policy.owner[:],i.message(1),ownerProof) ||
        !ed25519.Verify(i.actor[:],i.message(2),callerProof) { return reject() }
    now,err:=a.nowLocked()
    if err!=nil || !now.Before(i.expires) { return reject() }
    // Private to this single worker. Never hand this lease to Begin.
    var key [32]byte
    if _,err=rand.Read(key[:]);err!=nil { return reject() }
    a.stopped=false
    a.lease=&Lease{id:key,actor:string(i.actor[:]),kind:i.kind,epoch:a.epoch,desktop:a.desktop,expires:i.expires}
    return a.startWorkerLocked(Ticket{id:i.nonce,epoch:a.epoch},w)
}

// Gate is an in-process authorization boundary for a single enrolled workload.
// Its trusted initializer supplies the OS witness and a local preparation
// function. Neither the signer nor the transport can substitute a command.
type Gate struct {
    sampleMu sync.Mutex
    issuer *Authority
    observe func() (desktop,error)
    prepare func() (controlledWorker,[32]byte,error)
}

type GrantRequest struct {
    grant intent
}

func (r GrantRequest) OwnerMessage() []byte {return r.grant.message(1)}
func (r GrantRequest) CallerMessage() []byte {return r.grant.message(2)}

func newGate(policy workloadPolicy, observe func()(desktop,error), prepare func()(controlledWorker,[32]byte,error)) (*Gate,error) {
    if observe==nil || prepare==nil {return nil,ErrDenied}
    a,err:=newPolicyAuthority(policy)
    if err!=nil {return nil,err}
    return &Gate{issuer:a,observe:observe,prepare:prepare},nil
}

func (g *Gate) refresh() error {
    g.sampleMu.Lock()
    defer g.sampleMu.Unlock()
    d,err:=g.observe()
    if err!=nil {g.issuer.observeOS(desktop{});return ErrDenied}
    g.issuer.observeOS(d)
    if !g.issuer.Snapshot().SessionBound {return ErrDenied}
    return nil
}

func (g *Gate) Request(actor [32]byte, kind PrincipalKind, ttl time.Duration) (GrantRequest,error) {
    if err:=g.refresh();err!=nil {return GrantRequest{},err}
    i,err:=g.issuer.challenge(actor,kind,ttl)
    return GrantRequest{grant:i},err
}

// Verify before preparation and again at the commit point. A concurrent
// StopNow invalidates the challenge even while preparation is blocked.
func (g *Gate) Admit(r GrantRequest, ownerProof, callerProof []byte) error {
    i:=r.grant
    a:=g.issuer
    if !ed25519.Verify(a.policy.owner[:],i.message(1),ownerProof) ||
        !ed25519.Verify(i.actor[:],i.message(2),callerProof) {return ErrDenied}
    if g.refresh()!=nil {return ErrDenied}
    a.mu.Lock()
    now,err:=a.nowLocked()
    valid:=err==nil && a.pending!=nil && *a.pending==i && !a.preparing && now.Before(i.expires)
    if valid {a.preparing=true}
    a.mu.Unlock()
    if !valid {return ErrDenied}
    defer func(){a.mu.Lock();a.preparing=false;a.mu.Unlock()}()
    w,digest,err:=g.prepare()
    if err!=nil || w==nil {
        g.StopNow()
        if w!=nil && w.Stop()!=nil {
            a.mu.Lock();a.drainUnknown=true;a.revokeLocked();a.mu.Unlock()
            return ErrOutcomeUnknown
        }
        return ErrDenied
    }
    // A failed observation revokes the pending intent. The issuer still
    // consumes custody so every denial closes the suspended worker.
    _=g.refresh()
    return a.admitSigned(i,ownerProof,callerProof,digest,w)
}

func (g *Gate) StopNow(){g.issuer.StopNow()}
func (g *Gate) HumanActivity(){g.issuer.HumanActivity()}
func (g *Gate) Snapshot() Snapshot {return g.issuer.Snapshot()}

// Watch runs in the trusted host for the lifetime of the gate. Termination
// of monitoring revokes control. It never waits on the worker's application.
func (g *Gate) Watch(done <-chan struct{}) error {
    // A replacement monitor requires a new gate and fresh enrollment.
    defer func(){
        a:=g.issuer
        a.mu.Lock()
        defer a.mu.Unlock()
        a.monitorEnded=true
        a.bound=false
        a.desktop=desktop{}
        a.revokeLocked()
    }()
    if done==nil {return ErrDenied}
    timer:=time.NewTicker(100*time.Millisecond)
    defer timer.Stop()
    for {
        select {
        case <-done:return nil
        case <-timer.C:
            if err:=g.refresh();err!=nil {return err}
        }
    }
}
