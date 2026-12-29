//go:build qualification && guestapi && mtls && windows

package nativeissuer

import "testing"

func TestGuestLocalPilot(t *testing.T) { exerciseGuestAdmission(t,makeLocalProbe(t)) }
func TestGuestMTLSPilot(t *testing.T) { exerciseGuestAdmission(t,makeMTLSProbe(t)) }
