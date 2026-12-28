package nativeissuer

import (
	"errors"
	"sync"
	"testing"
	"time"
)

func fixture(t *testing.T) (*Authority, desktop, Lease) {
	t.Helper()
	a := New()
	d := desktop{session: 7, logon: "synthetic-logon-A", active: true, inputDefault: true}
	a.observeOS(d)
	lease, err := a.approveLocal(localConsent{actor: "agent-a", kind: Agent, desktop: d, approved: true}, time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	return a, d, lease
}

func denied(t *testing.T, err error) {
	t.Helper()
	if !errors.Is(err, ErrDenied) {
		t.Fatalf("expected denied, got %v", err)
	}
}

func TestColdStartDenies(t *testing.T) {
	a := New()
	_, err := a.approveLocal(localConsent{approved: true, actor: "agent-a", kind: Agent}, time.Minute)
	denied(t, err)
	if a.Snapshot().LeaseActive {
		t.Fatal("cold authority")
	}
}
func TestExactLocalConsentAndTicket(t *testing.T) {
	a, _, l := fixture(t)
	ticket, err := a.Begin("agent-a", Agent, l)
	if err != nil {
		t.Fatal(err)
	}
	if err := a.Check(ticket); err != nil {
		t.Fatal(err)
	}
	a.Finish(ticket)
	denied(t, a.Check(ticket))
}
func TestWrongActorAndKindDenied(t *testing.T) {
	a, _, l := fixture(t)
	_, err := a.Begin("agent-b", Agent, l)
	denied(t, err)
	_, err = a.Begin("agent-a", Automation, l)
	denied(t, err)
}
func TestForgedLeaseDenied(t *testing.T) {
	a, _, l := fixture(t)
	l.id[0] ^= 255
	_, err := a.Begin("agent-a", Agent, l)
	denied(t, err)
}
func TestConsentNotAClientBoolean(t *testing.T) {
	a, d, _ := fixture(t)
	_, err := a.approveLocal(localConsent{actor: "agent-a", kind: Agent, desktop: d, approved: false}, time.Minute)
	denied(t, err)
}
func TestStaleSessionAndSecureDesktopDenied(t *testing.T) {
	for _, change := range []desktop{
		{session: 7, logon: "synthetic-logon-B", active: true, inputDefault: true},
		{session: 7, logon: "synthetic-logon-A", active: false, inputDefault: true},
		{session: 7, logon: "synthetic-logon-A", active: true, inputDefault: false},
		{session: 0, logon: "synthetic-logon-A", active: true, inputDefault: true},
	} {
		a, _, l := fixture(t)
		ticket, err := a.Begin("agent-a", Agent, l)
		if err != nil {
			t.Fatal(err)
		}
		a.observeOS(change)
		denied(t, a.Check(ticket))
	}
}
func TestStopNowRevokesAndRegrantFencesOld(t *testing.T) {
	a, d, old := fixture(t)
	ticket, err := a.Begin("agent-a", Agent, old)
	if err != nil {
		t.Fatal(err)
	}
	a.StopNow()
	denied(t, a.Check(ticket))
	_, err = a.Begin("agent-a", Agent, old)
	denied(t, err)
	next, err := a.approveLocal(localConsent{actor: "agent-a", kind: Agent, desktop: d, approved: true}, time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	if next.epoch == old.epoch {
		t.Fatal("replay epoch")
	}
	_, err = a.Begin("agent-a", Agent, old)
	denied(t, err)
	_, err = a.Begin("agent-a", Agent, next)
	if err != nil {
		t.Fatal(err)
	}
}
func TestExpiryRevokes(t *testing.T) {
	clock := time.Now()
	a := newWithClock(func() time.Time { return clock })
	d := desktop{session: 7, logon: "L", active: true, inputDefault: true}
	a.observeOS(d)
	l, err := a.approveLocal(localConsent{actor: "agent-a", kind: Agent, desktop: d, approved: true}, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	clock = clock.Add(time.Second)
	_, err = a.Begin("agent-a", Agent, l)
	denied(t, err)
	if a.Snapshot().LeaseActive {
		t.Fatal("stale lease")
	}
}
func TestConcurrentStopRevokesEveryTicket(t *testing.T) {
	a, _, l := fixture(t)
	tickets := make([]Ticket, 128)
	for i := range tickets {
		var err error
		tickets[i], err = a.Begin("agent-a", Agent, l)
		if err != nil {
			t.Fatal(err)
		}
	}
	var wg sync.WaitGroup
	wg.Add(1)
	go func() { defer wg.Done(); a.StopNow() }()
	wg.Wait()
	for _, ticket := range tickets {
		denied(t, a.Check(ticket))
	}
}
func TestInvalidDurationDenied(t *testing.T) {
	a, d, _ := fixture(t)
	for _, duration := range []time.Duration{0, -1, time.Hour + time.Nanosecond} {
		_, err := a.approveLocal(localConsent{actor: "agent-a", kind: Agent, desktop: d, approved: true}, duration)
		denied(t, err)
	}
}

func TestRejectedConsentRevokesExistingAuthority(t *testing.T) {
	a, d, old := fixture(t)
	ticket, err := a.Begin("agent-a", Agent, old)
	if err != nil {
		t.Fatal(err)
	}
	_, err = a.approveLocal(localConsent{actor: "agent-a", kind: Agent, desktop: d, approved: false}, time.Minute)
	denied(t, err)
	denied(t, a.Check(ticket))
}
func TestClockRollbackRevokes(t *testing.T) {
	clock := time.Now()
	a := newWithClock(func() time.Time { return clock })
	d := desktop{session: 7, logon: "L", active: true, inputDefault: true}
	a.observeOS(d)
	l, err := a.approveLocal(localConsent{actor: "agent-a", kind: Agent, desktop: d, approved: true}, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	ticket, err := a.Begin("agent-a", Agent, l)
	if err != nil {
		t.Fatal(err)
	}
	clock = clock.Add(-time.Second)
	denied(t, a.Check(ticket))
	if a.Snapshot().LeaseActive {
		t.Fatal("rollback retained authority")
	}
}
func TestHumanActivityRevokes(t *testing.T) {
	a, _, l := fixture(t)
	ticket, err := a.Begin("agent-a", Agent, l)
	if err != nil {
		t.Fatal(err)
	}
	a.HumanActivity()
	denied(t, a.Check(ticket))
}

// Epoch exhaustion is a terminal fail-closed condition. Neither StopNow nor
// reapproval may wrap the generation to zero and re-admit stale tickets.
func TestEpochExhaustionIsTerminal(t *testing.T) {
	a, d, lease := fixture(t)
	ticket, err := a.Begin("agent-a", Agent, lease)
	if err != nil { t.Fatal(err) }
	a.mu.Lock()
	a.epoch = ^uint64(0) - 1
	a.mu.Unlock()
	a.StopNow()
	if a.Snapshot().Epoch != ^uint64(0) { t.Fatal("epoch did not saturate") }
	for i := 0; i < 3; i++ {
		a.StopNow()
		if a.Snapshot().Epoch != ^uint64(0) { t.Fatal("epoch wrapped") }
		_, err := a.approveLocal(localConsent{actor: "agent-a", kind: Agent, desktop: d, approved: true}, time.Minute)
		denied(t, err)
		if a.Snapshot().LeaseActive { t.Fatal("exhausted authority regranted") }
	}
	denied(t, a.Check(ticket))
}
