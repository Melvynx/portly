#!/bin/bash
# Builds Portly.app and the portly CLI, then installs both.
#
#   ./build.sh            build + install to /Applications and /usr/local/bin
#   ./build.sh --no-install   build only, leaves the bundle in ./dist
#   ./build.sh --run          build, install, and relaunch the app
#   ./build.sh --forever      build, install, and enable launch at login
#   ./build.sh --release      signed + notarized ZIP and Sparkle appcast

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIST="$ROOT/dist"
APP="$DIST/Portly.app"
INSTALL=1
RUN=0
FOREVER=0
RELEASE=0
RUNNING_SERVERS=()

for arg in "$@"; do
  case "$arg" in
    --no-install) INSTALL=0 ;;
    --run) RUN=1 ;;
    --forever) FOREVER=1 ;;
    --release) RELEASE=1; INSTALL=0 ;;
    *) echo "Unknown flag: $arg" >&2; exit 1 ;;
  esac
done

echo "==> Building (release)"
cd "$ROOT"
if [ "$RELEASE" -eq 1 ]; then
  swift build -c release --triple arm64-apple-macosx14.0 --product PortlyApp
  swift build -c release --triple x86_64-apple-macosx14.0 --product PortlyApp
  swift build -c release --triple arm64-apple-macosx14.0 --product portly
  swift build -c release --triple x86_64-apple-macosx14.0 --product portly
  ARM64_BIN_DIR="$(swift build -c release --triple arm64-apple-macosx14.0 --show-bin-path)"
  X86_64_BIN_DIR="$(swift build -c release --triple x86_64-apple-macosx14.0 --show-bin-path)"
  BIN_DIR="$ARM64_BIN_DIR"
else
  swift build -c release --product PortlyApp
  swift build -c release --product portly
  BIN_DIR="$(swift build -c release --show-bin-path)"
fi

VERSION="$(grep -o '"[0-9][^"]*"' "$ROOT/Sources/PortlyCore/Version.swift" | tr -d '"')"
SPARKLE_ACCOUNT="${PORTLY_SPARKLE_ACCOUNT:-dev.portly.app}"
SPARKLE_PUBLIC_KEY="$(tr -d '\n' < "$ROOT/Config/sparkle-public-key")"
SPARKLE_FEED_URL="https://github.com/Melvynx/portly/releases/latest/download/appcast.xml"

echo "==> Assembling Portly.app"
if [ -e "$APP" ]; then
  trash "$APP"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

if [ "$RELEASE" -eq 1 ]; then
  lipo -create "$ARM64_BIN_DIR/PortlyApp" "$X86_64_BIN_DIR/PortlyApp" -output "$APP/Contents/MacOS/Portly"
  ARCHITECTURES="$(lipo -archs "$APP/Contents/MacOS/Portly")"
  case " $ARCHITECTURES " in
    *" arm64 "*) ;;
    *) echo "Universal build is missing arm64: $ARCHITECTURES" >&2; exit 1 ;;
  esac
  case " $ARCHITECTURES " in
    *" x86_64 "*) ;;
    *) echo "Universal build is missing x86_64: $ARCHITECTURES" >&2; exit 1 ;;
  esac
  echo "    architectures: $ARCHITECTURES"
else
  cp "$BIN_DIR/PortlyApp" "$APP/Contents/MacOS/Portly"
fi
# Ship the standard-library HTTP worker with the app. End users need no Go installation.
echo "==> Building local URL proxy"
build_proxy() {
  (cd "$ROOT/cli" && CGO_ENABLED=0 GOOS=darwin GOARCH="$1" go build -trimpath -ldflags="-s -w" -o "$2" ./cmd/portly-proxy)
}
PROXY="$APP/Contents/MacOS/portly-proxy"
if [ "$RELEASE" -eq 1 ]; then
  build_proxy arm64 "$ARM64_BIN_DIR/portly-proxy"
  build_proxy amd64 "$X86_64_BIN_DIR/portly-proxy"
  lipo -create "$ARM64_BIN_DIR/portly-proxy" "$X86_64_BIN_DIR/portly-proxy" -output "$PROXY"
else
  build_proxy "$(go env GOARCH)" "$PROXY"
fi

cp -R "$BIN_DIR/Sparkle.framework" "$APP/Contents/Frameworks/"
install_name_tool -add_rpath '@executable_path/../Frameworks' "$APP/Contents/MacOS/Portly"

