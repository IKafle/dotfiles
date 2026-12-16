#!/bin/bash
# bx-purpose: wire Claude Code's status line to ~/.bin/claude/statusline-wrapper.sh and install ccstatusline (idempotent)
# bx-tool-kind: installer
#
# claude-init.sh
# ─────────────────────────────────────────────────────────────────────────────
# Sets up Claude Code's status line on a fresh machine so every laptop you
# use shows the same line: repo path, git branch, staged/unstaged/untracked
# counts, model name, effort level, and context percentage. The setup is
# Matt Pocock's plus ccstatusline's model and effort widgets. His setup:
# https://www.aihero.dev/creating-the-perfect-claude-code-status-line
# Does NOT install the Claude Code CLI itself.
#
# Safe to run multiple times — skips any work that is already done.
#
# What it does:
#   1. Verifies python3, git and npm are installed
#   2. Creates ~/.claude/ if it doesn't exist
#   3. Installs the ccstatusline npm package (it prints the model, effort
#      level and context percentage) and its config, unless they are
#      already there. Sets npm's global prefix to ~/.npm-global first
#      when the current prefix needs root
#   4. Symlinks ~/.claude/statusline-{wrapper,command}.sh → ~/.bin/claude/
#      (so future edits in your .bin repo propagate via `git pull` alone)
#   5. Merges the statusLine block into ~/.claude/settings.json without
#      touching other keys like `model` or `theme`
#
# Usage:
#   bash claude-init.sh
#
# Rules:
#   - Never deletes anything; renames anything in the way to *.bak
#   - Logs every action to ~/.claude/claude-init.log
#   - Source of truth: ~/.bin/claude/ (git-tracked)
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

H="$HOME"
SRC_DIR="$H/.bin/claude"
SCRIPTS=(statusline-wrapper.sh statusline-command.sh)
CLAUDE_DIR="$H/.claude"
SETTINGS="$CLAUDE_DIR/settings.json"
LOG="$CLAUDE_DIR/claude-init.log"
CC_VERSION="2.2.34"
CC_CONFIG="$H/.config/ccstatusline/settings.json"
CHANGED_COUNT=0

# ── Helpers ──────────────────────────────────────────────────
ts()   { date '+%Y-%m-%d %H:%M:%S'; }
log()  { echo "[$(ts)] $1" >> "$LOG"; }
ok()   { echo "  OK: $1"; }
skip() { echo "  --: $1"; }
warn() { echo "  WARNING: $1"; }

mark_changed() { (( CHANGED_COUNT++ )) || true; }

# ── Step 1: dependencies ─────────────────────────────────────
check_deps() {
    echo "── Step 1: Dependencies ─────────────────────────────────"
    local cmd
    for cmd in python3 git npm; do
        if command -v "$cmd" >/dev/null 2>&1; then
            ok "$cmd found: $("$cmd" --version 2>&1)"
        else
            warn "$cmd not found — install it before re-running"
            exit 1
        fi
    done
    echo ""
}

# ── Step 2: ~/.claude/ directory ─────────────────────────────
ensure_claude_dir() {
    echo "── Step 2: ~/.claude/ directory ─────────────────────────"
    if [ -d "$CLAUDE_DIR" ]; then
        skip "$CLAUDE_DIR already exists"
    else
        mkdir -p "$CLAUDE_DIR"
        ok "Created $CLAUDE_DIR"
        mark_changed
    fi
    echo ""
}

# ── Step 3: ccstatusline ─────────────────────────────────────
# No sudo: apt's npm installs global packages under /usr/local, which needs root. ~/.npm-global/bin is on PATH through modules/10-env.sh.
use_writable_npm_prefix() {
    local dir; dir="$(npm config get prefix)/lib/node_modules"
    while [ ! -e "$dir" ]; do dir=$(dirname "$dir"); done
    [ -w "$dir" ] && return 0
    npm config set prefix "$H/.npm-global" >/dev/null 2>&1 || return 0
    ok "Set npm prefix to $H/.npm-global"
    log "SET: npm prefix → $H/.npm-global"
    mark_changed
}

install_ccstatusline() {
    echo "── Step 3: ccstatusline ─────────────────────────────────"

    if npm ls -g --depth=0 ccstatusline >/dev/null 2>&1; then
        skip "ccstatusline already installed"
    elif use_writable_npm_prefix && npm install -g --ignore-scripts "ccstatusline@$CC_VERSION" >/dev/null 2>&1; then
        ok "Installed ccstatusline@$CC_VERSION"
        log "INSTALLED: ccstatusline@$CC_VERSION"
        mark_changed
    else
        warn "npm install -g ccstatusline@$CC_VERSION failed — check that your npm prefix is writable (npm config get prefix)"
        exit 1
    fi

    # Copied, not symlinked: ccstatusline rewrites its config when it upgrades the format
    # shortcut: an existing config is left as is, so repo config edits reach only fresh installs; add a diff-and-replace step when a second machine needs them
    if [ -e "$CC_CONFIG" ]; then
        skip "$CC_CONFIG already exists"
    else
        mkdir -p "$(dirname "$CC_CONFIG")"
        cp "$SRC_DIR/ccstatusline-settings.json" "$CC_CONFIG"
        ok "Wrote $CC_CONFIG"
        log "WROTE: $CC_CONFIG"
        mark_changed
    fi
    echo ""
}

