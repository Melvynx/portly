package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func dtPtr[T any](v T) *T { return &v }

func dtServer(id, name, command string, port int) ServerConfig {
	s := newServerConfig(name, command)
	s.ID = id
	if port != 0 {
		s.Port = dtPtr(port)
	}
	return s
}

func dtProject(name, root string, servers ...ServerConfig) Project {
	p := newProject(name, root)
	p.Servers = servers
	return p
}

// dtFacts returns facts where only `dirs` exist and only `executables` run.
func dtFacts(dirs []string, executables []string) doctorFacts {
	f := defaultDoctorFacts()
	f.Now = time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	f.Home = "/home/me"
	f.LogsDir = "/home/me/.config/portly/logs"
	dirSet := map[string]bool{}
	for _, d := range dirs {
		dirSet[d] = true
	}
	exeSet := map[string]bool{}
	for _, e := range executables {
		exeSet[e] = true
	}
	f.DirExists = func(p string) bool { return dirSet[p] }
	f.IsExecutable = func(p string) bool { return exeSet[p] }
	f.ResolvePath = func(p string) string { return strings.TrimSuffix(p, "/") }
	return f
}

func kinds(issues []doctorIssue) []string {
	var out []string
	for _, i := range issues {
		out = append(out, i.Kind+":"+i.Target)
	}
	return out
}

func TestDoctorMissingDirectory(t *testing.T) {
	cfg := PortlyConfig{Projects: []Project{
		dtProject("gone", "/nope", dtServer("srv_a", "web", "pnpm dev", 3000)),
		dtProject("app", "/work/app",
			dtServer("srv_b", "web", "pnpm dev", 3001),
			func() ServerConfig {
				s := dtServer("srv_c", "api", "pnpm api", 3002)
				s.Directory = dtPtr("packages/api")
				return s
			}(),
		),
	}}
	issues := doctorMissingDirectories(cfg, dtFacts([]string{"/work/app"}, nil))
	if len(issues) != 2 {
		t.Fatalf("want 2 issues, got %v", kinds(issues))
	}
	if issues[0].Target != "gone" || issues[0].Severity != doctorError || issues[0].Fix != "portly remove --project gone" {
		t.Fatalf("project issue wrong: %+v", issues[0])
	}
	if issues[1].Target != "app/api" || !strings.Contains(issues[1].Message, "/work/app/packages/api") ||
		issues[1].Fix != "portly update-server app/api --directory <path>" {
		t.Fatalf("server issue wrong: %+v", issues[1])
	}
}

func TestDoctorDuplicateProjectPath(t *testing.T) {
	cfg := PortlyConfig{Projects: []Project{
		dtProject("sav", "/work/sav"),
		dtProject("sav copy", "/work/sav/", dtServer("srv_x", "palette", "pnpm dev", 0)),
		dtProject("other", "/work/other"),
	}}
	issues := doctorDuplicateProjectPaths(cfg, dtFacts(nil, nil))
	if len(issues) != 1 || issues[0].Target != "sav copy" || issues[0].Severity != doctorWarning {
		t.Fatalf("got %+v", issues)
	}
	if issues[0].Fix != "portly remove --project 'sav copy'" || !strings.Contains(issues[0].Message, "Re-add its 1 server to sav") {
		t.Fatalf("fix/message wrong: %+v", issues[0])
	}
}

func TestDoctorScratchpadPath(t *testing.T) {
	cfg := PortlyConfig{Projects: []Project{
		dtProject("demo", "/private/tmp/demo", dtServer("srv_a", "web", "pnpm dev", 0)),
		dtProject("app", "/work/app", func() ServerConfig {
			s := dtServer("srv_b", "preview", "pnpm dev", 0)
			s.Directory = dtPtr("/Users/me/x/claude-501/abc/scratchpad/preview")
			return s
		}(), dtServer("srv_c", "web", "pnpm dev", 0)),
	}}
	issues := doctorScratchpadPaths(cfg, dtFacts(nil, nil))
	got := kinds(issues)
	if len(got) != 2 || got[0] != "scratchpadPath:demo" || got[1] != "scratchpadPath:app/preview" {
		t.Fatalf("got %v", got)
	}
	if issues[1].Fix != "portly remove app/preview" {
		t.Fatalf("fix wrong: %s", issues[1].Fix)
	}
	for _, p := range []string{"/tmp", "/var/folders/xy/T/a", "/x/claude-501/y"} {
		if !isScratchPath(p) {
			t.Fatalf("%s should be scratch", p)
		}
	}
	for _, p := range []string{"/tmpx/a", "/work/claude-code/app", "/home/me/app"} {
		if isScratchPath(p) {
			t.Fatalf("%s should not be scratch", p)
		}
	}
}

