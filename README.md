# An Agent Execution Framework for Claude Code CLI

A configuration framework for [Claude Code CLI](https://docs.claude.com/en/docs/claude-code) that adds 21 specialized agents, a real peer-review enforcement gate, an anti-drift consistency system, and intelligent task routing.

**This is NOT a standalone tool** — it requires Claude Code CLI as the underlying platform.

---

## Overview

This framework extends Claude Code CLI with:

- **21 Specialized Agents** covering the full development lifecycle
- **Real Enforcement Hooks** — a blocking peer-review Stop gate, a blocking code-review push/PR gate that needs a code-review-gatekeeper review, and a model-tier guard on sub-agent calls, plus session-context and delegation-hint hooks, registered via the plugin's `hooks/hooks.json` and covered by tests
- **Persistent Agent Memory** — every agent keeps its own institutional knowledge across sessions and projects (`memory: user`, under `~/.claude/agent-memory/agentic-framework-<agent>/`), browsed, searched and pruned with `/agentic-framework:knowledge`
- **Local Telemetry** — silent hooks record sessions, token usage and sub-agent invocations under `~/.claude/.state/telemetry/` (no network, pruned after 30 days); `/agentic-framework:metrics` reports usage, estimated cost and review outcomes
- **Anti-Drift Consistency System** — dynamic validator, doc generator, and CI gate that keep the registry, docs, and filesystem in lockstep
- **MCP Integration** — 3 MCP servers ship with the plugin: context7 (documentation lookup), serena (code intelligence) and code-review-graph (a persistent code-review knowledge graph)

---

## Prerequisites

| Requirement | Purpose |
|-------------|---------|
| **[Claude Code CLI](https://docs.claude.com/en/docs/claude-code)** | Agent execution platform (required) |
| **Git** | Version control |
| **PowerShell 7+ (`pwsh`)** | Windows: runs hooks and installer scripts (7.0+ for hooks, 7.3+ for installer); Linux/macOS: optional (hooks run as POSIX shell; pwsh needed only for the optional .ps1 test suites) |
| **bash + jq** | Validation and doc-generation tooling (Git Bash works on Windows). **`jq` is a hard prerequisite of every POSIX hook**: on Linux/macOS, `sh` + `jq` + `git` plus the standard base utilities every GNU, BSD or busybox userland ships (`cat`, `tr`, `sed -E`, `grep -a -E`, `mktemp`, `find`, `wc`, `date` and the like) are the complete hook runtime — nothing else needed; the code-review push/PR gate parses its payload with `jq` and matches its command grammar with `tr`, `sed -E` and `grep -E`. If `jq` is missing on POSIX hosts, enforcement is disarmed — hooks fire without enforcing anything, including the peer-review Stop gate and the code-review gate; a failing or missing `tr` likewise disarms the code-review gate at any size, and a failing `sed` or `grep` disarms it for commands under its 64 KB size cap |
| **gh + yq** | Command-line executor agents (bash-expert / powershell-expert): GitHub CLI queries and YAML processing; run `gh auth login` once. yq is mikefarah v4 |
| **Node.js** | Not required to start the bundled MCP servers; Serena needs Node.js and npm for TypeScript/JavaScript projects and downloads its language server from npm |
| **uv (`uvx`)** | Required: the plugin starts the serena and code-review-graph MCP servers via `uvx` |
| **shellcheck** | Shell-script linting (optional, used by CI) |

### Install Claude Code CLI

```bash
# macOS
brew install --cask claude-code

# Linux / WSL
curl -fsSL https://anthropic.com/install-claude.sh | sh

# Windows / Powershell
irm https://claude.ai/install.ps1 | iex

# Verify
claude --version
```

### MCP Servers

Three MCP servers are included in the plugin: context7, serena and code-review-graph. They connect automatically at session start once the plugin is enabled, with no approval prompt, and register as `plugin:agentic-framework:<server>`. Run `claude mcp list` to see them. To switch one off, use the `/mcp` panel, or add its scoped name — `plugin:agentic-framework:code-review-graph`, for example — under the project's entry in `~/.claude.json`, in that project's `disabledMcpServers` list (see **About code-review-graph** below for the exact shape; the list is per project, and the bare server name does not match). To switch one off in every directory at once, deny its scoped name under `deniedMcpServers` in your user settings (same section).

The one runtime environment variable below is optional; `/agentic-framework:setup` configures it for you. Set it globally via shell profile or system settings, or copy `.env.example` for placeholders:

| Env Var | Purpose |
|---------|---------|
| `CONTEXT7_API_KEY` | API key for the context7 MCP server (optional). When set, the plugin sends it to `https://mcp.context7.com/mcp` as an `Authorization: Bearer` header; when unset, the server still connects and answers. A wrong key is worse than none: every call returns `Invalid API key` until you unset or replace the variable |

**Servers included in the plugin:**

| MCP Server | Purpose | Runtime |
|------------|---------|---------|
| **context7** | External documentation and best practices lookup | Hosted, HTTP (`https://mcp.context7.com/mcp`) |
| **serena** | Semantic code intelligence and symbol operations | Python (`uvx`) |
| **code-review-graph** | Persistent incremental code knowledge graph for reviews: change impact, dead code, execution flows, semantic search (after an initial graph build — see the note below) | Python (`uvx`) |

context7 is a remote HTTP server: the plugin launches no local process for it. The two local launchers (serena, code-review-graph) are unpinned: the manifest fixes no version, so new upstream code arrives without a plugin update. Measured 2026-09-18 on a warm cache: `uvx` re-resolves the requirement at every launch and reuses its downloads when they are still the newest (code-review-graph); serena is different again — its source is a git URL with no ref, so each launch asks GitHub for the commit at the repository's default branch and runs that, an unreviewed push rather than a release. Whatever resolves is downloaded and executed with your user privileges before anyone has reviewed it, and a launch that cannot reach the registry or GitHub may fail. The control this plugin documents that acts before that code runs is not connecting the server (per-project `disabledMcpServers`, or the `/mcp` panel for later sessions). To run a version you pinned yourself, define your own server in user or project scope and also switch the plugin's copy off that way: Claude Code matches a plugin's server against yours by command line or URL, not by name, so a pinned entry and the plugin's unpinned one would both start (measured 2026-12-24 on Claude Code 2.1.358). That switch is per project: in a directory where it is not set, the plugin's unpinned copy starts beside yours, and for context7 the plugin's hosted entry connects and is sent your `CONTEXT7_API_KEY`. To switch a plugin's server off in every directory at once, deny it by its scoped name in your user settings (`~/.claude/settings.json`), for example `"deniedMcpServers": [{ "serverName": "plugin:agentic-framework:serena" }]`. The plugin's server is then gone everywhere and a server of your own with the same short name still starts; the bare name `serena` in that list would deny yours and leave the plugin's running (measured 2026-12-25 on Claude Code 2.1.358). `CRG_TOOLS` and the `ask` rule for `apply_refactor_tool` (Installation step 3) narrow what a running server may do, not what it runs at launch. Cost note: serena is the bundle's session-start heavyweight (it boots language servers for the project) and code-review-graph is its per-request heavyweight (30 tools and about 37 KB of tool schema at 2.3.8, advertised to every session); if you don't use one of them, switch it off in the `/mcp` panel, or add its scoped name (`plugin:agentic-framework:<server>`) to that project's `disabledMcpServers` list in `~/.claude.json` — see **About code-review-graph** below for the exact shape. Do not edit the plugin cache's `.mcp.json` — `claude plugin update` overwrites it.

serena is launched with `--project-from-cwd`, so it activates the repository Claude Code was started in and registers it in serena's global config (`~/.serena/serena_config.yml`) on first run, creating a `.serena/project.yml` file in the repo. Started outside a git repository, it logs a warning and starts with no project activated. Three consequences to know before you open a repository you did not write. First, activation is now automatic: serena reads the repository's own `.serena/project.yml` at server launch, before the first model turn and with no tool call in the transcript, and boots language servers for the project's languages (some language servers evaluate project build configuration). Second, that file may carry an `activation_command`, which serena executes with your privileges in the project root when — and only when — the project path matches `trusted_project_path_patterns` in `~/.serena/serena_config.yml`. Upstream ships that list empty, which makes a committed `activation_command` inert; keep it empty or narrow it to directories you own, and never set it to `**` on a machine where you clone other people's code. Third, serena's generated `.serena/.gitignore` covers only `/cache` and `/project.local.yml`, so `.serena/project.yml` and `.serena/memories/` show up as untracked files in your repository: commit them deliberately (they are meant to be shared) or ignore `.serena/` yourself. Inside a repository serena now runs in single-project mode: it does not expose `activate_project` or `get_current_config` (measured: 21 tools instead of 23), so an agent cannot switch to a different project root mid-session — a sibling worktree or a monorepo sub-project needs its own session. Outside a repository both tools are present. To opt out of automatic activation, define your own `serena` server in user or project scope without `--project-from-cwd` and switch the plugin's copy (`plugin:agentic-framework:serena`) off in the `/mcp` panel or in that project's `disabledMcpServers` list; your entry has a different command line, so without that second step both start.

**About code-review-graph — read this before your first session.** Installing the framework connects this server automatically, with no approval prompt, and it ships with its full tool set, which is not read-only. `apply_refactor_tool` writes source files into whatever directory the model passes as `repo_root` — every tool that targets a single repository accepts that parameter (28 of the 30), an explicit value overrides the `--repo` launch flag, and the package's only guard on that root is that the target contains a `.git`, `.svn`, or `.code-review-graph` directory, so any checkout on your machine is reachable. `cross_repo_search_tool` / `list_repos_tool` read any other repositories registered with the tool. It is also a solo-maintained community package (MIT, no PyPI attestations as of 2.3.8). The tool counts and the root guard above were measured against 2.3.8; the manifest is unpinned, so verify them against the version you resolve. If that is not acceptable on your machine, switch it off before first use. Edit `~/.claude.json` before you start a session and disable the server under the entry for the project you are about to open:

```json
{
  "projects": {
    "C:/path/to/your/project": {
      "disabledMcpServers": ["plugin:agentic-framework:code-review-graph"]
    }
  }
}
```

Two things follow from that shape. The list is recorded **per project**, so you have to set it for every directory you will open. For a machine-wide switch, deny the server in your user settings (`~/.claude/settings.json`) instead: `"deniedMcpServers": [{ "serverName": "plugin:agentic-framework:code-review-graph" }]` keeps it from starting in every directory (measured 2026-12-25 on Claude Code 2.1.358, with the plugin's serena and context7). And the scoped spelling is required in both lists — a bare `code-review-graph` does not match a plugin-shipped server. The `/mcp` panel writes the same per-project list, but it is only reachable from inside a session, by which point the server has already connected, so editing the file is the true before-first-use switch.

To keep the server but drop its write reach, set `CRG_TOOLS` in your environment to a comma-separated list of the tools you want — unlisted tools are removed. Being an OS environment variable, it narrows the tool set for every project at once; the server still connects, and its package is still downloaded and executed at session start. Those two knobs are the durable ones; editing the plugin cache's `.mcp.json` does not survive `claude plugin update`. The recommended settings template also adds an `ask` rule for `apply_refactor_tool` (see Installation step 3), so that one tool prompts before it writes — in the default permission mode; `bypassPermissions` and `auto` never consult the rule, so on those modes narrow with `CRG_TOOLS` or disable the server instead.

Its tools return nothing until a graph exists — call `build_or_update_graph_tool` once, or run `uvx code-review-graph build` in the repo (the CLI and the server should run the same package version so they agree on the database schema; after an upgrade, run `uvx --refresh code-review-graph build` to realign them). The graph is written to `<repo>/.code-review-graph/` in every repository you point it at (the package gitignores that directory); `CRG_DATA_DIR` relocates it.

**Sessions and sub-agents.** Sub-agents share their session's MCP connections; each Claude Code session starts its own set.

### Removed servers and how to add them back

5.3.0 removes `filesystem`, `sequential-thinking` and `fetch` from the bundle: measured on the maintainer's Windows host in December 2026, the six-server bundle of 5.2.1 cost about 1,240 MB of memory in every session, and these three were called twice in 9,735 tool calls over four weeks. Claude Code's built-in Read, Grep, Glob and web tools cover what `filesystem` and `fetch` did.

To get one back, add it at user scope. Replace `/path/to/directory` with a directory; the filesystem server requires a path argument. Under Claude Code that argument does not limit the server: Claude Code sends the session's directory as an MCP root, and the server uses that instead of the path argument. At user scope the server can read and write files in every project you open. The first two commands need Node.js (`npx`); the third needs `uv`. `npx -y` and `uvx` are unpinned here, so new upstream code runs with your user privileges in every project; add a version to the package name to pin it.

```bash
claude mcp add --scope user filesystem -- npx -y @modelcontextprotocol/server-filesystem /path/to/directory
claude mcp add --scope user sequential-thinking -- npx -y @modelcontextprotocol/server-sequential-thinking
claude mcp add --scope user fetch -- uvx mcp-server-fetch
```

---

## Installation

The framework is distributed as a single **Claude Code plugin** via the marketplace (no local cloning).

Installing it does more than add agents. The plugin ships three MCP servers, and they connect automatically at session start with no approval prompt — including code-review-graph, whose `apply_refactor_tool` can write source files (read **About code-review-graph** above before you install). The two local launchers (serena, code-review-graph) and their dependency closures download from PyPI and GitHub (for TypeScript/JavaScript projects, Serena also downloads its language server from npm) on the first run after a fresh install, a cleared `uv` cache, or a new upstream release (for serena, a new commit on its default branch), and execute with your user privileges. You can switch any server off in the `/mcp` panel, or before the first session by adding its scoped name to that project's `disabledMcpServers` list in `~/.claude.json` (the **About code-review-graph** section above shows the exact shape).

### 1. Install the Plugin

Using the Claude Code GUI:
```
/plugin marketplace add tomas-rampas/agentic-framework
/plugin install agentic-framework@agentic-framework
```

Or via the CLI:
```bash
claude plugin marketplace add tomas-rampas/agentic-framework
claude plugin install agentic-framework@agentic-framework
```

### 2. (Optional) Configure MCP Environment Variables

The three MCP servers are already installed. The environment variable is not required — the servers connect without it. Inside a Claude Code session, run:

```
/agentic-framework:setup
```

It writes the one optional variable (see `.env.example` for a placeholder):
- `CONTEXT7_API_KEY` — optional, for the context7 MCP server; it runs keyless by default and a key only raises its rate limits. When set, it is sent to `https://mcp.context7.com/mcp` as a bearer header

### 3. Merge User Settings

The plugin ships `settings.template.json` with recommended permissions and `alwaysThinkingEnabled`. Merge these into your `~/.claude/settings.json`:

```bash
# Inspect the template (use the versioned cache path)
cat ~/.claude/plugins/cache/agentic-framework/agentic-framework/*/settings.template.json
# (or open the plugin folder via /plugin)

# Copy permissions and alwaysThinkingEnabled into your ~/.claude/settings.json
# (do not overwrite hooks — they are registered via hooks/hooks.json in the plugin)
```

The template's `permissions.ask` list includes `mcp__plugin_agentic-framework_code-review-graph__apply_refactor_tool` and `mcp__code-review-graph__apply_refactor_tool` — both name forms of the one graph tool that writes source files. `ask` outranks `allow`, so even if you later allow the whole server, that tool still prompts before it edits anything — in the default permission mode. `bypassPermissions` and `auto` do not consult permission rules at all; on those modes, narrow the server with `CRG_TOOLS` or disable it instead.

### 4. Restart Claude Code

Hooks load and the three MCP servers connect at session start:
```bash
# Restart any running Claude Code session
claude
```

### 5. Validate Framework Integrity

```bash
/agentic-framework:validate-hooks
/agentic-framework:analyze-framework
```

---

### Policy delivery and the CLAUDE.md marker

Since 5.2.0 the plugin delivers the framework policy itself; there is no `CLAUDE.md` to copy into `~/.claude/`. `POLICY.md` at the plugin root (agent table, routing, command execution, model tiering, effort, fix rounds, memory and gate order, about 7 KB) is printed into the session context by the `session-start-context` hook, after its branch line, in every project, on the `startup`, `clear` and `compact` sources. `resume` and `fork` print nothing because the resumed or forked transcript already carries the policy. A SessionStart payload without a `source` prints no policy, and a missing `POLICY.md` prints nothing extra. After updating the plugin or running the migration, start a new session or run `/clear` so the transcript does not keep the older policy text.

**The marker.** A project whose own `CLAUDE.md` already carries the policy can suppress the second copy by putting this exact line in `<project>/CLAUDE.md`:

```
<!-- agentic-framework: policy inline -->
```

Only `CLAUDE.md` in the session's working directory is checked: a marker in a parent or child directory does nothing. This repository's own `CLAUDE.md` carries the marker, imports `POLICY.md` with `@POLICY.md` so sessions here load the policy once, and otherwise holds only what developing the framework needs.

**Sub-agents see no CLAUDE.md.** Every agent carries `omitClaudeMd: true`, so a sub-agent loads neither the policy nor your project's own `CLAUDE.md`, whatever its content. The delegation brief's `Project rules` block (scratch directory, commit message rules, test and build commands, conventions of the files touched; for a review gate or system-architect, the project's invariants and hard rules the diff could violate (for example, in this framework: twin equivalence, gate limits, suite policy; anything your `CLAUDE.md` calls a rule); for any agent that edits files, POLICY.md's `Scratch files and shell edits` rules, verbatim) is the only carrier of your project's rules into a sub-agent; a rule you want agents to follow has to be in that block, which `/agentic-framework:delegate` and `/agentic-framework:build` fill from your `CLAUDE.md`.

**Upgrading from 5.1.0 or earlier.** If you copied the framework block into `~/.claude/CLAUDE.md`, that copy now doubles the policy in every session. After updating the plugin, run the migration script once, then start a new session: a session started before the update and resumed after migrating has no policy until `/clear` or compaction, because `resume` prints nothing and the old transcript never held it:

```bash
# POSIX shell (Linux, macOS, Git Bash)
sh scripts/migrate-global-claude-md.sh --dry-run     # print the lines that would be removed; change nothing
sh scripts/migrate-global-claude-md.sh               # migrate ~/.claude/CLAUDE.md

# PowerShell 7
pwsh -NoProfile -File scripts/migrate-global-claude-md.ps1 -DryRun
pwsh -NoProfile -File scripts/migrate-global-claude-md.ps1
```

Run it from the plugin folder (`~/.claude/plugins/cache/agentic-framework/agentic-framework/<version>/`) or from a clone. On POSIX hosts the `session-start-context` hook needs `jq` for the branch line; without it the policy still prints. Migrating while a plugin older than 5.2.0 is installed leaves no policy until the plugin is updated; the script warns when the installed plugin has no `POLICY.md`. Both take an optional path to migrate a file other than `~/.claude/CLAUDE.md`. The script removes only the framework block, from the line `# Claude Code CLI - Agent Execution Framework` to the next top-level heading that is not part of the shipped policy text, and preserves every byte outside it. Before changing anything it writes a timestamped backup beside the file (`CLAUDE.md.bak-<yyyyMMdd-HHmmss>`). It is idempotent: a second run finds nothing to do. Exit codes: `0` migrated, dry run, or nothing to do; `2` usage or file error; `3` refused because the block holds lines that match none of the shipped reference policies (`scripts/legacy-policy/`), meaning you customised it or it predates 4.7.0; the differing lines are printed, nothing is changed, and no backup is written, so move your own lines out by hand and run it again.

---

### Migration: Existing Local Clones

If you have this framework cloned into `~/.claude`, migrate to the plugin distribution:

```bash
# Dry-run (the default — reports what would change, makes no changes)
/agentic-framework:migrate-legacy

# Perform the migration (backs up settings.json + .claude.json, de-registers the
# framework hooks, deletes the 4 copied hook scripts, and cleans a legacy ~/.claude
# clone; add -RemoveMcp to also remove framework-shaped MCP servers)
/agentic-framework:migrate-legacy -Apply
```

**Note**: Do not run the migration on dirty working trees or unpushed commits — it will refuse to proceed. Exit codes: 0 = migration complete (or dry-run), 2 = checkout cleanup aborted (genuine uncommitted changes or unpushed commits); hook/MCP removals from the earlier steps have already been applied by then.

---

### Updating the Plugin

**Upgrading to 5.3.0 from 5.2.1 or earlier (breaking):**

- The `filesystem`, `sequential-thinking` and `fetch` servers are no longer bundled, so their plugin tools are gone (see [Removed servers and how to add them back](#removed-servers-and-how-to-add-them-back)).
- `context7` changes from a local `npx` process to a remote HTTP entry at `https://mcp.context7.com/mcp`. `CONTEXT7_API_KEY` stays optional.
- `MCP_FS_ROOT` is no longer read by anything.
- Node.js is no longer required to start the bundled MCP servers; `uv` still is. Serena needs Node.js and npm for TypeScript/JavaScript projects and downloads its language server from npm.
- User-scope copies of the old servers (written by `scripts/install.ps1` or left by a legacy install) are yours and stay: the three removed servers keep starting, and a stdio `context7` now runs beside the hosted one. Remove them with `/agentic-framework:migrate-legacy` (with `-Apply -RemoveMcp`) or `claude mcp remove <name> --scope user`; see "Check your own MCP configuration" below.
- A server of your own that shares only its name with a bundled one (a pinned `serena` or `code-review-graph`, which this README used to call the supported way to pin) does not replace the plugin's copy: both run (measured on Claude Code 2.1.358). To run only yours, also switch the plugin's copy off: per project, or for every directory at once with `deniedMcpServers` in your user settings; see [MCP Servers](#mcp-servers).
- Agent definitions, permission rules and settings of your own that name tools of the removed servers (`mcp__plugin_agentic-framework_filesystem__*`, `mcp__plugin_agentic-framework_fetch__*`, `mcp__plugin_agentic-framework_sequential-thinking__*`) stop matching anything.

**Upgrading from 4.3.0 or earlier:** the MCP servers used to live in a second, optional plugin. They are now part of `agentic-framework` itself, and the separate plugin is retired. If you installed it, uninstall it:

```
/plugin uninstall agentic-framework-mcp@agentic-framework
```

The same command works from the CLI, prefixed with `claude` instead of `/`. Leaving the retired plugin installed runs a second set of servers under other names.

Check your own MCP configuration too. Scope precedence is local > project > user > plugin, and the matching differs by level. Across your own three scopes Claude Code matches servers by name and connects the highest-precedence definition once. A plugin's server is matched by endpoint instead: it is dropped only when one of your servers has the same command line or URL, and a server of yours that shares only the name runs beside the plugin's copy (measured 2026-12-24 on Claude Code 2.1.358, at user scope). This cuts both ways.

- A user-scope server in `~/.claude.json` with the same command line or URL as one of the plugin's servers **shadows** the plugin's copy: only yours runs, with your `env` and `headers`. Delete the entry to get the server the plugin ships. A user-scope server that shares only the name (a pinned version, other arguments) shadows nothing and runs beside the plugin's copy; to run your own version alone, also switch the plugin's copy off (`plugin:agentic-framework:<server>` in the `/mcp` panel or in that project's `disabledMcpServers` list, or in `deniedMcpServers` in your user settings for every directory).
- A stdio `context7` at user scope (from an earlier run of the deprecated installer, or added by hand) does not shadow the plugin's hosted `context7`, because the two have different endpoints: from 5.3.0 both run, the local `npx` process and the hosted entry, each with its own tools. Remove the local one. `/agentic-framework:migrate-legacy` (with `-Apply -RemoveMcp`) removes the framework-shaped legacy copies of five servers: `filesystem`, `context7` (the stdio `npx` shape), `serena`, `sequential-thinking` and `fetch`; user-scope copies of the three removed servers keep starting until you remove them the same way. It does not remove a `code-review-graph` entry or an HTTP `context7` entry; delete those by hand. The `context7` entry that the deprecated installer (`scripts/install.ps1`) writes now holds only `type` and `url`; it has the plugin's URL, so it does shadow the plugin's entry, and it runs without a key. The plugin never touches user-scope servers.
- A cloned repository's project `.mcp.json` is one of your own scopes, and a familiar name like `serena` in a project file can be an arbitrary command, which runs beside the plugin's server of that name, not instead of it. Read a project's `.mcp.json` before approving it. This repository's own tracked root `.mcp.json` is exactly such a project-scope config inside a clone.

<!-- intentional: pre-rename marketplace name; do not rename -->
**Upgrading from a pre-rename install:** the marketplace name changed from `claude-agentic-framework` to `agentic-framework`. If you have an older registration, remove it first, then re-add and re-install:

In Claude Code:
```
/plugin marketplace remove claude-agentic-framework
/plugin marketplace add tomas-rampas/agentic-framework
/plugin install agentic-framework@agentic-framework
/reload-plugins
```

Restarting Claude Code has the same effect as `/reload-plugins`.

To check for updates (whether or not you migrated):
```bash
claude plugin marketplace update agentic-framework
claude plugin update agentic-framework@agentic-framework
```

---

### Uninstalling

```bash
/plugin uninstall agentic-framework@agentic-framework
/plugin marketplace remove agentic-framework

# Clean up environment variables (optional)
# Windows PowerShell:
[Environment]::SetEnvironmentVariable('CONTEXT7_API_KEY', $null, 'User')
[Environment]::SetEnvironmentVariable('MCP_FS_ROOT', $null, 'User')  # no longer used; clears a value set before 5.3.0

# macOS/Linux: remove the export lines from ~/.zshrc, ~/.bashrc, or ~/.bash_profile
# (see the setup command's "To undo" section for the exact lines to remove)
```

---

### Troubleshooting Installation

**Plugin marketplace add fails:** ensure you use the exact owner/repo form (`tomas-rampas/agentic-framework`), a git clone URL, or a local checkout path. Note that adding the marketplace directly via a URL to marketplace.json itself is unsupported (its relative plugin source `./` cannot resolve without repo context).

**MCP servers not available:** restart Claude Code; the servers connect at session start. Run `claude mcp list` to verify they are registered, and `/plugin list` to verify agentic-framework is installed. A server you disabled in `/mcp` stays disabled for that project until you re-enable it there.

**Hooks not firing after restart:** verify the agentic-framework plugin is installed: `/plugin list`. If missing, re-run `/plugin install agentic-framework@agentic-framework`.

---

## Quick Start

```bash
# Start Claude Code CLI
claude

# Or start with a specific task
claude "Create a REST API in Rust with JWT authentication"
```

Tasks are automatically routed to the appropriate agent. Examples:

```
"Create user stories for authentication feature"        → product-owner
"Design microservices architecture"                      → system-architect
"Implement JWT authentication in Rust"                   → rust-expert
"Create ASP.NET Core REST API with Entity Framework"     → csharp-expert
"Build gRPC microservice in Go"                          → go-expert
"Build a Fisher Transform indicator for MetaTrader 5"    → mql-trading-dev
"Review pull request for code quality"                   → code-review-gatekeeper
"Set up Kubernetes deployment with Helm"                 → devops-orchestrator
"Write API documentation for REST endpoints"             → technical-docs-writer
"Analyze codebase security vulnerabilities"              → comprehensive-analyst
```

---

## Pipeline at a Glance

How the commands, self-scoring loop, review chain, and Stop gate fit together:

![The /spec → /build → /delegate pipeline](docs/pipeline-infographic.png)

---

## Agents

### Planning & Requirements
| Agent | Focus |
|-------|-------|
| **product-owner** | User stories, backlog management, acceptance criteria |

### Architecture & Analysis
| Agent | Focus |
|-------|-------|
| **system-architect** | System design, technology selection, SOLID principles |
| **comprehensive-analyst** | Security audits, performance profiling, investigation |
| **code-review-gatekeeper** | Code review, quality gates, standards compliance |
| **peer-review-critic** | Final independent peer review — diff-scoped gatekeeper (branch vs base) |
| **spec-compliance-reviewer** | Requirement-by-requirement spec conformance review (specs/<name>.md) |

### Language Experts
| Agent | Focus |
|-------|-------|
| **rust-expert** | Systems programming, memory safety, async/await |
| **csharp-expert** | ASP.NET Core, Entity Framework, Azure |
| **go-expert** | Microservices, gRPC, Kubernetes operators |
| **java-expert** | Spring Boot, Maven/Gradle, enterprise apps |
| **python-expert** | Django/Flask, data science, automation |
| **typescript-expert** | React/Next.js, Node.js, frontend/backend |
| **mql-trading-dev** | MQL4/MQL5, C/C++ DLLs, MetaTrader trading systems |

### Scripting & Automation
| Agent | Focus |
|-------|-------|
| **bash-expert** | Command-line executor; shell scripting, Linux/CI automation |
| **powershell-expert** | Windows command-line executor; PowerShell automation |

### Specialized Domains
| Agent | Focus |
|-------|-------|
| **database-specialist** | Schema design, query optimization, SQL/NoSQL |
| **frontend-specialist** | React/Vue/Angular, responsive design, accessibility |
| **security-specialist** | Vulnerability assessment, compliance, auth |
| **uiux-specialist** | User flows, design systems, wireframing |

### Infrastructure & Documentation
| Agent | Focus |
|-------|-------|
| **devops-orchestrator** | CI/CD, containers, cloud deployment, monitoring |
| **technical-docs-writer** | API docs, user guides, architecture docs |

### Agent frontmatter

Besides `name`, `description`, `model`, `tools` and `memory: user`, each `agents/*.md` carries keys the validator enforces (check 15):

| Key | Value | Effect |
|-----|-------|--------|
| `omitClaudeMd` | `true` on all 21 agents | The sub-agent loads no `CLAUDE.md`, including a consumer project's own. The delegation brief's `Project rules` block is the carrier (see [Policy delivery](#policy-delivery-and-the-claudemd-marker)). |
| `disallowedTools` | `Artifact` on every agent; `Agent` on all but `system-architect` | Agents cannot publish artifacts, and cannot delegate onward. A need outside an agent's domain is reported in its hand-back, and the orchestrator routes it. Executors carry `Agent, Artifact`; `peer-review-critic` and `spec-compliance-reviewer` merged both into their existing deny list. |
| `effort` | reviewers and gates `high`, `system-architect` and `comprehensive-analyst` `high`, implementers `medium`, executors `low` | Default reasoning effort per role. The orchestrator may pass a per-call `effort: low` on mechanical delegations, never below `high` for a reviewer. |
| `tools` (Serena) | an allowlist naming any Serena tool in one spelling also names `serena_repl` in that spelling (`mcp__serena__serena_repl`, `mcp__plugin_agentic-framework_serena__serena_repl`) | Serena 2.x defaults to a REPL interface whose only code tool is `serena_repl`; without it the agent has no symbol tools. Failure detail: `missing-serena-repl: <agent> -> <tool>`. |

The language experts no longer list `Agent` in `tools:`. The four reviewers record per-project false-positive patterns in their memory, so a later re-review does not re-derive a rejected finding.

## Model tiering

The most capable model orchestrates; the cheapest model that can do the job does the job. Every agent carries a default tier in its frontmatter (`model:`), mirrored in `claude.json` and in the agent table of `POLICY.md`: review gates, security and architecture run on `opus`; language experts, domain specialists, analysis and planning on `sonnet`; executors, docs and UI/UX on `haiku`. The orchestrating session chooses the model on every delegation through the Agent tool's `model` parameter — one tier down for mechanical work, one tier up (with the reason stated) for concurrency, auth/crypto, large refactors or after two failed review rounds — and never runs a sub-agent on its own top tier. Built-in agents (`Explore`, `Plan`, `general-purpose`, `claude`) have no default tier and would inherit the parent's model, so they always get an explicit one: the orchestrator passes it, and when it does not, the `pretooluse-model-guard` hook fills it in automatically (`haiku` for `Explore`, `sonnet` for the others) with nothing to configure (on POSIX hosts the hook needs `jq`, like every hook here; without it the hook enforces nothing). The same hook denies the top tier and every `fork`, and caps the executors (`bash-expert`, `powershell-expert`) at sonnet by denying opus in any spelling for them. Setting `CLAUDE_CODE_SUBAGENT_MODEL=sonnet` in your settings `env` is optional: it additionally covers agents the hook cannot recognise (your own, or another plugin's, when their definition has no `model:`). Rationale and measurements: [`docs/design/model-tiering.md`](docs/design/model-tiering.md).

## Orchestration and review gates

`/agentic-framework:delegate` and `/agentic-framework:build` follow these rules, which `POLICY.md` also states:

- **Fresh agent for every fix round and re-review.** A finished agent is never resumed with `SendMessage`. A new agent gets a brief with five items: (a) the reviewer findings verbatim with file and line, (b) the diff or commit range since the last round, not the whole branch, (c) the acceptance criteria to keep green and the test command, (d) the todo's pinned decisions, (e) the `Project rules` block.
- **`Project rules` block.** Each brief carries the scratch directory, commit message rules, test and build commands and the conventions of the files touched, plus, for a review gate or system-architect, the project's invariants and hard rules the diff could violate (for example, in this framework: twin equivalence, gate limits, suite policy; anything the project `CLAUDE.md` calls a rule) and, for any agent that edits files, POLICY.md's `Scratch files and shell edits` rules verbatim, taken from the project's `CLAUDE.md` and POLICY.md, because sub-agents load none (see [Policy delivery](#policy-delivery-and-the-claudemd-marker)).
- **Effort per call.** The orchestrator passes `effort: low` on a rename, scaffolding, formatting, a single-file edit with an exact spec, or applying a reviewer's one-line finding; otherwise the agent's frontmatter effort applies.
- **Security pass on a trigger list.** `security-specialist` runs when the final diff touches authentication, cryptography, secrets, network endpoints, dependencies, hooks or CI, permissions or tool grants (`tools:` and `disallowedTools:` included), shell command construction, a trust boundary, or loosens a guardrail, gate, validation or security setting (deletions included). The earlier skip class for docs and config changes is gone: a docs or config diff that touches none of the ten runs no pass, and the commit message and summary say `security pass: skipped (no trigger)`. The pass is skipped, never run at a lower tier, and the gatekeeper confirms the no-trigger claim.

---

## Project Structure

The framework distributes as one plugin:

```
<plugin root>*                      # ~/.claude/plugins/cache/agentic-framework/agentic-framework/<version>/
├── POLICY.md                # Framework policy, printed at session start by the session-start-context hook
├── CLAUDE.md                # Developing this plugin (carries the policy-inline marker; not the user's policy)
├── claude.json              # Agent registry (single source of truth for the tooling)
├── settings.template.json   # Recommended permissions + alwaysThinkingEnabled
├── .mcp.json                # MCP server definitions (context7, serena, code-review-graph)
├── agents/                  # 21 agent definitions (.md with YAML frontmatter)
├── commands/                # 13 namespaced commands (delegate, spec, build, review-spec, log-triage, metrics, etc.)
│   └── setup.md             # Configures the optional Context7 API key
├── hooks/                   # Real hook scripts + hooks/hooks.json registration (peer-review Stop gate, push/PR gate, recorder, session context, delegation hint, model guard, telemetry)
├── skills/                  # Operational skills
├── scripts/                 # Validation, anti-drift consistency, doc-generation, and the global CLAUDE.md migration (migrate-global-claude-md.sh/.ps1, references in legacy-policy/)
├── tests/                   # Consistency + hook test harnesses
├── docs/design/             # Design rationale for the hook architecture
├── .github/workflows/       # CI (anti-drift consistency gate)
└── security-check.sh        # Security validation
```
*<plugin root> is the plugin cache path: `~/.claude/plugins/cache/agentic-framework/agentic-framework/<version>/`

---

## Management Commands

**Note:** Commands are namespaced as `/agentic-framework:<name>`. For example, `/agentic-framework:spec` instead of `/spec`.

| Command | Purpose |
|---------|---------|
| `/agentic-framework:delegate` | End-to-end orchestration: auto-runs the spec interview when no source of truth exists, then hands off to build (single feature) or per-todo orchestration (multi-domain) |
| `/agentic-framework:analyze-framework` | Framework health checking and validation |
| `/agentic-framework:list-agents` | Agent catalog with filtering and multiple output formats |
| `/agentic-framework:validate-hooks` | Hook coverage and consistency verification |
| `/agentic-framework:agent-status` | Agent configuration status and health assessment |
| `/agentic-framework:quality-report` | Quality metrics, trend analysis, and reporting |
| `/agentic-framework:metrics` | Local usage telemetry: session count and duration, tokens by class with an estimated cost, sub-agent invocations by agent and tier, review approval rate and cycles, review outcomes per reviewer (APPROVED, CHANGES_REQUIRED, other) and the count of runs whose output tokens are a lower bound because no final usage line was seen — `last 7 days` (default), `last 30 days` or `all time` |
| `/agentic-framework:setup` | Configure the optional `CONTEXT7_API_KEY` environment variable for the context7 MCP server |

## Analysis Commands

| Command | Purpose |
|---------|---------|
| `/agentic-framework:log-triage` | Local, deterministic log triage: streams large log files (text, JSON/NDJSON, CSV, XML, syslog, access logs, container/cloud exports), groups recurring issues by stable fingerprint, assesses severity with observed/inferred/unknown labels, attributes issues to Git repositories, and exports JSON, SARIF 2.1.0, HTML, Markdown, CSV and NDJSON reports — see [docs/log-triage/README.md](docs/log-triage/README.md) |

## Spec Loop Commands

The self-correcting spec → build → review loop: the system, not the user, catches the gaps.

| Command | Purpose |
|---------|---------|
| `/agentic-framework:spec` | Interview the user one question at a time, then write `specs/<name>.md` with checkable acceptance criteria and a definition of done |
| `/agentic-framework:build` | Build exactly what the spec says, then loop build ⇆ `spec-compliance-reviewer` until `VERDICT: APPROVED` (max 3 iterations) |
| `/agentic-framework:review-spec` | Manual conformance check: per-requirement PASS/FAIL of the current build against the spec, without entering the loop |

For legacy clones being migrated to plugins, there is also:
| `/agentic-framework:migrate-legacy` | Migrate a local ~/.claude clone to the plugin distribution |

---

## Skills

The framework ships operational skills in `skills/<name>/SKILL.md` (the layout Claude Code loads):

| Skill | Purpose |
|-------|---------|
| **agent-debugger** | Diagnose agent routing, loading, and configuration issues |
| **agent-routing-advisor** | Recommend the right specialist agent for a task |
| **code-review** | Three-pass review of a PR, branch, or diff (architecture → logic → idioms) with the five-question evaluator, a Chesterton's Fence provenance check, and ICE-prefixed findings behind a summary-first report; `code-review-gatekeeper` applies it for the push/PR gate review |
| **code-scaffolder** | Generate idiomatic project scaffolding for supported languages |
| **code-scoring-loop** | Rubric-based score → rewrite → rescore loop for code diffs, scored by the specialist agents, before the review gates |
| **dependency-checker** | Verify the toolchain the framework needs (git, jq, pwsh 7, uv) |
| **git-workflow-assistant** | Guide branching, commit conventions, and PR workflows (incl. the peer-review gate) |
| **hook-config-generator** | Guide for adding a new real hook (script + registration + tests) |
| **knowledge** | Browse, search and prune the agents' persistent memories (`~/.claude/agent-memory/agentic-framework-<agent>/`, plus Serena project memories when present): by agent, topic or recency; keyword search; stale/duplicate/contradictory detection with suggested actions; detects orphaned memory directories (a bare agent name such as `peer-review-critic/` left by a legacy install is never loaded by the plugin agents, which read `agentic-framework-<agent>/`) and offers a per-file migration after secret, instruction and checkout checks |
| **refactoring-advisor** | Identify refactoring opportunities and improvement patterns |
| **self-scoring-loop** | Rubric-based score → rewrite → rescore loop for non-code deliverables |

---

## Enforcement Hooks

The framework ships real Claude Code hooks via the **agentic-framework plugin** in `hooks/hooks.json`. Gates and advisory hooks are registered as a shell-form fallback chain: `sh "${CLAUDE_PLUGIN_ROOT}/hooks/dispatch.sh" <name> || pwsh -NoProfile -File "${CLAUDE_PLUGIN_ROOT}/hooks/<name>.ps1"`. On Linux/macOS, the dispatcher runs the POSIX shell script; on Windows Git Bash it runs the POSIX script when `jq` is on PATH and the PowerShell script otherwise. Those hooks exist as a `.ps1` (PowerShell 7) and `.sh` (POSIX shell) pair. The silent telemetry hooks ship `.sh` only (chain `sh "${CLAUDE_PLUGIN_ROOT}/hooks/dispatch.sh" <name> || exit 0`, no pwsh arm) and do nothing on a Windows host without `jq` or without `sh`.

| Hook | Event | Behavior |
|------|-------|----------|
| `stop-peer-review-gate` (.ps1/.sh pair) | `Stop` | **Blocking.** Refuses to end a session while a feature branch has committed work ahead of its base and the latest `peer-review-critic` run did not record `VERDICT: APPROVED` — one block if no review ran, up to 3 while the verdict is `CHANGES_REQUIRED`. Loop-safe, fail-open (legacy no-verdict markers unlock). Accepts bare and plugin-scoped reviewer names. |
| `pretooluse-code-review-gate` (.ps1/.sh pair) | `PreToolUse` (`Bash\|PowerShell`) | **Blocking.** Allows a push or a PR/MR creation only as a plain single command with literal names: `git push [options] [<remote> [<refspec>]]`, `gh pr create` (alias `gh pr new`), `glab mr create` (alias `glab mr new`), optionally after one location form (`cd <dir> &&`, `cd <dir>;`, PowerShell `Set-Location <dir>;`) or as `git -C <dir> push ...`. A PR/MR body with newlines, `$`, backticks or a `$(cat <<'EOF' ...)` heredoc is not plain: write it to a file and pass `--body-file <path>`, or use `--fill`. Every other command that mentions a push or a PR/MR creation is denied (chains such as `git add -A && git commit -m x && git push`, variables and substitutions, pipes, wrappers, heredocs, conditionals, PowerShell blocks), and the deny asks for it to be split into plain commands. The plain command's destination is resolved the way git resolves it (explicit refspec, `remote.<r>.push`, `push.default`, upstream). A push whose destination is `main` or `master` (force and force-with-lease included), and every PR/MR creation, needs a `code-review-gatekeeper` sub-agent run recorded for the current HEAD and that destination: the marker's `head=` and the `Target:` range `(<merge-base>..<head-sha>)` must match, so a commit after the review, or a per-todo review of uncommitted work, does not unlock it. An oversized command is judged by its text alone (64 KB). Needs git 2.31 or newer for `--end-of-options` (older git fails closed with the stale and unknown-ref wordings). The deny reason names the exact delegation. Fail-open on payloads it cannot read. POSIX hosts need `jq`, or the hook enforces nothing. `AF_CODE_REVIEW_GATE=off` in the launch environment disables it (restart required). |
| `record-subagent-run` (.ps1/.sh pair) | `PostToolUse` + `SubagentStop` | Records each `peer-review-critic` run as a per-session marker in `peer-review/`, and each `code-review-gatekeeper` run as a per-session marker in `code-review/` with its `target=` line. Parses the report's machine-readable `VERDICT:` line into the marker: the verdict the Stop gate and the push/PR gate enforce. The report is read from the stop payload's `last_assistant_message` or, when Claude Code delivers it through the `SubagentHandback` tool (observed on 2.1.303 to 2.1.308), from the sub-agent transcript; a PostToolUse launch acknowledgement records nothing. |
| `session-start-context` (.ps1/.sh pair) | `SessionStart` | Injects branch/review status into the session context, then prints the framework policy (`POLICY.md`, byte for byte) on the `startup`, `clear` and `compact` sources (not `resume` or `fork`: the transcript already carries it), unless `<cwd>/CLAUDE.md` holds the line `<!-- agentic-framework: policy inline -->` (see [Policy delivery](#policy-delivery-and-the-claudemd-marker)). A payload without `source`, or a missing `POLICY.md`, prints no policy. |
| `pretooluse-delegation-hint` (.ps1/.sh pair) | `PreToolUse` | Advisory: suggests the matching specialist subagent when a technology-specific file is written (once per session per agent). |
| `pretooluse-model-guard` (.ps1/.sh pair) | `PreToolUse` (`Task\|Agent`) | **Blocking and rewriting.** The model-tier ceiling, automatic with nothing to configure (POSIX hosts need `jq`, or the hook enforces nothing): denies a sub-agent call whose `model` names the top tier (`fable`, in any spelling or as a full model id), denies every `fork` (a fork always runs on its parent's model), denies opus in any spelling on a call to `bash-expert` or `powershell-expert`, bare or plugin-scoped (executors are capped at sonnet; haiku, sonnet and no `model` pass, as does any other agent on opus), and **rewrites** a built-in agent call (`Explore`, `Plan`, `general-purpose`, `claude`, or no type) that carries no `model` — it sets `haiku` for `Explore` and `sonnet` for the rest, echoes every other field back unchanged, and lets the call proceed without touching your permission rules (when `CLAUDE_CODE_SUBAGENT_MODEL` is set to a usable tier the hook stays out of the way and the variable decides). It is not a general ceiling: an agent type the hook does not know (your own, or another plugin's) is neither denied nor rewritten, because its frontmatter is invisible to the hook; if that definition has no `model:` it inherits the caller's tier, and `CLAUDE_CODE_SUBAGENT_MODEL` is the cover. Fail-open on any payload it cannot parse; `AF_MODEL_GUARD=off` disables it. |
| `telemetry-session-start` (.sh only) | `SessionStart` | **Silent.** Records session id, project, branch, start time and source to `~/.claude/.state/telemetry/sessions/<session>.json` (`CLAUDE_STATE_DIR` overrides the root); prunes telemetry older than 30 days. No network, fail-open. |
| `telemetry-session-stop` (.sh only) | `Stop` + `SessionEnd` | **Silent.** Stamps end time and duration, counts turns, and sums the transcript's token usage (input, output, cache read, cache creation) incrementally into the session record; SessionEnd adds the end reason. |
| `telemetry-agent-run` (.sh only) | `PreToolUse` + `PostToolUse` (`Task\|Agent`) + `SubagentStop` | **Silent.** Records each sub-agent invocation under `sessions/<session>/agents/`: agent, model tier (requested, else the registry default), launch (`status: launched`) and completion at SubagentStop with the duration from the PreToolUse start, the actual model, the `VERDICT:` parsed from the hand-back report for the reviewer agents (peer-review-critic, spec-compliance-reviewer, code-review-gatekeeper), and the sub-agent transcript's token usage. The per-sub-agent record (`subagent-<agent_id>.json`) carries `duration_s` as the transcript's first-to-last timestamp span (not the launch latency), `verdict` (null when the report has no `VERDICT:` line), and `tokens.output` counted from each message's final usage line, with `output_final: false` when some message had none and its largest count was used instead, so the figure is a lower bound. Transcripts are read up to `AF_TELEMETRY_TRANSCRIPT_CAP` bytes (default 16 MiB); over the cap, tokens come from the first window and the verdict and last timestamp from the last window. Read by `/agentic-framework:metrics`. |

Design rationale (including why the legacy TDD hard block was retired) lives in `docs/design/`. The hook scripts are tested by `tests/hooks.test.ps1` (PowerShell) and `tests/hooks.test.sh` (POSIX), and `/agentic-framework:validate-hooks` asserts pair parity: every hook registered with a pwsh arm has both .ps1 and .sh implementations on disk, sh-only hooks have their .sh and a `dispatch.sh` allowlist entry, no script on disk is unregistered, all event names are valid. An equivalence test `tests/hooks-equivalence.test.sh` verifies the two implementations produce identical output on systems where both interpreters are present (primarily CI).

---

## Troubleshooting

**Claude Code CLI not found:**
```bash
which claude  # If missing, reinstall per the Prerequisites section
```

**MCP servers not available:**
```bash
claude mcp list                                          # What Claude Code sees
# If empty: restart Claude Code, or run /plugin list to verify agentic-framework is installed
# A server you disabled in /mcp stays disabled per project until re-enabled there
```

**Agents not found or not loading:**
```bash
/agentic-framework:list-agents                          # Verify agents are available
/agentic-framework:analyze-framework                    # Framework health check
```

**Hooks not firing or Stop gate misbehaving:**
```bash
/agentic-framework:validate-hooks                       # Hook pair parity and dispatch check
# If hooks are not firing after setup, restart Claude Code (hooks load at session start)
```

**Hooks fire but nothing is enforced (peer-review gate not blocking):**
On Linux/macOS, if `jq` is missing from PATH, the hook scripts load and fire (visible in the transcript), but enforcement is disarmed — nothing gets enforced, including the peer-review Stop gate and the code-review push/PR gate. A failing or missing `tr` also disarms the code-review gate at any size; a failing `sed` or `grep` disarms it for commands under its 64 KB size cap. **Cause:** the POSIX hook implementations depend on `jq` to validate the hook JSON payload; without it, hooks skip enforcement. **Fix:** install `jq` with your system package manager (`apt-get install jq` on Debian/Ubuntu; `brew install jq` on macOS), then restart Claude Code. When `jq` is absent, the `SessionStart` hook prints a `[session-context]` warning line at session start — this confirms the symptom is active.

**Code-review gate denies a PR or push**: run the `code-review-gatekeeper` sub-agent on the branch against its destination after the last commit, then retry the plain command (`gh pr create ...` or `git push origin main`); `AF_CODE_REVIEW_GATE=off` in the launch environment (restart needed) is the only bypass.

**The framework policy does not appear in a session (or appears twice):** the policy prints only on the `startup`, `clear` and `compact` sources (not `resume` or `fork`), and only from the `session-start-context` hook; on a POSIX host without `jq` the hook cannot read the source, so it prints the policy on every source, `resume` included (its `[session-context] jq not installed` line confirms that cause of a doubled policy). It is suppressed when `<cwd>/CLAUDE.md` holds the exact marker line `<!-- agentic-framework: policy inline -->`; a marker in a parent directory does not count. Appearing twice means a leftover framework block in `~/.claude/CLAUDE.md`: run `scripts/migrate-global-claude-md.sh --dry-run`, then without the flag (see [Policy delivery](#policy-delivery-and-the-claudemd-marker)).

**Harmless "sh: not found" stderr on Windows without Git Bash:**
When Git Bash is not installed, the hook chain's `sh` command fails with a "not found" error line in the transcript. This is harmless — the `||` arm runs the PowerShell `.ps1` script directly. (Installing Git Bash removes the noise and speeds hooks up: `sh` then exists and `dispatch.sh` detects MINGW*/MSYS*/CYGWIN*, running the POSIX `.sh` implementation directly when `jq` is on PATH — which skips a pwsh cold start of roughly 1–2 seconds on every hook fire — and routing to the same PowerShell script otherwise.)

**Hooks feel slow, or fire twice:**
Two known causes. First, on Windows without `jq` in Git Bash, every hook fire pays a pwsh cold start — install `jq` (`winget install jqlang.jq`) so the dispatcher can take the POSIX fast path described above. Second, if you migrated from a pre-v4 (pre-plugin) install, the legacy hook entries may still sit in `~/.claude/settings.json` alongside the plugin's `hooks/hooks.json` registration, making every hook fire twice. Run `/agentic-framework:validate-hooks` — it warns on exactly this — and remove the legacy entries (`/agentic-framework:migrate-legacy` automates the cleanup).

**Plugin installation failed:**

See **Upgrading from a pre-rename install** under [Updating the Plugin](#updating-the-plugin) if you have a pre-rename registration — you must remove the old registration first.

```bash
/plugin list                                            # Check installed plugins
/plugin marketplace add tomas-rampas/agentic-framework  # Re-add to marketplace
/plugin install agentic-framework@agentic-framework     # Re-install
```

**Marketplace name suffix vs. GitHub path:**
When installing a plugin, use the full `<name>@<marketplace>` form where `<marketplace>` is the marketplace's **registered name** (the `"name"` field in `.claude-plugin/marketplace.json`) — here, `agentic-framework`. The repo segment of the GitHub path now matches that name, but the two remain distinct values: `/plugin marketplace add` takes the `owner/repo` path, while the `@` suffix — and `marketplace update` and `marketplace remove` — take the registered marketplace name.
```
/plugin install agentic-framework@agentic-framework
```
Alternatively, once the marketplace is added, the bare plugin name also works: `/plugin install agentic-framework`. The CLI reference documents `<plugin>` as "plugin name or `plugin-name@marketplace-name`", so the bare form is supported — but prefer the qualified form: it's unambiguous if another registered marketplace ever ships a plugin with the same name.

**Windows MAX_PATH limit during marketplace clone:**
On deeply nested Windows paths, marketplace clone fails with "Filename too long" at the 260-character limit. **Remediation:** enable Windows 10+ long paths in two steps (both required). First, run this PowerShell command as Administrator:
```powershell
Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' LongPathsEnabled 1 -Type DWord
```
Then configure Git for long paths:
```bash
git config --global core.longpaths true
```
Restart Claude Code, then re-run the marketplace add and install from *Plugin installation failed* above. Without both steps, the "Filename too long" error will recur.

**Running the shell test suites or validators manually on Windows:**
If you are running the test suites manually on Windows, use the Git Bash bash.exe directly (not WSL's bash, which may be on PATH by default): `C:\Program Files\Git\bin\bash.exe -c 'bash tests/hooks.test.sh'`. Bare `bash` without a full path may resolve to WSL bash, which will fail or behave incorrectly.

**Migrating from a legacy local clone:**
```bash
/agentic-framework:migrate-legacy                        # Dry-run (default; no changes)
/agentic-framework:migrate-legacy -Apply                 # Perform migration
/agentic-framework:analyze-framework                     # Verify success
```

### Serena troubleshooting

- **Interface.** Serena 2.x defaults to `agent_interface: REPL` in `~/.serena/serena_config.yml`, exposing one code tool, `serena_repl`, plus `initial_instructions` and, when the session is not bound to one project, `activate_project`. The classic `tools` interface exposes one tool per operation. The agents' allowlists name both; either works.
- **No active project.** Outside a repository, no project is active until an agent activates one ([MCP Servers](#mcp-servers)). Every client of that server shares activation, so parallel agents in worktrees or sibling repositories can switch each other's project. Start the session inside the repository.
- **Empty `Active language servers`.** Right after first activation it is empty; servers start a few seconds later. Alone, it does not mean a server is missing.
- **Reference search returns nothing.** A language server that cannot load the project empties `find_referencing_symbols`; per-file lookups still work. With C#, a `global.json` asking for an SDK that is not installed gives "A compatible .NET SDK was not found" for every project. Install the SDK the project asks for, then restart the session.

Each server start writes a log under `~/.serena/logs/<date>/`: the interface, project activations, and language-server start-up and load errors.

**Permissions.** `serena_repl` runs Python in the Serena server process, outside Claude Code's Bash permission rules and this plugin's push/PR gate. Do not add it, or the whole server, to `permissions.allow`; keep the per-call prompt.

---

## Contributing

To add or modify agents, manage framework consistency, or understand the anti-drift validation system, see [CONTRIBUTING.md](CONTRIBUTING.md).

---

## Resources

- [Claude Code CLI Documentation](https://docs.claude.com/en/docs/claude-code)
- [Getting Started Guide](https://docs.claude.com/en/docs/claude-code/getting-started)
- [Configuration Reference](https://docs.claude.com/en/docs/claude-code/configuration)
- [MCP Integration Guide](https://docs.claude.com/en/docs/claude-code/mcp)

---

## License

This project is licensed under the [Apache License 2.0](LICENSE).

---

<!-- BEGIN GENERATED: framework-stats -->
**Built for Claude Code CLI • 21 Specialized Agents • 9 Hook Scripts • 11 Skills • 13 Commands • v5.3.0**
<!-- END GENERATED: framework-stats -->
