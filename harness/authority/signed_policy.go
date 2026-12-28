package nativeissuer

import (
    "crypto/ed25519"
    "crypto/rand"
    "encoding/binary"
    "time"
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
    if err!=nil || !a.bound || a.drainUnknown || a.lease!=nil || a.worker!=nil ||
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
    if a.pending==nil || *a.pending!=i || !a.bound || a.drainUnknown ||
        a.worker!=nil || a.lease!=nil || i.epoch!=a.epoch ||
        i.workload!=a.policy.workload || prepared!=i.workload { return reject() }
    a.pending=nil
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
