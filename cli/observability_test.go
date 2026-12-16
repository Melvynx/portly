package main

import (
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"time"
)

var obsNow = time.Unix(2_000_000_000, 0)

func TestNormalizeScopePath(t *testing.T) {
	cases := map[string]string{
		"/private/tmp/portly-x/":    "/tmp/portly-x",
		"/private/var/folders/ab":   "/var/folders/ab",
		"/a/b/../c":                 "/a/c",
		"/nonexistent-portly/x/../": "/nonexistent-portly",
	}
	for in, want := range cases {
		if got := normalizeScopePath(in); got != want {
			t.Errorf("normalize(%q)=%q want %q", in, got, want)
		}
	}
	base := t.TempDir()
	realDir := filepath.Join(base, "real", "app")
	if err := os.MkdirAll(realDir, 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(base, "link")
	if err := os.Symlink(filepath.Join(base, "real"), link); err != nil {
		t.Fatal(err)
	}
	if normalizeScopePath(filepath.Join(link, "app")) != normalizeScopePath(realDir) {
		t.Fatal("a symlinked path must match its target")
	}
}

func TestPathContainsAndDepth(t *testing.T) {
	if !pathContains("/a/app", "/a/app/src") || !pathContains("/a/app", "/a/app") || pathContains("/a/app", "/a/application") {
		t.Fatal("containment must respect path boundaries")
	}
	if !pathContains("/", "/a") {
		t.Fatal("/ contains everything")
	}
	if d := matchDepth("/a/b/c", []string{"/a", "/a/b", "/x"}); d != 2 {
		t.Fatalf("depth=%d", d)
	}
	if d := matchDepth("/z", []string{"/a"}); d != -1 {
		t.Fatalf("depth=%d", d)
	}
}

func obsServer(id, project string, state ServerState, dir string) ServerStatus {
	return ServerStatus{ID: id, Name: id, ProjectID: project, ProjectName: project, Command: "run", Directory: dir, State: state, RestartCount: 1, Healthy: state == StateRunning}
}

func obsStatus() PortlyStatus {
	boom := "boom"
	api := obsServer("api", "mono", StateFailed, "/code/mono/apps/api")
	api.LastError = &boom
	site := obsServer("site", "web-only", StateStarting, "/code/mono/apps/web")
	site.StartedAt = ptrTime(obsNow.Add(-45 * time.Second))
	temp := obsServer("tmp_1", temporaryProjectID, StateRunning, "/code/mono/apps/web")
	yes := true
	temp.Temporary = &yes
	return PortlyStatus{
		Projects: []ProjectStatus{
			{ID: "mono", Name: "mono", Root: "/code/mono", Servers: []ServerStatus{obsServer("web", "mono", StateRunning, "/code/mono/apps/web"), api}},
			{ID: "web-only", Name: "web-only", Root: "/code/mono/apps/web", Servers: []ServerStatus{site}},
			{ID: "other", Name: "other", Root: "/code/other", Servers: []ServerStatus{obsServer("svc", "other", StateStopped, "/code/other")}},
		},
		TemporaryServers: []ServerStatus{temp},
	}
}

func projectIDs(s PortlyStatus) []string {
	out := []string{}
	for _, p := range s.Projects {
		out = append(out, p.ID)
	}
	return out
}

func allExist(string) bool { return true }

func TestStatusFilterEmptyIsIdentity(t *testing.T) {
	st := obsStatus()
	if got := (statusFilter{}).apply(st, obsNow, allExist); !reflect.DeepEqual(got, st) {
		t.Fatal("no filter must return the status unchanged")
	}
}

func TestStatusFilterHereKeepsDeepestProjects(t *testing.T) {
	st := obsStatus()
	deep := statusFilter{Path: "/code/mono/apps/web/src"}.apply(st, obsNow, allExist)
	if got := projectIDs(deep); !reflect.DeepEqual(got, []string{"mono", "web-only"}) {
		t.Fatalf("projects=%v", got)
	}
	if len(deep.TemporaryServers) != 1 {
		t.Fatalf("temporary=%v", deep.TemporaryServers)
	}
	root := statusFilter{Path: "/code/mono"}.apply(st, obsNow, allExist)
	if got := projectIDs(root); !reflect.DeepEqual(got, []string{"mono"}) || len(root.TemporaryServers) != 0 {
		t.Fatalf("projects=%v temps=%d", got, len(root.TemporaryServers))
	}
	if none := (statusFilter{Path: "/elsewhere"}).apply(st, obsNow, allExist); len(none.Projects) != 0 {
		t.Fatal("no project contains /elsewhere")
	}
}

func TestStatusFilterProblems(t *testing.T) {
	st := obsStatus()
	got := statusFilter{Problems: true}.apply(st, obsNow, func(p string) bool { return p != "/code/other" })
	var ids, reasons []string
	for _, p := range got.Projects {
		for _, s := range p.Servers {
			ids = append(ids, s.ID)
			reasons = append(reasons, *s.Problem)
		}
	}
	if !reflect.DeepEqual(ids, []string{"api", "site", "svc"}) {
		t.Fatalf("ids=%v", ids)
	}
	want := []string{"failed: boom", "starting for 45s", "directory missing: /code/other"}
	if !reflect.DeepEqual(reasons, want) {
		t.Fatalf("reasons=%v", reasons)
	}
	if len(got.TemporaryServers) != 0 {
		t.Fatal("a healthy temporary job is not a problem")
	}
	restarting := obsServer("r", "p", StateRestarting, "/x")
	exit1 := "exit 1"
	restarting.LastError = &exit1
	if r := serverProblem(restarting, obsNow, allExist); r != "crashed, restart 1: exit 1" {
		t.Fatalf("restarting=%q", r)
	}
	fresh := obsServer("s", "p", StateStarting, "/x")
	fresh.StartedAt = ptrTime(obsNow.Add(-5 * time.Second))
	if r := serverProblem(fresh, obsNow, allExist); r != "" {
		t.Fatalf("a fresh start is fine, got %q", r)
	}
}

func TestStatusFilterProjectAndServer(t *testing.T) {
	st := obsStatus()
	byProject := statusFilter{ProjectID: "other"}.apply(st, obsNow, allExist)
	if got := projectIDs(byProject); !reflect.DeepEqual(got, []string{"other"}) || len(byProject.TemporaryServers) != 0 {
		t.Fatalf("projects=%v", got)
	}
	byServer := statusFilter{ServerID: "api"}.apply(st, obsNow, allExist)
	if got := projectIDs(byServer); !reflect.DeepEqual(got, []string{"mono"}) || len(byServer.Projects[0].Servers) != 1 {
		t.Fatalf("projects=%v", got)
	}
	temp := statusFilter{ServerID: "tmp_1"}.apply(st, obsNow, allExist)
	if len(temp.Projects) != 0 || len(temp.TemporaryServers) != 1 {
		t.Fatal("server filter must reach temporary jobs")
	}
}

func obsEntries(texts ...string) []logEntry {
	out := make([]logEntry, len(texts))
	for i, text := range texts {
		out[i] = logEntry{Seq: i + 1, Time: isoTime{obsNow.Add(time.Duration(i) * time.Second)}, Text: text}
	}
	return out
}

func seqs(entries []logEntry) []int {
	out := []int{}
	for _, e := range entries {
		out = append(out, e.Seq)
	}
	return out
}

func texts(entries []logEntry) []string {
	out := []string{}
	for _, e := range entries {
		out = append(out, e.Text)
	}
	return out
}

func TestLogFilterTailAndCursor(t *testing.T) {
	var lines []string
	for i := 1; i <= 10; i++ {
		lines = append(lines, fmt.Sprintf("line %d", i))
	}
	all := obsEntries(lines...)
	q := newLogQuery()
	q.Lines = 3
	got, next := applyLogFilter(all, q)
	if !reflect.DeepEqual(seqs(got), []int{8, 9, 10}) || next != 10 {
		t.Fatalf("tail=%v next=%d", seqs(got), next)
	}
	q = newLogQuery()
	q.Lines, q.After = 2, 5
	got, next = applyLogFilter(all, q)
	if !reflect.DeepEqual(seqs(got), []int{6, 7}) || next != 7 {
		t.Fatalf("follow page=%v next=%d", seqs(got), next)
	}
	q = newLogQuery()
	q.After = 10
	if got, next = applyLogFilter(all, q); len(got) != 0 || next != 10 {
		t.Fatalf("caught up=%v next=%d", seqs(got), next)
	}
	q = newLogQuery()
	q.Lines, q.After = 2, 99
	if got, _ = applyLogFilter(all, q); !reflect.DeepEqual(seqs(got), []int{9, 10}) {
		t.Fatalf("stale cursor=%v", seqs(got))
	}
}

func TestLogFilterSinceAndRestart(t *testing.T) {
	all := obsEntries("old", "[portly] starting: npm run dev", "a", "[portly] starting: npm run dev", "b", "c")
	q := newLogQuery()
	q.Since = obsNow.Add(4 * time.Second)
	if got, _ := applyLogFilter(all, q); !reflect.DeepEqual(texts(got), []string{"b", "c"}) {
		t.Fatalf("since=%v", texts(got))
	}
	q = newLogQuery()
	q.SinceRestart = true
	if got, _ := applyLogFilter(all, q); !reflect.DeepEqual(texts(got), []string{"[portly] starting: npm run dev", "b", "c"}) {
		t.Fatalf("since restart=%v", texts(got))
	}
}

func TestLogFilterErrorsAndGrep(t *testing.T) {
	all := obsEntries(
		"ready", "compiling", "ok 1", "ok 2",
		"TypeError: x is undefined",
		"    at foo (/app/a.js:1:2)",
		"    at bar (/app/b.js:3:4)",
		"after 1", "after 2", "after 3",
		"npm ERR! code 1",
		"tail",
	)
	q := newLogQuery()
	q.Errors = true
	got, _ := applyLogFilter(all, q)
	want := []string{"ok 1", "ok 2", "TypeError: x is undefined", "    at foo (/app/a.js:1:2)", "    at bar (/app/b.js:3:4)",
		"after 1", "after 2", "after 3", "npm ERR! code 1", "tail"}
	if !reflect.DeepEqual(texts(got), want) {
		t.Fatalf("errors=%q", texts(got))
	}
	for _, line := range []string{"Error: nope", "Unhandled exception", "Traceback (most recent call last):", "panic: oops",
		"build failed", "✖ 1 problem", "⨯ Failed to compile", "npm ERR! missing", "FATAL boom"} {
		if !isErrorLine(line) {
			t.Errorf("not an error: %q", line)
		}
	}
	if isErrorLine("ready in 300 ms") || !isStackFrame(`  File "app.py", line 3`) || !isStackFrame("\tmain.go:12 +0x1d") || isStackFrame("at the end") {
		t.Fatal("pattern mismatch")
	}

	db := obsEntries("DB connected", "error: db timeout", "error: cache miss", "db idle")
	q = newLogQuery()
	q.Grep = "db"
	if got, _ := applyLogFilter(db, q); !reflect.DeepEqual(seqs(got), []int{1, 2, 4}) {
		t.Fatalf("grep=%v", seqs(got))
	}
	q.After = 1
	if got, _ := applyLogFilter(db, q); !reflect.DeepEqual(seqs(got), []int{2, 4}) {
		t.Fatalf("grep after=%v", seqs(got))
	}
}

func TestFileLineFormats(t *testing.T) {
	at := time.Unix(1_800_000_000, 250_000_000)
	line := strings.TrimSuffix(formatFileLine("hello world", at), "\n")
	got, text := parseFileLine(line, obsNow)
	if text != "hello world" || !got.Equal(at) {
		t.Fatalf("round trip %v %q", got, text)
	}
	// Swift writes the same layout.
	if swift, _ := parseFileLine("2026-12-16T10:04:05.123Z x", obsNow); swift.UnixMilli() != time.Date(2026, 12, 16, 10, 4, 5, 123_000_000, time.UTC).UnixMilli() {
		t.Fatalf("swift stamp=%v", swift)
	}
	paris, _ := time.LoadLocation("Europe/Paris")
	modified := time.Date(2026, 12, 16, 1, 0, 0, 0, paris)
	legacy, text := parseFileLine("23:59:30 late line", modified)
	if text != "late line" || legacy.Day() != 15 {
		t.Fatalf("legacy=%v %q", legacy, text)
	}
	if bare, text := parseFileLine("no stamp here", modified); text != "no stamp here" || !bare.Equal(modified) {
		t.Fatalf("bare=%v %q", bare, text)
	}
}

func TestLogStoreReloadsHistory(t *testing.T) {
	t.Setenv("PORTLY_HOME", t.TempDir())
	_ = ensureDirs()
	var b strings.Builder
	for i := 1; i <= 150; i++ {
		b.WriteString(formatFileLine(fmt.Sprintf("line %d", i), obsNow.Add(time.Duration(i)*time.Second)))
	}
	if err := os.WriteFile(logFile("srv_reload"), []byte(b.String()), 0o644); err != nil {
		t.Fatal(err)
	}
	store := newLogStore("srv_reload", 100, 1)
	store.note("after relaunch")
	got := store.tail(3)
	if !reflect.DeepEqual(got, []string{"line 149", "line 150", "[portly] after relaunch"}) {
		t.Fatalf("tail=%v", got)
	}
	entries, next := store.query(logQuery{Lines: 2, After: -1})
	if next != entries[len(entries)-1].Seq || entries[0].Time.Unix() != obsNow.Add(150*time.Second).Unix() {
		t.Fatalf("entries=%+v next=%d", entries, next)
	}
}

func TestParseLogQuery(t *testing.T) {
	q, err := parseLogQuery(url.Values{"tail": {"50"}, "since": {"1700000000"}, "sinceRestart": {"1"}, "errors": {"true"}, "grep": {"db"}})
	if err != nil || q.Lines != 50 || q.Since.Unix() != 1_700_000_000 || !q.SinceRestart || !q.Errors || q.Grep != "db" || q.After != -1 {
		t.Fatalf("q=%+v err=%v", q, err)
	}
	if q, _ := parseLogQuery(url.Values{"after": {"12"}}); q.After != 12 || q.Lines != maximumLogLines {
		t.Fatalf("follow q=%+v", q)
	}
	if _, err := parseLogQuery(url.Values{"since": {"5m"}}); err == nil {
		t.Fatal("since must be unix seconds")
	}
}

func TestEventStoreRingAndFilters(t *testing.T) {
	s := newEventStore(3)
	for i := 1; i <= 5; i++ {
		s.record("s"+strconv.Itoa(i%2), "p/s", EventStarted, strconv.Itoa(i))
	}
	resp, _ := s.response(0, "")
	evSeqs := func(r eventsResponse) []int {
		out := []int{}
		for _, e := range r.Events {
			out = append(out, e.Seq)
		}
		return out
	}
	if !reflect.DeepEqual(evSeqs(resp), []int{3, 4, 5}) || resp.NextSeq != 5 {
		t.Fatalf("ring=%v next=%d", evSeqs(resp), resp.NextSeq)
	}
	if resp, _ = s.response(3, ""); !reflect.DeepEqual(evSeqs(resp), []int{4, 5}) {
		t.Fatalf("after=%v", evSeqs(resp))
	}
	if resp, _ = s.response(0, "s1"); !reflect.DeepEqual(evSeqs(resp), []int{3, 5}) {
		t.Fatalf("server=%v", evSeqs(resp))
	}
	if resp, _ = s.response(42, ""); !reflect.DeepEqual(evSeqs(resp), []int{3, 4, 5}) {
		t.Fatalf("stale cursor=%v", evSeqs(resp))
	}
	s.observeDiagnosis("a", "p/a", nil)
	msg := "port drift"
	s.observeDiagnosis("a", "p/a", &msg)
	s.observeDiagnosis("a", "p/a", &msg)
	if resp, _ = s.response(5, ""); len(resp.Events) != 1 || resp.Events[0].Type != EventDiagnosis {
		t.Fatalf("diagnosis events=%+v", resp.Events)
	}
}

func TestEventStoreWaitHoldsUntilMatchingEvent(t *testing.T) {
	s := newEventStore(10)
	s.record("a", "p/a", EventStarted, "go")
	if resp := s.wait(0, "", 30*time.Second, nil); len(resp.Events) != 1 {
		t.Fatal("existing events answer at once")
	}
	done := make(chan eventsResponse, 1)
	go func() { done <- s.wait(1, "a", 5*time.Second, nil) }()
	time.Sleep(50 * time.Millisecond)
	s.record("b", "p/b", EventHealthy, "other")
	select {
	case <-done:
		t.Fatal("an event for another server must not release the wait")
	case <-time.After(50 * time.Millisecond):
	}
	s.record("a", "p/a", EventHealthy, "up")
	select {
	case resp := <-done:
		if len(resp.Events) != 1 || resp.Events[0].Type != EventHealthy || resp.NextSeq != 3 {
			t.Fatalf("resp=%+v", resp)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("wait was not released")
	}
	start := time.Now()
	if resp := s.wait(3, "", 200*time.Millisecond, nil); len(resp.Events) != 0 || time.Since(start) < 150*time.Millisecond {
		t.Fatal("timeout must return an empty page after the wait")
	}
}

func TestUntilEvaluation(t *testing.T) {
	cases := []struct {
		target, typ string
		want        untilOutcome
	}{
		{"healthy", EventHealthy, untilReached},
		{"healthy", EventFailed, untilFailed},
		{"healthy", EventTempTimedOut, untilFailed},
		{"healthy", EventStarted, untilPending},
		{"healthy", EventStopped, untilFailed},
		{"failed", EventTempFailed, untilReached},
		{"failed", EventHealthy, untilPending},
		{"stopped", EventIdleStopped, untilReached},
		{"stopped", EventTempSucceeded, untilReached},
		{"stopped", EventFailed, untilFailed},
	}
	for _, c := range cases {
		if got := evaluateUntilEvent(c.target, c.typ); got != c.want {
			t.Errorf("%s/%s=%d want %d", c.target, c.typ, got, c.want)
		}
	}
	if evaluateUntilStatus("healthy", obsServer("a", "p", StateRunning, "/")) != untilReached ||
		evaluateUntilStatus("healthy", obsServer("a", "p", StateStarting, "/")) != untilPending ||
		evaluateUntilStatus("healthy", obsServer("a", "p", StateFailed, "/")) != untilFailed ||
		evaluateUntilStatus("healthy", obsServer("a", "p", StateStopped, "/")) != untilFailed ||
		evaluateUntilStatus("stopped", obsServer("a", "p", StateStopped, "/")) != untilReached ||
		evaluateUntilStatus("failed", obsServer("a", "p", StateFailed, "/")) != untilReached {
		t.Fatal("status evaluation mismatch")
	}
}

func TestRuntimeEmitsLifecycleEvents(t *testing.T) {
	t.Setenv("PORTLY_HOME", t.TempDir())
	events := newEventStore(100)
	ok := newTemporaryTestRuntime(t, "true", 60)
	ok.events = events
	ok.start()
	waitUntil(t, 5*time.Second, func() bool { return ok.jobStatus().State.isFinished() })
	bad := newTemporaryTestRuntime(t, "exit 3", 60)
	bad.events = events
	bad.start()
	waitUntil(t, 5*time.Second, func() bool { return bad.jobStatus().State.isFinished() })

	resp, _ := events.response(0, "")
	var types []string
	for _, ev := range resp.Events {
		types = append(types, ev.Type)
		if ev.Server != "Temporary/job" {
			t.Fatalf("server=%q", ev.Server)
		}
	}
	want := []string{EventStarted, EventTempSucceeded, EventStarted, EventTempFailed}
	if !reflect.DeepEqual(types, want) {
		t.Fatalf("types=%v want %v", types, want)
	}
}
