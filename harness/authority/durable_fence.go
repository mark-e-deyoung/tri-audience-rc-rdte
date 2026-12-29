package nativeissuer

import (
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"strings"
	"sync"
)

const durableFenceLineSize = 130 // 64 hex id digest + space + 64 hex checksum + newline

// durableFence is a single-writer, append-only synthetic reference journal.
// It MUST NOT be used as the product actuator's cross-process arbitration:
// no trusted storage custody, cross-host replication, or
// automatic recovery from an unknown/partially completed native effect.
type durableFence struct {
	mu sync.Mutex
	file *os.File
	seen map[string]struct{}
	poisoned bool // failed write or sync permanently denies further reservations
}

// Per-record checks cannot detect whole-record deletion, reordering or rollback.
// Exclusive file sharing on Windows protects only the current open lifetime.
// openDurableFence fails closed on malformed, torn or duplicate
// journal entries. The caller must own an isolated, trusted directory and
// ensure exactly one process holds the file for the journal's lifetime.
func openDurableFence(path string) (*durableFence, error) {
    return loadFence(path,true)
}

// A restart must not silently create an empty history.
func loadFence(path string, allowCreate bool) (*durableFence, error) {
	if path == "" { return nil, ErrDenied }
	// Refuse an existing symlink even when it points to a regular file.
	// This is defense in depth for a trusted single-writer test directory,
	// NOT a race-free no-follow open or a production storage custody check.
	if info, statErr := os.Lstat(path); statErr == nil {
		if info.Mode()&os.ModeSymlink != 0 { return nil, ErrDenied }
	} else if !os.IsNotExist(statErr) {
		return nil, ErrDenied
	}
	f, err := openFenceFile(path,allowCreate)
	if err != nil { return nil, ErrDenied }
	cleanup := func() (*durableFence, error) { _ = f.Close(); return nil, ErrDenied }
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() { return cleanup() }
	j := &durableFence{file: f, seen: make(map[string]struct{})}
	// A previous short write, checksum failure, or trailing garbage is not
	// discardable recovery data: fail closed instead of reusing an ID.
	reader := bufio.NewReader(f)
	for {
		line, err := reader.ReadString('\n')
		if err == io.EOF && line == "" { break }
		if err != nil || len(line) != durableFenceLineSize || !strings.HasSuffix(line, "\n") {
			return cleanup()
		}
		idDigest := line[:64]
		checksum := line[65:129]
		if line[64] != ' ' || !validLowerHexDigest(idDigest) || !validLowerHexDigest(checksum) {
			return cleanup()
		}
		expected := sha256.Sum256([]byte("WinBot-R042-journal-v1:" + idDigest))
		if hex.EncodeToString(expected[:]) != checksum { return cleanup() }
		if _, duplicate := j.seen[idDigest]; duplicate { return cleanup() }
		j.seen[idDigest] = struct{}{}
		if err == io.EOF { break }
	}
	if _, err := f.Seek(0, io.SeekEnd); err != nil { return cleanup() }
	return j, nil
}

func validLowerHexDigest(value string) bool {
	if len(value) != 64 { return false }
	for _, b := range []byte(value) {
		if !((b >= '0' && b <= '9') || (b >= 'a' && b <= 'f')) { return false }
	}
	return true
}

// reserve creates a durable pre-effect admission record. A replay never
// executes again after restart; a crashed/incomplete effect remains UNKNOWN.
// Failure to append and fsync revokes the authority and stops further work.
func (j *durableFence) reserve(operationID string) error {
	if j == nil || operationID == "" { return ErrDenied }
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.file == nil || j.poisoned { return ErrDenied }
	digest := sha256.Sum256([]byte(operationID))
	key := hex.EncodeToString(digest[:])
	if _, exists := j.seen[key]; exists { return ErrDenied }
	sum := sha256.Sum256([]byte("WinBot-R042-journal-v1:" + key))
	record := key + " " + hex.EncodeToString(sum[:]) + "\n"
	n, err := j.file.WriteString(record)
	if err != nil || n != len(record) {
		j.poisoned = true
		return ErrDenied
	}
	if err := j.file.Sync(); err != nil {
		j.poisoned = true
		return ErrDenied
	}
	j.seen[key] = struct{}{}
	return nil
}

func (j *durableFence) close() error {
	if j == nil { return ErrDenied }
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.file == nil { return ErrDenied }
	err := j.file.Close()
	j.file = nil
	if err != nil { return errors.Join(ErrDenied, err) }
	return nil
}
