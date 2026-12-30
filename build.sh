#!/bin/bash
# Build (or rebuild) agent-sandbox container image(s).
# Pass --no-cache to pull the latest versions of installed agent CLIs.
set -euo pipefail
cd "$(dirname "$0")"

usage() {
  cat <<'EOF'
Usage: build.sh [target] [container-build-options...]

Targets:
  base     (default) Build 'agent-sandbox' (Claude Code, Codex, Antigravity CLI)
  bionic   Build 'agent-sandbox-bionic' (adds LM Studio llmster/lms, ~1.4 GB download)
  all      Build both images

Examples:
  ./build.sh
  ./build.sh --no-cache
  ./build.sh bionic
  ./build.sh all --no-cache
EOF
}

for arg in "$@"; do
  case "$arg" in
    -h|--help) usage; exit 0 ;;
  esac
done

TARGET="base"
if [ "$#" -gt 0 ]; then
  case "$1" in
    base|bionic|all)
      TARGET="$1"
      shift
      ;;
    -*)
      ;;
    *)
      echo "Unknown target: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
fi

if ! container system status &>/dev/null; then
  container system start
fi

build_image() {
  local stage="$1" tag="$2"
  shift 2
  echo "Building '$tag' image (target: $stage)..."
  container build --target "$stage" -t "$tag" "$@" .
  echo "Done. Image '$tag' is ready."
}

case "$TARGET" in
  base)
    build_image base agent-sandbox "$@"
    ;;
  bionic)
    build_image bionic agent-sandbox-bionic "$@"
    ;;
  all)
    build_image base agent-sandbox "$@"
    build_image bionic agent-sandbox-bionic "$@"
    ;;
esac
