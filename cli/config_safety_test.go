package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func twoWebsConfig(root string) PortlyConfig {
	cfg := defaultConfig()
	cfg.Projects = []Project{
		{ID: "prj_lumail", Name: "lumail", Root: root, Servers: []ServerConfig{
			{ID: "srv_lumail_web", Name: "web", Command: "true"},
			{ID: "srv_lumail_worker", Name: "worker", Command: "true"},
		}},
		{ID: "prj_sav", Name: "sav", Root: root, Servers: []ServerConfig{
			{ID: "srv_sav_web", Name: "Web", Command: "true"},
		}},
	}
	return cfg
}

func TestResolveServerRejectsAmbiguousBareName(t *testing.T) {
	cfg := twoWebsConfig(t.TempDir())

	hit, err := cfg.resolveServer("web")
	var amb *ambiguousServerError
	if hit != nil || !errors.As(err, &amb) {
		t.Fatalf("bare 'web' should be ambiguous, got hit=%v err=%v", hit, err)
	}
	want := "ambiguous server 'web': matches lumail/web, sav/Web — use project/server"
	if err.Error() != want {
		t.Fatalf("error = %q, want %q", err.Error(), want)
	}

	cases := map[string]string{
		"sav/web":        "srv_sav_web",
		"LUMAIL/WEB":     "srv_lumail_web",
		"prj_sav/web":    "srv_sav_web",
		"srv_lumail_web": "srv_lumail_web",
		"worker":         "srv_lumail_worker",
		"WORKER":         "srv_lumail_worker",
	}
	for query, id := range cases {
		hit, err := cfg.resolveServer(query)
		if err != nil || hit == nil || hit.Server.ID != id {
			t.Fatalf("resolveServer(%q) = %v, %v; want %s", query, hit, err, id)
		}
	}
	for _, query := range []string{"api", "nope/web", "sav/worker"} {
		if hit, err := cfg.resolveServer(query); hit != nil || err != nil {
			t.Fatalf("resolveServer(%q) = %v, %v; want nil, nil", query, hit, err)
		}
	}
}

