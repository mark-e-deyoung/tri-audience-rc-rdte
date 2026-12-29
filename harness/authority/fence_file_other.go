//go:build !windows

package nativeissuer

import "os"

// Portable reference tests still require an externally enforced single writer.
func openFenceFile(path string, allowCreate bool) (*os.File,error) {
    flags:=os.O_RDWR
    if allowCreate {flags|=os.O_CREATE}
    return os.OpenFile(path,flags,0600)
}
