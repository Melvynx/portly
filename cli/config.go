package main

import (
	"bytes"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"time"
)

type configStore struct {
	mu             sync.Mutex
	path           string
	config         PortlyConfig
	onChange       func(PortlyConfig)
	selfWriteUntil time.Time
	lastMod        time.Time
	stopWatch      chan struct{}
	// loadErr is set when config.json exists but could not be read or
	// decoded. While set, every mutation fails so the unreadable file is never
	// replaced by an empty config. A valid external edit clears it.
	loadErr error
}

// configUnreadableError means config.json exists but is not a valid config.
type configUnreadableError struct {
	Path   string
	Backup string
	Reason error
}

func (e *configUnreadableError) Error() string {
	msg := "could not read " + e.Path + " (" + e.Reason.Error() + "), so Portly will not overwrite it."
	if e.Backup != "" {
		msg += " A copy was saved to " + e.Backup + "."
	}
	return msg + " Fix or restore the file (config.json.bak holds the last good version); Portly reloads it automatically."
}

func newConfigStore(path string) *configStore {
	_ = ensureDirs()
	store := &configStore{path: path, config: defaultConfig(), stopWatch: make(chan struct{})}
	loaded, err := loadConfig(path)
	switch {
	case err == nil:
		store.config = loaded
	case errors.Is(err, fs.ErrNotExist):
		if werr := writeConfig(path, store.config); werr != nil {
			fmt.Fprintln(os.Stderr, "portly: could not create config:", werr)
		}
	default:
		backup, _ := preserveUnreadableConfig(path)
		store.loadErr = &configUnreadableError{Path: path, Backup: backup, Reason: err}
		fmt.Fprintln(os.Stderr, "portly:", store.loadErr)
	}
	if info, err := os.Stat(path); err == nil {
		store.lastMod = info.ModTime()
	}
	return store
}

func (s *configStore) current() PortlyConfig {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.config
}

// mutate applies fn to a copy of the config and saves it. The in-memory
// config only changes once the file is written, so a failed save leaves both
// in their previous state and the error is returned to the caller.
func (s *configStore) mutate(fn func(*PortlyConfig)) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.loadErr != nil {
		return s.loadErr
	}
	next, err := cloneConfig(s.config)
	if err != nil {
		return err
	}
	fn(&next)
	s.selfWriteUntil = time.Now().Add(time.Second)
	if err := writeConfig(s.path, next); err != nil {
		return err
	}
	s.config = next
	if info, err := os.Stat(s.path); err == nil {
		s.lastMod = info.ModTime()
	}
	return nil
}

func (s *configStore) startWatching() {
	go func() {
		ticker := time.NewTicker(400 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-s.stopWatch:
				return
			case <-ticker.C:
				s.reloadIfChanged()
			}
		}
	}()
}

func (s *configStore) stopWatching() {
	select {
	case <-s.stopWatch:
	default:
		close(s.stopWatch)
	}
}

func (s *configStore) reloadIfChanged() {
	info, err := os.Stat(s.path)
	if err != nil {
		return
	}
	s.mu.Lock()
	if !info.ModTime().After(s.lastMod) || time.Now().Before(s.selfWriteUntil) {
		s.mu.Unlock()
		return
	}
	s.lastMod = info.ModTime()
	s.mu.Unlock()
	loaded, ok := readConfig(s.path)
	if !ok {
		return
	}
	s.mu.Lock()
	s.config = loaded
	s.loadErr = nil
	cb := s.onChange
	s.mu.Unlock()
	if cb != nil {
		cb(loaded)
	}
}

// loadConfig returns an error wrapping fs.ErrNotExist when the file is
// missing, and any other error when it exists but cannot be used.
func loadConfig(path string) (PortlyConfig, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return PortlyConfig{}, err
	}
	var cfg PortlyConfig
	if err := decodeJSON(data, &cfg); err != nil {
		return PortlyConfig{}, err
	}
	return cfg, nil
}

func readConfig(path string) (PortlyConfig, bool) {
	cfg, err := loadConfig(path)
	return cfg, err == nil
}

func cloneConfig(cfg PortlyConfig) (PortlyConfig, error) {
	data, err := encodeJSON(cfg)
	if err != nil {
		return PortlyConfig{}, err
	}
	var out PortlyConfig
	if err := decodeJSON(data, &out); err != nil {
		return PortlyConfig{}, err
	}
	return out, nil
}

func configBackupPath(path string) string { return path + ".bak" }

// preserveUnreadableConfig copies path to path.corrupt-<timestamp> and never
// deletes the original.
func preserveUnreadableConfig(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	base := path + ".corrupt-" + time.Now().Format("20060102-150405")
	target := base
	for i := 2; ; i++ {
		if _, err := os.Stat(target); errors.Is(err, fs.ErrNotExist) {
			break
		}
		target = base + "-" + strconv.Itoa(i)
	}
	if err := writeFileAtomic(target, data); err != nil {
		return "", err
	}
	return target, nil
}

// writeConfig writes atomically (temp file + fsync + rename). The file being
// replaced is kept first: as config.json.bak when it is a valid config, or as
// config.json.corrupt-<timestamp> when it is not. If that copy fails, nothing
// is overwritten.
func writeConfig(path string, cfg PortlyConfig) error {
	_ = ensureDirs()
	data, err := encodeJSON(cfg)
	if err != nil {
		return err
	}
	data = append(data, '\n')
	previous, err := os.ReadFile(path)
	switch {
	case err == nil:
		if !bytes.Equal(previous, data) {
			var old PortlyConfig
			if decodeJSON(previous, &old) == nil {
				if err := writeFileAtomic(configBackupPath(path), previous); err != nil {
					return fmt.Errorf("could not back up %s, so it was left untouched: %w", path, err)
				}
			} else if _, err := preserveUnreadableConfig(path); err != nil {
				return fmt.Errorf("could not back up %s, so it was left untouched: %w", path, err)
			}
		}
	case !errors.Is(err, fs.ErrNotExist):
		return err
	}
	return writeFileAtomic(path, data)
}

func writeFileAtomic(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, "."+filepath.Base(path)+".tmp-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := func() { _ = os.Remove(tmpName) }
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		cleanup()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		cleanup()
		return err
	}
	if err := tmp.Close(); err != nil {
		cleanup()
		return err
	}
	if err := os.Chmod(tmpName, 0o644); err != nil {
		cleanup()
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		cleanup()
		return err
	}
	return nil
}
