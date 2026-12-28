package nativeissuer

import (
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestSyntheticFencedStepSingleUseAndStaleEpoch(t *testing.T) {
	a, d, lease := fixture(t)
	ticket, err := a.Begin("agent-a", Agent, lease)
	if err != nil { t.Fatal(err) }
	var effects atomic.Int32
	step := func() error { effects.Add(1); return nil }
	if err := a.performSyntheticFencedStep("agent-a", Agent, lease, ticket, "op-1", step); err != nil {
		t.Fatalf("first synthetic step: %v", err)
	}
	if err := a.performSyntheticFencedStep("agent-a", Agent, lease, ticket, "op-1", step); !errors.Is(err, ErrDenied) {
		t.Fatalf("replayed operation ID must deny: %v", err)
	}
	a.StopNow()
	if err := a.performSyntheticFencedStep("agent-a", Agent, lease, ticket, "op-2", step); !errors.Is(err, ErrDenied) {
		t.Fatalf("stale epoch must deny: %v", err)
	}
	next, err := a.approveLocal(localConsent{actor:"agent-a", kind:Agent, desktop:d, approved:true}, time.Minute)
	if err != nil { t.Fatal(err) }
	newTicket, err := a.Begin("agent-a", Agent, next)
	if err != nil { t.Fatal(err) }
	if err := a.performSyntheticFencedStep("agent-a", Agent, next, newTicket, "op-1", step); !errors.Is(err, ErrDenied) {
		t.Fatalf("operation ID replay across new epoch must deny: %v", err)
	}
	if effects.Load() != 1 { t.Fatalf("unexpected effects: %d", effects.Load()) }
}

func TestSyntheticFencedStepStopSerializesWithShortEffect(t *testing.T) {
	a, _, lease := fixture(t)
	ticket, err := a.Begin("agent-a", Agent, lease)
	if err != nil { t.Fatal(err) }
	entered := make(chan struct{})
	release := make(chan struct{})
	stepDone := make(chan error, 1)
	stopDone := make(chan struct{})
	var effects atomic.Int32
	go func() {
		stepDone <- a.performSyntheticFencedStep("agent-a", Agent, lease, ticket, "short",
			func() error {
				close(entered)
				<-release
				effects.Add(1)
				return nil
			})
	}()
	select { case <-entered: case <-time.After(2*time.Second): t.Fatal("synthetic step did not start") }
	go func() { a.StopNow(); close(stopDone) }()
	// No wall-clock assertion here: STOP cannot linearize until this short
	// callback completes. That limitation MUST NOT become native STOP latency.
	close(release)
	if err := <-stepDone; err != nil { t.Fatal(err) }
	select { case <-stopDone: case <-time.After(2*time.Second): t.Fatal("STOP failed to complete") }
	if err := a.performSyntheticFencedStep("agent-a", Agent, lease, ticket, "later",
		func() error { effects.Add(1); return nil }); !errors.Is(err, ErrDenied) {
		t.Fatalf("effect after STOP must deny: %v", err)
	}
	if effects.Load() != 1 { t.Fatalf("effect count after STOP: %d", effects.Load()) }
}

func TestSyntheticFencedStepConcurrentDuplicateOnlyOne(t *testing.T) {
	a, _, lease := fixture(t)
	ticket, err := a.Begin("agent-a", Agent, lease)
	if err != nil { t.Fatal(err) }
	var effects, success atomic.Int32
	const workers = 24
	var wg sync.WaitGroup
	wg.Add(workers)
	for i:=0; i<workers; i++ {
		go func() {
			defer wg.Done()
			err := a.performSyntheticFencedStep("agent-a", Agent, lease, ticket, "same",
				func() error { effects.Add(1); return nil })
			if err == nil { success.Add(1) } else if !errors.Is(err, ErrDenied) {
				t.Errorf("unexpected duplicate outcome: %v", err)
			}
		}()
	}
	wg.Wait()
	if effects.Load()!=1 || success.Load()!=1 {
		t.Fatalf("duplicate step effect=%d success=%d", effects.Load(), success.Load())
	}
}

func TestSyntheticFencedStepUnknownFailureRevokes(t *testing.T) {
	a, _, lease := fixture(t)
	ticket, err := a.Begin("agent-a", Agent, lease)
	if err != nil { t.Fatal(err) }
	err = a.performSyntheticFencedStep("agent-a", Agent, lease, ticket, "fault",
		func() error { return errors.New("opaque partial effect") })
	if !errors.Is(err, ErrOutcomeUnknown) { t.Fatalf("expected unknown outcome: %v", err) }
	if !a.Snapshot().StopRequested || a.Snapshot().LeaseActive {
		t.Fatal("failure must revoke control")
	}
	if err := a.Check(ticket); !errors.Is(err, ErrDenied) { t.Fatal("stale ticket after fault") }
}

func TestSyntheticFencedStepPanicRevokesAndBurnsOperation(t *testing.T) {
	a, d, lease := fixture(t)
	ticket, err := a.Begin("agent-a", Agent, lease)
	if err != nil { t.Fatal(err) }
	func() {
		defer func() {
			if recover() == nil { t.Error("effect panic must propagate") }
		}()
		_ = a.performSyntheticFencedStep("agent-a", Agent, lease, ticket, "panic-op",
			func() error { panic("synthetic partial effect") })
	}()
	if !a.Snapshot().StopRequested || a.Snapshot().LeaseActive {
		t.Fatal("panic must revoke lease")
	}
	denied(t, a.Check(ticket))
	next, err := a.approveLocal(localConsent{actor:"agent-a",kind:Agent,desktop:d,approved:true}, time.Minute)
	if err != nil { t.Fatal(err) }
	fresh, err := a.Begin("agent-a", Agent, next)
	if err != nil { t.Fatal(err) }
	var count atomic.Int32
	err = a.performSyntheticFencedStep("agent-a", Agent, next, fresh, "panic-op",
		func() error { count.Add(1); return nil })
	denied(t, err)
	if count.Load() != 0 { t.Fatal("panicked operation replayed") }
}

func TestSyntheticFencedStepRejectsNilAndForgedTicketWithoutEffect(t *testing.T) {
	a, _, lease := fixture(t)
	ticket, err := a.Begin("agent-a", Agent, lease)
	if err != nil { t.Fatal(err) }
	denied(t, a.performSyntheticFencedStep("agent-a", Agent, lease, ticket, "nil", nil))
	forged := ticket
	forged.id[0] ^= 0xff
	var count atomic.Int32
	denied(t, a.performSyntheticFencedStep("agent-a", Agent, lease, forged, "forged",
		func() error { count.Add(1); return nil }))
	if count.Load() != 0 { t.Fatal("forged ticket produced effect") }
	if err := a.performSyntheticFencedStep("agent-a", Agent, lease, ticket, "valid",
		func() error { count.Add(1); return nil }); err != nil { t.Fatal(err) }
	if count.Load() != 1 { t.Fatal("valid reference step missing") }
}
