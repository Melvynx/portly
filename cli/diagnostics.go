package main

import (
	"regexp"
	"strconv"
	"strings"
)

// startupDiagnosis is a deterministic explanation for a server that failed or
// is stuck starting. priority decides which cause wins when several lines
// match: a specific root cause beats the generic wrapper error a package
// manager prints after it. Mirrors Sources/PortlyApp/StartupDiagnostics.swift.
type startupDiagnosis struct {
	Kind     string
	Message  string
	Priority int
	// Port is the port the server left (portMoved) or reports (urlPortMismatch).
	Port int
}

const (
	diagPortMoved           = "portMoved"
	diagURLPortMismatch     = "urlPortMismatch"
	diagPortDrift           = "portDrift"
	diagPortInUse           = "portInUse"
	diagCommandNotFound     = "commandNotFound"
	diagMissingScript       = "missingScript"
	diagMissingModule       = "missingModule"
	diagMissingEnv          = "missingEnv"
	diagDatabaseUnreachable = "databaseUnreachable"
	diagDependencyDown      = "dependencyDown"
	diagPermissionDenied    = "permissionDenied"
	diagCompileFailed       = "compileFailed"
	diagPnpmError           = "pnpmError"
	diagScriptFailed        = "scriptFailed"
)

var (
	rePortBusy      = regexp.MustCompile(`[Pp]ort (\d+) is (?:already )?in use`)
	rePortNext      = regexp.MustCompile(`trying (\d+) instead|using available port (\d+)`)
	reAnnouncedURL  = regexp.MustCompile(`(?i)(?:Local|Network|ready|started server on|listening on)[^\n]*?https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\]):(\d+)`)
	reColonPort     = regexp.MustCompile(`:(\d{2,5})\b`)
	reCmdNotFound   = regexp.MustCompile(`command not found: ([^\s'"]+)`)
	reShellNotFound = regexp.MustCompile(`^(?:/bin/|/usr/bin/(?:env )?)?(?:z|ba|da)?sh: (?:line )?(?:\d+: )?([^\s:'"]+): (?:command )?not found`)
	reMissingScript = regexp.MustCompile("[Mm]issing script:?\\s*[\"'`]?([\\w:.\\-]+)")
	reMissingModule = regexp.MustCompile(`Cannot find (?:module|package) ['"]([^'"]+)['"]`)
	reEnvNotFound   = regexp.MustCompile(`Environment variable not found: ([A-Za-z_][A-Za-z0-9_]*)`)
	reMissingEnv    = regexp.MustCompile("[Mm]issing (?:required )?env(?:ironment)?(?: var(?:iable)?)?s?:?\\s*[\"'`]?([A-Z][A-Z0-9_]{2,})")
	reEnvUndefined  = regexp.MustCompile(`process\.env\.([A-Za-z_][A-Za-z0-9_]*) is not defined|\b([A-Z][A-Z0-9]*_[A-Z0-9_]+) is not defined`)
	reDatabaseAt    = regexp.MustCompile("database server at [`'\"]?([^`'\"\\s]+)")
	reRefusedAt     = regexp.MustCompile(`ECONNREFUSED\s+([\w.\-]+:\d+|\[[0-9a-fA-F:]+\]:\d+)`)
	rePnpmCode      = regexp.MustCompile(`\b(ERR_PNPM_[A-Z_]+)`)
)

// firstGroup returns the first non-empty capture group of the first match.
func firstGroup(re *regexp.Regexp, line string) string {
	m := re.FindStringSubmatch(line)
	for i := 1; i < len(m); i++ {
		if m[i] != "" {
			return m[i]
		}
	}
	return ""
}

func firstGroupInt(re *regexp.Regexp, line string) int {
	n, err := strconv.Atoi(firstGroup(re, line))
	if err != nil {
		return 0
	}
	return n
}

