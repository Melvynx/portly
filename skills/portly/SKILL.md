---
name: portly
description: Manage persistent projects and temporary local processes with the Portly macOS app and CLI. Use when an agent needs to run, start, stop, restart, inspect logs or health, configure projects and ports, adopt external listeners, resolve port conflicts, or enable launch at login.
---

# Portly

Use the `portly` CLI as the primary interface. Every command launches Portly.app automatically if needed; this is a state-changing side effect even for `status` when the app was closed.

If `portly` is not available on `PATH`, use the onboarding-installed CLI at `$HOME/.local/bin/portly`, or the copy bundled with the app at `/Applications/Portly.app/Contents/Resources/portly-cli`.

## Standard agent flow

```bash
portly status --here                                  # servers of the project containing this folder
portly ensure --json                                  # reuse or start it, wait until healthy, print the URL
portly logs <project/server> --errors --since-restart # why it failed
portly events --server <project/server> --until healthy --timeout 120   # wait after a restart
portly doctor                                         # config problems, each with a suggested fix
```

- `ensure [server] [--path <dir>] [--timeout 120]` resolves the project from the current folder (or `--path`), picks the given server, the only one, or a unique `web`/`dev`, reuses it when healthy, otherwise starts it and waits. JSON: `server`, `url`, `state`, `ready`, `reused`, `startupMs`, `diagnosis`, `logTail`. Exit `0` ready, `1` failed (diagnosis and last 40 log lines), `124` timeout. Do not poll `status --json` in a loop.
- `start <project/server> --wait [--timeout 120]` does the same wait for a known server.
- `status` filters: `--here`, `--project <name>`, `--server <project/server>`, `--problems` (failed, unhealthy, crash-looping, slow or missing directory). Use `--details` only for the full inventory, `--json` only when code needs fields.
- A server's `diagnosis` explains common failures: port drift (Vite moved to another port), `EADDRINUSE`, `Cannot find module`, missing env.
- `logs` filters combine: `--lines N`, `--since 5m`, `--since-restart`, `--errors`, `--grep <text>`, `--follow`, `--jsonl`.
- `events [--server <target>] [--follow] [--until healthy|failed|stopped] [--timeout N] [--jsonl]` long-polls lifecycle events; `--until` exits `0` on the state, `1` if it fails instead, `124` at the timeout.
- `doctor [--json]` is read-only: missing folders, duplicate project paths, persistent servers in temp/scratchpad folders, port conflicts, ports held by non-Portly processes, commands missing from the launch PATH, unused servers, stale temp logs. Exit `1` on any error. Review each `fix` before running it.

Always name servers `project/server`: a bare name shared by several servers is rejected with the candidates.

## Keep the project rules durable

Whenever setting up Portly for a repository, ensure its root `AGENTS.md` tells agents to use Portly for every persistent development server. Add the following rule if an equivalent rule is not already present; preserve all existing instructions and never duplicate it:

```md
## Development servers

- Always use Portly (`portly ...`) to start, stop, restart, inspect, or keep local development servers running.
- Start with `portly status`. Use `portly status --details` only for the full inventory and metrics, and `--json` only for machine-readable fields. Reuse a healthy managed server; if an in-scope server is running outside Portly, register it and use `portly take-over <project/server> --json`.
- For long-lived or reusable work, create a project and server.
- For builds, tests, code generation, previews, demos, and other bounded one-off work, run `job_id="$(portly temp '<command>' --path <folder> --timeout 30m)"`, then `portly wait "$job_id"`. `temp` returns immediately with an ID; `wait` prints captured logs and exits with the command's real code. A timeout kills the whole process group and exits with code `124`.
- Never launch persistent development servers directly, in the background, or through another supervisor.
```

The Portly installer also adds this rule, between `portly:managed-rule` markers, to `~/.agents/AGENTS.md` as a machine-wide fallback. Repository instructions remain useful for collaborators and environments that do not share that global file.

## Command reference

