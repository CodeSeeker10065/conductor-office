#!/bin/zsh
# Build Conductor and install it:
#   ~/Applications/Conductor Office.app   (office window + bundled `cond`)
#   ~/.local/bin/cond                     (symlink into the app bundle)
#   ~/.conductor/unattended.md            (worker rules, from config/)
set -euo pipefail
cd "${0:A:h}/.."

# The office shows a technician while the hub is being rebuilt (old cond builds just ignore this).
[[ -x "$HOME/.local/bin/cond" ]] && "$HOME/.local/bin/cond" maint touch build-app.sh --what "Rebuilding the hub" >/dev/null 2>&1 || true

swift build -c release
BIN=$(swift build -c release --show-bin-path)

APP="$HOME/Applications/Conductor Office.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/ConductorOffice" "$APP/Contents/MacOS/ConductorOffice"
cp "$BIN/cond" "$APP/Contents/MacOS/cond"
# App icon: assets/AppIcon.png (from scripts/render-icon.swift) → AppIcon.icns.
ICONSET="$(mktemp -d)/AppIcon.iconset"; mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s assets/AppIcon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) assets/AppIcon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "${ICONSET:h}"
# The mockup is written for the artifact host, which adds the document skeleton; add it here.
{ print -r -- '<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"></head><body>'
  cat mockup/office.html
  print -r -- '</body></html>'; } > "$APP/Contents/Resources/office.html"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.conductoroffice.app</string>
  <key>CFBundleName</key><string>Conductor Office</string>
  <key>CFBundleDisplayName</key><string>Conductor Office</string>
  <key>CFBundleExecutable</key><string>ConductorOffice</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Conductor opens worker feeds and sessions in Terminal.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>Conductor shows today's meetings on your morning desk and reminds you before they start.</string>
  <key>NSCalendarsUsageDescription</key><string>Conductor shows today's meetings on your morning desk and reminds you before they start.</string>
</dict>
</plist>
PLIST

codesign --force --deep -s - "$APP" >/dev/null 2>&1 || echo "warning: ad-hoc codesign failed"
# Re-register so Finder and the Dock pick up a changed icon instead of a cached one.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true

mkdir -p "$HOME/.local/bin" "$HOME/.conductor"
ln -sf "$APP/Contents/MacOS/cond" "$HOME/.local/bin/cond"
print -r -- "$PWD" > "$HOME/.conductor/source-root"
# Workspace settings (Jira site + cloudId, GitHub owner, AWS profile) live in ~/.conductor/workspace.json.
# Setup fills them in (the office's Setup window, or `cond setup`); a config/workspace.json, if you keep one, is copied over it.
[[ -f config/workspace.json ]] && cp config/workspace.json "$HOME/.conductor/workspace.json"
# Prompts (config/*.md → ~/.conductor) and the workers' skills and agents (skills/, agents/ → ~/.claude), with those
# values filled in. One you already have is kept unless Conductor installed it and you haven't changed it since;
# `CONDUCTOR_SKILLS=overwrite` replaces them all. Setup re-runs this whenever the values change.
"$HOME/.local/bin/cond" _render $([[ "${CONDUCTOR_SKILLS:-}" == overwrite ]] && echo --overwrite)
COND="$HOME/.local/bin/cond"

# Save Jira credentials for the app when this shell has them.
if [[ -n "${JIRA_API_TOKEN:-}" ]]; then "$COND" setup --from-env || echo "warning: cond setup --from-env failed"; fi

# Lean MCP config for workers: only the Atlassian MCP v2 server, named `jira` (cuts startup tokens).
# Interactive sessions use the claude.ai Atlassian connector instead; workers can't (--strict-mcp-config),
# so authenticate this one once: `claude --strict-mcp-config --mcp-config ~/.conductor/workers.mcp.json` → /mcp.
if [[ ! -f "$HOME/.conductor/workers.mcp.json" ]]; then
  print -r -- '{"mcpServers":{"jira":{"type":"http","url":"https://mcp.atlassian.com/v2/mcp"}}}' \
    > "$HOME/.conductor/workers.mcp.json" && chmod 600 "$HOME/.conductor/workers.mcp.json"
fi

# The conductor may read claude.ai artifacts but never change them: a PreToolUse hook (`cond _artifact-guard`)
# blocks every Artifact action except read/list. Loaded with --settings by the launcher and the office chat.
"$COND" _conductor-settings > "$HOME/.conductor/conductor.settings.json"

