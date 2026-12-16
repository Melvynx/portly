package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func diagKind(line string, port *int) string {
	if d := matchStartupLine(line, port); d != nil {
		return d.Kind
	}
	return ""
}

func TestStartupSignatures(t *testing.T) {
	port := 3000
	cases := map[string]string{
		"Error: listen EADDRINUSE: address already in use :::3000":          diagPortInUse,
		"OSError: [Errno 48] Address already in use":                        diagPortInUse,
		"Port 3000 is in use":                                               diagPortInUse,
		"Port 5173 is in use, trying another one...":                        diagPortMoved,
		" ⚠ Port 3000 is in use, trying 3001 instead.":                      diagPortMoved,
		"Error: Cannot find module 'next/dist/bin/next'":                    diagMissingModule,
		"  code: 'MODULE_NOT_FOUND',":                                       diagMissingModule,
		"zsh: command not found: vite":                                      diagCommandNotFound,
		"sh: next: command not found":                                       diagCommandNotFound,
		"sh: 1: vite: not found":                                            diagCommandNotFound,
		" ELIFECYCLE  Command failed with exit code 1.":                     diagScriptFailed,
		" ERR_PNPM_RECURSIVE_RUN_FIRST_FAIL  web@0.1.0 dev: `next dev`":     diagPnpmError,
		`npm error Missing script: "dev"`:                                   diagMissingScript,
		" ERR_PNPM_NO_SCRIPT  Missing script: dev":                          diagMissingScript,
		"zsh: permission denied: ./start.sh":                                diagPermissionDenied,
		"Error: P1001: Can't reach database server at `localhost:5432`":     diagDatabaseUnreachable,
		"Error: connect ECONNREFUSED 127.0.0.1:6379":                        diagDependencyDown,
		"error: Environment variable not found: DATABASE_URL.":              diagMissingEnv,
		"ReferenceError: STRIPE_SECRET_KEY is not defined":                  diagMissingEnv,
		"❌ Invalid environment variables: { DATABASE_URL: [ 'Required' ] }": diagMissingEnv,
		" ⨯ Failed to compile":                                              diagCompileFailed,
		"  ➜  Local:   http://localhost:5174/":                              diagURLPortMismatch,
	}
	for line, want := range cases {
		if got := diagKind(line, &port); got != want {
			t.Errorf("%q: got %q want %q", line, got, want)
		}
	}
}

func TestStartupSignaturesIgnoreNoise(t *testing.T) {
	port := 3000
	for _, line := range []string{
		"  VITE v5.0.0  ready in 300 ms",
		"ReferenceError: window is not defined",
		"ReferenceError: URL is not defined",
		"[portly] cannot start, Port 3000 is already used by node (pid 1)",
		"  ➜  Local:   http://localhost:3000/",
		"GET /api/users 404 not found",
		"",
	} {
		if got := diagKind(line, &port); got != "" {
			t.Errorf("%q: unexpected %q", line, got)
		}
	}
	if got := diagKind("  ➜  Local:   http://localhost:5174/", nil); got != "" {
		t.Errorf("no configured port should not report drift, got %q", got)
	}
}

func TestStartupMessagesMatchSwift(t *testing.T) {
	port := 5180
	moved := matchStartupLine("Port 5173 is in use, trying another one...", &port)
	url := matchStartupLine("  ➜  Local:   http://localhost:5174/", &port)
	merged := combineDiagnosis(moved, url)
	if want := "Vite moved to 5174 because 5173 is in use — set --port $PORT or strictPort"; merged.Message != want {
		t.Fatalf("merged = %q", merged.Message)
	}
	drift := portDriftDiagnosis(3000, []int{5173})
	if want := "the process listens on 5173, not the configured port 3000 — make the command honor PORT (--port $PORT) or set the server port to 5173"; drift.Message != want {
		t.Fatalf("drift = %q", drift.Message)
	}
	if portDriftDiagnosis(3000, nil) != nil {
		t.Fatal("no other ports is not drift")
	}
	if d := matchStartupLine("Error: Cannot find module 'express'", nil); !strings.Contains(d.Message, "'express'") {
		t.Fatalf("module message %q", d.Message)
	}
	if d := matchStartupLine("connect ECONNREFUSED 127.0.0.1:5432", nil); !strings.Contains(d.Message, "127.0.0.1:5432") {
		t.Fatalf("refused message %q", d.Message)
	}
	if d := matchStartupLine("listen EADDRINUSE: address already in use 127.0.0.1:4000", &port); d.Port != 4000 {
		t.Fatalf("EADDRINUSE port %d", d.Port)
	}
}

func TestSpecificCauseBeatsGenericWrapper(t *testing.T) {
	module := matchStartupLine("Error: Cannot find module 'x'", nil)
	lifecycle := matchStartupLine(" ELIFECYCLE  Command failed with exit code 1.", nil)
	if combineDiagnosis(module, lifecycle) != module || combineDiagnosis(lifecycle, module) != module {
		t.Fatal("missing module must win over ELIFECYCLE")
	}
	if combineDiagnosis(nil, lifecycle) != lifecycle {
		t.Fatal("first diagnosis is kept")
	}
}

