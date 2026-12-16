package main

import (
	"context"
	"flag"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// `portly doctor` / GET /doctor: read-only configuration checks. Nothing here
// mutates config or processes; every issue carries a suggested command.

const (
	doctorError   = "error"
	doctorWarning = "warning"
	doctorInfo    = "info"

	doctorUnusedAfter      = 30 * 24 * time.Hour
	doctorStaleTempLogAge  = 24 * time.Hour
	doctorDefaultGatherFor = 6 * time.Second
)

type doctorIssue struct {
	Severity string `json:"severity"`
	Kind     string `json:"kind"`
	Target   string `json:"target"`
	Message  string `json:"message"`
	Fix      string `json:"fix"`
}

type doctorSummary struct {
	Errors   int `json:"errors"`
	Warnings int `json:"warnings"`
	Infos    int `json:"infos"`
}

type doctorReport struct {
	Issues  []doctorIssue `json:"issues"`
	Summary doctorSummary `json:"summary"`
}

type doctorListener struct {
	PID     int
	Command string
}

type doctorLogFile struct {
	Name     string
	Size     int64
	Modified time.Time
}

// doctorFacts is everything doctor knows besides the config. Gathered once per
// run so each check stays a pure function tests can drive with fake facts.
type doctorFacts struct {
	Now  time.Time
	Home string
	// Live state of configured servers by id. A missing id counts as stopped.
	ServerStates map[string]ServerState
	// Ports configured on running Portly runtimes, persistent or temporary.
	PortlyPorts map[int]bool
	PortlyPIDs  map[int]bool
	// Listeners by port. Nil skips the external-occupant check.
	Listeners         map[int]doctorListener
	ListenersTimedOut bool
	// PATH of the login shell servers launch through. Nil skips unknownCommand.
	LaunchPATH *string
	// Log files (current and rotated) per configured server id.
	ServerLogs       map[string][]doctorLogFile
	TemporaryLogs    []doctorLogFile
	LiveTemporaryIDs map[string]bool
	LogsDir          string
	DirExists        func(string) bool
	IsExecutable     func(string) bool
	ResolvePath      func(string) string
}

func defaultDoctorFacts() doctorFacts {
	home, _ := os.UserHomeDir()
	return doctorFacts{
		Now:              time.Now(),
		Home:             home,
		ServerStates:     map[string]ServerState{},
		PortlyPorts:      map[int]bool{},
		PortlyPIDs:       map[int]bool{},
		ServerLogs:       map[string][]doctorLogFile{},
		LiveTemporaryIDs: map[string]bool{},
		LogsDir:          logsDir(),
		DirExists: func(path string) bool {
			info, err := os.Stat(path)
			return err == nil && info.IsDir()
		},
		IsExecutable: func(path string) bool {
			info, err := os.Stat(path)
			return err == nil && !info.IsDir() && info.Mode()&0o111 != 0
		},
		ResolvePath: func(path string) string {
			if resolved, err := filepath.EvalSymlinks(path); err == nil {
				return resolved
			}
			return filepath.Clean(path)
		},
	}
}

func severityRank(s string) int {
	switch s {
	case doctorError:
		return 0
	case doctorWarning:
		return 1
	default:
		return 2
	}
}

func newDoctorReport(issues []doctorIssue) doctorReport {
	ordered := append([]doctorIssue{}, issues...)
	sort.SliceStable(ordered, func(i, j int) bool {
		return severityRank(ordered[i].Severity) < severityRank(ordered[j].Severity)
	})
	report := doctorReport{Issues: ordered}
	for _, issue := range ordered {
		switch issue.Severity {
		case doctorError:
			report.Summary.Errors++
		case doctorWarning:
			report.Summary.Warnings++
		default:
			report.Summary.Infos++
		}
	}
	return report
}

func (r doctorReport) exitCode() int {
	if r.Summary.Errors > 0 {
		return 1
	}
	return 0
}

func (r doctorReport) render() string {
	var lines []string
	groups := []struct{ severity, title, glyph string }{
		{doctorError, "Errors", "✕"}, {doctorWarning, "Warnings", "!"}, {doctorInfo, "Info", "i"},
	}
	for _, g := range groups {
		var group []doctorIssue
		for _, issue := range r.Issues {
			if issue.Severity == g.severity {
				group = append(group, issue)
			}
		}
		if len(group) == 0 {
			continue
		}
		if len(lines) > 0 {
			lines = append(lines, "")
		}
		lines = append(lines, fmt.Sprintf("%s (%d)", g.title, len(group)))
		for _, issue := range group {
			lines = append(lines, fmt.Sprintf("  %s %s: %s [%s]", g.glyph, issue.Target, issue.Message, issue.Kind))
			if issue.Fix != "" {
				lines = append(lines, "      fix: "+issue.Fix)
			}
		}
	}
	if len(lines) > 0 {
		lines = append(lines, "")
	}
	if len(r.Issues) == 0 {
		lines = append(lines, "No issues found.")
	} else {
		lines = append(lines, fmt.Sprintf("%s, %s, %s",
			pluralize(r.Summary.Errors, "error"), pluralize(r.Summary.Warnings, "warning"), pluralize(r.Summary.Infos, "info")))
	}
	return strings.Join(lines, "\n")
}

func pluralize(n int, word string) string {
	if n == 1 {
		return fmt.Sprintf("%d %s", n, word)
	}
	return fmt.Sprintf("%d %ss", n, word)
}

// shellQuote quotes a value for a copy-pasteable command only when needed.
func shellQuote(value string) string {
	const safe = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:@%+=,"
	if value != "" && strings.Trim(value, safe) == "" {
		return value
	}
	return "'" + strings.ReplaceAll(value, "'", `'\''`) + "'"
}

func runDoctor(cfg PortlyConfig, facts doctorFacts) doctorReport {
	var issues []doctorIssue
	issues = append(issues, doctorMissingDirectories(cfg, facts)...)
	issues = append(issues, doctorDuplicateProjectPaths(cfg, facts)...)
	issues = append(issues, doctorScratchpadPaths(cfg, facts)...)
	issues = append(issues, doctorPortConflicts(cfg, facts)...)
	issues = append(issues, doctorExternalPortOccupants(cfg, facts)...)
	issues = append(issues, doctorUnknownCommands(cfg, facts)...)
	issues = append(issues, doctorUnusedServers(cfg, facts)...)
	issues = append(issues, doctorStaleTemporaryLogs(facts)...)
	return newDoctorReport(issues)
}

// MARK: helpers

func doctorName(p Project, s ServerConfig) string { return p.Name + "/" + s.Name }

func doctorExpand(path, home string) string {
	if path == "~" {
		return home
	}
	if strings.HasPrefix(path, "~/") {
		return home + path[1:]
	}
	return path
}

// doctorWorkingDirectory mirrors serverRuntime.workingDirectoryLocked.
func doctorWorkingDirectory(p Project, s ServerConfig, home string) string {
	root := doctorExpand(p.Root, home)
	if s.Directory == nil || *s.Directory == "" {
		return root
	}
	dir := *s.Directory
	if filepath.IsAbs(dir) || strings.HasPrefix(dir, "~") {
		return doctorExpand(dir, home)
	}
	return filepath.Join(root, dir)
}

func doctorServerState(facts doctorFacts, id string) ServerState {
	if state, ok := facts.ServerStates[id]; ok {
		return state
	}
	return StateStopped
}

// MARK: missingDirectory

func doctorMissingDirectories(cfg PortlyConfig, facts doctorFacts) []doctorIssue {
	var issues []doctorIssue
	for _, p := range cfg.Projects {
		root := doctorExpand(p.Root, facts.Home)
		if !facts.DirExists(root) {
			// Every server under a missing root is broken too: one issue is enough.
			issues = append(issues, doctorIssue{
				Severity: doctorError, Kind: "missingDirectory", Target: p.Name,
				Message: "Project root does not exist: " + root,
				Fix:     "portly remove --project " + shellQuote(p.Name),
			})
			continue
		}
		for _, s := range p.Servers {
			dir := doctorWorkingDirectory(p, s, facts.Home)
			if facts.DirExists(dir) {
				continue
			}
			target := doctorName(p, s)
			issues = append(issues, doctorIssue{
				Severity: doctorError, Kind: "missingDirectory", Target: target,
				Message: "Working directory does not exist: " + dir,
				Fix:     "portly update-server " + shellQuote(target) + " --directory <path>",
			})
		}
	}
	return issues
}

// MARK: duplicateProjectPath

func doctorDuplicateProjectPaths(cfg PortlyConfig, facts doctorFacts) []doctorIssue {
	first := map[string]Project{}
	var issues []doctorIssue
	for _, p := range cfg.Projects {
		path := facts.ResolvePath(doctorExpand(p.Root, facts.Home))
		original, seen := first[path]
		if !seen {
			first[path] = p
			continue
		}
		move := ""
		if n := len(p.Servers); n > 0 {
			move = fmt.Sprintf(" Re-add its %s to %s before removing it.", pluralize(n, "server"), original.Name)
		}
		issues = append(issues, doctorIssue{
			Severity: doctorWarning, Kind: "duplicateProjectPath", Target: p.Name,
			Message: fmt.Sprintf("Same folder as project %s: %s.%s", original.Name, path, move),
			Fix:     "portly remove --project " + shellQuote(p.Name),
		})
	}
	return issues
}

// MARK: scratchpadPath

func isScratchPath(path string) bool {
	for _, root := range []string{"/tmp", "/private/tmp", "/var/folders", "/private/var/folders", "/var/tmp", "/private/var/tmp"} {
		if path == root || strings.HasPrefix(path, root+"/") {
			return true
		}
	}
	// Agent scratchpads, e.g. …/claude-501/<session>/scratchpad.
	for _, component := range strings.Split(path, "/") {
		if component == "scratchpad" {
			return true
		}
		if rest, ok := strings.CutPrefix(component, "claude-"); ok && rest != "" {
			if _, err := strconv.Atoi(rest); err == nil {
				return true
			}
		}
	}
	return false
}

func doctorScratchpadPaths(cfg PortlyConfig, facts doctorFacts) []doctorIssue {
	var issues []doctorIssue
	for _, p := range cfg.Projects {
		root := doctorExpand(p.Root, facts.Home)
		if isScratchPath(root) || isScratchPath(facts.ResolvePath(root)) {
			issues = append(issues, doctorIssue{
				Severity: doctorWarning, Kind: "scratchpadPath", Target: p.Name,
				Message: "Persistent project lives in a temporary folder that the system or an agent will delete: " + root + ". Use `portly temp` for one-off work.",
				Fix:     "portly remove --project " + shellQuote(p.Name),
			})
			continue
		}
		for _, s := range p.Servers {
			dir := doctorWorkingDirectory(p, s, facts.Home)
			if !isScratchPath(dir) && !isScratchPath(facts.ResolvePath(dir)) {
				continue
			}
			target := doctorName(p, s)
			issues = append(issues, doctorIssue{
				Severity: doctorWarning, Kind: "scratchpadPath", Target: target,
				Message: "Persistent server runs in a temporary folder that the system or an agent will delete: " + dir + ". Use `portly temp` for one-off work.",
				Fix:     "portly remove " + shellQuote(target),
			})
		}
	}
	return issues
}

// MARK: portConflict

func doctorNextFreePort(port int, taken map[int]bool) int {
	candidate := port + 1
	for i := 0; i < 65535; i++ {
		if candidate > 65535 {
			candidate = 3000
		}
		if !taken[candidate] {
			return candidate
		}
		candidate++
	}
	return port + 1
}

func doctorPortConflicts(cfg PortlyConfig, facts doctorFacts) []doctorIssue {
	type owner struct {
		p Project
		s ServerConfig
	}
	owners := map[int][]owner{}
	var order []int
	taken := map[int]bool{}
	for _, p := range cfg.Projects {
		for _, s := range p.Servers {
			if s.Port == nil {
				continue
			}
			port := *s.Port
			if _, ok := owners[port]; !ok {
				order = append(order, port)
			}
			owners[port] = append(owners[port], owner{p, s})
			taken[port] = true
		}
	}
	for port := range facts.Listeners {
		taken[port] = true
	}
	var issues []doctorIssue
	for _, port := range order {
		list := owners[port]
		if len(list) < 2 {
			continue
		}
		first := doctorName(list[0].p, list[0].s)
		for _, o := range list[1:] {
			target := doctorName(o.p, o.s)
			free := doctorNextFreePort(port, taken)
			taken[free] = true
			issues = append(issues, doctorIssue{
				Severity: doctorError, Kind: "portConflict", Target: target,
				Message: fmt.Sprintf("Port %d is also configured for %s; only one of them can run.", port, first),
				Fix:     fmt.Sprintf("portly update-server %s --port %d", shellQuote(target), free),
			})
		}
	}
	return issues
}

// MARK: portOccupiedByExternal

func doctorExternalPortOccupants(cfg PortlyConfig, facts doctorFacts) []doctorIssue {
	if facts.Listeners == nil {
		if !facts.ListenersTimedOut {
			return nil
		}
		return []doctorIssue{{
			Severity: doctorInfo, Kind: "inspectionTimedOut", Target: "ports",
			Message: "Port inspection did not answer in time; the external-listener check was skipped.",
			Fix:     "portly doctor",
		}}
	}
	var issues []doctorIssue
	for _, p := range cfg.Projects {
		for _, s := range p.Servers {
			if s.Port == nil {
				continue
			}
			port := *s.Port
			state := doctorServerState(facts, s.ID)
			if state != StateStopped && state != StateFailed {
				continue
			}
			l, held := facts.Listeners[port]
			if !held || facts.PortlyPIDs[l.PID] || facts.PortlyPorts[port] {
				continue
			}
			target := doctorName(p, s)
			issues = append(issues, doctorIssue{
				Severity: doctorWarning, Kind: "portOccupiedByExternal", Target: target,
				Message: fmt.Sprintf("Port %d is held by %s (pid %d) outside Portly, so this server cannot start. Inspect it with `portly port %d`.", port, l.Command, l.PID, port),
				Fix:     "portly take-over " + shellQuote(target),
			})
		}
	}
	return issues
}

// MARK: unknownCommand

// doctorShellBuiltins are builtins, reserved words and precommand modifiers
// of zsh, bash and sh.
var doctorShellBuiltins = map[string]bool{}

func init() {
	for _, name := range strings.Fields(". : [ [[ alias bg builtin case cd command declare echo eval exec exit export false fg for function hash if jobs kill let local nocorrect noglob print printf pushd pwd read readonly repeat return select set shift source test time trap true type typeset ulimit umask unalias unset until wait whence while") {
		doctorShellBuiltins[name] = true
	}
}

// firstCommandToken is the program a command line runs first, or "" when it
// starts with an environment assignment or shell syntax doctor cannot evaluate.
func firstCommandToken(command string) string {
	fields := strings.Fields(command)
	if len(fields) == 0 {
		return ""
	}
	token := fields[0]
	if strings.ContainsAny(token, "$`'\"\\(){}[]*?<>|;&!=#") {
		if token == "[" || token == "[[" {
			return token
		}
		return ""
	}
	if strings.HasPrefix(token, "~") && token != "~" && !strings.HasPrefix(token, "~/") {
		return ""
	}
	return token
}

func doctorUnknownCommands(cfg PortlyConfig, facts doctorFacts) []doctorIssue {
	if facts.LaunchPATH == nil {
		return nil
	}
	var issues []doctorIssue
	for _, p := range cfg.Projects {
		for _, s := range p.Servers {
			token := firstCommandToken(s.Command)
			if token == "" || doctorShellBuiltins[token] {
				continue
			}
			dir := doctorWorkingDirectory(p, s, facts.Home)
			target := doctorName(p, s)
			fix := "portly update-server " + shellQuote(target) + " --command '<command>'"
			if strings.Contains(token, "/") {
				var path string
				switch {
				case strings.HasPrefix(token, "~/"):
					path = doctorExpand(token, facts.Home)
				case filepath.IsAbs(token):
					path = token
				default:
					// A relative program cannot be judged without its folder.
					if !facts.DirExists(dir) {
						continue
					}
					path = filepath.Join(dir, token)
				}
				if facts.IsExecutable(path) {
					continue
				}
				issues = append(issues, doctorIssue{
					Severity: doctorError, Kind: "unknownCommand", Target: target,
					Message: fmt.Sprintf("Command %s is not an executable file (%s).", token, path),
					Fix:     fix,
				})
				continue
			}
			// Login shells keep an inherited PATH and prepend to it, so search both.
			search := *facts.LaunchPATH
			if override, ok := s.Env["PATH"]; ok {
				search = override + ":" + search
			}
			found := false
			for _, d := range strings.Split(search, ":") {
				if filepath.IsAbs(d) && facts.IsExecutable(filepath.Join(d, token)) {
					found = true
					break
				}
			}
			if found {
				continue
			}
			issues = append(issues, doctorIssue{
				Severity: doctorError, Kind: "unknownCommand", Target: target,
				Message: fmt.Sprintf("Command %s is not on the PATH servers launch with (login shell). Install it, use an absolute path, or set PATH in the server env.", token),
				Fix:     fix,
			})
		}
	}
	return issues
}

// MARK: unusedServers

func doctorUnusedServers(cfg PortlyConfig, facts doctorFacts) []doctorIssue {
	var issues []doctorIssue
	for _, p := range cfg.Projects {
		for _, s := range p.Servers {
			state := doctorServerState(facts, s.ID)
			files := facts.ServerLogs[s.ID]
			if (state != StateStopped && state != StateFailed) || len(files) == 0 {
				continue
			}
			var last time.Time
			var size int64
			for _, f := range files {
				if f.Modified.After(last) {
					last = f.Modified
				}
				size += f.Size
			}
			age := facts.Now.Sub(last)
			if age < doctorUnusedAfter {
				continue
			}
			days := int(age.Hours() / 24)
			// Portly creates an empty log when it registers a server and writes a
			// line on every start, so an empty file means it never started.
			message := fmt.Sprintf("Not started for %d days.", days)
			if size == 0 {
				message = fmt.Sprintf("Never started in the %d days since it was registered.", days)
			}
			target := doctorName(p, s)
			issues = append(issues, doctorIssue{
				Severity: doctorInfo, Kind: "unusedServers", Target: target,
				Message: message,
				Fix:     "portly remove " + shellQuote(target),
			})
		}
	}
	return issues
}

// MARK: staleTempLogs

func doctorStaleTemporaryLogs(facts doctorFacts) []doctorIssue {
	count := 0
	var bytes int64
	for _, f := range facts.TemporaryLogs {
		id := temporaryLogServerID(f.Name)
		if id == "" || facts.LiveTemporaryIDs[id] || facts.Now.Sub(f.Modified) < doctorStaleTempLogAge {
			continue
		}
		count++
		bytes += f.Size
	}
	if count == 0 {
		return nil
	}
	noun := "log"
	if count != 1 {
		noun = "logs"
	}
	return []doctorIssue{{
		Severity: doctorInfo, Kind: "staleTempLogs", Target: "logs",
		Message: fmt.Sprintf("%d temporary job %s older than 24h (%s) in %s. Portly sweeps them at launch.", count, noun, doctorBytes(bytes), facts.LogsDir),
		Fix:     "find " + shellQuote(facts.LogsDir) + " -name 'tmp_*.log' -mtime +1 -delete",
	}}
}

func doctorBytes(n int64) string {
	switch {
	case n >= 1_000_000_000:
		return fmt.Sprintf("%.1f GB", float64(n)/1e9)
	case n >= 1_000_000:
		return fmt.Sprintf("%.1f MB", float64(n)/1e6)
	case n >= 1_000:
		return fmt.Sprintf("%d KB", n/1_000)
	default:
		return fmt.Sprintf("%d bytes", n)
	}
}

// MARK: gathering

// doctorFactsFor snapshots supervisor state, then runs the slow probes (port
// scan, login shell PATH) in parallel with a deadline.
func (s *supervisor) doctorFactsFor(cfg PortlyConfig, timeout time.Duration) doctorFacts {
	facts := defaultDoctorFacts()
	s.mu.Lock()
	for id, rt := range s.runtimes {
		st := rt.status()
		facts.ServerStates[id] = st.State
		if !st.State.isActive() {
			continue
		}
		if st.Port != nil {
			facts.PortlyPorts[*st.Port] = true
		}
		if st.PID != nil {
			facts.PortlyPIDs[*st.PID] = true
		}
	}
	for _, id := range s.temporaryIDs {
		facts.LiveTemporaryIDs[id] = true
	}
	s.mu.Unlock()

	// Only stopped servers' ports matter for the occupant check.
	var ports []int
	for _, p := range cfg.Projects {
		for _, srv := range p.Servers {
			state := doctorServerState(facts, srv.ID)
			if srv.Port != nil && (state == StateStopped || state == StateFailed) {
				ports = append(ports, *srv.Port)
			}
		}
	}

	var mu sync.Mutex
	var listeners map[int]doctorListener
	var launchPATH *string
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		found := map[int]doctorListener{}
		for _, port := range ports {
			if occ := occupantOf(port); occ != nil {
				found[port] = doctorListener{PID: occ.PID, Command: occ.Command}
			}
		}
		mu.Lock()
		listeners = found
		mu.Unlock()
	}()
	go func() {
		defer wg.Done()
		path := loginShellPATH(timeout - time.Second)
		mu.Lock()
		launchPATH = path
		mu.Unlock()
	}()

	facts.ServerLogs, facts.TemporaryLogs = doctorLogFiles(facts.LogsDir, cfg)

	done := make(chan struct{})
	go func() { wg.Wait(); close(done) }()
	timedOut := false
	select {
	case <-done:
	case <-time.After(timeout):
		timedOut = true
	}
	mu.Lock()
	facts.Listeners = listeners
	facts.LaunchPATH = launchPATH
	mu.Unlock()
	facts.ListenersTimedOut = timedOut && facts.Listeners == nil
	facts.Now = time.Now()
	return facts
}

