package nativeissuer

import (
	"errors"
	"testing"
	"time"
)

type admissionProbe struct {
	starts, stops int
	failStart, failStop bool
}

func (w *admissionProbe) Resume() error {
	w.starts++
	if w.failStart { return errors.New("resume unknown") }
	return nil
}

func (w *admissionProbe) Stop() error {
	w.stops++
	if w.failStop { return errors.New("drain unknown") }
	return nil
}

func TestWorkerRevocationPaths(t *testing.T) {
	for _, path := range []string{"stop","human","finish","session","expiry","regrant"} {
		t.Run(path, func(t *testing.T) {
			a,d,l := fixture(t)
			ticket,err := a.Begin("agent-a",Agent,l)
			if err != nil { t.Fatal(err) }
			w := new(admissionProbe)
			if err := a.admitSuspended("agent-a",Agent,l,ticket,w); err != nil { t.Fatal(err) }
			if !a.Snapshot().WorkerAttached { t.Fatal("missing custody") }
			denied(t,a.Check(ticket))
			replay := new(admissionProbe)
			denied(t,a.admitSuspended("agent-a",Agent,l,ticket,replay))
			if replay.starts != 0 || replay.stops != 1 { t.Fatal("replay escaped") }
			switch path {
			case "stop": a.StopNow()
			case "human": a.HumanActivity()
			case "finish": a.Finish(ticket)
			case "session": a.observeOS(desktop{})
			case "expiry":
				a.mu.Lock()
				a.now = func() time.Time { return l.expires }
				a.mu.Unlock()
			case "regrant":
				if _,err := a.approveLocal(localConsent{actor:"agent-a",kind:Agent,desktop:d,approved:true},time.Minute); err != nil { t.Fatal(err) }
			}
			s:=a.Snapshot()
			if s.WorkerAttached || s.DrainUnknown || w.starts != 1 || w.stops != 1 { t.Fatal("revocation incomplete") }
			a.StopNow()
			if w.stops != 1 { t.Fatal("double release") }
		})
	}
}

func TestWorkerUnknownDrainPreventsRegrant(t *testing.T) {
	a,d,l:=fixture(t)
	ticket,err:=a.Begin("agent-a",Agent,l)
	if err!=nil { t.Fatal(err) }
	w:=&admissionProbe{failStop:true}
	if err:=a.admitSuspended("agent-a",Agent,l,ticket,w); err!=nil { t.Fatal(err) }
	a.StopNow()
	if !a.Snapshot().DrainUnknown { t.Fatal("missing unknown") }
	_,err=a.approveLocal(localConsent{actor:"agent-a",kind:Agent,desktop:d,approved:true},time.Minute)
	denied(t,err)
}

func TestWorkerResumeFailureRevokes(t *testing.T) {
	a,_,l:=fixture(t)
	ticket,err:=a.Begin("agent-a",Agent,l)
	if err!=nil { t.Fatal(err) }
	w:=&admissionProbe{failStart:true}
	if !errors.Is(a.admitSuspended("agent-a",Agent,l,ticket,w),ErrOutcomeUnknown) { t.Fatal("unexpected success") }
	if w.stops!=1 || a.Snapshot().LeaseActive { t.Fatal("state retained") }
}

type expiryProbe struct{ done chan struct{} }

func (p *expiryProbe) Resume() error { return nil }
func (p *expiryProbe) Stop() error { close(p.done); return nil }

func TestWorkerDeadlineWithoutPolling(t *testing.T) {
	a, d, _ := fixture(t)
	l, err := a.approveLocal(localConsent{actor:"agent-a", kind:Agent, desktop:d, approved:true}, 500*time.Millisecond)
	if err != nil { t.Fatal(err) }
	ticket, err := a.Begin("agent-a", Agent, l)
	if err != nil { t.Fatal(err) }
	w := &expiryProbe{done:make(chan struct{})}
	if err = a.admitSuspended("agent-a", Agent, l, ticket, w); err != nil { t.Fatal(err) }
	select {
	case <-w.done:
		if s := a.Snapshot(); s.WorkerAttached || s.LeaseActive || s.DrainUnknown { t.Fatal("deadline state") }
	case <-time.After(4*time.Second):
		t.Fatal("automatic expiry did not stop worker")
	}
}

func TestWorkerStopBeforeAdmission(t *testing.T) {
	a, _, l := fixture(t)
	ticket, err := a.Begin("agent-a", Agent, l)
	if err != nil { t.Fatal(err) }
	a.StopNow()
	w := new(admissionProbe)
	denied(t, a.admitSuspended("agent-a", Agent, l, ticket, w))
	if w.starts != 0 || w.stops != 1 { t.Fatal("stale worker escaped") }
}
