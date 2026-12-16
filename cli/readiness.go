package main

import (
	"errors"
	"flag"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Readiness: `GET /wait`, `POST /ensure`, `portly ensure` and
// `portly start --wait`. Mirrors Sources/PortlyCore/Readiness.swift and
// Sources/PortlyApp/ReadinessRoutes.swift.

const (
	readinessLogTailLines          = 40
	defaultReadinessTimeoutSeconds = 120
	maximumReadinessTimeoutSeconds = 3600
	// portDriftCheckAfter is how long a starting server may go without a
	// listener before Portly looks for the ports its process tree opened.
	portDriftCheckAfter = 12 * time.Second
)

type ensureRequest struct {
	Path    string  `json:"path"`
	Server  *string `json:"server,omitempty"`
	Timeout *int    `json:"timeout,omitempty"`
}

type readinessResponse struct {
	Server    string      `json:"server"`
	URL       *string     `json:"url,omitempty"`
	State     ServerState `json:"state"`
	Ready     bool        `json:"ready"`
	Reused    bool        `json:"reused"`
	StartupMs *int        `json:"startupMs,omitempty"`
	Diagnosis *string     `json:"diagnosis,omitempty"`
	LogTail   []string    `json:"logTail"`
}

// exitCode is 0 ready, 1 failed or stopped, 124 still starting at the deadline.
func (r readinessResponse) exitCode() int {
	if r.Ready {
		return 0
	}
	if r.State == StateFailed || r.State == StateStopped {
		return 1
	}
	return 124
}

// MARK: - Runtime side

// diagnosticGate lets the log store match lines without taking the runtime
// lock (log notes are written while it is held). Matches queue up here and
// consumeOutput drains them in order once no lock is held.
type diagnosticGate struct {
	mu      sync.Mutex
	enabled bool
	port    *int
	gen     int
	pending []*startupDiagnosis
}

func (g *diagnosticGate) update(enabled bool, port *int, gen int) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.enabled = enabled
	g.port = port
	g.gen = gen
	if !enabled {
		g.pending = nil
	}
}

// observe runs under the log store lock: pure matching plus a leaf lock.
func (g *diagnosticGate) observe(line string) {
	if strings.HasPrefix(strings.TrimLeft(line, " \t"), "[portly]") {
		return
	}
	g.mu.Lock()
	enabled, port := g.enabled, g.port
	g.mu.Unlock()
	if !enabled {
		return
	}
	if d := matchStartupLine(line, port); d != nil {
		g.mu.Lock()
		g.pending = append(g.pending, d)
		g.mu.Unlock()
	}
}

func (g *diagnosticGate) drain() ([]*startupDiagnosis, int) {
	g.mu.Lock()
	defer g.mu.Unlock()
	out := g.pending
	g.pending = nil
	return out, g.gen
}

// recordDiagnosisLocked combines a new cause with the current one.
func (r *serverRuntime) recordDiagnosisLocked(d *startupDiagnosis) {
	combined := combineDiagnosis(r.diagnosis, d)
	if r.diagnosis != nil && *combined == *r.diagnosis {
		return
	}
	r.diagnosis = combined
	r.logs.note("diagnosis: " + combined.Message)
	r.notify()
}

