#!/bin/bash
# Run an AI coding agent inside an isolated Apple Container micro-VM.
set -euo pipefail

CPUS="${SANDBOX_CPUS:-2}"
MEMORY="${SANDBOX_MEMORY:-4G}"
STATE_ROOT="${SANDBOX_STATE_DIR:-$HOME/.config/agent-sandbox}"
WORKSPACE="$(pwd)"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

usage() {
  cat <<'EOF'
Usage: sandbox.sh <agent> [agent-args...]

Agents:
  claude              Claude Code (--dangerously-skip-permissions)
  codex               OpenAI Codex (--dangerously-bypass-approvals-and-sandbox)
  antigravity | agy   Google Antigravity CLI (--dangerously-skip-permissions)
  bionic | lmstudio   LM Studio headless daemon (llmster + LM Link) for Bionic

Environment overrides:
  SANDBOX_CPUS        vCPUs per container (default: 2)
  SANDBOX_MEMORY      Memory per container (default: 4G)
  SANDBOX_STATE_DIR   Host dir for sandbox agent state (default: ~/.config/agent-sandbox)
  BIONIC_DEVICE_NAME  LM Link device name for Bionic (default: agent-sandbox)
EOF
}

if [ "$#" -eq 0 ]; then
  usage >&2
  exit 1
fi

case "$1" in
  -h|--help) usage; exit 0 ;;
  claude) AGENT="claude" ;;
  codex) AGENT="codex" ;;
  antigravity|agy) AGENT="antigravity" ;;
  bionic|lmstudio) AGENT="bionic" ;;
  *)
    echo "Unknown agent: $1" >&2
    usage >&2
    exit 1
    ;;
esac
shift

IMAGE_NAME="agent-sandbox"
BUILD_HINT="$SCRIPT_DIR/build.sh"
if [ "$AGENT" = "bionic" ]; then
  IMAGE_NAME="agent-sandbox-bionic"
  BUILD_HINT="$SCRIPT_DIR/build.sh bionic"
fi

CONTAINER_NAME="agent-sandbox-$AGENT"

# Ensure Apple Container service is running
if ! container system status &>/dev/null; then
  container system start
fi

has_container() {
  local ids
  ids="$(container list "$@" -q 2>/dev/null || true)"
  [ -n "$ids" ] && printf '%s\n' "$ids" | grep -Fx "$CONTAINER_NAME" >/dev/null
}

add_env_if_set() {
  local var="$1"
  if [ -n "${!var:-}" ]; then
    # Pass key name only so container inherits from host env without leaking secrets in ps argv
    EXEC_ENV+=(-e "$var")
  fi
}

add_bind_mount() {
  local src="$1" dst="$2" mode="${3:-rw}"
  if [[ "$src" != *:* ]]; then
    if [ "$mode" = "ro" ]; then
      RUN_ARGS+=(-v "$src:$dst:ro")
    else
      RUN_ARGS+=(-v "$src:$dst")
    fi
  else
    if [[ "$src" == *,* || "$src" == *=* ]]; then
      echo "Error: cannot bind-mount path containing ':' together with ',' or '=': $src" >&2
      exit 1
    fi
    if [ "$mode" = "ro" ]; then
      RUN_ARGS+=(--mount "type=bind,source=$src,target=$dst,readonly")
    else
      RUN_ARGS+=(--mount "type=bind,source=$src,target=$dst")
    fi
  fi
}

has_arg() {
  local needle="$1" arg
  shift
  for arg in "$@"; do
    [ "$arg" = "$needle" ] && return 0
  done
  return 1
}

# Sandbox-dedicated host state dirs keep host ~/.claude, ~/.codex, and ~/.gemini
# (and their host-executed hooks / MCP configs / binaries) unreachable from the VM.
EXEC_ENV=()
STATE_MOUNT_SRC=""
STATE_MOUNT_DST=""

