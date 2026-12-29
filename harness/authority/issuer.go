// Package nativeissuer is a fail-closed, process-local authority core.
//
// This package is NOT a Windows identity or human-consent provider. There is
// intentionally no exported OS-session binding or approval method. A future
// audited Windows-only adapter, compiled into the same protected issuer
// process, must supply OS-derived observations and foreground local consent.
// No HTTP handler, shared API key or remote user_ack may invoke these seams.
// This code never calls a Windows desktop actuator.
package nativeissuer

import (
	"crypto/rand"
	"crypto/subtle"
	"errors"
	"sync"
	"time"
)

var ErrDenied = errors.New("CONTROL_AUTHORITY_NOT_ADMITTED")
var ErrOutcomeUnknown = errors.New("FENCED_STEP_OUTCOME_UNKNOWN")

type PrincipalKind uint8

const (
	Agent PrincipalKind = iota + 1
	Automation
)

type desktop struct {
	inputTick uint32
	session      uint32
	logon        string
	inputDefault bool
	active       bool
}

type localConsent struct {
	actor   string
	kind    PrincipalKind
	desktop desktop
	// Foreground approval proof must be obtained by the trusted Windows UI;
	// this unexported type is not a remote protocol message.
	approved bool
}

type Lease struct {
	id      [32]byte
	actor   string
	kind    PrincipalKind
	epoch   uint64
	desktop desktop
	expires time.Time
}

type Ticket struct {
	id    [32]byte
	epoch uint64
}

type Snapshot struct {
	Preparing bool
	MonitorEnded bool
	WorkerAttached bool
	DrainUnknown bool
	Epoch         uint64
	SessionBound  bool
	LeaseActive   bool
	StopRequested bool
}

// A controlledWorker is already suspended and belongs to a kill-on-close
// job. Implementations must not call Authority or run application callbacks.
type controlledWorker interface {
	Resume() error
	Stop() error
}

type Authority struct {
	monitorEnded bool
	preparing bool
	policy workloadPolicy
	pending *intent
	worker controlledWorker
	workerTicket Ticket
	workerTimer *time.Timer
	drainUnknown bool
	mu        sync.Mutex
	now       func() time.Time
	epoch     uint64
	stopped   bool
	desktop   desktop
	bound     bool
	lease     *Lease
	tickets   map[[32]byte]struct{}
	usedOps   map[string]struct{} // retain across revocation to fence operation ID replay
	journal   interface{ reserve(string) error } // optional test-only pre-effect journal; no product admission
	lastClock time.Time
}

func New() *Authority { return newWithClock(time.Now) }

func newWithClock(clock func() time.Time) *Authority {
	return &Authority{now: clock, stopped: true, tickets: make(map[[32]byte]struct{}), usedOps: make(map[string]struct{})}
}

// Exhausted epochs are terminal for this Authority instance. Wrapping
// would let a very old generation become current again after revocation.
func (a *Authority) revokeLocked() {
	if a.epoch != ^uint64(0) {
		a.epoch++
	}
	a.stopped = true
	a.lease = nil
	clear(a.tickets)
	a.pending = nil
	if a.workerTimer != nil {
		a.workerTimer.Stop()
		a.workerTimer = nil
	}
	if a.worker != nil {
		if a.worker.Stop() != nil {
			a.drainUnknown = true
		}
		a.worker = nil
		a.workerTicket = Ticket{}
	}
}

func (a *Authority) observeOS(d desktop) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.monitorEnded || d.session == 0 || d.session == ^uint32(0) || d.logon == "" || !d.active || !d.inputDefault {
		a.revokeLocked()
		a.bound = false
		a.desktop = desktop{}
		return
	}
	if !a.bound || a.desktop != d {
		a.revokeLocked()
	}
	a.bound = true
	a.desktop = d
}

func (a *Authority) approveLocal(c localConsent, ttl time.Duration) (Lease, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.policy.owner != [32]byte{} || !a.bound || a.desktop != c.desktop || !c.approved || c.actor == "" ||
		(c.kind != Agent && c.kind != Automation) || ttl <= 0 || ttl > time.Hour {
		// A failed local approval invalidates any prior lease as well.
		a.revokeLocked()
		return Lease{}, ErrDenied
	}
	a.revokeLocked()
	if a.drainUnknown || a.epoch == ^uint64(0) {
		return Lease{}, ErrDenied
	}
	var secret [32]byte
	if _, err := rand.Read(secret[:]); err != nil {
		a.revokeLocked()
		return Lease{}, ErrDenied
	}
	now, err := a.nowLocked()
	if err != nil {
		return Lease{}, ErrDenied
	}
	lease := Lease{id: secret, actor: c.actor, kind: c.kind, epoch: a.epoch,
		desktop: a.desktop, expires: now.Add(ttl)}
	latest, err := a.nowLocked()
	if err != nil || !lease.expires.After(latest) {
		a.revokeLocked()
		return Lease{}, ErrDenied
	}
	a.lease = &lease
	a.stopped = false
	return lease, nil
}

func (a *Authority) nowLocked() (time.Time, error) {
	current := a.now()
	if current.IsZero() || (!a.lastClock.IsZero() && current.Before(a.lastClock)) {
		a.revokeLocked()
		return time.Time{}, ErrDenied
	}
	a.lastClock = current
	return current, nil
}

func (a *Authority) expireLocked() {
	current, err := a.nowLocked()
	if err != nil {
		return
	}
	if a.lease != nil && !current.Before(a.lease.expires) {
		a.revokeLocked()
	}
}