func TestAPIRejectsAmbiguousServerName(t *testing.T) {
	home := t.TempDir()
	t.Setenv("PORTLY_HOME", home)
	path := filepath.Join(home, "config.json")
	if err := writeConfig(path, twoWebsConfig(t.TempDir())); err != nil {
		t.Fatal(err)
	}
	store := newConfigStore(path)
	sup := newSupervisor(store, 0)
	defer sup.close()
	srv, err := startAPI(sup, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.close()
	c := newClient(srv.port)

	var logs logsResponse
	err = c.request("GET", "logs?server=web&tail=5", nil, &logs, false)
	if err == nil || !strings.Contains(err.Error(), "lumail/web, sav/Web") {
		t.Fatalf("logs web: err=%v", err)
	}
	web := "web"
	var action actionResponse
	err = c.post("restart", targetRequest{Server: &web}, &action)
	if err == nil || !strings.Contains(err.Error(), "ambiguous server 'web'") {
		t.Fatalf("restart web: err=%v", err)
	}
	if err := c.request("GET", "logs?server=sav/web&tail=5", nil, &logs, false); err != nil {
		t.Fatalf("logs sav/web: %v", err)
	}
}

func TestCorruptConfigIsPreservedAndNeverOverwritten(t *testing.T) {
	home := t.TempDir()
	t.Setenv("PORTLY_HOME", home)
	path := filepath.Join(home, "config.json")
	corrupt := []byte(`{"projects": [ {"id": "prj_1", "name": "lumail", `)
	if err := os.WriteFile(path, corrupt, 0o644); err != nil {
		t.Fatal(err)
	}

	store := newConfigStore(path)
	if store.loadErr == nil {
		t.Fatal("expected loadErr for an undecodable config")
	}
	copies, _ := filepath.Glob(path + ".corrupt-*")
	if len(copies) != 1 {
		t.Fatalf("corrupt copies = %v", copies)
	}
	if data, _ := os.ReadFile(copies[0]); string(data) != string(corrupt) {
		t.Fatalf("corrupt copy = %q", data)
	}

	err := store.mutate(func(cfg *PortlyConfig) { cfg.Projects = append(cfg.Projects, Project{ID: "prj_new", Name: "new"}) })
	if err == nil || !strings.Contains(err.Error(), "will not overwrite") {
		t.Fatalf("mutate err = %v", err)
	}
	if data, _ := os.ReadFile(path); string(data) != string(corrupt) {
		t.Fatalf("config.json was overwritten: %q", data)
	}
	if len(store.current().Projects) != 0 {
		t.Fatal("failed mutation leaked into memory")
	}

	// A valid hand edit clears the load error and saves work again.
	if err := os.WriteFile(path, []byte(`{"projects": []}`), 0o644); err != nil {
		t.Fatal(err)
	}
	store.lastMod = store.lastMod.Add(-1)
	store.reloadIfChanged()
	if store.loadErr != nil {
		t.Fatalf("loadErr not cleared: %v", store.loadErr)
	}
	if err := store.mutate(func(cfg *PortlyConfig) { cfg.APIPort = 9999 }); err != nil {
		t.Fatal(err)
	}
}

func TestAPIReportsUnsavedConfig(t *testing.T) {
	home := t.TempDir()
	t.Setenv("PORTLY_HOME", home)
	path := filepath.Join(home, "config.json")
	if err := os.WriteFile(path, []byte("not json"), 0o644); err != nil {
		t.Fatal(err)
	}
	store := newConfigStore(path)
	sup := newSupervisor(store, 0)
	defer sup.close()
	srv, err := startAPI(sup, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.close()
	c := newClient(srv.port)

	var project Project
	err = c.post("projects/add", addProjectRequest{Name: "demo", Root: t.TempDir()}, &project)
	if err == nil || !strings.Contains(err.Error(), "Config was not saved") {
		t.Fatalf("projects/add err = %v", err)
	}
	if data, _ := os.ReadFile(path); string(data) != "not json" {
		t.Fatalf("config.json was overwritten: %q", data)
	}
}

func TestWriteConfigKeepsPreviousVersionAsBackup(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("PORTLY_HOME", dir)
	path := filepath.Join(dir, "config.json")
	first := twoWebsConfig(dir)
	if err := writeConfig(path, first); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(configBackupPath(path)); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("no backup expected for a brand-new file")
	}
	firstBytes, _ := os.ReadFile(path)

	second := first
	second.APIPort = 9999
	if err := writeConfig(path, second); err != nil {
		t.Fatal(err)
	}
	if bak, _ := os.ReadFile(configBackupPath(path)); string(bak) != string(firstBytes) {
		t.Fatalf("backup = %q, want previous version", bak)
	}
	loaded, ok := readConfig(path)
	if !ok || loaded.APIPort != 9999 || len(loaded.Projects) != 2 {
		t.Fatalf("loaded = %+v ok=%v", loaded, ok)
	}
	leftovers, _ := filepath.Glob(filepath.Join(dir, ".config.json.tmp-*"))
	if len(leftovers) != 0 {
		t.Fatalf("temp files left behind: %v", leftovers)
	}

	// An undecodable file about to be replaced is kept as a corrupt copy,
	// and the last good .bak is not clobbered by it.
	if err := os.WriteFile(path, []byte("garbage"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := writeConfig(path, first); err != nil {
		t.Fatal(err)
	}
	copies, _ := filepath.Glob(path + ".corrupt-*")
	if len(copies) != 1 {
		t.Fatalf("corrupt copies = %v", copies)
	}
	if bak, _ := os.ReadFile(configBackupPath(path)); string(bak) != string(firstBytes) {
		t.Fatal("backup was replaced by the corrupt file")
	}
}