case "$AGENT" in
  claude)
    STATE_MOUNT_SRC="$STATE_ROOT/claude"
    STATE_MOUNT_DST="/home/agent/.claude"
    EXEC_ENV+=(-e "CLAUDE_CONFIG_DIR=/home/agent/.claude")
    add_env_if_set ANTHROPIC_API_KEY
    add_env_if_set CLAUDE_CODE_OAUTH_TOKEN
    ;;
  codex)
    STATE_MOUNT_SRC="$STATE_ROOT/codex"
    STATE_MOUNT_DST="/home/agent/.codex"
    add_env_if_set OPENAI_API_KEY
    add_env_if_set CODEX_API_KEY
    ;;
  antigravity)
    STATE_MOUNT_SRC="$STATE_ROOT/antigravity"
    STATE_MOUNT_DST="/home/agent/.gemini"
    EXEC_ENV+=(-e "XDG_CONFIG_HOME=/home/agent/.gemini/.config")
    add_env_if_set GEMINI_API_KEY
    add_env_if_set GOOGLE_GEMINI_BASE_URL
    ;;
  bionic)
    # Never mount over /home/agent/.lmstudio: Linux lms/llmster binaries live there
    # and LM Link needs a container-local device identity distinct from the Mac host.
    ;;
esac

# Ensure sandbox state directory exists before create or start (ContainerStart
# requires every mounted host directory to exist on disk).
if [ -n "$STATE_MOUNT_SRC" ]; then
  mkdir -p "$STATE_MOUNT_SRC"
  chmod 700 "$STATE_MOUNT_SRC"
fi

# Create or reuse the persistent container (checking workspace before starting)
if ! has_container -a; then
  if ! container image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
    echo "Error: image '$IMAGE_NAME' not found. Build it first with:" >&2
    echo "  $BUILD_HINT" >&2
    exit 1
  fi

  echo "Creating persistent sandbox container '$CONTAINER_NAME'..."
  RUN_ARGS=(
    -d
    --init
    --name "$CONTAINER_NAME"
    --cpus "$CPUS" --memory "$MEMORY"
    -u agent -w /workspace
  )
  # Apple Container's label parser rejects values containing '='; omit label and
  # rely on the /workspace mount source check below in that case.
  if [[ "$WORKSPACE" != *=* ]]; then
    RUN_ARGS+=(-l "agent-sandbox.workspace=$WORKSPACE")
  fi
  add_bind_mount "$WORKSPACE" "/workspace" rw
  if [ -n "$STATE_MOUNT_SRC" ]; then
    add_bind_mount "$STATE_MOUNT_SRC" "$STATE_MOUNT_DST" rw
  fi
  if [ -d "$HOME/Downloads" ]; then
    add_bind_mount "$HOME/Downloads" "/home/agent/Downloads" ro
  fi

  container run "${RUN_ARGS[@]}" "$IMAGE_NAME" sleep infinity >/dev/null
else
  MOUNTED_WORKSPACE="$(container inspect "$CONTAINER_NAME" 2>/dev/null \
    | jq -r '(.[0].configuration.labels["agent-sandbox.workspace"] | select(type == "string" and length > 0)) // (.[0].configuration.mounts[]? | select(.destination == "/workspace") | .source) // empty' 2>/dev/null || true)"
  if [ -z "$MOUNTED_WORKSPACE" ]; then
    echo "Error: could not determine workspace mounted in '$CONTAINER_NAME'." >&2
    echo "Run '$SCRIPT_DIR/reset.sh $AGENT' to recreate it, or inspect with 'container inspect $CONTAINER_NAME'." >&2
    exit 1
  fi
  if [ "$MOUNTED_WORKSPACE" != "$WORKSPACE" ]; then
    echo "Error: '$CONTAINER_NAME' is mounted to '$MOUNTED_WORKSPACE' (current directory: '$WORKSPACE')." >&2
    echo "Run '$SCRIPT_DIR/reset.sh $AGENT' to switch workspaces, or cd to '$MOUNTED_WORKSPACE'." >&2
    exit 1
  fi
  if ! has_container; then
    echo "Starting sandbox '$CONTAINER_NAME'..."
    container start "$CONTAINER_NAME" >/dev/null
  fi
fi

TTY_FLAGS=(-i)
if [ -t 0 ] && [ -t 1 ]; then
  TTY_FLAGS=(-it)
fi

EXEC_BASE=(container exec "${TTY_FLAGS[@]}" -u agent -w /workspace)
if [ "${#EXEC_ENV[@]}" -gt 0 ]; then
  EXEC_BASE+=("${EXEC_ENV[@]}")
