//go:build qualification && observer

package nativeissuer

import "testing"

func TestAuthorizedDesktopObservation(t *testing.T) { exerciseDesktop(t,true) }