// matchStartupLine returns the diagnosis a single sanitized output line
// proves, or nil. configuredPort is the port Portly health-checks (nil when
// the server has none).
func matchStartupLine(raw string, configuredPort *int) *startupDiagnosis {
	line := strings.Trim(raw, " \t")
	if line == "" || strings.HasPrefix(line, "[portly]") {
		return nil
	}
	lower := strings.ToLower(line)

	if busy := firstGroupInt(rePortBusy, line); busy != 0 {
		if next := firstGroupInt(rePortNext, line); next != 0 {
			return &startupDiagnosis{
				Kind:     diagPortMoved,
				Message:  "moved to " + itoa(next) + " because " + itoa(busy) + " is in use — free " + itoa(busy) + " or pin the port (--port $PORT, strictPort)",
				Priority: 90,
				Port:     busy,
			}
		}
		if strings.Contains(lower, "trying another") {
			return &startupDiagnosis{
				Kind:     diagPortMoved,
				Message:  "Vite left " + itoa(busy) + " because it is in use — free " + itoa(busy) + " or set --port $PORT --strictPort",
				Priority: 90,
				Port:     busy,
			}
		}
		return portInUseDiagnosis(busy)
	}

	if configuredPort != nil {
		if announced := firstGroupInt(reAnnouncedURL, line); announced != 0 && announced != *configuredPort {
			configured := itoa(*configuredPort)
			return &startupDiagnosis{
				Kind:     diagURLPortMismatch,
				Message:  "the server listens on " + itoa(announced) + ", not the configured port " + configured + " — make the command honor PORT (--port $PORT) or set the server port to " + itoa(announced),
				Priority: 88,
				Port:     announced,
			}
		}
	}

	if strings.Contains(line, "EADDRINUSE") || strings.Contains(lower, "address already in use") {
		port := firstGroupInt(reColonPort, line)
		if port == 0 && configuredPort != nil {
			port = *configuredPort
		}
		if port != 0 {
			return portInUseDiagnosis(port)
		}
		return &startupDiagnosis{
			Kind:     diagPortInUse,
			Message:  "a port the server needs is already in use (EADDRINUSE) — stop the other process or change the port",
			Priority: 85,
		}
	}

	command := firstGroup(reCmdNotFound, line)
	if command == "" {
		command = firstGroup(reShellNotFound, line)
	}
	if command != "" {
		return &startupDiagnosis{
			Kind:     diagCommandNotFound,
			Message:  "command not found: " + command + " — install dependencies (npm/pnpm/bun install) or fix the command and PATH",
			Priority: 80,
		}
	}

	if strings.Contains(lower, "missing script") {
		name := "for this command"
		if script := firstGroup(reMissingScript, line); script != "" {
			name = `"` + script + `"`
		}
		return &startupDiagnosis{
			Kind:     diagMissingScript,
			Message:  "package.json has no script " + name + " — fix the server command or add the script",
			Priority: 80,
		}
	}

	if strings.Contains(line, "Cannot find module") || strings.Contains(line, "MODULE_NOT_FOUND") || strings.Contains(line, "Cannot find package") {
		what := "a module is missing (MODULE_NOT_FOUND)"
		if module := firstGroup(reMissingModule, line); module != "" {
			what = "module '" + module + "' is missing"
		}
		return &startupDiagnosis{
			Kind:     diagMissingModule,
			Message:  what + " — run the package install (npm/pnpm/bun install) in the project",
			Priority: 75,
		}
	}

	env := firstGroup(reEnvNotFound, line)
	if env == "" {
		env = firstGroup(reMissingEnv, line)
	}
	if env == "" {
		env = firstGroup(reEnvUndefined, line)
	}
	if env != "" {
		return &startupDiagnosis{
			Kind:     diagMissingEnv,
			Message:  "environment variable " + env + " is not set — add it to .env or the server's env",
			Priority: 70,
		}
	}

	if strings.Contains(lower, "invalid environment variables") {
		return &startupDiagnosis{
			Kind:     diagMissingEnv,
			Message:  "environment variables are missing or invalid — check .env against the env schema",
			Priority: 70,
		}
	}

	if strings.Contains(line, "P1001") || strings.Contains(line, "Can't reach database server") {
		at := ""
		if target := firstGroup(reDatabaseAt, line); target != "" {
			at = " at " + target
		}
		return &startupDiagnosis{
			Kind:     diagDatabaseUnreachable,
			Message:  "Prisma cannot reach the database" + at + " (P1001) — start the database or fix DATABASE_URL",
			Priority: 70,
		}
	}

	if strings.Contains(line, "ECONNREFUSED") {
		at := ""
		if target := firstGroup(reRefusedAt, line); target != "" {
			at = " (" + target + ")"
		}
		return &startupDiagnosis{
			Kind:     diagDependencyDown,
			Message:  "a dependency refused the connection" + at + " — start the database or service it needs",
			Priority: 60,
		}
	}

	if strings.Contains(lower, "permission denied") || strings.Contains(line, "EACCES") {
		return &startupDiagnosis{
			Kind:     diagPermissionDenied,
			Message:  "permission denied — check file permissions, or use a port above 1024",
			Priority: 60,
		}
	}

	if strings.Contains(line, "Failed to compile") {
		return &startupDiagnosis{
			Kind:     diagCompileFailed,
			Message:  "the app failed to compile — fix the error printed above it in the logs",
			Priority: 50,
		}
	}

	if code := firstGroup(rePnpmCode, line); code != "" {
		return &startupDiagnosis{
			Kind:     diagPnpmError,
			Message:  "pnpm failed (" + code + ") — see the log tail",
			Priority: 30,
		}
	}

	if strings.Contains(line, "ELIFECYCLE") {
		return &startupDiagnosis{
			Kind:     diagScriptFailed,
			Message:  "the package script exited with an error (ELIFECYCLE) — the cause is in the lines above",
			Priority: 20,
		}
	}
	return nil
}

