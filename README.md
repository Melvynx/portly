# Portly

Portly is a native macOS supervisor for local development servers. It keeps each command in a real interactive PTY, checks its port, restarts it after crashes, and exposes the same controls through a menu bar app, a CLI, and a loopback-only HTTP API.

Use persistent projects for long-lived, reusable services. Use top-level **Temporary** jobs for builds, tests, one-off previews, demos, generated artifacts, and short tasks; they run in the background with a deadline, expose their logs and exit code, and are never restored on the next launch.

Portly runs on macOS 14 or newer. Building the app bundle from source requires Swift 6 and Go 1.22 or newer for the bundled HTTP proxy.

## Smart resource dashboard

The native **Resources** screen samples every Portly-owned process tree every two seconds and keeps a five-minute memory history. It shows physical footprint, resident RAM, CPU, project trends, and the current user's heaviest processes running outside Portly. Configure the optional global project limit and per-project inherit/off/custom overrides in **Settings → Memory**. A project restarts after three consecutive over-limit footprint samples, then sampling starts fresh on the replacement processes.

Portly turns those measurements into machine-aware recommendations instead of relying on one fixed limit. It detects unusually large servers and processes, sustained growth while ignoring isolated build spikes, and duplicate dev sessions outside Portly. Advice is tailored to common Next.js, Vite, Node, TypeScript, browser, Docker, Redis, and Postgres failure modes. Managed servers can be restarted or stopped from the recommendation card. External process cards show the validated stop target, parent, working directory, listening ports, and the difference between footprint and resident RAM; an explicit confirmation can send SIGTERM, but Portly never terminates them automatically or escalates to SIGKILL.

When Docker Desktop owns a published host port, Portly resolves the actual container through the Docker CLI. **Stop** and **Move to Portly** stop only that container instead of signaling the global `com.docker.backend` process.

## Install

```bash
./build.sh --run
```

This builds and ad-hoc signs `Portly.app`, installs it in `/Applications`, installs `portly` in the first writable bin directory on `PATH`, installs the bundled skill in `~/.agents/skills/portly`, adds idempotent Portly server-management rules to `~/.agents/AGENTS.md`, and launches the app. Reinstalling quits the running app first, which stops every server supervised by Portly. Public GitHub releases are signed with Developer ID and notarized by Apple.

People who download the signed macOS app can complete the same agent setup from the onboarding card at the top of Portly. It installs the bundled skill and CLI, then adds marker-delimited global rules to `~/.agents/AGENTS.md` and `~/.claude/CLAUDE.md` without replacing existing instructions.

To launch Portly automatically at every macOS login, use:

```bash
./build.sh --forever
portly forever status --json
```

`portly forever enable` preserves and restarts the servers that were active during the handoff to `launchd`. `portly forever disable` removes the LaunchAgent recoverably and leaves active servers running under a regular Portly launch. This mode supervises the macOS app.

Use `./build.sh --no-install` to assemble `dist/Portly.app` without installing it.

## Linux

Linux uses the headless supervisor in [`cli/`](cli). Do not install the SwiftUI/AppKit app there. The binary is the supervisor: a CLI command auto-starts a loopback daemon on `127.0.0.1` (default `7737`) if needed.

```bash
cd cli
go test ./...
go build -o portly .
sudo install -m 755 portly /usr/local/bin/portly
# or: GOOS=linux GOARCH=amd64 go build -o portly .
```

The command surface matches macOS (`status`, `temp`, `wait`, `add-project`, `add-server`, `start`/`stop`/`restart`, `logs`, `take-over`, `memory-limit`, `forever`, …). `open` succeeds with a no-UI message. `forever` manages a systemd user unit (`portly forever enable|status|disable`); it fails clearly when `systemctl --user` is unavailable instead of writing a LaunchAgent.

Do not run the macOS app and this daemon on the same host: they both claim `127.0.0.1:7737`. Config and logs stay at `~/.config/portly/`.