func TestDoctorPortConflict(t *testing.T) {
	cfg := PortlyConfig{Projects: []Project{
		dtProject("a", "/a", dtServer("srv_1", "web", "pnpm dev", 3000)),
		dtProject("b", "/b", dtServer("srv_2", "web", "pnpm dev", 3000), dtServer("srv_3", "api", "x", 3001)),
	}}
	facts := dtFacts(nil, nil)
	facts.Listeners = map[int]doctorListener{3002: {PID: 9, Command: "node"}}
	issues := doctorPortConflicts(cfg, facts)
	if len(issues) != 1 || issues[0].Target != "b/web" || issues[0].Severity != doctorError {
		t.Fatalf("got %+v", issues)
	}
	// 3001 is configured and 3002 is occupied, so the suggestion skips both.
	if issues[0].Fix != "portly update-server b/web --port 3003" {
		t.Fatalf("fix wrong: %s", issues[0].Fix)
	}
}

func TestDoctorExternalPortOccupant(t *testing.T) {
	cfg := PortlyConfig{Projects: []Project{dtProject("a", "/a",
		dtServer("srv_stopped", "web", "pnpm dev", 3000),
		dtServer("srv_running", "api", "pnpm api", 3001),
		dtServer("srv_free", "docs", "pnpm docs", 3002),
		dtServer("srv_temp", "preview", "pnpm preview", 3003),
	)}}
	facts := dtFacts(nil, nil)
	facts.ServerStates = map[string]ServerState{"srv_running": StateRunning}
	facts.PortlyPorts = map[int]bool{3001: true, 3003: true} // 3003: a running temporary job
	facts.Listeners = map[int]doctorListener{
		3000: {PID: 42, Command: "node"},
		3001: {PID: 43, Command: "node"},
		3003: {PID: 44, Command: "vite"},
	}
	issues := doctorExternalPortOccupants(cfg, facts)
	if len(issues) != 1 || issues[0].Target != "a/web" || issues[0].Fix != "portly take-over a/web" ||
		!strings.Contains(issues[0].Message, "node (pid 42)") {
		t.Fatalf("got %+v", issues)
	}
	facts.Listeners = nil
	if got := doctorExternalPortOccupants(cfg, facts); len(got) != 0 {
		t.Fatalf("no data must skip, got %v", kinds(got))
	}
	facts.ListenersTimedOut = true
	if got := doctorExternalPortOccupants(cfg, facts); len(got) != 1 || got[0].Kind != "inspectionTimedOut" {
		t.Fatalf("timeout must be reported, got %v", kinds(got))
	}
}

