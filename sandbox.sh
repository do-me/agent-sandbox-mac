#!/bin/bash
# Run an AI coding agent inside an isolated Apple Container micro-VM.
set -euo pipefail
unset CDPATH

CPUS="${SANDBOX_CPUS:-2}"
MEMORY="${SANDBOX_MEMORY:-4G}"
SCRIPT_DIR="$(cd -P -- "$(dirname -- "$0")" && pwd -P)"

usage() {
  cat <<'EOF'
Usage: sandbox.sh [options] <agent> [options] [--] [agent-args...]

Agents:
  claude              Claude Code (--dangerously-skip-permissions)
  codex               OpenAI Codex (--dangerously-bypass-approvals-and-sandbox)
  antigravity | agy   Google Antigravity CLI (--dangerously-skip-permissions)
  bionic | lmstudio   LM Studio headless daemon (llmster + LM Link) for Bionic

Options:
  -d, --dir <path>    Host folder to mount read/write at /workspace (default: pwd)
  --ro <path>         Extra host folder to mount read-only at /home/agent/mounts/<name>
                      (repeatable; ~/Downloads is never mounted by default)
  --no-skills         Do not mount host skills read-only into the sandbox
  -h, --help          Show this help (before <agent>)

Note: Use `--` before agent flags that overlap with sandbox options (e.g. `claude -- -d`).

Environment overrides:
  SANDBOX_CPUS        vCPUs per container (default: 2)
  SANDBOX_MEMORY      Memory per container (default: 4G)
  SANDBOX_STATE_DIR   Host dir for sandbox agent state (default: ~/.config/agent-sandbox)
  BIONIC_DEVICE_NAME  LM Link device name for Bionic (default: agent-sandbox)

Examples:
  sandbox.sh bionic --dir ~/work/my-project
  sandbox.sh bionic --dir ~/work/my-project --ro ~/data/samples
  sandbox.sh claude --dir ~/work/my-project --resume
EOF
}

if [ "$#" -eq 0 ]; then
  usage >&2
  exit 1
fi

AGENT=""
RAW_DIR=""
MOUNT_SKILLS=1
RO_RAW_DIRS=()
AGENT_ARGS=()

parse_agent() {
  case "$1" in
    claude) AGENT="claude" ;;
    codex) AGENT="codex" ;;
    antigravity|agy) AGENT="antigravity" ;;
    bionic|lmstudio) AGENT="bionic" ;;
    *) return 1 ;;
  esac
}

require_opt_val() {
  local flag="$1"
  if [ "$#" -lt 2 ] || [ -z "$2" ]; then
    echo "Error: $flag requires a directory path." >&2
    exit 1
  fi
}

# Parse sandbox options before and immediately after <agent>.
# Stop option parsing at '--' or the first non-sandbox argument after <agent>.
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      if [ -z "$AGENT" ]; then
        usage
        exit 0
      fi
      AGENT_ARGS+=("$@")
      break
      ;;
    --)
      shift
      if [ "$#" -gt 0 ]; then
        AGENT_ARGS+=("$@")
      fi
      break
      ;;
    -d|--dir)
      require_opt_val "$1" "${2:-}"
      if [ -n "$RAW_DIR" ]; then
        echo "Error: --dir specified more than once." >&2
        exit 1
      fi
      RAW_DIR="$2"
      shift 2
      ;;
    --dir=*)
      val="${1#--dir=}"
      require_opt_val "--dir" "$val"
      if [ -n "$RAW_DIR" ]; then
        echo "Error: --dir specified more than once." >&2
        exit 1
      fi
      RAW_DIR="$val"
      shift
      ;;
    --ro|--mount-ro)
      require_opt_val "$1" "${2:-}"
      RO_RAW_DIRS+=("$2")
      shift 2
      ;;
    --ro=*|--mount-ro=*)
      val="${1#*=}"
      require_opt_val "${1%%=*}" "$val"
      RO_RAW_DIRS+=("$val")
      shift
      ;;
    --no-skills)
      MOUNT_SKILLS=0
      shift
      ;;
    *)
      if [ -z "$AGENT" ]; then
        if parse_agent "$1"; then
          shift
        else
          echo "Unknown agent or option: $1" >&2
          usage >&2
          exit 1
        fi
      else
        AGENT_ARGS+=("$@")
        break
      fi
      ;;
  esac
