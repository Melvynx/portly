package main

import (
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func newTemporaryTestRuntime(t *testing.T, command string, timeout int) *serverRuntime {
	t.Helper()
	cfg := newServerConfig("job", command)
	cfg.ID = newID("tmp")
	cfg.AutoRestart = false
	project := Project{ID: temporaryProjectID, Name: "Temporary", Root: t.TempDir()}
	rt := newRuntime(cfg, project, defaultConfig())
	rt.configureTemporary(timeout)
	return rt
}

func TestStopKeepsFinishedTemporaryJobResult(t *testing.T) {
	t.Setenv("PORTLY_HOME", t.TempDir())
	rt := newTemporaryTestRuntime(t, "true", 60)
	rt.start()
	waitUntil(t, 5*time.Second, func() bool { return rt.jobStatus().State.isFinished() })

	rt.stop(nil)

	job := rt.jobStatus()
	if job.State != JobSucceeded || job.processExitCode() != 0 {
		t.Fatalf("stopping a finished job rewrote it: state=%s exit=%d", job.State, job.processExitCode())
	}
}

func TestTimedOutJobStaysRunningUntilTheProcessExits(t *testing.T) {
	t.Setenv("PORTLY_HOME", t.TempDir())
	// Ignore SIGTERM so the group only dies at the SIGKILL escalation.
	rt := newTemporaryTestRuntime(t, "trap '' TERM; echo trap-ready; sleep 30", 3600)
	rt.start()
	defer rt.stop(nil)
	waitUntil(t, 5*time.Second, func() bool {
		for _, line := range rt.logTail(50) {
			if strings.TrimSpace(line) == "trap-ready" {
				return true
			}
		}
		return false
	})

	rt.expireTemporary(time.Now(), false)
	if rt.status().TimedOut != nil && *rt.status().TimedOut {
		t.Fatal("expired before the wall-clock deadline")
	}

	// A deadline that passed while the machine slept: the metrics loop
	// compares wall time, the monotonic timer has not fired yet.
	rt.expireTemporary(time.Now().Add(2*time.Hour), false)
	// The group ignores SIGTERM and lives until the 5s SIGKILL escalation.
	for end := time.Now().Add(time.Second); time.Now().Before(end); time.Sleep(50 * time.Millisecond) {
		if job := rt.jobStatus(); job.State != JobRunning {
			t.Fatalf("job reported %s while its process is still alive", job.State)
		}
	}
	waitUntil(t, 8*time.Second, func() bool { return rt.jobStatus().State == JobTimedOut })
	if code := rt.jobStatus().processExitCode(); code != 124 {
		t.Fatalf("exit=%d want 124", code)
	}
}

func TestTemporaryDeadlineIgnoresMonotonicClock(t *testing.T) {
	t.Setenv("PORTLY_HOME", t.TempDir())
	rt := newTemporaryTestRuntime(t, "sleep 30", 60)
	rt.start()
	defer rt.stop(nil)
	waitUntil(t, 5*time.Second, func() bool { return rt.currentPID() > 0 })
	rt.mu.Lock()
	deadline := rt.deadline
	rt.mu.Unlock()
	if deadline != deadline.Round(0) {
		t.Fatal("deadline keeps a monotonic reading, so sleep would not count")
	}
}

func TestFinishedTemporaryJobDoesNotHoldItsPort(t *testing.T) {
	home := t.TempDir()
	t.Setenv("PORTLY_HOME", home)
	store := newConfigStore(filepath.Join(home, "config.json"))
	sup := newSupervisor(store, 0)
	defer sup.close()

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	ln.Close()

	rt := sup.runTemporary("preview", "sleep 30", t.TempDir(), &port, nil, nil, nil, 60)
	waitUntil(t, 5*time.Second, func() bool { return rt.currentPID() > 0 })
	if sup.serverConfiguredOn(port, "") == nil {
		t.Fatal("a running temporary job must reserve its port")
	}
	rt.stop(nil)
	waitUntil(t, 8*time.Second, func() bool { return !rt.isRunning() })
	if hit := sup.serverConfiguredOn(port, ""); hit != nil {
		t.Fatalf("finished job still blocks port %d", port)
	}
}

func TestRemovingTemporaryJobDeletesItsLog(t *testing.T) {
	home := t.TempDir()
	t.Setenv("PORTLY_HOME", home)
	store := newConfigStore(filepath.Join(home, "config.json"))
	sup := newSupervisor(store, 0)
	defer sup.close()

	rt := sup.runTemporary("quick", "echo hi", t.TempDir(), nil, nil, nil, nil, 60)
	waitUntil(t, 5*time.Second, func() bool { return rt.jobStatus().State.isFinished() })
	path := logFile(rt.id)
	if _, err := os.Stat(path); err != nil {
		t.Fatalf("log missing before removal: %v", err)
	}
	sup.removeServer(rt.id)
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("log still on disk after the job was pruned: %v", err)
	}
}

func TestSweepTemporaryLogsDeletesOnlyOldOrphans(t *testing.T) {
	dir := t.TempDir()
	now := time.Now()
	old := now.Add(-48 * time.Hour)
	files := map[string]time.Time{
		"tmp_old00001.log":   old,
		"tmp_old00001.1.log": old,
		"tmp_live0001.log":   old,
		"tmp_new00001.log":   now,
		"srv_abcdef01.log":   old,
	}
	for name, mtime := range files {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(path, mtime, mtime); err != nil {
			t.Fatal(err)
		}
	}

	removed := sweepTemporaryLogs(dir, 24*time.Hour, map[string]bool{"tmp_live0001": true}, now)

	if removed != 2 {
		t.Fatalf("removed %d files, want 2", removed)
	}
	for name, wantKept := range map[string]bool{
		"tmp_old00001.log": false, "tmp_old00001.1.log": false,
		"tmp_live0001.log": true, "tmp_new00001.log": true, "srv_abcdef01.log": true,
	} {
		_, err := os.Stat(filepath.Join(dir, name))
		if kept := err == nil; kept != wantKept {
			t.Fatalf("%s kept=%v want %v", name, kept, wantKept)
		}
	}
}

func TestStartupTimeoutPolicyAndMessage(t *testing.T) {
	start := time.Now()
	if startupTimedOut(time.Time{}, start.Add(time.Hour), defaultStartupTimeout) {
		t.Fatal("a server that never launched cannot time out")
	}
	if startupTimedOut(start, start.Add(119*time.Second), defaultStartupTimeout) {
		t.Fatal("timed out before 120s")
	}
	if !startupTimedOut(start, start.Add(120*time.Second), defaultStartupTimeout) {
		t.Fatal("still starting after 120s")
	}

	port := 5180
	msg := startupTimeoutMessage(&port, nil, defaultStartupTimeout, []int{5173})
	if !strings.Contains(msg, "no listener on port 5180 after 120s") || !strings.Contains(msg, "5173") {
		t.Fatalf("message=%q", msg)
	}
	health := "/api/health"
	if msg := startupTimeoutMessage(nil, &health, defaultStartupTimeout, nil); !strings.Contains(msg, "/api/health still failing after 120s") {
		t.Fatalf("message=%q", msg)
	}
}

func TestNextAvailablePortClampsOutOfRangeStart(t *testing.T) {
	home := t.TempDir()
	t.Setenv("PORTLY_HOME", home)
	store := newConfigStore(filepath.Join(home, "config.json"))
	sup := newSupervisor(store, 0)
	defer sup.close()

	if port := sup.nextAvailablePort(70000, ""); port < 1 || port > 65535 {
		t.Fatalf("nextAvailablePort(70000)=%d", port)
	}
}
