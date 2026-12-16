package main

import (
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

type logStore struct {
	mu           sync.Mutex
	serverID     string
	maxLines     int
	maxBytes     int
	entries      []logEntry
	lastSeq      int
	partial      []byte
	bytesWritten int
	file         *os.File
	// onLine is called with every sanitized line while mu is held: it must
	// not take the runtime lock (diagnosticGate.observe only takes a leaf lock).
	onLine func(string)
}

func newLogStore(serverID string, maxLines, maxMB int) *logStore {
	s := &logStore{
		serverID: serverID,
		maxLines: max(100, maxLines),
		maxBytes: max(1, maxMB) * 1_000_000,
	}
	s.openFile()
	s.loadHistory()
	return s
}

func (s *logStore) appendBytes(chunk []byte) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.ingest(string(chunk))
}

func (s *logStore) note(message string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.ingest("[portly] " + message + "\n")
}

func (s *logStore) ingest(chunk string) {
	s.partial = append(s.partial, chunk...)
	for {
		idx := indexByte(s.partial, '\n')
		if idx < 0 {
			break
		}
		line := s.partial[:idx]
		if len(line) > 0 && line[len(line)-1] == '\r' {
			line = line[:len(line)-1]
		}
		s.emit(sanitizeLog(string(line)))
		s.partial = s.partial[idx+1:]
	}
	if len(s.partial) > 8000 {
		s.emit(sanitizeLog(string(s.partial)))
		s.partial = nil
	}
}

func (s *logStore) emit(line string) {
	s.lastSeq++
	entry := logEntry{Seq: s.lastSeq, Time: isoTime{time.Now()}, Text: line}
	s.entries = append(s.entries, entry)
	s.trimLocked()
	s.writeToFile(entry)
	if s.onLine != nil {
		s.onLine(line)
	}
}

func (s *logStore) trimLocked() {
	if len(s.entries) > s.maxLines {
		s.entries = append([]logEntry(nil), s.entries[len(s.entries)-s.maxLines:]...)
	}
}

func (s *logStore) tail(count int) []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if count < 1 {
		count = 1
	}
	if count > len(s.entries) {
		count = len(s.entries)
	}
	out := make([]string, 0, count)
	for _, e := range s.entries[len(s.entries)-count:] {
		out = append(out, e.Text)
	}
	return out
}

// query returns filtered entries and the cursor to pass as after next time.
func (s *logStore) query(q logQuery) ([]logEntry, int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return applyLogFilter(s.entries, q)
}

// loadHistory reloads the newest lines of the log files, so `portly logs`
// keeps its history across a daemon restart.
func (s *logStore) loadHistory() {
	s.mu.Lock()
	defer s.mu.Unlock()
	path := logFile(s.serverID)
	loaded := readLogTail(path, s.maxLines)
	if len(loaded) < s.maxLines {
		previous := strings.TrimSuffix(path, ".log") + ".1.log"
		loaded = append(readLogTail(previous, s.maxLines-len(loaded)), loaded...)
	}
	if len(loaded) == 0 {
		return
	}
	live := s.entries
	s.entries = nil
	s.lastSeq = 0
	for _, e := range append(loaded, live...) {
		s.lastSeq++
		e.Seq = s.lastSeq
		s.entries = append(s.entries, e)
	}
	s.trimLocked()
}

// readLogTail returns up to maxLines trailing lines of a log file with their
// timestamps. Seq numbers are assigned by the caller.
func readLogTail(path string, maxLines int) []logEntry {
	if maxLines <= 0 {
		return nil
	}
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || info.Size() == 0 {
		return nil
	}
	// Generous per-line budget, capped so a huge log never stalls startup.
	budget := int64(min(maxLines*512, 16_000_000))
	offset := int64(0)
	if info.Size() > budget {
		offset = info.Size() - budget
	}
	buf := make([]byte, info.Size()-offset)
	n, _ := f.ReadAt(buf, offset)
	lines := strings.Split(string(buf[:n]), "\n")
	if offset > 0 && len(lines) > 0 {
		lines = lines[1:]
	}
	if len(lines) > 0 && lines[len(lines)-1] == "" {
		lines = lines[:len(lines)-1]
	}
	if len(lines) > maxLines {
		lines = lines[len(lines)-maxLines:]
	}
	out := make([]logEntry, 0, len(lines))
	for _, line := range lines {
		t, text := parseFileLine(line, info.ModTime())
		out = append(out, logEntry{Time: isoTime{t}, Text: text})
	}
	return out
}