done

if [ -z "$AGENT" ]; then
  echo "Error: missing <agent>." >&2
  usage >&2
  exit 1
fi

normalize_mount_path() {
  local p="$1"
  while [ "$p" != "/" ] && [[ "$p" == */ ]]; do
    p="${p%/}"
  done
  printf '%s' "$p"
}

to_lower() {
  printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]'
}

resolve_dir() {
  local raw="$1" label="$2" target
  target="$raw"
  if [[ "$target" == -* ]]; then
    target="./$target"
  fi
  if [ ! -e "$target" ]; then
    echo "Error: $label path does not exist: $raw" >&2
    exit 1
  fi
  if [ ! -d "$target" ]; then
    echo "Error: $label path is not a directory: $raw" >&2
    exit 1
  fi
  (cd -P -- "$target" && pwd -P)
}

resolve_any_path() {
  # Canonicalize an existing or not-yet-created path by resolving the deepest existing ancestor.
  local raw="$1" cur tail="" base parent
  cur="$(normalize_mount_path "$raw")"
  if [[ "$cur" != /* ]]; then
    cur="$(pwd -P)/$cur"
  fi
  while [ ! -d "$cur" ] && [ "$cur" != "/" ]; do
    base="$(basename -- "$cur")"
    if [ -n "$tail" ]; then
      tail="$base/$tail"
    else
      tail="$base"
    fi
    parent="$(dirname -- "$cur")"
    [ "$parent" = "$cur" ] && break
    cur="$parent"
  done
  if [ -d "$cur" ]; then
    cur="$(cd -P -- "$cur" && pwd -P)"
  fi
  if [ -n "$tail" ]; then
    if [ "$cur" = "/" ]; then
      printf '/%s' "$tail"
    else
      printf '%s/%s' "$cur" "$tail"
    fi
  else
    printf '%s' "$cur"
  fi
}

# Case-insensitive comparison so macOS APFS case variants (e.g. ~/downloads, ~/.SSH)
# cannot bypass security guards.
is_same_or_subpath_ci() {
  local path_lc base_lc
  path_lc="$(to_lower "$(normalize_mount_path "$1")")"
  base_lc="$(to_lower "$(normalize_mount_path "$2")")"
  [ -n "$base_lc" ] || return 1
  [ "$path_lc" = "$base_lc" ] || [[ "$path_lc" == "$base_lc/"* ]]
}

paths_equal_ci() {
  [ "$(to_lower "$(normalize_mount_path "$1")")" = "$(to_lower "$(normalize_mount_path "$2")")" ]
}

if [ -z "${HOME:-}" ] || [ ! -d "$HOME" ]; then
  echo "Error: HOME is unset or not a directory." >&2
  exit 1
fi
REAL_HOME="$(cd -P -- "$HOME" && pwd -P)"
STATE_ROOT="${SANDBOX_STATE_DIR:-$REAL_HOME/.config/agent-sandbox}"
REAL_STATE_ROOT="$(resolve_any_path "$STATE_ROOT")"

reject_sensitive_tree() {
  local path="$1" label="$2" path_lc
  path_lc="$(to_lower "$(normalize_mount_path "$path")")"
  case "$path_lc" in
    /|/users|/system|/system/*|/library|/library/*|/applications|/applications/*|/volumes|/volumes/*|/usr|/usr/*|/bin|/bin/*|/sbin|/sbin/*|/dev|/dev/*|/etc|/etc/*|/private|/private/etc|/private/etc/*|/private/var|/private/var/db|/private/var/db/*|/private/var/root|/private/var/root/*|/var|/tmp|/private/tmp)
      echo "Error: refusing to mount system directory as $label: $path" >&2
      exit 1
      ;;
  esac
  if paths_equal_ci "$path" "$REAL_HOME"; then
    echo "Error: refusing to mount home directory as $label: $path" >&2
    echo "Pass --dir <project-folder> or cd into a specific project directory." >&2
    exit 1
  fi
  local blocked
  for blocked in \
    "$REAL_HOME/Library" \
    "$REAL_HOME/.ssh" \
    "$REAL_HOME/.aws" \
    "$REAL_HOME/.gnupg" \
    "$REAL_HOME/.kube" \
    "$REAL_HOME/.tavily" \
    "$REAL_HOME/.config" \
    "$REAL_HOME/.claude" \
    "$REAL_HOME/.codex" \
    "$REAL_HOME/.gemini" \
    "$REAL_HOME/.lmstudio" \
    "$REAL_HOME/.copilot" \
    "$REAL_STATE_ROOT"; do
    if is_same_or_subpath_ci "$path" "$blocked" || is_same_or_subpath_ci "$blocked" "$path"; then
      echo "Error: refusing to mount sensitive directory (or parent of one) as $label: $path" >&2
      exit 1
    fi
  done
}

validate_workspace_path() {
  local path="$1"
  reject_sensitive_tree "$path" "/workspace"
  local broad
  for broad in \
    "$REAL_HOME/Desktop" \
    "$REAL_HOME/Documents" \
    "$REAL_HOME/Downloads" \
    "$REAL_HOME/Pictures" \
    "$REAL_HOME/Movies" \
    "$REAL_HOME/Music"; do
    if paths_equal_ci "$path" "$broad"; then
      echo "Error: refusing to mount broad user folder as /workspace: $path" >&2
      echo "Mount a specific project subfolder with --dir, or pass a read-only folder with --ro." >&2
      exit 1
    fi
  done
}

validate_ro_path() {
  local path="$1"
  reject_sensitive_tree "$path" "read-only mount"
}

if [ -n "$RAW_DIR" ]; then
  WORKSPACE="$(resolve_dir "$RAW_DIR" "--dir")"
else
  WORKSPACE="$(pwd -P)"
fi
validate_workspace_path "$WORKSPACE"

# Resolve and deduplicate optional read-only extra mounts
RO_SRCS=()
RO_DSTS=()
if [ "${#RO_RAW_DIRS[@]}" -gt 0 ]; then
  for raw_ro in "${RO_RAW_DIRS[@]}"; do
    resolved_ro="$(resolve_dir "$raw_ro" "--ro")"
    validate_ro_path "$resolved_ro"

    # Skip duplicates (case-insensitively on macOS)
    dup=0
    if [ "${#RO_SRCS[@]}" -gt 0 ]; then
      for existing_src in "${RO_SRCS[@]}"; do
        if paths_equal_ci "$existing_src" "$resolved_ro"; then
          dup=1
          break
        fi
      done
    fi
    [ "$dup" -eq 1 ] && continue

    base_name="$(basename -- "$resolved_ro")"
    base_name="${base_name//[:,=]/_}"
    dst="/home/agent/mounts/$base_name"
    suffix=2
    while true; do
      taken=0
      if [ "${#RO_DSTS[@]}" -gt 0 ]; then
        for existing_dst in "${RO_DSTS[@]}"; do
          if [ "$existing_dst" = "$dst" ]; then
            taken=1
            break
          fi
        done
      fi
      [ "$taken" -eq 0 ] && break
      dst="/home/agent/mounts/${base_name}-${suffix}"
      suffix=$((suffix + 1))
    done

    RO_SRCS+=("$resolved_ro")
    RO_DSTS+=("$dst")
  done
fi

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

ensure_clean_nested_mountpoint() {
  # Guard against a sandboxed agent replacing a nested mountpoint inside its writable
  # state dir with a symlink or regular file during a --no-skills session.
  local host_stub="$1"
  if [ -L "$host_stub" ] || { [ -e "$host_stub" ] && [ ! -d "$host_stub" ]; }; then
    echo "Error: unsafe non-directory or symlink at nested mountpoint: $host_stub" >&2
    echo "Inspect or remove it before starting the sandbox." >&2
    exit 1
  fi
}

# Sandbox-dedicated host state dirs keep host ~/.claude, ~/.codex, and ~/.gemini
# (and their host-executed hooks / MCP configs / binaries) unreachable from the VM.
EXEC_ENV=()
STATE_MOUNT_SRC=""
STATE_MOUNT_DST=""
SKILL_SRCS=()
SKILL_DSTS=()

add_skill_mount_if_exists() {
  local src="$1" dst="$2"
  if [ "$MOUNT_SKILLS" -eq 1 ] && [ -d "$src" ]; then
    SKILL_SRCS+=("$(cd -P -- "$src" && pwd -P)")
    SKILL_DSTS+=("$dst")
  fi
}

case "$AGENT" in
  claude)
    STATE_MOUNT_SRC="$REAL_STATE_ROOT/claude"
    STATE_MOUNT_DST="/home/agent/.claude"
    EXEC_ENV+=(-e "CLAUDE_CONFIG_DIR=/home/agent/.claude")
    add_env_if_set ANTHROPIC_API_KEY
    add_env_if_set CLAUDE_CODE_OAUTH_TOKEN
    add_skill_mount_if_exists "$REAL_HOME/.claude/skills" "/home/agent/.claude/skills"
    add_skill_mount_if_exists "$REAL_HOME/.agents/skills" "/home/agent/.agents/skills"
    ;;
  codex)
    STATE_MOUNT_SRC="$REAL_STATE_ROOT/codex"
    STATE_MOUNT_DST="/home/agent/.codex"
    add_env_if_set OPENAI_API_KEY
    add_env_if_set CODEX_API_KEY
    add_skill_mount_if_exists "$REAL_HOME/.agents/skills" "/home/agent/.agents/skills"
    ;;
  antigravity)
    STATE_MOUNT_SRC="$REAL_STATE_ROOT/antigravity"
    STATE_MOUNT_DST="/home/agent/.gemini"
    EXEC_ENV+=(-e "XDG_CONFIG_HOME=/home/agent/.gemini/.config")
    add_env_if_set GEMINI_API_KEY
    add_env_if_set GOOGLE_GEMINI_BASE_URL
    add_skill_mount_if_exists "$REAL_HOME/.gemini/config/skills" "/home/agent/.gemini/config/skills"
    add_skill_mount_if_exists "$REAL_HOME/.agents/skills" "/home/agent/.agents/skills"
    ;;
  bionic)
    # Never mount over /home/agent/.lmstudio: Linux lms/llmster binaries live there
    # and LM Link needs a container-local device identity distinct from the Mac host.
    # Mounting only the skills/ subdirectory read-only preserves binaries and LM Link state.
    add_skill_mount_if_exists "$REAL_HOME/.lmstudio/skills" "/home/agent/.lmstudio/skills"
    ;;
esac

# Ensure sandbox state directory exists and is canonical before create or start
# (ContainerStart requires every mounted host directory to exist on disk).
if [ -n "$STATE_MOUNT_SRC" ]; then
  mkdir -p -- "$STATE_MOUNT_SRC"
  chmod 700 "$STATE_MOUNT_SRC"
  STATE_MOUNT_SRC="$(cd -P -- "$STATE_MOUNT_SRC" && pwd -P)"
  if [ "$MOUNT_SKILLS" -eq 1 ]; then
    case "$AGENT" in
      claude) ensure_clean_nested_mountpoint "$STATE_MOUNT_SRC/skills" ;;
      antigravity)
        ensure_clean_nested_mountpoint "$STATE_MOUNT_SRC/config"
        ensure_clean_nested_mountpoint "$STATE_MOUNT_SRC/config/skills"
        ;;
    esac
  fi
fi

# Create or reuse the persistent container (checking workspace and mounts before starting)
if ! has_container -a; then
  if ! container image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
    echo "Error: image '$IMAGE_NAME' not found. Build it first with:" >&2
    echo "  $BUILD_HINT" >&2
    exit 1
  fi

  echo "Creating persistent sandbox container '$CONTAINER_NAME'..."
  echo "  /workspace -> $WORKSPACE (rw)"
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
  if [ "${#SKILL_SRCS[@]}" -gt 0 ]; then
    for i in "${!SKILL_SRCS[@]}"; do
      add_bind_mount "${SKILL_SRCS[$i]}" "${SKILL_DSTS[$i]}" ro
      echo "  ${SKILL_DSTS[$i]} -> ${SKILL_SRCS[$i]} (ro, skills)"
    done
  fi
  if [ "${#RO_SRCS[@]}" -gt 0 ]; then
    for i in "${!RO_SRCS[@]}"; do
      add_bind_mount "${RO_SRCS[$i]}" "${RO_DSTS[$i]}" ro
      echo "  ${RO_DSTS[$i]} -> ${RO_SRCS[$i]} (ro)"
    done
  fi

  container run "${RUN_ARGS[@]}" "$IMAGE_NAME" sleep infinity >/dev/null
else
  INSPECT_JSON="$(container inspect "$CONTAINER_NAME" 2>/dev/null || true)"
  MOUNTED_WORKSPACE="$(printf '%s\n' "$INSPECT_JSON" \
    | jq -r '(.[0].configuration.labels["agent-sandbox.workspace"] | select(type == "string" and length > 0)) // (.[0].configuration.mounts[]? | select((.destination | rtrimstr("/")) == "/workspace") | .source) // empty' 2>/dev/null || true)"
  if [ -z "$MOUNTED_WORKSPACE" ]; then
    echo "Error: could not determine workspace mounted in '$CONTAINER_NAME'." >&2
    echo "Run '$SCRIPT_DIR/reset.sh $AGENT' to recreate it, or inspect with 'container inspect $CONTAINER_NAME'." >&2
    exit 1
  fi
  MOUNTED_WORKSPACE="$(normalize_mount_path "$MOUNTED_WORKSPACE")"
  if [ -d "$MOUNTED_WORKSPACE" ]; then
    MOUNTED_WORKSPACE="$(cd -P -- "$MOUNTED_WORKSPACE" && pwd -P)"
  fi
  if ! paths_equal_ci "$MOUNTED_WORKSPACE" "$WORKSPACE"; then
    echo "Error: '$CONTAINER_NAME' is mounted to '$MOUNTED_WORKSPACE' (requested: '$WORKSPACE')." >&2
    echo "Run '$SCRIPT_DIR/reset.sh $AGENT' to switch workspaces, or pass --dir '$MOUNTED_WORKSPACE'." >&2
    exit 1
  fi

  # Fail closed if this container was created by an older version with ~/Downloads mounted
  LEGACY_DOWNLOADS="$(printf '%s\n' "$INSPECT_JSON" \
    | jq -r '.[0].configuration.mounts[]? | select((.destination | rtrimstr("/")) == "/home/agent/Downloads") | .source' 2>/dev/null || true)"
  if [ -n "$LEGACY_DOWNLOADS" ]; then
    echo "Error: '$CONTAINER_NAME' still has legacy /home/agent/Downloads mount ($LEGACY_DOWNLOADS)." >&2
    echo "Run '$SCRIPT_DIR/reset.sh $AGENT' to recreate it without ~/Downloads." >&2
    exit 1
  fi

  # Enforce symmetric set equality on /home/agent/mounts/* (read-only) so omitted or new
  # --ro paths are never silently exposed or silently ignored.
  EXISTING_RO_ROWS="$(printf '%s\n' "$INSPECT_JSON" \
    | jq -r '.[0].configuration.mounts[]? | select((.destination | rtrimstr("/")) | startswith("/home/agent/mounts/")) | "\((.options // []) | index("ro") != null)\t\(.source)"' 2>/dev/null || true)"
  EXISTING_RO_SRCS=()
  while IFS=$'\t' read -r is_ro src_path; do
    [ -z "$src_path" ] && continue
    if [ "$is_ro" != "true" ]; then
      echo "Error: '$CONTAINER_NAME' has non-read-only mount under /home/agent/mounts/: $src_path" >&2
      echo "Run '$SCRIPT_DIR/reset.sh $AGENT' to recreate it." >&2
      exit 1
    fi
    norm="$(normalize_mount_path "$src_path")"
    if [ -d "$norm" ]; then
      norm="$(cd -P -- "$norm" && pwd -P)"
    fi
    EXISTING_RO_SRCS+=("$norm")
  done <<< "$EXISTING_RO_ROWS"

  # Check requested ⊆ existing
  if [ "${#RO_SRCS[@]}" -gt 0 ]; then
    for req_ro in "${RO_SRCS[@]}"; do
      found_ro=0
      if [ "${#EXISTING_RO_SRCS[@]}" -gt 0 ]; then
        for ex_ro in "${EXISTING_RO_SRCS[@]}"; do
          if paths_equal_ci "$ex_ro" "$req_ro"; then
            found_ro=1
            break
          fi
        done
      fi
      if [ "$found_ro" -eq 0 ]; then
        echo "Error: '$CONTAINER_NAME' does not have --ro mount '$req_ro'." >&2
        echo "Run '$SCRIPT_DIR/reset.sh $AGENT' to recreate it with the new mounts." >&2
        exit 1
      fi
    done
  fi
  # Check existing ⊆ requested (prevent stale --ro mounts staying silently exposed)
  if [ "${#EXISTING_RO_SRCS[@]}" -gt 0 ]; then
    for ex_ro in "${EXISTING_RO_SRCS[@]}"; do
      found_req=0
      if [ "${#RO_SRCS[@]}" -gt 0 ]; then
        for req_ro in "${RO_SRCS[@]}"; do
          if paths_equal_ci "$ex_ro" "$req_ro"; then
            found_req=1
            break
          fi
        done
      fi
      if [ "$found_req" -eq 0 ]; then
        echo "Error: '$CONTAINER_NAME' still has --ro mount '$ex_ro' that was not requested." >&2
        echo "Pass --ro '$ex_ro' to keep it, or run '$SCRIPT_DIR/reset.sh $AGENT' to remove it." >&2
        exit 1
      fi
    done
  fi

  # Verify skills mounts match (destination, source, and read-only option)
  EXISTING_SKILL_ROWS="$(printf '%s\n' "$INSPECT_JSON" \
    | jq -r '.[0].configuration.mounts[]? | (.destination | rtrimstr("/")) as $dst | select($dst == "/home/agent/.lmstudio/skills" or $dst == "/home/agent/.claude/skills" or $dst == "/home/agent/.agents/skills" or $dst == "/home/agent/.gemini/config/skills") | "\($dst)\t\((.options // []) | index("ro") != null)\t\(.source)"' 2>/dev/null || true)"
  if [ "$MOUNT_SKILLS" -eq 0 ]; then
    if [ -n "$EXISTING_SKILL_ROWS" ]; then
      echo "Error: '$CONTAINER_NAME' was created with host skills mounted, but --no-skills was passed." >&2
      echo "Run '$SCRIPT_DIR/reset.sh $AGENT' to recreate it without skills." >&2
      exit 1
    fi
  elif [ "${#SKILL_DSTS[@]}" -gt 0 ]; then
    for i in "${!SKILL_DSTS[@]}"; do
      req_dst="${SKILL_DSTS[$i]}"
      req_src="${SKILL_SRCS[$i]}"
      matched=0
      while IFS=$'\t' read -r ex_dst ex_ro ex_src; do
        [ -z "$ex_dst" ] && continue
        if [ "$ex_dst" = "$req_dst" ]; then
          if [ "$ex_ro" != "true" ]; then
            echo "Error: '$CONTAINER_NAME' skills mount '$ex_dst' is not read-only." >&2
            echo "Run '$SCRIPT_DIR/reset.sh $AGENT' to recreate it." >&2
            exit 1
          fi
          ex_norm="$(normalize_mount_path "$ex_src")"
          if [ -d "$ex_norm" ]; then
            ex_norm="$(cd -P -- "$ex_norm" && pwd -P)"
          fi
          if paths_equal_ci "$ex_norm" "$req_src"; then
            matched=1
            break
          fi
        fi
      done <<< "$EXISTING_SKILL_ROWS"
      if [ "$matched" -eq 0 ]; then
        echo "Error: '$CONTAINER_NAME' is missing expected skills mount '$req_dst' -> '$req_src' (ro)." >&2
        echo "Run '$SCRIPT_DIR/reset.sh $AGENT' to recreate it with skills mounted, or pass --no-skills." >&2
        exit 1
      fi
    done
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

# Restore remaining agent args into positional parameters
if [ "${#AGENT_ARGS[@]}" -gt 0 ]; then
  set -- "${AGENT_ARGS[@]}"
else
  set --
fi

# Launch agent using explicit binary paths (Apple Container's vmexec does not
# search custom Dockerfile ENV PATH entries when resolving argv[0]).
FIRST_ARG="${1:-}"
case "$AGENT" in
  claude)
    case "$FIRST_ARG" in
      auth|setup-token|update|upgrade|install|doctor|mcp|plugin|plugins|agents|attach|logs|stop|kill|rm|respawn|auto-mode|project|import|gateway|ultrareview|-h|--help|-v|--version)
        exec "${EXEC_BASE[@]}" /home/agent/.local/bin/claude "$@" ;;
      *)
        if has_arg --dangerously-skip-permissions "$@"; then
          exec "${EXEC_BASE[@]}" /home/agent/.local/bin/claude "$@"
        fi
        exec "${EXEC_BASE[@]}" /home/agent/.local/bin/claude --dangerously-skip-permissions "$@" ;;
    esac
    ;;
  codex)
    case "$FIRST_ARG" in
      login|logout|doctor|help|mcp|plugin|update|features|completion|sandbox|app-server|remote-control|apply|a|agents|archive|delete|unarchive|queue|debug|app|exec-server|migrate-rollouts|-h|--help|-V|--version)
        exec "${EXEC_BASE[@]}" /home/agent/.local/bin/codex "$@" ;;
      *)
        if has_arg --dangerously-bypass-approvals-and-sandbox "$@" || has_arg --yolo "$@"; then
          exec "${EXEC_BASE[@]}" /home/agent/.local/bin/codex "$@"
        fi
        exec "${EXEC_BASE[@]}" /home/agent/.local/bin/codex --dangerously-bypass-approvals-and-sandbox "$@" ;;
    esac
    ;;
  antigravity)
    case "$FIRST_ARG" in
      login|logout|help|models|usage|agents|agent|conversations|mcp|plugin|plugins|update|changelog|install|acp|agentview|server|remote-control|mic-serve|-h|--help|--version)
        exec "${EXEC_BASE[@]}" /home/agent/.local/bin/agy "$@" ;;
      *)
        if has_arg --dangerously-skip-permissions "$@"; then
          exec "${EXEC_BASE[@]}" /home/agent/.local/bin/agy "$@"
        fi
        exec "${EXEC_BASE[@]}" /home/agent/.local/bin/agy --dangerously-skip-permissions "$@" ;;
    esac
    ;;
  bionic)
    if [ "$#" -gt 0 ]; then
      exec "${EXEC_BASE[@]}" /home/agent/.lmstudio/bin/lms "$@"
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