# ── Step 4: status line scripts ──────────────────────────────
link_scripts() {
    echo "── Step 4: status line scripts ──────────────────────────"

    local name src dest backup
    for name in "${SCRIPTS[@]}"; do
        src="$SRC_DIR/$name"
        dest="$CLAUDE_DIR/$name"

        if [ ! -f "$src" ]; then
            warn "Source script missing: $src"
            warn "Restore your .bin repo first, then re-run."
            exit 1
        fi

        chmod +x "$src" 2>/dev/null || true

        # Already the right symlink — nothing to do
        if [ -L "$dest" ] && [ "$(readlink "$dest")" = "$src" ]; then
            skip "$dest already linked to $src"
            continue
        fi

        # Something else is in the way — back it up
        if [ -e "$dest" ] || [ -L "$dest" ]; then
            backup="${dest}.bak.$(date '+%s')"
            mv "$dest" "$backup"
            ok "Backed up existing file → $backup"
            log "BACKED UP: $dest → $backup"
        fi

        ln -s "$src" "$dest"
        ok "Symlinked $dest → $src"
        log "LINKED: $dest → $src"
        mark_changed
    done
    echo ""
}

# ── Step 5: settings.json merge ──────────────────────────────
merge_settings() {
    echo "── Step 5: settings.json ────────────────────────────────"

    # Use python3 to read existing settings (or start with {}), set the
    # statusLine block, and write back — preserving every other key.
    # Compares before/after so we only report "changed" when it really changed.
    local result
    result=$(SETTINGS_PATH="$SETTINGS" python3 <<'PY'
import json, os, sys

path = os.environ["SETTINGS_PATH"]

if os.path.exists(path):
    try:
        with open(path) as f:
            data = json.load(f)
    except (json.JSONDecodeError, ValueError):
        print("PARSE_ERROR")
        sys.exit(0)
else:
    data = {}

if not isinstance(data, dict):
    print("NOT_OBJECT")
    sys.exit(0)

# No refreshInterval: the line shows nothing time-based, and Claude Code
# already re-runs it on every event. A 1s timer would start git and node each second.
desired = {
    "type": "command",
    "command": "bash ~/.claude/statusline-wrapper.sh",
}

before = json.dumps(data, sort_keys=True)
data["statusLine"] = desired
after = json.dumps(data, sort_keys=True)

if before == after:
    print("UNCHANGED")
    sys.exit(0)

# Back up the existing file before overwriting
if os.path.exists(path):
    import shutil, time
    backup = f"{path}.bak.{int(time.time())}"
    shutil.copy2(path, backup)
    print(f"BACKED_UP:{backup}")

with open(path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
print("WROTE")
PY
)

    case "$result" in
        UNCHANGED)
            skip "statusLine block already configured"
            ;;
        PARSE_ERROR)
            warn "$SETTINGS exists but is not valid JSON — fix or remove it, then re-run"
            exit 1
            ;;
        NOT_OBJECT)
            warn "$SETTINGS is valid JSON but not an object — fix or remove it, then re-run"
            exit 1
            ;;
        *)
            if [[ "$result" == *BACKED_UP:* ]]; then
                local backup="${result#*BACKED_UP:}"
                backup="${backup%%$'\n'*}"
                ok "Backed up settings → $backup"
                log "BACKED UP: $SETTINGS → $backup"
            fi
            ok "Wrote statusLine block into $SETTINGS"
            log "WROTE: statusLine block in $SETTINGS"
            mark_changed
            ;;
    esac
    echo ""
}

# ── Step 6: smoke test ───────────────────────────────────────
smoke_test() {
    echo "── Step 6: Smoke test ───────────────────────────────────"
    # The % proves ccstatusline answered, not only the git half of the line
    local out
    if out=$(printf '%s' '{"workspace":{"current_dir":"'"$H"'"},"context_window":{"total_input_tokens":1000,"used_percentage":1}}' \
             | bash "$CLAUDE_DIR/statusline-wrapper.sh" 2>&1) && [[ "$out" == *%* ]]; then
        ok "status line runs cleanly"
        echo "      sample → $out"
    else
        warn "status line failed to run — output: $out"
    fi
    echo ""
}

# ── Main ─────────────────────────────────────────────────────
main() {
    check_deps
    ensure_claude_dir

    log "══════════════════════════════════════════"
    log "claude-init.sh run at $(ts)"
    log "══════════════════════════════════════════"

    install_ccstatusline
    link_scripts
    merge_settings
    smoke_test

    log "══════════════════════════════════════════"
    log "Run complete. Items changed this run: $CHANGED_COUNT"
    log "══════════════════════════════════════════"

    if (( CHANGED_COUNT == 0 )); then
        echo "  Nothing to do — Claude status line is already set up."
    else
        echo "  Applied $CHANGED_COUNT change(s) to your Claude config."
        echo "  Full log: $LOG"
    fi
    echo ""
    echo "  Restart Claude Code (or open a new session) to see the new status line."
    echo ""
}

main