Docs: [portly.melvynx.dev/linux](https://portly.melvynx.dev/linux)

## Updates and releases

Portly checks the signed Sparkle feed once a day and also exposes **Check for Updates…** in the app menu and Settings. The installed version is visible in Settings and in the standard About window.

To publish a new version, update the single value in `Sources/PortlyCore/Version.swift`, commit and push it, then run:

```bash
./release.sh 0.1.2
```

The release script builds a universal Apple silicon and Intel binary from the pushed commit. It creates a hardened-runtime Developer ID build, submits it to Apple for notarization, staples the ticket, signs the update with the Sparkle key stored in the macOS Keychain, and publishes `Portly-macOS.zip` plus `appcast.xml` to a versioned GitHub release. The landing page and the app feed both follow GitHub's latest release URLs.

## CLI

Every CLI command launches Portly automatically when it is closed. `status` is compact by default: it shows only active servers and problems. Use `--details` for the full human inventory and `--json` for complete machine-readable data.

```bash
portly status
portly status --details
portly status --json

portly memory-limit 5GB
portly memory-limit 3GB --project lumail.io
portly memory-limit inherit --project lumail.io
portly memory-limit off

portly idle-timeout 30m
portly idle-timeout off --server lumail.io/redis
portly idle-timeout inherit --server lumail.io/redis

job_id="$(portly temp 'npm run build' --timeout 20m)"
portly wait "$job_id"

portly temp 'npm run dev -- --host 127.0.0.1 --port 5180' \
  --name transcript-preview \
  --path /path/to/generated/transcript \
  --port 5180 \
  --timeout 1h

portly add-project \
  --name codelynx \
  --path ~/Developer/projects/codelynx.dev-v2 \
  --icon globe \
  --color '#0A84FF' \
  --json

portly add-server \
  --project codelynx \
  --name web \
  --command 'pnpm dev' \
  --port 5173 \
  --start \
  --json

portly logs codelynx/web --tail 100
portly restart codelynx/web --json
portly update-server codelynx/web --action 'clear-cache=trash .next/cache'
job_id="$(portly action codelynx/web clear-cache)"
portly wait "$job_id"
portly take-over codelynx/web --json
portly stop --project codelynx --json
```

Other commands are `temp` (`temporary`, `run-temp`), `wait`, `action`, `memory-limit` (`ram-limit`), `start`, `stop`, `restart`, `take-over` (`adopt`), `update-server`, `remove`, `port`, `kill-port`, `open`, `quit`, `forever`, and `config`. `temp` returns a job ID immediately; `wait` blocks for that ID and exits with the job's real exit code (`124` for timeout). `action` runs a configured maintenance command beside a server without restarting it. `memory-limit` shows or changes the global default and project overrides; it is off by default. `idle-timeout` (`idle`) stops a server that has printed nothing and stayed under 5% CPU for the configured duration; output that only answers Portly's own health checks does not count. It is off by default, servers inherit the global value, and `--server <project/server> off` exempts quiet workloads such as databases. An idle stop is a normal stop, so Portly does not restart the server. `take-over` stops an external listener on the configured port and relaunches the server under Portly. `forever` manages the per-user macOS LaunchAgent. Run `portly <command> --help` for exact flags. `quit` stops every managed server because the app is the supervisor.

## Local URLs on macOS

Give any persistent HTTP server a name such as `http://studio.local` in **Edit → Local hostname** or with the CLI.

```bash
portly add-server --project example --name web --command 'pnpm dev' --port 5173 --hostname studio.local --start
portly update-server example/web --hostname preview.local
portly status --details
curl -i http://preview.local/
portly update-server example/web --clear-hostname
```

Use one DNS label of up to 63 letters, digits or internal hyphens followed by `.local`. Names are case-insensitive and unique across projects, including stopped servers. Portly reserves the Mac’s own name and aliases from `/etc/hosts`. The upstream needs a valid port other than 80 or the control API port.

- Hostname changes take effect live. Restart the server after changing its listening port. The original port and health checks remain independent of the proxy.
- Portly publishes Bonjour A and AAAA records on this Mac only while the server is running and healthy. A stop, failed health check or removal withdraws the name and its route. The last removal releases port 80.
- The bundled Go HTTP reverse proxy accepts only loopback connections, routes by hostname, forwards to IPv4 or IPv6 localhost, and sets `Host: localhost:<port>` for tools such as Vite. It supports streaming and WebSocket upgrades for HMR. The app sends route changes through a private pipe. No separate proxy installation, admin endpoint, sudo or hosts-file edits are needed.
- If port 80 is busy, Portly leaves its owner alone and retries every five seconds. Check `portly port 80 --json`. The underlying server remains available on its own port. Unknown hosts get HTTP 404.
- `portly status --json` reports the configured `hostname`, the preferred `url` even when stopped, and `urlError` for proxy or Bonjour failures. Check `state`, `healthy` and the actual URL before relying on it. Open and Copy fall back to localhost during a conflict.

The control API accepts `"hostname": "studio.local"` on `POST /servers/add` and `POST /servers/update`. On update, omit the field to keep the name or send `"hostname": ""` to clear it. Temporary jobs and the headless Linux CLI do not publish local URLs.

## Configuration

Portly stores its source of truth in `~/.config/portly/config.json` and watches the file for external changes. Server logs live in `~/.config/portly/logs/`.

Temporary jobs are intentionally absent from `config.json`. They exist only in the current Portly app session, appear separately as `temporaryServers` in `portly status --json`, and retain their terminal result for one hour so an agent can wait or inspect logs after a fast command completes.

```json
{
  "version": 1,
  "apiPort": 7737,
  "healthIntervalSeconds": 10,
  "maxRestartAttempts": 5,
  "logBufferLines": 5000,
  "logFileMaxMB": 10,
  "projects": [
    {
      "id": "prj_example",
      "name": "Example",
      "icon": "globe",
      "color": "#0A84FF",
      "root": "/absolute/path/to/project",
      "servers": [
        {
          "id": "srv_example",
          "name": "web",
          "command": "pnpm dev",
          "port": 5173,
          "hostname": "studio.local",
          "directory": null,
          "env": {},
          "healthURL": null,
          "healthStatus": null,
          "autoRestart": true,
          "actions": [
            {
              "name": "clear-cache",
              "command": "trash .next/cache"
            }
          ]
        }
      ]
    }
  ]
}
```

`directory` may be absolute or relative to the project root. Portly provides `PORT`, `PORTLY=1`, and `PORTLY_SERVER` to child processes and configured actions. Actions run as supervised temporary jobs in the server's working directory without restarting or stopping the server. A bare port check connects to `localhost` over IPv4 or IPv6; `healthURL` may be a path such as `/api/health` or a complete URL.

## Local API

The control API listens only on `127.0.0.1:7737`. It can start processes, so it is deliberately unavailable to the network.

| Method | Route | Purpose |
| --- | --- | --- |
| `GET` | `/ping` | Version and availability |
| `GET` | `/status` | Projects and live server state |
| `GET` | `/config` | Current configuration |
| `GET` | `/logs?server=web&tail=200` | Recent server output |
| `GET` | `/temporary/status?id=tmp_1234` | Temporary job state, deadline and exit code |
| `GET` | `/ports?port=5173` | Process occupying a port |
| `POST` | `/start`, `/stop`, `/restart` | Act on a server or project |
| `POST` | `/temporary/run` | Start a supervised background job outside any project |
| `POST` | `/actions/run` | Run a configured server action without restarting it |
| `POST` | `/memory-limit` | Configure the global default or a project memory guard |
| `POST` | `/idle-timeout` | Configure the global default or a server inactivity stop (`{"server"?, "seconds"}`; `0` = never, `null` = inherit) |
| `POST` | `/projects/add`, `/projects/remove` | Mutate projects |
| `POST` | `/servers/add`, `/servers/update`, `/servers/remove` | Mutate servers |
| `POST` | `/servers/take-over` | Move an external listener under Portly |
| `POST` | `/ports/kill` | Send SIGTERM to a port occupant |
| `POST` | `/open`, `/quit` | Control the app |

Responses are JSON envelopes with `ok`, `data`, and `error` fields. The CLI is the supported agent-facing interface and handles launching the app and encoding requests.

## Agent skill

The distributable skill is in [`skills/portly`](skills/portly). The installer copies it to the canonical personal root at `~/.agents/skills/portly`, which is shared by Codex and Cursor and exposed to Claude through the standard `~/.claude/skills` compatibility link.

The source installer maintains a marker-delimited rule in `~/.agents/AGENTS.md`. The downloadable app's onboarding also installs it in `~/.claude/CLAUDE.md` so Claude receives the same global fallback. During project setup, the skill requires the same rule in the repository's root `AGENTS.md`; this makes the behavior portable to collaborators and other machines. Every write is idempotent and preserves existing instructions.