func (s *logStore) updateLimits(maxLines, maxMB int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.maxLines = max(100, maxLines)
	s.maxBytes = max(1, maxMB) * 1_000_000
	s.trimLocked()
}

func (s *logStore) openFile() {
	_ = ensureDirs()
	path := logFile(s.serverID)
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return
	}
	info, _ := f.Stat()
	if info != nil {
		s.bytesWritten = int(info.Size())
	}
	s.file = f
}

func (s *logStore) writeToFile(entry logEntry) {
	if s.file == nil {
		return
	}
	n, err := s.file.WriteString(formatFileLine(entry.Text, entry.Time.Time))
	if err == nil {
		s.bytesWritten += n
	}
	if s.bytesWritten > s.maxBytes {
		s.rotate()
	}
}

func (s *logStore) rotate() {
	if s.file != nil {
		_ = s.file.Close()
		s.file = nil
	}
	path := logFile(s.serverID)
	previous := strings.TrimSuffix(path, ".log") + ".1.log"
	_ = os.Remove(previous)
	_ = os.Rename(path, previous)
	s.bytesWritten = 0
	s.openFile()
}

// removeFiles closes the log and deletes it with its rotated copy. Used when
// a temporary job is pruned, so finished jobs do not pile up on disk.
func (s *logStore) removeFiles() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.file != nil {
		_ = s.file.Close()
		s.file = nil
	}
	s.bytesWritten = 0
	path := logFile(s.serverID)
	_ = os.Remove(path)
	_ = os.Remove(strings.TrimSuffix(path, ".log") + ".1.log")
}

// temporaryLogServerID returns the job id for a temporary job log file name
// (tmp_ab12cd34.log or its rotated tmp_ab12cd34.1.log), or "" otherwise.
func temporaryLogServerID(name string) string {
	if !strings.HasPrefix(name, "tmp_") || !strings.HasSuffix(name, ".log") {
		return ""
	}
	id := strings.TrimSuffix(name, ".log")
	return strings.TrimSuffix(id, ".1")
}

// sweepTemporaryLogs deletes temporary job logs older than maxAge whose job is
// not live. Temporary jobs never survive a restart, so their logs would
// otherwise stay on disk forever.
func sweepTemporaryLogs(dir string, maxAge time.Duration, live map[string]bool, now time.Time) int {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0
	}
	removed := 0
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		id := temporaryLogServerID(entry.Name())
		if id == "" || live[id] {
			continue
		}
		info, err := entry.Info()
		if err != nil || now.Sub(info.ModTime()) < maxAge {
			continue
		}
		if os.Remove(filepath.Join(dir, entry.Name())) == nil {
			removed++
		}
	}
	return removed
}

func indexByte(b []byte, c byte) int {
	for i, v := range b {
		if v == c {
			return i
		}
	}
	return -1
}

func sanitizeLog(input string) string {
	var out []rune
	runes := []rune(input)
	for i := 0; i < len(runes); i++ {
		r := runes[i]
		if r == 0x1b {
			i++
			if i >= len(runes) {
				break
			}
			next := runes[i]
			switch next {
			case '[':
				i++
				for i < len(runes) && (runes[i] < 0x40 || runes[i] > 0x7e) {
					i++
				}
			case ']':
				i++
				for i < len(runes) {
					if runes[i] == 0x07 {
						break
					}
					if runes[i] == 0x1b && i+1 < len(runes) && runes[i+1] == '\\' {
						i++
						break
					}
					i++
				}
			}
			continue
		}
		if r == '\r' {
			out = out[:0]
			continue
		}
		if r == 0x07 || r == 0x08 {
			continue
		}
		out = append(out, r)
	}
	return string(out)
}