# The conductor chat launcher.
cat > "$HOME/.local/bin/conductor" <<'SH'
#!/bin/zsh
# Conductor: your chats with the background workers. Each chat is its own conversation; the office
# panel lists the same chats.
#   conductor                        pick a chat to continue (a new one if there are none yet)
#   conductor "…"                    start a new chat with this message
#   conductor --last ["…"]           continue the most recent chat
#   conductor --new ["…"]            start a new chat
#   conductor --resume ID ["…"]      continue a specific chat   (--session-id ID starts one with that id)
# Other claude flags pass through.
mkdir -p "$HOME/.conductor/conductor" && cd "$HOME/.conductor/conductor"
SESS="$HOME/.claude/projects/${PWD//[^A-Za-z0-9]/-}"
OLD=("$SESS"/*.jsonl(N))
MODE=()
case "${1:-}" in
  --new) shift ;;
  --last|--continue|-c) shift; (( ${#OLD} )) && MODE=(--continue) ;;
  --resume|-r|--session-id)
    if [[ -n "${2:-}" && "$2" != -* ]]; then MODE=("$1" "$2"); shift 2; else MODE=(--resume); shift; fi ;;
  "") (( ${#OLD} )) && MODE=(--resume) ;;
esac
PROMPT=""
if [[ $# -gt 0 && "$1" != -* ]]; then PROMPT="$*"; set --; fi
COND="$HOME/.local/bin/cond"
printf '\e]1;Conductor\a'
exec claude "${MODE[@]}" ${PROMPT:+"$PROMPT"} \
  --append-system-prompt-file "$HOME/.conductor/conductor.md" \
  --strict-mcp-config --mcp-config "$("$COND" _conductor-tools mcp)" \
  --add-dir "$HOME/Documents" \
  --settings "$HOME/.conductor/conductor.settings.json" \
  --allowedTools "$("$COND" _conductor-tools allow)" \
  --disallowedTools "$("$COND" _conductor-tools deny)" \
  "$@"
SH
chmod +x "$HOME/.local/bin/conductor"

# Hub daemon under launchd (starts at login, restarts if it dies). It inherits this shell's environment.
"$COND" _saveenv
PLIST="$HOME/Library/LaunchAgents/com.conductoroffice.hub.plist"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.conductoroffice.hub</string>
  <key>ProgramArguments</key><array><string>$COND</string><string>daemon</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$HOME/.conductor/daemon.out</string>
  <key>StandardErrorPath</key><string>$HOME/.conductor/daemon.out</string>
</dict>
</plist>
PLIST
# Older builds used another launchd label: stop and remove any other agent that runs this hub, so only one hub runs.
for old in "$HOME"/Library/LaunchAgents/*.plist; do
  [[ "$old" != "$PLIST" ]] && grep -q "<string>$COND</string><string>daemon</string>" "$old" 2>/dev/null || continue
  launchctl bootout "gui/$(id -u)" "$old" 2>/dev/null || true
  rm -f "$old" && echo "  removed old hub agent $(basename "$old")"
done
launchctl bootout "gui/$(id -u)/com.conductoroffice.hub" 2>/dev/null || true
rm -f "$HOME/.conductor/daemon.pid"
launchctl bootstrap "gui/$(id -u)" "$PLIST" && echo "  hub daemon (launchd com.conductoroffice.hub)"
echo "  $HOME/.local/bin/conductor (chat launcher)"

# Claude Code hook (global): any edit to this checkout or to ~/.conductor config sends the technician into the office.
# `cond _maint-hook` ignores every other file and never prints or fails.
/usr/bin/python3 - <<'PYHOOK' || echo "warning: could not add the technician hook to ~/.claude/settings.json"
import json, os
p = os.path.expanduser('~/.claude/settings.json')
d = json.load(open(p)) if os.path.exists(p) else {}
cmd = '$HOME/.local/bin/cond _maint-hook'
post = d.setdefault('hooks', {}).setdefault('PostToolUse', [])
if not any(h.get('command') == cmd for e in post for h in e.get('hooks', [])):
    post.append({'matcher': 'Edit|Write|MultiEdit|NotebookEdit', 'hooks': [{'type': 'command', 'command': cmd, 'timeout': 5}]})
    tmp = p + '.conductor.tmp'
    with open(tmp, 'w') as f:
        json.dump(d, f, indent=2, ensure_ascii=False)
        f.write('\n')
    os.replace(tmp, p)
    print("  technician hook (PostToolUse in ~/.claude/settings.json)")
PYHOOK
"$COND" maint touch build-app.sh --what "Installed · hub restarted" >/dev/null 2>&1 || true

# A running office keeps the old binary (its chat panel builds the conductor's claude command), so relaunch it.
if pgrep -xq ConductorOffice; then
  osascript -e 'quit app id "com.conductoroffice.app"' >/dev/null 2>&1 || pkill -x ConductorOffice
  for _ in {1..20}; do pgrep -xq ConductorOffice || break; sleep 0.25; done
  open "$APP" && echo "  office relaunched with the new build"
fi

echo "Installed:"
echo "  $APP"
echo "  $HOME/.local/bin/cond -> app bundle"
echo "  $HOME/.conductor/unattended.md"

# First-run checklist: logins, Jira, repos, hub. Anything missing → open the office, whose Setup window walks through it.
echo ""
if ! "$COND" setup --check; then
  echo ""
  echo "Finish setup in Conductor Office (it opens on the Setup window), or run: cond setup"
  open -a "$APP" >/dev/null 2>&1 || true
fi