func TestDoctorFirstCommandToken(t *testing.T) {
	cases := map[string]string{
		"pnpm dev":             "pnpm",
		"  ./bin/dev --port 1": "./bin/dev",
		"PORT=3000 pnpm dev":   "",
		"$HOME/bin/x":          "",
		"(cd web && pnpm dev)": "",
		"\"my tool\" run":      "",
		"[ -f x ] && pnpm dev": "[",
		"~/bin/serve":          "~/bin/serve",
		"~other/bin/serve":     "",
		"":                     "",
	}
	for in, want := range cases {
		if got := firstCommandToken(in); got != want {
			t.Errorf("firstCommandToken(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestDoctorUnknownCommand(t *testing.T) {
	withEnv := dtServer("srv_env", "env", "mytool serve", 0)
	withEnv.Env = map[string]string{"PATH": "/opt/custom/bin"}
	cfg := PortlyConfig{Projects: []Project{dtProject("a", "/work/a",
		dtServer("srv_ok", "web", "pnpm dev", 0),
		dtServer("srv_missing", "api", "bunx serve", 0),
		dtServer("srv_builtin", "cd", "cd web && pnpm dev", 0),
		dtServer("srv_assign", "assign", "FOO=1 nothing", 0),
		dtServer("srv_rel_ok", "rel", "./bin/dev", 0),
		dtServer("srv_rel_bad", "relbad", "./bin/missing", 0),
		dtServer("srv_home", "home", "~/bin/serve", 0),
		withEnv,
	)}}
	facts := dtFacts([]string{"/work/a"}, []string{
		"/usr/local/bin/pnpm", "/work/a/bin/dev", "/home/me/bin/serve", "/opt/custom/bin/mytool",
	})
	if got := doctorUnknownCommands(cfg, facts); len(got) != 0 {
		t.Fatalf("no PATH must skip the check, got %v", kinds(got))
	}
	facts.LaunchPATH = dtPtr("/usr/bin:/usr/local/bin")
	got := kinds(doctorUnknownCommands(cfg, facts))
	want := []string{"unknownCommand:a/api", "unknownCommand:a/relbad"}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("got %v want %v", got, want)
	}
}

func TestDoctorUnusedServers(t *testing.T) {
	cfg := PortlyConfig{Projects: []Project{dtProject("a", "/a",
		dtServer("srv_old", "old", "x", 0),
		dtServer("srv_never", "never", "x", 0),
		dtServer("srv_recent", "recent", "x", 0),
		dtServer("srv_running", "running", "x", 0),
		dtServer("srv_nodata", "nodata", "x", 0),
	)}}
	facts := dtFacts(nil, nil)
	old := facts.Now.Add(-45 * 24 * time.Hour)
	facts.ServerStates = map[string]ServerState{"srv_running": StateRunning}
	facts.ServerLogs = map[string][]doctorLogFile{
		"srv_old":     {{Name: "srv_old.log", Size: 10, Modified: old}, {Name: "srv_old.1.log", Size: 5, Modified: old.Add(-time.Hour)}},
		"srv_never":   {{Name: "srv_never.log", Size: 0, Modified: old}},
		"srv_recent":  {{Name: "srv_recent.log", Size: 10, Modified: facts.Now.Add(-2 * 24 * time.Hour)}},
		"srv_running": {{Name: "srv_running.log", Size: 10, Modified: old}},
	}
	issues := doctorUnusedServers(cfg, facts)
	if len(issues) != 2 {
		t.Fatalf("got %v", kinds(issues))
	}
	if issues[0].Target != "a/old" || issues[0].Message != "Not started for 45 days." || issues[0].Severity != doctorInfo {
		t.Fatalf("old wrong: %+v", issues[0])
	}
	if issues[1].Target != "a/never" || !strings.HasPrefix(issues[1].Message, "Never started") || issues[1].Fix != "portly remove a/never" {
		t.Fatalf("never wrong: %+v", issues[1])
	}
}

func TestDoctorStaleTempLogs(t *testing.T) {
	facts := dtFacts(nil, nil)
	day := 24 * time.Hour
	facts.LiveTemporaryIDs = map[string]bool{"tmp_live0001": true}
	facts.TemporaryLogs = []doctorLogFile{
		{Name: "tmp_old00001.log", Size: 2_000_000, Modified: facts.Now.Add(-2 * day)},
		{Name: "tmp_old00001.1.log", Size: 1_000_000, Modified: facts.Now.Add(-2 * day)},
		{Name: "tmp_new00001.log", Size: 1, Modified: facts.Now.Add(-time.Hour)},
		{Name: "tmp_live0001.log", Size: 1, Modified: facts.Now.Add(-3 * day)},
	}
	issues := doctorStaleTemporaryLogs(facts)
	if len(issues) != 1 || !strings.HasPrefix(issues[0].Message, "2 temporary job logs older than 24h (3.0 MB)") {
		t.Fatalf("got %+v", issues)
	}
	if issues[0].Fix != "find /home/me/.config/portly/logs -name 'tmp_*.log' -mtime +1 -delete" {
		t.Fatalf("fix wrong: %s", issues[0].Fix)
	}
	facts.TemporaryLogs = facts.TemporaryLogs[2:]
	if got := doctorStaleTemporaryLogs(facts); len(got) != 0 {
		t.Fatalf("got %v", kinds(got))
	}
}

func TestDoctorReportOrderSummaryAndRender(t *testing.T) {
	report := newDoctorReport([]doctorIssue{
		{Severity: doctorInfo, Kind: "staleTempLogs", Target: "logs", Message: "m1", Fix: "f1"},
		{Severity: doctorError, Kind: "portConflict", Target: "a/web", Message: "m2", Fix: "f2"},
		{Severity: doctorWarning, Kind: "scratchpadPath", Target: "demo", Message: "m3", Fix: "f3"},
	})
	if report.Issues[0].Severity != doctorError || report.Issues[2].Severity != doctorInfo {
		t.Fatalf("not ordered: %v", kinds(report.Issues))
	}
	if report.Summary != (doctorSummary{Errors: 1, Warnings: 1, Infos: 1}) || report.exitCode() != 1 {
		t.Fatalf("summary wrong: %+v", report.Summary)
	}
	text := report.render()
	for _, want := range []string{"Errors (1)", "  ✕ a/web: m2 [portConflict]", "      fix: f2", "Warnings (1)", "Info (1)", "1 error, 1 warning, 1 info"} {
		if !strings.Contains(text, want) {
			t.Fatalf("render missing %q:\n%s", want, text)
		}
	}
	empty := newDoctorReport(nil)
	if empty.exitCode() != 0 || empty.render() != "No issues found." {
		t.Fatalf("empty report wrong: %q", empty.render())
	}
	data, _ := json.Marshal(empty)
	if string(data) != `{"issues":[],"summary":{"errors":0,"warnings":0,"infos":0}}` {
		t.Fatalf("json wrong: %s", data)
	}
	if shellQuote("it's") != `'it'\''s'` || shellQuote("sav/web") != "sav/web" {
		t.Fatal("shellQuote wrong")
	}
}