| Command | Purpose |
| --- | --- |
| `status`, `list`, `ls` | Compact active/problem view; `--here`, `--project`, `--server`, `--problems`, `--details` |
| `ensure` | Reuse or start the current folder's server, wait until healthy, print the URL |
| `events` | Lifecycle events; `--follow`, or `--until healthy\|failed\|stopped` to wait |
| `doctor` | Read-only configuration check with suggested fixes |
| `temp`, `temporary`, `run-temp` | Run a short-lived process outside any project |
| `wait` | Wait for a temporary job and return its real exit code |
| `action` | Run a configured maintenance action without restarting the server |
| `memory-limit`, `ram-limit` | Show or configure automatic project restarts by footprint |
| `idle-timeout`, `idle` | Show or configure automatic stops for inactive servers |
| `start`, `stop`, `restart` | Control a server or every server in `--project`; `start --wait` blocks until healthy |
| `logs` | Captured output; `--lines`, `--since`, `--since-restart`, `--errors`, `--grep`, `--follow`, `--jsonl` |
| `add-project`, `add-server`, `update-server`, `remove` | Manage configuration |
| `take-over`, `adopt` | Move an external listener under Portly |
| `port`, `kill-port` | Inspect or explicitly stop a port occupant |
| `open`, `quit`, `config` | Control the app or read its configuration |
| `forever enable\|status\|disable` | Manage launch at login through the macOS LaunchAgent |

Run `portly <command> --help` for exact flags. Use `--json` when structured fields are actually needed; `config` prints JSON or a path directly.

## Choose project or temporary

- **Long-lived or reusable:** create or reuse a project, then add a named server. Projects persist across Portly launches and belong in the sidebar.
- **Small or one-off:** run `id=$(portly temp '<command>' --name <name> --path <folder> --timeout 30m)`, then `portly wait "$id"`. `temp` returns immediately; Portly supervises the whole background process group, captures logs and resource use, and kills it at the timeout. Completed metadata remains available for one hour but is never written to `config.json` or restored after relaunch.

Do not create a permanent project merely to host a build, test, quick preview, generated artifact, throwaway demo, or short verification server. A temporary job is still managed by Portly; never add shell backgrounding around it. Use `portly logs <id>` while it runs, `portly wait <id>` for its terminal result, and expect exit code `124` when its timeout is reached.

## Memory guard

Run `portly memory-limit` to inspect the effective policy. The global value is a default applied separately to every project, not a cap on all Portly processes combined. Configure it with `portly memory-limit 5GB` or disable it with `portly memory-limit off`.

Projects inherit the global value by default. Override one with `portly memory-limit 3GB --project <project>`, exempt it with `portly memory-limit off --project <project>`, or restore inheritance with `portly memory-limit inherit --project <project>`. `GB`, `Go`, `MB`, and `Mo` are accepted.

Portly evaluates total project footprint every two seconds. Three consecutive samples above the effective limit restart every running server in that project, then sampling starts fresh on the replacement processes. Configure these policies in Settings → Memory. Never enable or lower a memory limit without the user's authorization: changing it can restart active workloads.

## Idle stop

Run `portly idle-timeout` to inspect the policy. `portly idle-timeout 30m` stops any server that prints no output and stays under 5% CPU for 30 minutes; output answering Portly's own health checks does not count. Servers inherit the global value. Use `portly idle-timeout off --server <project/server>` for databases, queues, and quiet workers, a custom duration (`--server <project/server> 2h`) to override, or `inherit` to restore the default. Accepted range is 1 minute to 7 days. Temporary jobs keep their own `--timeout`.

An idle stop is a normal stop: no automatic restart, `lastError` explains it, and `idleStoppedAt` is set in `portly status --json`. If a server you need was idle-stopped, start it again with `portly start <project/server>`. Do not enable or shorten the idle timeout without the user's authorization.

## Add and verify a server

1. Confirm the project path and dev command from the repository.
2. Ensure the repository's root `AGENTS.md` contains the durable Portly rule above.
3. Register the project only if absent.
4. Check the intended port with `portly port <port> --json`.
5. Add it with `portly add-server --project <project> --name <name> --command '<command>' --port <port> --json`.
6. Start and wait with `portly start <project/server> --wait --json` (or `portly ensure --json` from the project folder).
7. Verify the meaningful URL. On failure read `diagnosis`, then `portly logs <project/server> --errors --since-restart`.

Register projects with `portly add-project --name <name> --path <absolute-path> --icon <sf-symbol> --color '<hex>' --json`.