// drainDiagnoses applies matched log lines. Called without any lock held.
func (r *serverRuntime) drainDiagnoses() {
	found, gen := r.diagGate.drain()
	if len(found) == 0 {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if gen != r.launchGen || r.healthy {
		return
	}
	for _, d := range found {
		r.recordDiagnosisLocked(d)
	}
}

// checkPortDrift looks, off any lock, for ports the process tree listens on
// instead of the configured one.
func (r *serverRuntime) checkPortDrift(gen, port, rootPID int) {
	if rootPID <= 0 {
		return
	}
	pids := processTree(rootPID)
	listening := listenerPortsByPID()
	seen := map[int]bool{}
	var others []int
	for pid := range pids {
		for _, p := range listening[pid] {
			if p != port && !seen[p] {
				seen[p] = true
				others = append(others, p)
			}
		}
	}
	sort.Ints(others)
	drift := portDriftDiagnosis(port, others)
	if drift == nil {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if gen != r.launchGen || r.healthy {
		return
	}
	r.recordDiagnosisLocked(drift)
}

// changedLocked returns a channel closed at the next notify().
func (r *serverRuntime) changedLocked() chan struct{} {
	if r.changeCh == nil {
		r.changeCh = make(chan struct{})
	}
	return r.changeCh
}

func (r *serverRuntime) broadcastLocked() {
	if r.changeCh != nil {
		close(r.changeCh)
	}
	r.changeCh = make(chan struct{})
}

func (r *serverRuntime) readyLocked() bool { return r.state == StateRunning && r.healthy }

func (r *serverRuntime) settledLocked() bool {
	return r.readyLocked() || r.state == StateFailed || r.state == StateStopped
}

func (r *serverRuntime) readiness(reused bool) readinessResponse {
	r.mu.Lock()
	ready := r.readyLocked()
	resp := readinessResponse{
		Server: r.projectName + "/" + r.config.Name,
		State:  r.state,
		Ready:  ready,
		Reused: reused,
	}
	if r.config.Port != nil {
		u := fmt.Sprintf("http://localhost:%d", *r.config.Port)
		resp.URL = &u
	}
	if !r.startedAt.IsZero() {
		end := r.readyAt
		if end.IsZero() {
			end = time.Now()
		}
		ms := int(end.Sub(r.startedAt).Milliseconds())
		if ms < 0 {
			ms = 0
		}
		resp.StartupMs = &ms
	}
	if !ready && r.diagnosis != nil {
		msg := r.diagnosis.Message
		resp.Diagnosis = &msg
	}
	r.mu.Unlock()
	resp.LogTail = r.logTail(readinessLogTailLines)
	if resp.LogTail == nil {
		resp.LogTail = []string{}
	}
	return resp
}

// waitReady blocks the calling goroutine until the server is healthy,
// failed, stopped, or the timeout passed. State changes wake it up.
func (r *serverRuntime) waitReady(timeout time.Duration, reused bool) readinessResponse {
	deadline := time.NewTimer(timeout)
	defer deadline.Stop()
	for {
		r.mu.Lock()
		settled := r.settledLocked()
		changed := r.changedLocked()
		r.mu.Unlock()
		if settled || timeout <= 0 {
			return r.readiness(reused)
		}
		select {
		case <-changed:
		case <-deadline.C:
			return r.readiness(reused)
		}
	}
}

func (r *serverRuntime) isReady() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.readyLocked()
}

// processTree returns rootPID and all its descendants.
func processTree(rootPID int) map[int]bool {
	tree := map[int]bool{rootPID: true}
	children := map[int][]int{}
	for _, p := range listProcesses() {
		children[p.ParentPID] = append(children[p.ParentPID], p.PID)
	}
	queue := []int{rootPID}
	for len(queue) > 0 {
		pid := queue[0]
		queue = queue[1:]
		for _, child := range children[pid] {
			if !tree[child] {
				tree[child] = true
				queue = append(queue, child)
			}
		}
	}
	return tree
}

var reSSPid = regexp.MustCompile(`pid=(\d+)`)

// listenerPortsByPID maps every TCP listener's pid to its ports, via lsof,
// falling back to ss on Linux hosts without lsof.
func listenerPortsByPID() map[int][]int {
	if out, err := exec.Command("lsof", "-nP", "-iTCP", "-sTCP:LISTEN", "-Fpn").Output(); err == nil && len(out) > 0 {
		return parseLsofListeners(string(out))
	}
	if out, err := exec.Command("ss", "-ltnpH").Output(); err == nil {
		return parseSSListeners(string(out))
	}
	return map[int][]int{}
}

func parseLsofListeners(out string) map[int][]int {
	result := map[int][]int{}
	pid := 0
	for _, line := range strings.Split(out, "\n") {
		if line == "" {
			continue
		}
		switch line[0] {
		case 'p':
			pid, _ = strconv.Atoi(line[1:])
		case 'n':
			if port := portFromAddress(line[1:]); pid != 0 && port != 0 {
				result[pid] = appendUnique(result[pid], port)
			}
		}
	}
	return result
}

func parseSSListeners(out string) map[int][]int {
	result := map[int][]int{}
	for _, line := range strings.Split(out, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 {
			continue
		}
		port := portFromAddress(fields[3])
		if port == 0 {
			continue
		}
		for _, m := range reSSPid.FindAllStringSubmatch(line, -1) {
			if pid, err := strconv.Atoi(m[1]); err == nil {
				result[pid] = appendUnique(result[pid], port)
			}
		}
	}
	return result
}

func portFromAddress(addr string) int {
	i := strings.LastIndex(addr, ":")
	if i < 0 {
		return 0
	}
	port, err := strconv.Atoi(strings.TrimSpace(addr[i+1:]))
	if err != nil {
		return 0
	}
	return port
}

func appendUnique(list []int, v int) []int {
	for _, x := range list {
		if x == v {
			return list
		}
	}
	return append(list, v)
}

// MARK: - Ensure resolution

type ensureMatch struct {
	Project Project
	Server  ServerConfig
}

func (m ensureMatch) target() string { return m.Project.Name + "/" + m.Server.Name }

// resolveEnsure picks the server `portly ensure` should bring up for path:
// the deepest project root or server directory containing it (symlinks
// resolved), then the server given, else the only one, else a unique web or
// dev. A server directory deeper than its project root selects that server.
func resolveEnsure(cfg PortlyConfig, path string, server string) (ensureMatch, error) {
	wanted := strings.TrimSpace(server)
	if wanted != "" && (strings.Contains(wanted, "/") || serverByID(cfg, wanted) != nil) {
		hit, err := cfg.resolveServer(wanted)
		if err != nil {
			return ensureMatch{}, err
		}
		if hit == nil {
			return ensureMatch{}, errors.New("No server matching '" + wanted + "'")
		}
		return ensureMatch{Project: *hit.Project, Server: *hit.Server}, nil
	}

	target := canonicalPath(path)
	bestDepth := -1
	var bestProject *Project
	var bestServers []ServerConfig
	for i := range cfg.Projects {
		project := &cfg.Projects[i]
		root := canonicalPath(project.Root)
		type scope struct {
			dir     string
			servers []ServerConfig
		}
		scopes := []scope{{dir: root}}
		for _, candidate := range project.Servers {
			dir := canonicalPath(serverDirectory(candidate, project.Root))
			if dir == root {
				continue
			}
			merged := false
			for j := range scopes {
				if scopes[j].dir == dir {
					scopes[j].servers = append(scopes[j].servers, candidate)
					merged = true
					break
				}
			}
			if !merged {
				scopes = append(scopes, scope{dir: dir, servers: []ServerConfig{candidate}})
			}
		}
		for _, sc := range scopes {
			if ensurePathContains(sc.dir, target) && len(sc.dir) > bestDepth {
				bestDepth = len(sc.dir)
				bestProject = project
				bestServers = sc.servers
			}
		}
	}
	if bestProject == nil {
		return ensureMatch{}, errors.New("No Portly project contains " + target + ". Register it: portly add-project --name <name> --path " + target)
	}
	project := *bestProject

	if wanted != "" {
		for _, s := range project.Servers {
			if strings.EqualFold(s.Name, wanted) {
				return ensureMatch{Project: project, Server: s}, nil
			}
		}
		return ensureMatch{}, errors.New(project.Name + " has no server named '" + wanted + "'. Servers: " + serverCandidates(project, project.Servers))
	}
	if len(bestServers) == 1 {
		return ensureMatch{Project: project, Server: bestServers[0]}, nil
	}
	pool := bestServers
	if len(pool) == 0 {
		pool = project.Servers
	}
	if len(pool) == 0 {
		return ensureMatch{}, errors.New(project.Name + " has no servers. Add one: portly add-server --project " + project.Name + " --name web --command '<command>' --port <port>")
	}
	if len(pool) == 1 {
		return ensureMatch{Project: project, Server: pool[0]}, nil
	}
	var preferred []ServerConfig
	for _, s := range pool {
		if name := strings.ToLower(s.Name); name == "web" || name == "dev" {
			preferred = append(preferred, s)
		}
	}
	if len(preferred) == 1 {
		return ensureMatch{Project: project, Server: preferred[0]}, nil
	}
	return ensureMatch{}, errors.New(project.Name + " has several servers: " + serverCandidates(project, pool) + ". Pass one: portly ensure <server>")
}

func serverByID(cfg PortlyConfig, id string) *ServerConfig {
	for i := range cfg.Projects {
		for j := range cfg.Projects[i].Servers {
			if cfg.Projects[i].Servers[j].ID == id {
				return &cfg.Projects[i].Servers[j]
			}
		}
	}
	return nil
}

func serverDirectory(s ServerConfig, root string) string {
	if s.Directory == nil || *s.Directory == "" {
		return root
	}
	dir := *s.Directory
	if filepath.IsAbs(dir) || stringsHasTilde(dir) {
		return dir
	}
	return filepath.Join(expandPath(root), dir)
}

func serverCandidates(project Project, servers []ServerConfig) string {
	names := make([]string, len(servers))
	for i, s := range servers {
		names[i] = project.Name + "/" + s.Name
	}
	return strings.Join(names, ", ")
}

func ensurePathContains(dir, path string) bool {
	if path == dir {
		return true
	}
	prefix := dir
	if !strings.HasSuffix(prefix, "/") {
		prefix += "/"
	}
	return strings.HasPrefix(path, prefix)
}

// canonicalPath is absolute and clean, with symlinks resolved through the
// deepest existing ancestor, so /tmp and /private/tmp agree.
func canonicalPath(path string) string {
	abs, err := filepath.Abs(expandPath(path))
	if err != nil {
		abs = filepath.Clean(path)
	}
	existing := abs
	var rest []string
	for {
		if resolved, err := filepath.EvalSymlinks(existing); err == nil {
			for i := len(rest) - 1; i >= 0; i-- {
				resolved = filepath.Join(resolved, rest[i])
			}
			return resolved
		}
		parent := filepath.Dir(existing)
		if parent == existing {
			return abs
		}
		rest = append(rest, filepath.Base(existing))
		existing = parent
	}
}

// MARK: - API

func readinessTimeout(raw *int) (time.Duration, bool) {
	value := defaultReadinessTimeoutSeconds
	if raw != nil {
		value = *raw
	}
	if value < 0 || value > maximumReadinessTimeoutSeconds {
		return 0, false
	}
	return time.Duration(value) * time.Second, true
}

var readinessTimeoutMessage = fmt.Sprintf("Timeout must be between 0 and %d seconds", maximumReadinessTimeoutSeconds)

func (s *apiServer) wait(w http.ResponseWriter, r *http.Request) {
	query := r.URL.Query().Get("server")
	if query == "" {
		writeFail(w, http.StatusBadRequest, "Missing ?server=")
		return
	}
	var raw *int
	if v := r.URL.Query().Get("timeout"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil {
			writeFail(w, http.StatusBadRequest, readinessTimeoutMessage)
			return
		}
		raw = &n
	}
	timeout, ok := readinessTimeout(raw)
	if !ok {
		writeFail(w, http.StatusBadRequest, readinessTimeoutMessage)
		return
	}
	rt, err := s.sup.resolveRuntime(query)
	if err != nil {
		writeFail(w, http.StatusBadRequest, err.Error())
		return
	}
	if rt == nil {
		writeFail(w, http.StatusNotFound, "No server matching '"+query+"'")
		return
	}
	writeOK(w, rt.waitReady(timeout, false))
}

func (s *apiServer) ensure(w http.ResponseWriter, r *http.Request) {
	var body ensureRequest
	if err := decodeBody(r, &body); err != nil {
		writeFail(w, http.StatusBadRequest, err.Error())
		return
	}
	if strings.TrimSpace(body.Path) == "" {
		writeFail(w, http.StatusBadRequest, `Missing "path"`)
		return
	}
	timeout, ok := readinessTimeout(body.Timeout)
	if !ok {
		writeFail(w, http.StatusBadRequest, readinessTimeoutMessage)
		return
	}
	server := ""
	if body.Server != nil {
		server = *body.Server
	}
	match, err := resolveEnsure(s.sup.settings(), body.Path, server)
	if err != nil {
		writeFail(w, http.StatusNotFound, err.Error())
		return
	}
	rt := s.sup.runtimeByID(match.Server.ID)
	if rt == nil {
		writeFail(w, http.StatusInternalServerError, match.target()+" has no runtime yet; retry in a moment")
		return
	}
	if rt.isReady() {
		writeOK(w, rt.readiness(true))
		return
	}
	// starting, restarting or unhealthy: already on its way, just wait.
	if !rt.isRunning() {
		rt.start()
	}
	writeOK(w, rt.waitReady(timeout, false))
}

// MARK: - CLI

// longPoll is a request allowed to stay open for the server-side wait.
func (c *portlyClient) longPoll(method, path string, body, dest any, seconds int) error {
	saved := c.http
	c.http = &http.Client{Timeout: time.Duration(max(0, seconds)+15) * time.Second}
	defer func() { c.http = saved }()
	return c.request(method, path, body, dest, true)
}

func cmdEnsure(g globalOpts, args []string) int {
	fs := flag.NewFlagSet("ensure", flag.ExitOnError)
	path := fs.String("path", "", "folder inside the project (default: current folder)")
	timeout := fs.Int("timeout", defaultReadinessTimeoutSeconds, "seconds to wait")
	_ = parseFlexible(fs, args)
	folder := *path
	if folder == "" {
		folder, _ = os.Getwd()
	}
	body := ensureRequest{Path: folder, Timeout: timeout}
	if fs.NArg() > 0 {
		server := fs.Arg(0)
		body.Server = &server
	}
	var resp readinessResponse
	if err := newClient(g.APIPort).longPoll(http.MethodPost, "ensure", body, &resp, *timeout); err != nil {
		fail(err.Error())
	}
	return finishReadiness(resp, g.JSON, *timeout)
}

// cmdStartWait is `portly start <server> --wait [--timeout 120]`.
func cmdStartWait(g globalOpts, server string, timeout int) int {
	c := newClient(g.APIPort)
	var started actionResponse
	if err := c.post("start", targetRequest{Server: &server}, &started); err != nil {
		fail(err.Error())
	}
	var resp readinessResponse
	path := fmt.Sprintf("wait?server=%s&timeout=%d", url.QueryEscape(server), timeout)
	if err := c.longPoll(http.MethodGet, path, nil, &resp, timeout); err != nil {
		fail(err.Error())
	}
	return finishReadiness(resp, g.JSON, timeout)
}

// finishReadiness prints the result and exits 0 ready, 1 failed, 124 timeout.
func finishReadiness(resp readinessResponse, asJSON bool, timeout int) int {
	if asJSON {
		emit(resp, true, func() string { return "" })
	} else if resp.Ready {
		if resp.URL != nil {
			fmt.Println(*resp.URL)
		} else {
			fmt.Println(resp.Server + " ready")
		}
	}
	code := resp.exitCode()
	if code != 0 && !asJSON {
		var lines []string
		if code == 124 {
			lines = append(lines, fmt.Sprintf("Error: %s not ready after %ds (state: %s)", resp.Server, timeout, resp.State))
		} else {
			lines = append(lines, fmt.Sprintf("Error: %s failed (state: %s)", resp.Server, resp.State))
		}
		if resp.Diagnosis != nil {
			lines = append(lines, "Diagnosis: "+*resp.Diagnosis)
		}
		if len(resp.LogTail) > 0 {
			lines = append(lines, fmt.Sprintf("--- last %d log lines ---", len(resp.LogTail)))
			lines = append(lines, resp.LogTail...)
		}
		fmt.Fprintln(os.Stderr, strings.Join(lines, "\n"))
	}
	os.Exit(code)
	return code
}

// startWaitArgs detects `start <server> --wait [--timeout N]`. ok is false
// without --wait, so plain starts keep their original parsing.
func startWaitArgs(args []string) (server string, timeout int, ok bool) {
	fs := flag.NewFlagSet("start", flag.ExitOnError)
	wait := fs.Bool("wait", false, "wait until healthy")
	project := fs.String("project", "", "project")
	seconds := fs.Int("timeout", defaultReadinessTimeoutSeconds, "seconds to wait")
	_ = parseFlexible(fs, args)
	if !*wait {
		return "", 0, false
	}
	if *project != "" || fs.NArg() == 0 {
		fail("--wait needs one server, not --project.")
	}
	return fs.Arg(0), *seconds, true
}
