#!/bin/bash
# Copies runtime-injected MCP config from the orientation mount
# into Claude Code's expected config location, then hands off to CMD.
# Non-PTY mode: CMD is "sleep infinity" (agent commands arrive via docker exec).
# PTY mode: CMD is the socat PTY command from buildPtyCommand().

# Bridge the MITM proxy UDS to local TCP (HTTPS_PROXY=127.0.0.1:18080) FIRST,
# as root, BEFORE the UID remap below. When the host UID is not 1000 the remap
# runs `usermod -u`, which recursively chowns the large codespace home dir and
# can take many seconds; the agent connects to the proxy almost immediately and
# must not race that. Running here as root (container UID 0) means socat owns
# the root-owned UDS; `setsid` fully detaches the bridge so it survives the
# remap's `exec runuser` re-exec. Guarded to the root pass so the post-remap
# codespace pass does not start a second bridge. Polls briefly in case the
# socket lands just after container start.
if [ "$(id -u)" = "0" ]; then
  setsid bash -c '
    for _ in $(seq 1 300); do
      if [ -S /run/ironcurtain/mitm-proxy.sock ]; then
        exec socat TCP-LISTEN:18080,fork,reuseaddr UNIX-CONNECT:/run/ironcurtain/mitm-proxy.sock
      fi
      sleep 0.2
    done
  ' </dev/null >/dev/null 2>&1 &
fi

# Runtime UID/GID remap (Linux only). The shared helper renumbers the
# baked codespace user/group to match the host UID/GID (issue #232) and
# re-execs this entrypoint as codespace. Sourced so it shares this
# script's $0/$@; see the helper for the full rationale (issues #232 and
# #291). No-op on macOS and when already running as codespace.
. /usr/local/bin/ironcurtain-uid-remap.sh

# Pre-seed .claude.json so Claude Code skips onboarding, trusts /workspace,
# and doesn't prompt for API key approval.
# On resume, restore the previous session's .claude.json from the state dir
# (it contains conversation metadata that --continue needs).
SAVED_CLAUDE_JSON="$HOME/.claude/.claude.json.saved"
if [ -n "$IRONCURTAIN_RESUME_FLAGS" ] && [ -f "$SAVED_CLAUDE_JSON" ]; then
  cp "$SAVED_CLAUDE_JSON" "$HOME/.claude.json"
else
  cat > "$HOME/.claude.json" <<'EOJSON'
{
  "hasCompletedOnboarding": true,
  "numStartups": 1,
  "projects": {
    "/workspace": {
      "allowedTools": [],
      "hasTrustDialogAccepted": true
    }
  }
}
EOJSON
fi

# Configure settings.json:
# - skipDangerousModePermissionPrompt: suppresses the bypass-permissions warning
# - skipWebFetchPreflight: bypasses domain safety check that fails in proxied env
# - env.HTTPS_PROXY: ensures Claude Code's WebFetch routes through the MITM proxy
# Auth mode determines how Claude Code gets its API credentials:
# - OAuth mode (CLAUDE_CODE_OAUTH_TOKEN set): Claude Code reads the token from
#   this env var directly -- no apiKeyHelper needed.
# - API key mode: apiKeyHelper echoes the fake key so Claude Code skips the
#   custom API key approval dialog entirely.
# Always written (even on resume) because auth mode is runtime-specific.
mkdir -p "$HOME/.claude"

if [ -n "$CLAUDE_CODE_OAUTH_TOKEN" ]; then
  # OAuth mode: Claude Code reads the token from env var directly.
  cat > "$HOME/.claude/settings.json" <<EOSETTINGS
{
  "permissions": {
    "allow": [],
    "deny": [],
    "additionalDirectories": [],
    "defaultMode": "bypassPermissions"
  },
  "skipDangerousModePermissionPrompt": true,
  "skipWebFetchPreflight": true,
  "env": {
    "HTTPS_PROXY": "${HTTPS_PROXY}"
  }
}
EOSETTINGS
else
  # API key mode: apiKeyHelper echoes the fake key at runtime.
  cat > "$HOME/.claude/settings.json" <<EOSETTINGS
{
  "permissions": {
    "allow": [],
    "deny": [],
    "additionalDirectories": [],
    "defaultMode": "bypassPermissions"
  },
  "apiKeyHelper": "echo \$IRONCURTAIN_API_KEY",
  "skipDangerousModePermissionPrompt": true,
  "skipWebFetchPreflight": true,
  "env": {
    "HTTPS_PROXY": "${HTTPS_PROXY}"
  }
}
EOSETTINGS
fi

# Load system prompt into env var so socat/bash -c doesn't have quoting issues
if [ -f /etc/ironcurtain/system-prompt.txt ]; then
  export IRONCURTAIN_SYSTEM_PROMPT
  IRONCURTAIN_SYSTEM_PROMPT=$(cat /etc/ironcurtain/system-prompt.txt)
fi

# Hand off to CMD (sleep infinity for non-PTY, socat PTY command for PTY mode)
exec "$@"
