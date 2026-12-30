#!/bin/bash
# Destroy persistent sandbox container(s) so they get recreated fresh next time.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ALL_AGENTS=(claude codex antigravity bionic)

usage() {
  cat <<'EOF'
Usage: reset.sh [agent...]

Destroys the persistent sandbox container(s) for the given agent(s), or all
sandbox containers if no agent is specified.

Agents: claude, codex, antigravity (agy), bionic (lmstudio)
EOF
}

TARGETS=()

add_target() {
  local agent="$1" existing
  if [ "${#TARGETS[@]}" -gt 0 ]; then
    for existing in "${TARGETS[@]}"; do
      [ "$existing" = "$agent" ] && return 0
    done
  fi
  TARGETS+=("$agent")
}

if [ "$#" -eq 0 ]; then
  TARGETS=("${ALL_AGENTS[@]}")
else
  for arg in "$@"; do
    case "$arg" in
      -h|--help) usage; exit 0 ;;
      claude) add_target claude ;;
      codex) add_target codex ;;
      antigravity|agy) add_target antigravity ;;
      bionic|lmstudio) add_target bionic ;;
      *)
        echo "Unknown agent: $arg" >&2
        usage >&2
        exit 1
        ;;
    esac
  done
fi

if ! container system status &>/dev/null; then
  container system start
fi

EXISTING_IDS="$(container list -a -q)"
REMOVED=0

for agent in "${TARGETS[@]}"; do
  name="agent-sandbox-$agent"
  if [ -n "$EXISTING_IDS" ] && printf '%s\n' "$EXISTING_IDS" | grep -Fx "$name" >/dev/null; then
    echo "Stopping and removing '$name'..."
    container stop "$name" 2>/dev/null || true
    container rm -f "$name" >/dev/null
    REMOVED=$((REMOVED + 1))
  fi
done

if [ "$REMOVED" -eq 0 ]; then
  echo "No matching sandbox container found."
else
  echo "Done. Run '$SCRIPT_DIR/sandbox.sh <agent>' to create a fresh sandbox."
fi