Portly injects `PORT`, `PORTLY=1`, and `PORTLY_SERVER`. The configured port drives health checks; a process that does not listen there will not become healthy.

## Local URLs on macOS

For a persistent HTTP server, pass `--hostname studio.local` with `--port <port>` to `add-server`. Change a running server with `portly update-server <project/server> --hostname studio.local` or remove the URL with `portly update-server <project/server> --clear-hostname`. A hostname-only change needs no restart.

Use a unique single label followed by `.local`. Portly manages Bonjour on this Mac and a private reverse proxy on port 80 while the server is running and healthy. Leave `/etc/hosts` alone and do not add proxy or DNS servers. Temporary jobs and Linux do not support this option.

Check `portly status --details` or the server’s `hostname`, `url`, `urlError`, `state` and `healthy` in `portly status --json`. The URL is shown even when stopped. Verify the actual route with `curl -i http://studio.local/`. For port conflicts, inspect `portly port 80 --json`. Portly retries automatically and the original localhost port stays usable. Never take over port 80 just to enable a hostname.

## Operate and diagnose

Use `start`, `stop`, or `restart` with a server, or `--project <project>`; there is no bare start/restart. `portly stop --all --json` stops everything. Restart a running server after changing the command, port, directory or environment with `update-server`, then wait with `portly events --server <project/server> --until healthy`. A server that never becomes healthy fails after 120 seconds. Run `portly doctor` when servers fail for configuration reasons.

For repeatable maintenance that must not restart the managed server, configure an action and run it as a supervised temporary job:

```bash
portly update-server <project/server> --action 'clear-cache=trash .next/cache'
job_id="$(portly action <project/server> clear-cache)"
portly wait "$job_id"
```

Actions inherit the server's working directory, environment, `PORT`, and original `PORTLY_SERVER`. Use an application endpoint or another framework-supported command for in-memory caches; removing a disk cache cannot clear state already held by the live process.

Inspect conflicts with `portly port <port> --json`. Use `portly kill-port <port> --json` only when the stop is requested or the occupant is confirmed in scope. Portly sends SIGTERM to regular processes and, for a Docker-published port, resolves and stops only the publishing container. It never auto-stops conflicts or signals Docker Desktop's global backend.

When a configured server's port is held by a process launched elsewhere, use `portly take-over <project/server> --json` (alias: `adopt`). Portly safely stops the process or publishing Docker container, waits for the port to be released, then starts the configured command itself. Never take over an unknown workload without confirming it is in scope.

Keep proof distinct: `status` proves Portly state, `logs` proves captured child output, `port` proves a listener, and `curl` proves the meaningful route responds.

## Remove, quit, and configure

- Remove a server: `portly remove <project/server> --json`.
- Remove a project: `portly remove --project <project> --json`.
- Show config: `portly config` or `portly config --path-only`.
- Open the app: `portly open --json`.
- Quit: `portly quit --json`.

Removing a project stops its servers. Quitting stops every managed server because Portly is the supervisor. The source of truth is `~/.config/portly/config.json`, hot-reloaded by the app; logs are in `~/.config/portly/logs/`.

## macOS forever mode

Use `portly forever enable --json` when Portly itself must launch at every macOS login. The command transfers currently active servers to the launchd-owned app. Verify both `portly forever status --json` and `portly status --json`; launchd state alone does not prove a managed server or its meaningful route works.

Use `portly forever disable --json` to unload the LaunchAgent recoverably while keeping currently active servers under a regular Portly launch.

## Linux

On Linux, use the headless `portly` binary from this repository's `cli/` folder. It is the supervisor: commands auto-start a loopback daemon and speak the same API as macOS. Do not install `Portly.app`. `open` has no window and reports that. `forever` uses a systemd user unit, not launchd; it errors clearly when systemd is missing. Do not run the macOS app and the Linux daemon against the same `7737` port.

## Windows

On Windows, use the same headless `portly.exe` built from `cli/` (no app, no WSL). Server commands run through `cmd.exe /c`, so reference the injected port as `%PORT%` (for example `pnpm dev --port %PORT%`). Each server runs in a Job Object: stopping it, quitting Portly, or a daemon crash ends the whole process tree. Stops are immediate (Windows has no SIGTERM for console processes). `forever` is unavailable; any `portly` command starts the daemon on demand.