# SwiftTerm ships a resource bundle; carry it along if this build produced one.
for bundle in "$BIN_DIR"/*.bundle; do
  [ -e "$bundle" ] || continue
  cp -R "$bundle" "$APP/Contents/Resources/"
done

# The downloadable app performs agent setup itself, so it must carry both the
# distributable skill and a CLI matching the app's architectures.
cp -R "$ROOT/skills/portly" "$APP/Contents/Resources/portly-skill"
if [ "$RELEASE" -eq 1 ]; then
  lipo -create "$ARM64_BIN_DIR/portly" "$X86_64_BIN_DIR/portly" -output "$APP/Contents/Resources/portly-cli"
else
  cp "$BIN_DIR/portly" "$APP/Contents/Resources/portly-cli"
fi
chmod +x "$APP/Contents/Resources/portly-cli"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>
	<string>Portly</string>
	<key>CFBundleDisplayName</key>
	<string>Portly</string>
	<key>CFBundleIdentifier</key>
	<string>dev.portly.app</string>
	<key>CFBundleExecutable</key>
	<string>Portly</string>
	<key>CFBundleIconFile</key>
	<string>Portly</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${VERSION}</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.developer-tools</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSSupportsAutomaticTermination</key>
	<false/>
	<key>NSSupportsSuddenTermination</key>
	<false/>
	<key>SUFeedURL</key>
	<string>${SPARKLE_FEED_URL}</string>
	<key>SUPublicEDKey</key>
	<string>${SPARKLE_PUBLIC_KEY}</string>
	<key>SUScheduledCheckInterval</key>
	<integer>86400</integer>
</dict>
</plist>
PLIST

echo "==> Icon"
if swift "$ROOT/Tools/makeicon.swift" "$APP/Contents/Resources/Portly.icns" >/dev/null 2>&1; then
  echo "    generated"
else
  echo "    skipped (icon generation failed, using the default)"
fi

if [ "$RELEASE" -eq 1 ]; then
  SIGN_IDENTITY="${PORTLY_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)}"
  if [ -z "$SIGN_IDENTITY" ]; then
    echo "No Developer ID Application identity is available in the keychain." >&2
    exit 1
  fi
  echo "==> Signing for Developer ID distribution"
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" \
    "$APP/Contents/Resources/portly-cli"
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$PROXY"
  codesign --force --deep --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
  codesign --verify --strict --verbose=2 "$APP/Contents/Resources/portly-cli"
  codesign --verify --deep --strict --verbose=2 "$APP"

  ARCHIVE="$DIST/Portly-macOS.zip"
  if [ -e "$ARCHIVE" ]; then
    trash "$ARCHIVE"
  fi
  echo "==> Archiving"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ARCHIVE"

  echo "==> Notarizing with Apple"
  asc notarization submit --file "$ARCHIVE" --wait --timeout 1h --output table
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"

  # The final archive contains the stapled ticket, so it works even when the
  # first launch cannot reach Apple's notarization service.
  trash "$ARCHIVE"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ARCHIVE"
  spctl --assess --type execute --verbose=2 "$APP"

  echo "==> Generating Sparkle appcast"
  UPDATE_DIR="$DIST/update"
  if [ -e "$UPDATE_DIR" ]; then
    trash "$UPDATE_DIR"
  fi
  mkdir -p "$UPDATE_DIR"
  cp "$ARCHIVE" "$UPDATE_DIR/"
  if [ -n "${PORTLY_PREVIOUS_APPCAST:-}" ] && [ -f "$PORTLY_PREVIOUS_APPCAST" ]; then
    cp "$PORTLY_PREVIOUS_APPCAST" "$UPDATE_DIR/appcast.xml"
  fi
  GENERATE_APPCAST="${PORTLY_GENERATE_APPCAST:-}"
  if [ -z "$GENERATE_APPCAST" ]; then
    GENERATE_APPCAST="$(find "$ROOT/.build/artifacts" -type f -name generate_appcast -print -quit)"
  fi
  if [ -z "$GENERATE_APPCAST" ] || [ ! -x "$GENERATE_APPCAST" ]; then
    echo "Sparkle's generate_appcast tool was not found." >&2
    exit 1
  fi
  "$GENERATE_APPCAST" \
    --account "$SPARKLE_ACCOUNT" \
    --download-url-prefix "https://github.com/Melvynx/portly/releases/download/v${VERSION}/" \
    --link "https://portly.melvynx.dev" \
    "$UPDATE_DIR"
  cp "$UPDATE_DIR/appcast.xml" "$DIST/appcast.xml"
  echo "    $ARCHIVE"
  echo "    $DIST/appcast.xml"
else
  echo "==> Signing (ad-hoc)"
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || echo "    ad-hoc signing failed, continuing"
fi

if [ "$INSTALL" -eq 1 ]; then
  echo "==> Installing"
  if pgrep -x Portly >/dev/null 2>&1; then
    if command -v portly >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
      while IFS= read -r server_id; do
        [ -n "$server_id" ] && RUNNING_SERVERS+=("$server_id")
      done < <(portly status --json 2>/dev/null | jq -r '.projects[].servers[] | select(.state != "stopped" and .state != "failed") | .id')
    fi
    echo "    quitting the running Portly (this stops your servers)"
    if command -v portly >/dev/null 2>&1; then
      portly quit >/dev/null 2>&1 || true
    fi
    for _ in {1..40}; do
      pgrep -x Portly >/dev/null 2>&1 || break
      sleep 0.25
    done
    # AppleScript `quit app` relaunches an app that already exited, so only
    # fall back to it while Portly is still running.
    if pgrep -x Portly >/dev/null 2>&1; then
      osascript -e 'if application "Portly" is running then tell application "Portly" to quit' >/dev/null 2>&1 || true
      for _ in {1..20}; do
        pgrep -x Portly >/dev/null 2>&1 || break
        sleep 0.25
      done
    fi
    if pgrep -x Portly >/dev/null 2>&1; then
      echo "    Portly did not quit; close its open sheet and run the installer again" >&2
      exit 1
    fi
  fi
  if [ -e /Applications/Portly.app ]; then
    trash /Applications/Portly.app
  fi
  cp -R "$APP" /Applications/Portly.app
  echo "    /Applications/Portly.app"

  # First writable directory that is already on PATH wins.
  CLI_TARGET=""
  for candidate in /opt/homebrew/bin /usr/local/bin "$HOME/.local/bin"; do
    if [ -d "$candidate" ] && [ -w "$candidate" ]; then
      CLI_TARGET="$candidate/portly"
      break
    fi
  done

  if [ -n "$CLI_TARGET" ]; then
    cp "$APP/Contents/Resources/portly-cli" "$CLI_TARGET"
    chmod +x "$CLI_TARGET"
    echo "    $CLI_TARGET"
  else
    echo "    no writable bin directory found, run:"
    echo "      sudo cp '$BIN_DIR/portly' /usr/local/bin/portly"
  fi

  SKILL_TARGET="$HOME/.agents/skills/portly"
  mkdir -p "$HOME/.agents/skills"
  if [ -e "$SKILL_TARGET" ] || [ -L "$SKILL_TARGET" ]; then
    trash "$SKILL_TARGET"
  fi
  cp -R "$ROOT/skills/portly" "$SKILL_TARGET"
  echo "    $SKILL_TARGET"

  AGENTS_FILE="$HOME/.agents/AGENTS.md"
  mkdir -p "$(dirname "$AGENTS_FILE")"
  RULE_SNIPPET="$(mktemp "${TMPDIR:-/tmp}/portly-rule.XXXXXX")"
  cat > "$RULE_SNIPPET" <<'RULE'
<!-- portly:managed-rule:start -->
## Development servers

- Always use Portly (`portly ...`) to start, stop, restart, inspect, or keep local development servers running.
- Start with `portly status`. Use `portly status --details` only for the full inventory and metrics, and `--json` only for machine-readable fields. Reuse a healthy managed server; if an in-scope server is running outside Portly, register it and use `portly take-over <project/server> --json`.
- For long-lived or reusable work, create a project and server.
- For builds, tests, code generation, previews, demos, and other bounded one-off work, run `job_id="$(portly temp '<command>' --path <folder> --timeout 30m)"`, then `portly wait "$job_id"`. `temp` returns immediately with an ID; `wait` prints captured logs and exits with the command's real code. A timeout kills the whole process group and exits with code `124`.
- Never launch persistent development servers directly, in the background, or through another supervisor.
<!-- portly:managed-rule:end -->
RULE

  if [ -f "$AGENTS_FILE" ] && grep -q 'portly:managed-rule:start' "$AGENTS_FILE" && grep -q 'portly:managed-rule:end' "$AGENTS_FILE"; then
    UPDATED_RULES="$(mktemp "${TMPDIR:-/tmp}/portly-agents.XXXXXX")"
    awk -v rule_file="$RULE_SNIPPET" '
      /<!-- portly:managed-rule:start -->/ {
        while ((getline line < rule_file) > 0) print line
        close(rule_file)
        replacing = 1
        next
      }
      replacing && /<!-- portly:managed-rule:end -->/ { replacing = 0; next }
      !replacing { print }
    ' "$AGENTS_FILE" > "$UPDATED_RULES"
    mv "$UPDATED_RULES" "$AGENTS_FILE"
    echo "    $AGENTS_FILE (Portly rules updated)"
  else
    if [ -s "$AGENTS_FILE" ]; then printf '\n' >> "$AGENTS_FILE"; fi
    cat "$RULE_SNIPPET" >> "$AGENTS_FILE"
    echo "    $AGENTS_FILE (Portly rules added)"
  fi
  trash "$RULE_SNIPPET"
fi

if [ "$FOREVER" -eq 1 ]; then
  if [ "$INSTALL" -ne 1 ]; then
    echo "    --forever requires installation; remove --no-install" >&2
    exit 1
  fi
  echo "==> Enabling launch at login"
  portly forever enable
elif [ "$RUN" -eq 1 ]; then
  echo "==> Launching"
  open /Applications/Portly.app
fi

if { [ "$FOREVER" -eq 1 ] || [ "$RUN" -eq 1 ]; } && [ "${#RUNNING_SERVERS[@]}" -gt 0 ]; then
  echo "==> Restoring active servers"
  for server_id in "${RUNNING_SERVERS[@]}"; do
    portly start "$server_id" --json >/dev/null
    echo "    $server_id"
  done
fi

echo "Done."