fi
EXEC_BASE+=("$CONTAINER_NAME")

# Launch agent (skip autonomous flags for utility/auth subcommands or if already passed)
FIRST_ARG="${1:-}"
case "$AGENT" in
  claude)
    case "$FIRST_ARG" in
      auth|setup-token|update|upgrade|install|doctor|mcp|plugin|plugins|agents|attach|logs|stop|kill|rm|respawn|auto-mode|project|import|gateway|ultrareview|-h|--help|-v|--version)
        exec "${EXEC_BASE[@]}" claude "$@" ;;
      *)
        if has_arg --dangerously-skip-permissions "$@"; then
          exec "${EXEC_BASE[@]}" claude "$@"
        fi
        exec "${EXEC_BASE[@]}" claude --dangerously-skip-permissions "$@" ;;
    esac
    ;;
  codex)
    case "$FIRST_ARG" in
      login|logout|doctor|help|mcp|plugin|update|features|completion|sandbox|app-server|remote-control|apply|a|agents|archive|delete|unarchive|queue|debug|app|exec-server|migrate-rollouts|-h|--help|-V|--version)
        exec "${EXEC_BASE[@]}" codex "$@" ;;
      *)
        if has_arg --dangerously-bypass-approvals-and-sandbox "$@" || has_arg --yolo "$@"; then
          exec "${EXEC_BASE[@]}" codex "$@"
        fi
        exec "${EXEC_BASE[@]}" codex --dangerously-bypass-approvals-and-sandbox "$@" ;;
    esac
    ;;
  antigravity)
    case "$FIRST_ARG" in
      login|logout|help|models|usage|agents|agent|conversations|mcp|plugin|plugins|update|changelog|install|acp|agentview|server|remote-control|mic-serve|-h|--help|--version)
        exec "${EXEC_BASE[@]}" agy "$@" ;;
      *)
        if has_arg --dangerously-skip-permissions "$@"; then
          exec "${EXEC_BASE[@]}" agy "$@"
        fi
        exec "${EXEC_BASE[@]}" agy --dangerously-skip-permissions "$@" ;;
    esac
    ;;
  bionic)
    if [ "$#" -gt 0 ]; then
      exec "${EXEC_BASE[@]}" lms "$@"
    fi
    exec "${EXEC_BASE[@]}" bash -c '
      set -euo pipefail
      device_name="$1"
      if ! lms daemon status --json 2>/dev/null | jq -e ".status == \"running\"" >/dev/null 2>&1; then
        lms daemon up
      fi
      status_json="$(lms link status --json 2>/dev/null || true)"
      if [ -n "$status_json" ]; then
        if printf "%s\n" "$status_json" | jq -e "(.issues // []) | index(\"notLoggedIn\") != null" >/dev/null 2>&1; then
          echo "Sign in to LM Studio to link this sandbox with Bionic:"
          lms login
          status_json="$(lms link status --json 2>/dev/null || true)"
        fi
      elif lms whoami 2>&1 | grep -i "not .*logged in" >/dev/null; then
        echo "Sign in to LM Studio to link this sandbox with Bionic:"
        lms login
        status_json="$(lms link status --json 2>/dev/null || true)"
      fi
      current_name="$(printf "%s\n" "$status_json" | jq -r ".deviceName // empty" 2>/dev/null || true)"
      if [ "$current_name" != "$device_name" ]; then
        lms link set-device-name -- "$device_name"
      fi
      current_status="$(printf "%s\n" "$status_json" | jq -r ".status // empty" 2>/dev/null || true)"
      if [ "$current_status" != "online" ]; then
        lms link enable
      fi
      lms link agent enable --yes
      echo ""
      lms link status
      final_json="$(lms link status --json 2>/dev/null || true)"
      if ! printf "%s\n" "$final_json" | jq -e ".status == \"online\"" >/dev/null 2>&1; then
        echo "" >&2
        echo "Warning: LM Link is not online yet. Check the status above before connecting from Bionic." >&2
        exit 1
      fi
      echo ""
      echo "Bionic sandbox is ready (running in background)."
      echo "Open Bionic on your Mac or iOS, select device '\''$device_name'\'', and work in /workspace."
    ' -- "${BIONIC_DEVICE_NAME:-agent-sandbox}"
    ;;
esac