func TestReadinessExitCodes(t *testing.T) {
	cases := []struct {
		state ServerState
		ready bool
		want  int
	}{
		{StateRunning, true, 0},
		{StateFailed, false, 1},
		{StateStopped, false, 1},
		{StateStarting, false, 124},
		{StateUnhealthy, false, 124},
	}
	for _, c := range cases {
		if got := (readinessResponse{State: c.state, Ready: c.ready}).exitCode(); got != c.want {
			t.Errorf("%s ready=%v: got %d want %d", c.state, c.ready, got, c.want)
		}
	}
}

func TestListenerParsers(t *testing.T) {
	lsof := "p100\nn*:3000\nn127.0.0.1:3001\np200\nn[::1]:5173\n"
	got := parseLsofListeners(lsof)
	if len(got[100]) != 2 || got[100][0] != 3000 || got[100][1] != 3001 || got[200][0] != 5173 {
		t.Fatalf("lsof parse = %v", got)
	}
	ss := `LISTEN 0 511 0.0.0.0:5174 0.0.0.0:* users:(("node",pid=321,fd=20))` + "\n" +
		`LISTEN 0 511 [::]:8080 [::]:* users:(("python3",pid=9,fd=3),("python3",pid=10,fd=3))` + "\n"
	got = parseSSListeners(ss)
	if got[321][0] != 5174 || got[9][0] != 8080 || got[10][0] != 8080 {
		t.Fatalf("ss parse = %v", got)
	}
}

func ensureFixture(t *testing.T) (PortlyConfig, string) {
	t.Helper()
	root := t.TempDir()
	for _, dir := range []string{"mono/apps/web", "mono/apps/api", "solo/src", "pair", "nested/inner"} {
		if err := os.MkdirAll(filepath.Join(root, dir), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	dir := func(d string) *string { return &d }
	srv := func(name string, directory *string) ServerConfig {
		return ServerConfig{ID: "srv_" + name, Name: name, Command: "true", Directory: directory}
	}
	cfg := PortlyConfig{Projects: []Project{
		{ID: "p1", Name: "mono", Root: filepath.Join(root, "mono"), Servers: []ServerConfig{
			srv("web", dir("apps/web")), srv("api", dir("apps/api")), {ID: "srv_worker", Name: "worker", Command: "true"},
		}},
		{ID: "p2", Name: "solo", Root: filepath.Join(root, "solo"), Servers: []ServerConfig{srv("app", nil)}},
		{ID: "p3", Name: "pair", Root: filepath.Join(root, "pair"), Servers: []ServerConfig{srv("one", nil), srv("two", nil)}},
		{ID: "p4", Name: "nested", Root: filepath.Join(root, "nested"), Servers: []ServerConfig{srv("outer", nil)}},
		{ID: "p5", Name: "inner", Root: filepath.Join(root, "nested/inner"), Servers: []ServerConfig{srv("dev", nil), srv("storybook", nil)}},
	}}
	return cfg, root
}

func TestResolveEnsure(t *testing.T) {
	cfg, root := ensureFixture(t)
	cases := []struct{ path, server, want string }{
		{"solo", "", "solo/app"},
		{"solo/src", "", "solo/app"},
		{"mono/apps/api", "", "mono/api"},
		{"mono/apps/web", "", "mono/web"},
		{"mono", "", "mono/web"},
		{"nested/inner", "", "inner/dev"},
		{"nested", "", "nested/outer"},
		{"nested/inner", "storybook", "inner/storybook"},
		{"mono/apps/web", "worker", "mono/worker"},
		{"pair", "two", "pair/two"},
		{"solo", "pair/one", "pair/one"},
	}
	for _, c := range cases {
		match, err := resolveEnsure(cfg, filepath.Join(root, c.path), c.server)
		if err != nil {
			t.Errorf("%s %q: %v", c.path, c.server, err)
			continue
		}
		if match.target() != c.want {
			t.Errorf("%s %q: got %s want %s", c.path, c.server, match.target(), c.want)
		}
	}
	for _, c := range []struct{ path, server, contains string }{
		{"pair", "", "pair/one, pair/two"},
		{"pair", "three", "pair/one, pair/two"},
	} {
		_, err := resolveEnsure(cfg, filepath.Join(root, c.path), c.server)
		if err == nil || !strings.Contains(err.Error(), c.contains) {
			t.Errorf("%s %q: err %v should mention %q", c.path, c.server, err, c.contains)
		}
	}
	if _, err := resolveEnsure(cfg, "/", ""); err == nil || !strings.Contains(err.Error(), "No Portly project contains") {
		t.Errorf("outside every project: %v", err)
	}
}

func TestResolveEnsureFollowsSymlinks(t *testing.T) {
	cfg, root := ensureFixture(t)
	link := filepath.Join(t.TempDir(), "link")
	if err := os.Symlink(filepath.Join(root, "mono"), link); err != nil {
		t.Fatal(err)
	}
	match, err := resolveEnsure(cfg, filepath.Join(link, "apps/api"), "")
	if err != nil || match.target() != "mono/api" {
		t.Fatalf("via symlink: %v %v", match.target(), err)
	}
	if _, err := os.Stat("/private/tmp"); err == nil {
		if canonicalPath("/tmp/portly-missing/x") != canonicalPath("/private/tmp/portly-missing/x") {
			t.Fatal("/tmp and /private/tmp must agree")
		}
	}
}