func doctorLogFiles(dir string, cfg PortlyConfig) (map[string][]doctorLogFile, []doctorLogFile) {
	servers := map[string]bool{}
	for _, p := range cfg.Projects {
		for _, s := range p.Servers {
			servers[s.ID] = true
		}
	}
	perServer := map[string][]doctorLogFile{}
	var temporary []doctorLogFile
	entries, err := os.ReadDir(dir)
	if err != nil {
		return perServer, nil
	}
	for _, entry := range entries {
		name := entry.Name()
		if entry.IsDir() || !strings.HasSuffix(name, ".log") {
			continue
		}
		info, err := entry.Info()
		if err != nil {
			continue
		}
		file := doctorLogFile{Name: name, Size: info.Size(), Modified: info.ModTime()}
		if temporaryLogServerID(name) != "" {
			temporary = append(temporary, file)
			continue
		}
		id := strings.TrimSuffix(strings.TrimSuffix(name, ".log"), ".1")
		if servers[id] {
			perServer[id] = append(perServer[id], file)
		}
	}
	return perServer, temporary
}

// loginShellPATH asks the same login shell servers launch through for its PATH.
func loginShellPATH(timeout time.Duration) *string {
	if timeout < time.Second {
		timeout = time.Second
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	shell, args := loginShell(`printf %s "$PATH"`)
	cmd := exec.CommandContext(ctx, shell, args...)
	cmd.Env = os.Environ()
	out, err := cmd.Output()
	if err != nil {
		return nil
	}
	path := strings.TrimSpace(string(out))
	if path == "" {
		return nil
	}
	return &path
}

// MARK: API and CLI

func (s *apiServer) doctor(w http.ResponseWriter, _ *http.Request) {
	cfg := s.sup.settings()
	writeOK(w, runDoctor(cfg, s.sup.doctorFactsFor(cfg, doctorDefaultGatherFor)))
}

func cmdDoctor(g globalOpts, args []string) int {
	fs := flag.NewFlagSet("doctor", flag.ExitOnError)
	_ = parseFlexible(fs, args)
	var report doctorReport
	if err := newClient(g.APIPort).get("doctor", &report); err != nil {
		fail(err.Error())
	}
	emit(report, g.JSON, report.render)
	return report.exitCode()
}
