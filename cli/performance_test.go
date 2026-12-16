package main

import (
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
)

func BenchmarkFullLog(b *testing.B) {
	b.Setenv("PORTLY_HOME", b.TempDir())
	store := newLogStore("bench", 5000, 100)
	defer store.removeFiles()
	chunk := []byte(strings.Repeat("GET /api/health 200 in 17ms\r\n", 100))
	for i := 0; i < 50; i++ {
		store.appendBytes(chunk)
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		store.appendBytes(chunk)
	}
}

func BenchmarkIdleMetrics(b *testing.B) {
	for i := 0; i < b.N; i++ {
		sampleMetrics(nil)
	}
}

func TestWrappedTailAndResize(t *testing.T) {
	store := &logStore{maxLines: 100}
	if got := store.tail(3); got == nil || len(got) != 0 {
		t.Fatalf("expected an empty JSON array, got %#v", got)
	}
	check := func(count, start, end int) {
		t.Helper()
		expected := make([]string, 0, end-start)
		for i := start; i < end; i++ {
			expected = append(expected, strconv.Itoa(i))
		}
		if got := store.tail(count); !slices.Equal(got, expected) {
			t.Fatalf("tail(%d) = %v, want %v", count, got, expected)
		}
	}
	for i := 0; i < 211; i++ {
		store.emit(strconv.Itoa(i))
	}
	check(0, 210, 211)
	check(15, 196, 211)
	check(1000, 111, 211)
	store.updateLimits(120, 1)
	for i := 211; i < 247; i++ {
		store.emit(strconv.Itoa(i))
	}
	check(120, 127, 247)
	store.updateLimits(100, 1)
	store.emit("247")
	check(120, 148, 248)
}

func TestFootprintOnlyForManagedTrees(t *testing.T) {
	roots := map[int]struct{}{10: {}, 12: {}}
	rows := []procRecord{
		{PID: 10, ParentPID: 1, RSSBytes: 20, FromProc: true},
		{PID: 11, ParentPID: 10, RSSBytes: 30, FromProc: true},
		{PID: 12, ParentPID: 10, RSSBytes: 40, FromProc: true},
		{PID: 13, ParentPID: 12, RSSBytes: 50}, // ps fallback
		{PID: 14, ParentPID: 1, FromProc: true},
		{PID: 15, ParentPID: 15, FromProc: true},
	}
	var scanned []int
	got := aggregateMetrics(roots, rows, func(pid int, rss uint64) uint64 {
		scanned = append(scanned, pid)
		return rss / 2
	})
	if !slices.Equal(scanned, []int{10, 11, 12}) || len(got) != 2 ||
		got[10].MemoryBytes != 25 || got[10].ResidentMemoryBytes != 50 ||
		got[12].MemoryBytes != 70 || got[12].ProcessCount != 2 {
		t.Fatalf("scanned %v, totals %+v", scanned, got)
	}
	if got := sampleMetrics(nil); len(got) != 0 {
		t.Fatalf("idle totals: %+v", got)
	}
}

func TestReadDoesNotPing(t *testing.T) {
	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		writeOK(w, map[string]string{"path": r.URL.Path})
	}))
	defer srv.Close()
	c := &portlyClient{base: srv.URL, http: srv.Client()}
	var data map[string]string
	if err := c.get("status", &data); err != nil || data["path"] != "/status" || requests.Load() != 1 {
		t.Fatalf("GET status: %v %v (%d requests)", data, err, requests.Load())
	}
	if err := c.post("test", struct{}{}, &data); err != nil || data["path"] != "/test" || requests.Load() != 3 {
		t.Fatalf("POST: %v %v (%d requests)", data, err, requests.Load())
	}
}

func TestRingQueryKeepsSequenceCursors(t *testing.T) {
	store := &logStore{maxLines: 100}
	seqs := func(entries []logEntry) []int {
		out := make([]int, len(entries))
		for i, e := range entries {
			out[i] = e.Seq
		}
		return out
	}
	for i := 0; i < 150; i++ {
		store.emit("line " + strconv.Itoa(i))
	}
	all := newLogQuery()
	all.Lines = maximumLogLines
	entries, next := store.query(all)
	if len(entries) != 100 || entries[0].Seq != 51 || entries[0].Text != "line 50" || next != 150 {
		t.Fatalf("wrapped query: first %+v, %d entries, next %d", entries[0], len(entries), next)
	}
	follow := func(after, lines int) ([]logEntry, int) {
		q := newLogQuery()
		q.After, q.Lines = after, lines
		return store.query(q)
	}
	if got, next := follow(150, 10); len(got) != 0 || next != 150 {
		t.Fatalf("idle follow: %v next %d", got, next)
	}
	store.emit(spawnMarker + "npm run dev")
	for i := 150; i < 155; i++ {
		store.emit("line " + strconv.Itoa(i))
	}
	page, next := follow(150, 3)
	if !slices.Equal(seqs(page), []int{151, 152, 153}) || next != 153 {
		t.Fatalf("page: %v next %d", seqs(page), next)
	}
	if rest, next := follow(next, 100); !slices.Equal(seqs(rest), []int{154, 155, 156}) || next != 156 {
		t.Fatalf("rest: %v next %d", seqs(rest), next)
	}
	for _, stale := range []int{3, 9999} {
		if got, _ := follow(stale, maximumLogLines); len(got) != 100 {
			t.Fatalf("stale cursor %d: %d entries", stale, len(got))
		}
	}
	restart := newLogQuery()
	restart.After, restart.SinceRestart = 140, true
	if got, _ := store.query(restart); len(got) != 6 || got[0].Text != spawnMarker+"npm run dev" {
		t.Fatalf("since restart after cursor: %v", seqs(got))
	}
}
