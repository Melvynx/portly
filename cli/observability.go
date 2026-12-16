package main

// Agent-facing read models: scoped status, structured logs and lifecycle
// events. Mirrors Sources/PortlyCore/Observability.swift rule for rule.

import (
	"fmt"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

// ---- Path scope (status --here) ----

// normalizeScopePath returns an absolute, tilde-expanded, symlink-resolved
// path without a trailing slash. /private/tmp, /private/var and /private/etc
// fold to their short form so /tmp/x and /private/tmp/x compare equal.
func normalizeScopePath(path string) string {
	p := filepath.Clean(expandPath(path))
	if !filepath.IsAbs(p) {
		if abs, err := filepath.Abs(p); err == nil {
			p = abs
		}
	}
	if resolved, err := filepath.EvalSymlinks(p); err == nil {
		p = resolved
	}
	for _, prefix := range []string{"/private/tmp", "/private/var", "/private/etc"} {
		if p == prefix || strings.HasPrefix(p, prefix+"/") {
			p = strings.TrimPrefix(p, "/private")
			break
		}
	}
	return p
}

// pathContains reports whether path is root or inside it. Both normalized.
func pathContains(root, path string) bool {
	if root == "/" {
		return strings.HasPrefix(path, "/")
	}
	return path == root || strings.HasPrefix(path, root+"/")
}

// matchDepth returns the component count of the deepest candidate containing
// path, or -1 when none does.
func matchDepth(path string, candidates []string) int {
	best := -1
	for _, c := range candidates {
		if c == "" || !pathContains(c, path) {
			continue
		}
		depth := len(strings.FieldsFunc(c, func(r rune) bool { return r == '/' }))
		if depth > best {
			best = depth
		}
	}
	return best
}

// ---- Status filters ----

type statusFilter struct {
	Path      string
	ProjectID string
	ServerID  string
	Problems  bool
}

// slowStart: a server stuck in starting longer than this counts as a problem.
const slowStart = 30 * time.Second

func (f statusFilter) empty() bool {
	return f.Path == "" && f.ProjectID == "" && f.ServerID == "" && !f.Problems
}

// serverProblem says why a server needs attention, or "" when it is fine.
func serverProblem(s ServerStatus, now time.Time, exists func(string) bool) string {
	detail := func(base string) string {
		if s.LastError != nil && strings.TrimSpace(*s.LastError) != "" {
			return base + ": " + strings.TrimSpace(*s.LastError)
		}
		return base
	}
	switch s.State {
	case StateFailed:
		if s.TimedOut != nil && *s.TimedOut {
			return detail("timed out")
		}
		return detail("failed")
	case StateUnhealthy:
		return detail("unhealthy")
	case StateRestarting:
		return detail(fmt.Sprintf("crashed, restart %d", s.RestartCount))
	case StateStarting:
		if s.StartedAt != nil && !s.StartedAt.IsZero() && now.Sub(s.StartedAt.Time) >= slowStart {
			return detail(fmt.Sprintf("starting for %ds", int(now.Sub(s.StartedAt.Time).Seconds())))
		}
	}
	// A finished temporary job's scratch folder may be gone on purpose.
	if (s.Temporary == nil || !*s.Temporary) && !exists(s.Directory) {
		return "directory missing: " + s.Directory
	}
	return ""
}

func (f statusFilter) apply(status PortlyStatus, now time.Time, exists func(string) bool) PortlyStatus {
	if f.empty() {
		return status
	}
	serverLevel := f.Problems || f.ServerID != ""
	keep := func(servers []ServerStatus) []ServerStatus {
		out := make([]ServerStatus, 0, len(servers))
		for _, s := range servers {
			if f.ServerID != "" && s.ID != f.ServerID {
				continue
			}
			if f.Problems {
				reason := serverProblem(s, now, exists)
				if reason == "" {
					continue
				}
				s.Problem = &reason
			}
			out = append(out, s)
		}
		return out
	}

	projects := status.Projects
	temporary := status.TemporaryServers
	if f.ProjectID != "" {
		filtered := []ProjectStatus{}
		for _, p := range projects {
			if p.ID == f.ProjectID {
				filtered = append(filtered, p)
			}
		}
		projects = filtered
		temporary = nil
	}
	if f.Path != "" {
		target := normalizeScopePath(f.Path)
		depths := make([]int, len(projects))
		deepest := -1
		for i, p := range projects {
			candidates := []string{normalizeScopePath(p.Root)}
			for _, s := range p.Servers {
				candidates = append(candidates, normalizeScopePath(s.Directory))
			}
			depths[i] = matchDepth(target, candidates)
			if depths[i] > deepest {
				deepest = depths[i]
			}
		}
		filtered := []ProjectStatus{}
		for i, p := range projects {
			if deepest >= 0 && depths[i] == deepest {
				filtered = append(filtered, p)
			}
		}
		projects = filtered
		temps := []ServerStatus{}
		for _, s := range temporary {
			if pathContains(normalizeScopePath(s.Directory), target) {
				temps = append(temps, s)
			}
		}
		temporary = temps
	}

	result := status
	result.Projects = make([]ProjectStatus, 0, len(projects))
	for _, p := range projects {
		p.Servers = keep(p.Servers)
		if serverLevel && len(p.Servers) == 0 {
			continue
		}
		result.Projects = append(result.Projects, p)
	}
	result.TemporaryServers = keep(temporary)
	return result
}

// ---- Logs ----

type logEntry struct {
	Seq  int     `json:"seq"`
	Time isoTime `json:"time"`
	Text string  `json:"text"`
}

type logQuery struct {
	Lines        int
	Since        time.Time
	After        int // -1 when absent
	SinceRestart bool
	Errors       bool
	Grep         string
}

const (
	defaultLogLines  = 200
	maximumLogLines  = 10_000
	spawnMarker      = "[portly] starting: "
	errorContext     = 2
	maxStackFrames   = 60
	fileStampLayout  = "2006-01-02T15:04:05.000Z07:00"
	legacyStampWidth = 8
)

func newLogQuery() logQuery { return logQuery{Lines: defaultLogLines, After: -1} }

// applyLogFilter returns the selected entries and the cursor to pass as
// after next time.
func applyLogFilter(all []logEntry, q logQuery) ([]logEntry, int) {
	lastSeq := 0
	if len(all) > 0 {
		lastSeq = all[len(all)-1].Seq
	}
	after := q.After
	// A cursor past the newest line comes from an earlier run: start over.
	if after > lastSeq {
		after = -1
	}
	entries := all
	if q.SinceRestart {
		for i := len(entries) - 1; i >= 0; i-- {
			if strings.HasPrefix(entries[i].Text, spawnMarker) {
				entries = entries[i:]
				break
			}
		}
	}
	if !q.Since.IsZero() {
		i := 0
		for i < len(entries) && entries[i].Time.Before(q.Since) {
			i++
		}
		entries = entries[i:]
	}
	if after >= 0 {
		i := 0
		for i < len(entries) && entries[i].Seq <= after {
			i++
		}
		entries = entries[i:]
	}
	selected := append([]logEntry(nil), entries...)
	if q.Errors {
		selected = errorSlices(selected)
	}
	if q.Grep != "" {
		needle := strings.ToLower(q.Grep)
		filtered := selected[:0]
		for _, e := range selected {
			if strings.Contains(strings.ToLower(e.Text), needle) {
				filtered = append(filtered, e)
			}
		}
		selected = filtered
	}
	limit := q.Lines
	if limit < 1 {
		limit = 1
	}
	if limit > maximumLogLines {
		limit = maximumLogLines
	}
	if len(selected) <= limit {
		return selected, lastSeq
	}
	if after >= 0 {
		page := selected[:limit]
		return page, page[len(page)-1].Seq
	}
	return selected[len(selected)-limit:], lastSeq
}

func isErrorLine(text string) bool {
	lower := strings.ToLower(text)
	for _, w := range []string{"error", "exception", "panic", "failed", "fatal"} {
		if strings.Contains(lower, w) {
			return true
		}
	}
	for _, t := range []string{"ERR!", "Traceback", "✖", "⨯"} {
		if strings.Contains(text, t) {
			return true
		}
	}
	return false
}

var stackFileRef = regexp.MustCompile(`\.\w+:\d+`)

// isStackFrame matches JS/Java "at …", Python `File "…"`, Go "file.go:12"
// and "goroutine N" lines.
func isStackFrame(text string) bool {
	trimmed := strings.TrimLeft(text, " \t")
	indented := len(trimmed) < len(text)
	if indented && (strings.HasPrefix(trimmed, "at ") || strings.HasPrefix(trimmed, "File \"") || strings.HasPrefix(trimmed, "...")) {
		return true
	}
	if indented && stackFileRef.MatchString(trimmed) {
		return true
	}
	return strings.HasPrefix(text, "goroutine ") || strings.HasPrefix(text, "Caused by:")
}

// errorSlices keeps error lines with their stack frames and errorContext
// lines on both sides, in order, without duplicates.
func errorSlices(entries []logEntry) []logEntry {
	include := make([]bool, len(entries))
	for i := 0; i < len(entries); {
		if !isErrorLine(entries[i].Text) {
			i++
			continue
		}
		end, frames := i, 0
		for end+1 < len(entries) && frames < maxStackFrames && isStackFrame(entries[end+1].Text) {
			end++
			frames++
		}
		lo := max(0, i-errorContext)
		hi := min(len(entries)-1, end+errorContext)
		for j := lo; j <= hi; j++ {
			include[j] = true
		}
		i = end + 1
	}
	out := []logEntry{}
	for i, e := range entries {
		if include[i] {
			out = append(out, e)
		}
	}
	return out
}

// formatFileLine is one line of the on-disk log: "2026-12-16T10:04:05.123Z text".
func formatFileLine(text string, at time.Time) string {
	return at.UTC().Format(fileStampLayout) + " " + text + "\n"
}

// parseFileLine reads a log file line. Older files stamped only HH:MM:SS get
// the date of fallback (the file's modification time), the day before when
// that would land in the future. Unstamped lines get fallback.
func parseFileLine(line string, fallback time.Time) (time.Time, string) {
	stamp, text, ok := strings.Cut(line, " ")
	if !ok {
		return fallback, line
	}
	for _, layout := range []string{time.RFC3339Nano, time.RFC3339} {
		if t, err := time.Parse(layout, stamp); err == nil {
			return t, text
		}
	}
	if len(stamp) == legacyStampWidth {
		if clock, err := time.ParseInLocation("15:04:05", stamp, fallback.Location()); err == nil {
			y, m, d := fallback.Date()
			t := time.Date(y, m, d, clock.Hour(), clock.Minute(), clock.Second(), 0, fallback.Location())
			if t.After(fallback.Add(time.Minute)) {
				t = t.AddDate(0, 0, -1)
			}
			return t, text
		}
	}
	return fallback, line
}

// ---- Events ----

const (
	EventStarted        = "started"
	EventHealthy        = "healthy"
	EventUnhealthy      = "unhealthy"
	EventCrashed        = "crashed"
	EventRestarted      = "restarted"
	EventStopped        = "stopped"
	EventFailed         = "failed"
	EventIdleStopped    = "idleStopped"
	EventMemoryRestart  = "memoryRestart"
	EventStartupTimeout = "startupTimeout"
	EventDiagnosis      = "diagnosis"
	EventTempSucceeded  = "tempSucceeded"
	EventTempFailed     = "tempFailed"
	EventTempTimedOut   = "tempTimedOut"
)

const (
	defaultEventCapacity = 2000
	maxEventWait         = 60 * time.Second
)

type portlyEvent struct {
	Seq      int     `json:"seq"`
	Time     isoTime `json:"time"`
	Server   string  `json:"server"`
	ServerID string  `json:"serverID"`
	Type     string  `json:"type"`
	Message  string  `json:"message"`
}

type eventsResponse struct {
	Events  []portlyEvent `json:"events"`
	NextSeq int           `json:"nextSeq"`
}

// eventStore is a fixed-size, thread-safe history of lifecycle events with
// a broadcast channel for long-poll waiters.
type eventStore struct {
	mu        sync.Mutex
	capacity  int
	events    []portlyEvent
	lastSeq   int
	changed   chan struct{}
	diagnoses map[string]string
}

func newEventStore(capacity int) *eventStore {
	return &eventStore{capacity: max(1, capacity), changed: make(chan struct{}), diagnoses: map[string]string{}}
}

func (s *eventStore) record(serverID, server, typ, message string) portlyEvent {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.lastSeq++
	ev := portlyEvent{Seq: s.lastSeq, Time: isoTime{time.Now()}, Server: server, ServerID: serverID, Type: typ, Message: message}
	s.events = append(s.events, ev)
	if len(s.events) > s.capacity {
		s.events = append([]portlyEvent(nil), s.events[len(s.events)-s.capacity:]...)
	}
	close(s.changed)
	s.changed = make(chan struct{})
	return ev
}

// observeDiagnosis records a diagnosis event when a server's diagnosis
// appears or changes.
func (s *eventStore) observeDiagnosis(serverID, server string, diagnosis *string) {
	current := ""
	if diagnosis != nil {
		current = *diagnosis
	}
	s.mu.Lock()
	previous := s.diagnoses[serverID]
	s.diagnoses[serverID] = current
	s.mu.Unlock()
	if current != "" && current != previous {
		s.record(serverID, server, EventDiagnosis, current)
	}
}

// response returns events after seq (all of them when seq is from an earlier
// run), optionally for one server, and the channel closed by the next event.
func (s *eventStore) response(after int, serverID string) (eventsResponse, chan struct{}) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if after > s.lastSeq {
		after = 0
	}
	out := []portlyEvent{}
	for _, ev := range s.events {
		if ev.Seq > after && (serverID == "" || ev.ServerID == serverID) {
			out = append(out, ev)
		}
	}
	return eventsResponse{Events: out, NextSeq: s.lastSeq}, s.changed
}