func (a *Authority) authorizeLocked(actor string, kind PrincipalKind, lease Lease) bool {
	if a.stopped || !a.bound || a.lease == nil || actor == "" ||
		kind != Agent && kind != Automation || a.lease.actor != actor ||
		a.lease.kind != kind || a.desktop != lease.desktop ||
		a.lease.epoch != lease.epoch || lease.epoch != a.epoch ||
		lease.actor != actor || lease.kind != kind ||
		!a.lastClock.Before(a.lease.expires) {
		return false
	}
	return subtle.ConstantTimeCompare(a.lease.id[:], lease.id[:]) == 1
}

// Begin only tracks an authority ticket. It does not execute or authorize
// any out-of-process desktop effect; the future native sequencer must perform
// its own final atomic check at each irreversible action boundary.
func (a *Authority) Begin(actor string, kind PrincipalKind, lease Lease) (Ticket, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.expireLocked()
	if !a.authorizeLocked(actor, kind, lease) {
		return Ticket{}, ErrDenied
	}
	var id [32]byte
	if _, err := rand.Read(id[:]); err != nil {
		a.revokeLocked()
		return Ticket{}, ErrDenied
	}
	a.tickets[id] = struct{}{}
	return Ticket{id: id, epoch: a.epoch}, nil
}

// Check is a reference observation, NOT a native check-then-act gate.
func (a *Authority) Check(t Ticket) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.expireLocked()
	if a.stopped || t.epoch != a.epoch || a.lease == nil {
		return ErrDenied
	}
	if _, ok := a.tickets[t.id]; !ok {
		return ErrDenied
	}
	return nil
}

func (a *Authority) Finish(t Ticket) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.worker != nil && t == a.workerTicket {
		a.revokeLocked()
		return
	}
	delete(a.tickets, t.id)
}

// StopNow is a local issuer event, NOT an HTTP endpoint.
// HumanActivity is a trusted local observation. It always revokes automation.
func (a *Authority) HumanActivity() { a.StopNow() }

func (a *Authority) StopNow() {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.revokeLocked()
}

func (a *Authority) Snapshot() Snapshot {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.expireLocked()
	return Snapshot{Preparing: a.preparing, MonitorEnded: a.monitorEnded, WorkerAttached: a.worker != nil, DrainUnknown: a.drainUnknown, Epoch: a.epoch, SessionBound: a.bound,
		LeaseActive: a.lease != nil && !a.stopped, StopRequested: a.stopped}
}

// performSyntheticFencedStep is a process-local *reference* linearization.
// It holds the issuer mutex for a SHORT synthetic callback so StopNow cannot
// linearize between the final lease check and effect commit. It is unexported,
// does not invoke SendInput or any OS effect, and MUST NOT be wired to HTTP,
// IPC, or a long-running callback. A native actuator needs its own owned
// sequencer and independently bounded cancellation mechanism.
//
// Operation IDs are process-lifetime single-use even after StopNow/regrant.
// Callback errors report UNKNOWN (never "zero effects") and revoke the lease.
func (a *Authority) performSyntheticFencedStep(
	actor string, kind PrincipalKind, lease Lease, ticket Ticket,
	operationID string, effect func() error,
) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.expireLocked()
	if a.worker != nil || operationID == "" || effect == nil ||
		!a.authorizeLocked(actor, kind, lease) ||
		ticket.epoch != a.epoch {
		return ErrDenied
	}
	if _, ok := a.tickets[ticket.id]; !ok {
		return ErrDenied
	}
	if _, duplicate := a.usedOps[operationID]; duplicate {
		return ErrDenied
	}
	// Persist the one-use operation ID before a synthetic effect, when the
	// test-only journal is installed. A sync failure revokes and denies.
	if a.journal != nil {
		if err := a.journal.reserve(operationID); err != nil {
			a.revokeLocked()
			return ErrDenied
		}
	}
	// Commit the one-use ID before entering the opaque effect boundary.
	a.usedOps[operationID] = struct{}{}
	// An arbitrary callback can panic or have partial effects. Always
	// revoke on a panic; never allow it to appear as a successful action.
	defer func() {
		if recovered := recover(); recovered != nil {
			a.revokeLocked()
			panic(recovered)
		}
	}()
	if err := effect(); err != nil {
		a.revokeLocked()
		return ErrOutcomeUnknown
	}
	return nil
}

// admitSuspended takes exclusive custody of a newly prepared worker even on
// denial. Only an internal trusted caller may supply a worker. No RPC entry.
// The ticket is consumed once. Finish, STOP, human activity, desktop changes,
// timer expiry and regrant all converge on the same revocation path.
func (a *Authority) admitSuspended(actor string, kind PrincipalKind, lease Lease, t Ticket, w controlledWorker) error {
	if w == nil {
		return ErrDenied
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	a.expireLocked()
	_, live := a.tickets[t.id]
	if !live || t.epoch != a.epoch || a.worker != nil || a.drainUnknown ||
		!a.authorizeLocked(actor, kind, lease) {
		if w.Stop() != nil {
			a.drainUnknown = true
			a.revokeLocked()
			return ErrOutcomeUnknown
		}
		return ErrDenied
	}
	delete(a.tickets, t.id)
	return a.startWorkerLocked(t, w)
}

func (a *Authority) startWorkerLocked(t Ticket, w controlledWorker) error {
	a.worker, a.workerTicket = w, t
	remaining := a.lease.expires.Sub(a.lastClock)
	a.workerTimer = time.AfterFunc(remaining, func() {
		a.mu.Lock()
		defer a.mu.Unlock()
		if a.worker != nil && a.workerTicket == t {
			a.revokeLocked()
		}
	})
	a.expireLocked()
	if a.worker == nil {
		if a.drainUnknown {
			return ErrOutcomeUnknown
		}
		return ErrDenied
	}
	if err := w.Resume(); err != nil {
		a.revokeLocked()
		return ErrOutcomeUnknown
	}
	return nil
}