func portInUseDiagnosis(port int) *startupDiagnosis {
	p := itoa(port)
	return &startupDiagnosis{
		Kind:     diagPortInUse,
		Message:  "port " + p + " is already in use — stop the other process (portly port " + p + ") or change the port",
		Priority: 85,
		Port:     port,
	}
}

// portDriftDiagnosis reports a process tree listening elsewhere than the
// configured port.
func portDriftDiagnosis(configuredPort int, otherPorts []int) *startupDiagnosis {
	if len(otherPorts) == 0 {
		return nil
	}
	list := make([]string, len(otherPorts))
	for i, p := range otherPorts {
		list[i] = itoa(p)
	}
	joined := strings.Join(list, ", ")
	suggestion := ""
	if len(otherPorts) == 1 {
		suggestion = " or set the server port to " + joined
	}
	return &startupDiagnosis{
		Kind:     diagPortDrift,
		Message:  "the process listens on " + joined + ", not the configured port " + itoa(configuredPort) + " — make the command honor PORT (--port $PORT)" + suggestion,
		Priority: 89,
		Port:     otherPorts[0],
	}
}

// occupiedDiagnosis is a port already owned by another process before spawn.
func occupiedDiagnosis(port int, command string, pid int) *startupDiagnosis {
	return &startupDiagnosis{
		Kind:     diagPortInUse,
		Message:  "port " + itoa(port) + " is already used by " + command + " (pid " + itoa(pid) + ") — stop it or run portly take-over",
		Priority: 95,
		Port:     port,
	}
}

// combineDiagnosis keeps the more specific cause. A Vite "port in use" line
// followed by its "Local:" URL becomes one sentence naming both ports.
func combineDiagnosis(current, next *startupDiagnosis) *startupDiagnosis {
	if current == nil {
		return next
	}
	if next == nil {
		return current
	}
	if current.Kind == diagPortMoved && next.Kind == diagURLPortMismatch &&
		current.Port != 0 && next.Port != 0 && current.Port != next.Port {
		vite := strings.HasPrefix(current.Message, "Vite")
		label, flags := "The server", "pin the port with --port $PORT"
		if vite {
			label, flags = "Vite", "set --port $PORT or strictPort"
		}
		return &startupDiagnosis{
			Kind:     diagPortMoved,
			Message:  label + " moved to " + itoa(next.Port) + " because " + itoa(current.Port) + " is in use — " + flags,
			Priority: current.Priority,
			Port:     current.Port,
		}
	}
	if next.Priority > current.Priority {
		return next
	}
	return current
}
