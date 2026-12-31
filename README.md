# Agent Sandbox for Mac (Apple Container)

Run **Claude Code**, **OpenAI Codex**, **Google Antigravity CLI (`agy`)**, and **LM Studio Bionic** inside isolated [Apple Container](https://github.com/apple/container) micro-VMs on Apple Silicon. No Docker daemon eating RAM, sub-second startup, and full autonomy inside the sandbox.

Only the project directory you pass with `--dir` (or your current directory) is bind-mounted at `/workspace` — the rest of your Mac stays invisible.

## Supported agents

| Agent | Command | Autonomous mode | Sandbox state dir (host) | Default skills mounted (`ro`) | Env vars forwarded |
|-------|---------|-----------------|--------------------------|-------------------------------|--------------------|
| **Claude Code** | `./sandbox.sh claude --dir <path>` | `--dangerously-skip-permissions` | `~/.config/agent-sandbox/claude` | `~/.claude/skills`, `~/.agents/skills` | `ANTHROPIC_API_KEY`, `CLAUDE_CODE_OAUTH_TOKEN` |
| **OpenAI Codex** | `./sandbox.sh codex --dir <path>` | `--dangerously-bypass-approvals-and-sandbox` | `~/.config/agent-sandbox/codex` | `~/.agents/skills` | `OPENAI_API_KEY`, `CODEX_API_KEY` |
| **Antigravity CLI** | `./sandbox.sh antigravity --dir <path>` (or `agy`) | `--dangerously-skip-permissions` | `~/.config/agent-sandbox/antigravity` | `~/.gemini/config/skills`, `~/.agents/skills` | `GEMINI_API_KEY`, `GOOGLE_GEMINI_BASE_URL` |
| **Bionic (LM Studio)** | `./sandbox.sh bionic --dir <path>` (or `lmstudio`) | `lms link agent enable --yes` | None (inside container) | `~/.lmstudio/skills` | — |

## What this does

- Builds a lightweight Debian ARM64 image (`agent-sandbox`) with Claude Code, OpenAI Codex, Antigravity CLI, and Python 3 pre-installed, plus an optional `bionic` stage (`agent-sandbox-bionic`) adding LM Studio's `llmster`/`lms` headless runtime
- Runs each agent in its own **persistent per-agent container** (`agent-sandbox-<agent>`) so credentials and state stay least-privilege
- Stores sandbox agent auth/settings in **sandbox-dedicated directories** (`~/.config/agent-sandbox/<agent>`) instead of mounting your host `~/.claude`, `~/.codex`, or `~/.gemini` — preventing sandboxed agents from modifying host-executed hooks, MCP configs, or native macOS binaries while still keeping auth across resets
- Mounts your chosen folder (`--dir <path>`, or `pwd`) at `/workspace` (read/write) and refuses dangerous paths (`/`, `$HOME`, `~/Downloads`, `~/Desktop`, `~/Documents`, `~/Library`, `~/.ssh`, `~/.aws`, etc.)
- **Never mounts `~/Downloads` by default** — pass `--ro <path>` (repeatable) only when you explicitly want to expose an extra read-only folder
- **Mounts host skills read-only by default** (pass `--no-skills` to opt out) so your installed skills work inside the sandbox without letting the agent tamper with them
- Refuses to attach an existing container if you pass a different workspace, new `--ro` mount, or conflicting `--no-skills` flag

### What an agent can access inside the sandbox

| Host path | Container path | Access |
|-----------|---------------|--------|
| `--dir <path>` (or current directory) | `/workspace` | read/write |
| `~/.config/agent-sandbox/<agent>` (not used for Bionic) | `/home/agent/.claude`, `.codex`, or `.gemini` | read/write |
| Agent's host skills dir(s), if present (disable with `--no-skills`) | `~/.lmstudio/skills`, `~/.agents/skills`, etc. | read-only |
| Optional `--ro <path>` (repeatable) | `/home/agent/mounts/<name>` | read-only |
| Internet | — | full |

No other host paths (including `~/Downloads`, `~/.ssh`, `~/.aws`, or host agent configs) are mounted into the container.

## Requirements

- **Apple Silicon Mac** (M1/M2/M3/M4)
- **macOS 26 (Tahoe)** or later
- [**Apple Container**](https://github.com/apple/container/releases) — Apple's lightweight container runtime for macOS

## Setup

### 1. Install Apple Container

Download the latest `.pkg` from [github.com/apple/container/releases](https://github.com/apple/container/releases) and double-click to install. Then:

```bash
container system start
```

It will prompt to install the default kernel — say yes.

### 2. Clone this repo

```bash
git clone https://github.com/do-me/agent-sandbox-mac.git
cd agent-sandbox-mac
```

### 3. Build the image(s)

```bash
./build.sh          # Lightweight 'agent-sandbox' image (Claude, Codex, Antigravity; ~1 min)
./build.sh bionic   # Optional 'agent-sandbox-bionic' image (adds LM Studio llmster; ~1.4 GB download / ~2.8 GB)
./build.sh all      # Build both images
```

To update the installed agent CLIs later, pass `--no-cache`:

```bash
./build.sh --no-cache
./build.sh all --no-cache
```

### 4. (Optional) Add shell aliases

Add to your `~/.zshrc` (then run `source ~/.zshrc`) for quick access from anywhere:

```bash
alias sandbox='/path/to/agent-sandbox-mac/sandbox.sh'
alias sandbox-reset='/path/to/agent-sandbox-mac/reset.sh'
```

## Usage

Pass a project directory directly with `--dir` (or `-d`), or `cd` into it first:

```bash
# LM Studio Bionic (headless remote agent host via LM Link)
sandbox bionic --dir ~/work/my-project
sandbox bionic -d ~/work/my-project --ro ~/data/samples

# Claude Code
sandbox claude --dir ~/work/my-project
sandbox claude --dir ~/work/my-project --resume

# OpenAI Codex
sandbox codex --dir ~/work/my-project
sandbox codex --dir ~/work/my-project resume --last

# Google Antigravity CLI
sandbox agy --dir ~/work/my-project
sandbox agy --dir ~/work/my-project -c

# Opt out of mounting host skills
sandbox bionic --dir ~/work/my-project --no-skills
```

Options (`-d`/`--dir`, `--ro`, `--no-skills`) are accepted either before or immediately after `<agent>`. Use `--` to forward any remaining flags verbatim to the inner agent CLI (for example `sandbox claude --dir ~/work/my-project -- -d` to pass `-d`/`--debug` to Claude Code).

### Authentication & secure local Bionic setup

Because sandbox state is isolated from your macOS Keychain and native host agent directories, sign in once per agent (credentials then persist across `./reset.sh` under `~/.config/agent-sandbox/<agent>`):

- **Claude Code**: Export `ANTHROPIC_API_KEY` or `CLAUDE_CODE_OAUTH_TOKEN`, or sign in interactively on first launch.
- **OpenAI Codex**: Export `OPENAI_API_KEY` (or `CODEX_API_KEY`), or run `sandbox codex --dir <path> login --device-auth`.
- **Antigravity CLI (`agy`)**: Run `sandbox agy --dir <path> login --no-browser` once (open the URL on your Mac and paste the code back), or set `"modelProvider": "gemini"` in `~/.config/agent-sandbox/antigravity/antigravity-cli/settings.json` and export `GEMINI_API_KEY`.
- **Bionic (LM Studio)**: After building with `./build.sh bionic`, running `sandbox bionic --dir <path>` starts `llmster`, prompts `lms login` if needed, enables LM Link + Agent Remote Control (`lms link agent enable --yes`), and keeps the container running in the background. Open **Bionic** on your Mac (or iOS), select the `agent-sandbox` remote device, and point your project at `/workspace`. Pass extra arguments to run `lms` commands directly (e.g. `sandbox bionic --dir <path> link status`).
  - **Fast Mac MLX inference + one-way isolation:** On your Mac host, enable LM Link (`lms link enable`) so the sandbox can use your Mac's local MLX models, while keeping remote agent control **off** on your Mac (`lms link agent disable`) and **Bionic -> Settings -> Agent -> Allow access to other sessions -> Off**. That way the sandbox can borrow your Mac's GPU for inference but cannot run commands or inspect sessions on your Mac.

### How persistence works

Each agent's container (`agent-sandbox-claude`, `agent-sandbox-codex`, `agent-sandbox-antigravity`, `agent-sandbox-bionic`) persists between sessions:

- Packages installed with `sudo apt-get install`, `uv`, `pip`, or `npm` inside the container stay isolated until you reset
- Sandbox auth and settings under `~/.config/agent-sandbox/<agent>` survive resets (for Bionic, LM Link login stays inside `agent-sandbox-bionic` until reset)
- Project files in `/workspace` live on a bind mount, so edits are immediately reflected on your Mac
- Need a shell inside a running sandbox? Run `container exec -it -u agent agent-sandbox-<agent> bash`

### Starting fresh & switching projects

Each container is bound to the workspace (and mounts) it was created with. To switch projects, add/change `--ro` mounts, or start clean:

```bash
sandbox-reset bionic        # Reset one agent (or ./reset.sh bionic)
sandbox-reset claude codex  # Reset multiple agents
sandbox-reset               # Reset all agents
```

Next run of `sandbox.sh <agent> --dir <path>` creates a fresh container. Your project files and `~/.config/agent-sandbox/` are untouched.

### After rebuilding an image

Reset the container(s) so they pick up the rebuilt image:

```bash
./build.sh --no-cache
./reset.sh
sandbox claude --dir ~/work/my-project
```

## Caveats

- **Apple Silicon & macOS 26+ only** — Apple Container requires Apple Silicon and macOS Tahoe or later.
- **Autonomous mode is enabled** — Agents can run arbitrary commands, use `sudo` inside the VM, make network requests, and modify any file in `/workspace` without asking.
- **Bind mount = real files** — Changes in `/workspace` modify your actual project files on disk (including git hooks or project scripts in that repo, which you should review before running locally on macOS). For risky experiments with untested local models, pass `--dir` pointing to a throwaway clone or git worktree.
- **Resource limits** — Defaults to 2 CPUs and 4 GB RAM per container. Override at container creation with `SANDBOX_CPUS=4 SANDBOX_MEMORY=8G sandbox bionic --dir <path>` (run `./reset.sh <agent>` first to resize an existing container).
- **No GUI/display** — Containers are headless (for Bionic, use the Bionic GUI on your Mac/iOS connected over LM Link to the headless container).

## Troubleshooting

**`container: command not found`** — Install Apple Container (step 1) and restart your terminal.

**`container system start` needed** — `build.sh`, `sandbox.sh`, and `reset.sh` start the Apple Container service automatically, but if you see connection errors run `container system start` manually.

**Workspace or mount mismatch error** — An existing container is still bound to an earlier project directory or mount set. Run `./reset.sh <agent>` to recreate it for your current `--dir` / `--ro` flags.

**Image not found for Bionic** — Build the optional Bionic stage once with `./build.sh bionic`.

**Bionic device not showing up** — Check status with `sandbox bionic --dir <path> link status`. Make sure you signed into the same LM Studio account in both Bionic on your Mac and `lms login` inside the container. Customize the device name with `BIONIC_DEVICE_NAME=my-sandbox sandbox bionic --dir <path>`.

## License

Apache-2.0 — see [LICENSE](LICENSE).