// wait answers at once when events newer than after exist, otherwise blocks
// the calling goroutine until one arrives, wait elapses or done closes.
func (s *eventStore) wait(after int, serverID string, wait time.Duration, done <-chan struct{}) eventsResponse {
	if wait > maxEventWait {
		wait = maxEventWait
	}
	resp, changed := s.response(after, serverID)
	if len(resp.Events) > 0 || wait <= 0 {
		return resp
	}
	cursor := resp.NextSeq
	timer := time.NewTimer(wait)
	defer timer.Stop()
	for {
		select {
		case <-changed:
			resp, changed = s.response(cursor, serverID)
			if len(resp.Events) > 0 {
				return resp
			}
		case <-timer.C:
			resp, _ = s.response(cursor, serverID)
			return resp
		case <-done:
			resp, _ = s.response(cursor, serverID)
			return resp
		}
	}
}

// ---- events --until ----

type untilOutcome int

const (
	untilPending untilOutcome = iota
	untilReached
	untilFailed
)

var untilFailureTypes = map[string]bool{EventFailed: true, EventTempFailed: true, EventTempTimedOut: true}

// untilStopTypes are final stops only: the stop half of a restart is never reported.
var untilStopTypes = map[string]bool{EventStopped: true, EventIdleStopped: true, EventTempSucceeded: true}

func validUntil(target string) bool {
	return target == "healthy" || target == "failed" || target == "stopped"
}

// evaluateUntilEvent decides whether an event ends `events --until target`.
func evaluateUntilEvent(target, typ string) untilOutcome {
	switch target {
	case "healthy":
		if typ == EventHealthy {
			return untilReached
		}
		if untilFailureTypes[typ] || untilStopTypes[typ] {
			return untilFailed
		}
	case "failed":
		if untilFailureTypes[typ] {
			return untilReached
		}
	case "stopped":
		if untilStopTypes[typ] {
			return untilReached
		}
		if untilFailureTypes[typ] {
			return untilFailed
		}
	}
	return untilPending
}

// evaluateUntilStatus: the current state may already settle it (kubectl-wait
// semantics).
func evaluateUntilStatus(target string, s ServerStatus) untilOutcome {
	switch target {
	case "healthy":
		if s.State == StateRunning && s.Healthy {
			return untilReached
		}
		if s.State == StateFailed || s.State == StateStopped {
			return untilFailed
		}
	case "failed":
		if s.State == StateFailed {
			return untilReached
		}
	case "stopped":
		if s.State == StateStopped {
			return untilReached
		}
		if s.State == StateFailed {
			return untilFailed
		}
	}
	return untilPending
}
