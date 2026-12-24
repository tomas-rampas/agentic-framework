#!/usr/bin/env bash
# plugin-manifests.test.sh - Test harness for plugin manifest validation
# (core plugin manifest, marketplace, hooks.json, bundled root .mcp.json).
#
# ISOLATION CONTRACT (same as consistency.test.sh):
#   Each test case operates on its own throwaway copy of the repo, extracted
#   from an archive built ONCE per run from git ls-files (NUL-delimited)
#   piped through tar (avoiding .git) — the git+tar-create cost is paid once,
#   extraction once per case. The real working tree is NEVER mutated.
#
# Usage:
#   bash tests/plugin-manifests.test.sh
#   echo "exit=$?"      # 0 = all cases passed, 1 = at least one failed
#
# Requirements: bash, jq, git, tar, mktemp, grep, basename, printf, sort, comm, tr.

set -uo pipefail
# NOTE: -e is intentionally NOT set — we run every case and aggregate results;
# a single failing assertion must not abort the whole suite.

# --- locate the repo under test --------------------------------------------
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_REPO="$(cd "$TEST_DIR/.." && pwd)"

# --- pin the bash interpreter (portability + Windows safety) ----------------
BASH_BIN="${BASH:-bash}"
if [[ -x "$BASH_BIN" ]]; then
  PATH="$(dirname "$BASH_BIN"):$PATH"
  export PATH
fi

# --- output helpers ---------------------------------------------------------
if [[ -t 1 ]]; then
  C_RED=$'\033[0;31m'; C_GRN=$'\033[0;32m'
  C_CYN=$'\033[0;36m'; C_NC=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_CYN=""; C_NC=""
fi

TESTS_RUN=0
TESTS_PASS=0
TESTS_FAIL=0

# --- shared predicate: a launcher arg that carries a version specifier -----
# Used by Assertion 14a and its RED-20 fixture. Deliberately checks .args
# only, not .command (commands are bare uvx today). Catches PEP 440 /
# npm range operators (==, ~=, !=, <, >) and any "@<something>" that follows
# a name character: npm dist-tags (@next, @latest), semver (@3.2.5, @v1.7.0)
# and git refs (@<sha>, @<tag>, with or without a #fragment). A scoped npm
# name (@upstash/context7-mcp) starts with "@" and has no preceding
# character, so it does not match.
readonly MANIFEST_VERSION_SPECIFIER_FILTER='.mcpServers | to_entries[] | .key as $srv | (.value.args // [])[] | select(test("==|~=|!=|<|>|.@[A-Za-z0-9]")) | "\($srv): \(.)"'

# --- shared predicate: serena launcher shape (REQ-006 / EDGE-006) -----------
# Used by Assertion 14b and its RED-21/RED-22 fixtures. Prints one line per
# violation found in .mcpServers.serena.args of the given .mcp.json path;
# prints nothing when the shape is correct. A jq error is reported as a
# single violation line, the same way Assertion 14a treats one.
# The legacy pre-rename context name is built at runtime (never written as a
# contiguous literal) so that a plain search for the old name finds only the
# places that must name it: the migrator, its test and the design doc. No
# check enforces that; it is a convenience for whoever greps next.
_serena_shape_violations() {
  local mcp_json="$1"
  local legacy_ctx="ide-""assistant"
  local args
  args="$(jq -c '.mcpServers.serena.args // []' "$mcp_json" 2>&1)" || {
    printf 'jq error: %s\n' "$args"
    return
  }
  # ADJACENT pair, not two independent substrings: `jq -c` prints the array
  # without whitespace, so the flag and its value are contiguous exactly when
  # claude-code is the value OF --context. Two loose substring tests would pass
  # ["--context","ide","claude-code"].
  if [[ "$args" != *'"--context","claude-code"'* ]]; then
    printf 'missing --context claude-code: %s\n' "$args"
  fi
  if [[ "$args" != *'"--project-from-cwd"'* ]]; then
    printf 'missing --project-from-cwd: %s\n' "$args"
  fi
  if [[ "$args" == *"$legacy_ctx"* ]]; then
    printf 'carries legacy %s context: %s\n' "$legacy_ctx" "$args"
  fi
}

# --- shared predicate: context7 Authorization header is the placeholder -------
# Used by Assertion 13 and its RED-10 fixture. Returns 0 only for the literal,
# unexpanded placeholder; any baked-in value fails.
_context7_auth_is_placeholder() {
  local actual
  actual="$(jq -r '.mcpServers.context7.headers.Authorization' "$1" | tr -d '\r')"
  [[ "$actual" == 'Bearer ${CONTEXT7_API_KEY:-}' ]]
}

# --- shared predicate: no nested ${...} in a launcher (REQ-006) -------------
# Used by Assertion 14c and its RED-23 and RED-24 fixtures. Claude Code expands
# ${VAR:-default} in a project-scope .mcp.json but stops the default at the
# first "}", so "${A:-${B}}" reaches the server as a path with a stray "}" and
# the server fails to connect. The pattern finds a "${" that opens while an
# earlier "${" is still unclosed. It covers .args, .command, .url and string
# .env and .headers values, and prints one "<server>: <value>" line per hit
# (nothing when clean). .url and .headers are the fields of an HTTP entry,
# which the manifest has held since 6.0.0; that a nested default is cut short
# there the same way is assumed from the shared expansion, not probed.
readonly MANIFEST_NESTED_DEFAULT_FILTER='.mcpServers | to_entries[] | .key as $srv | ((.value.args // []) + [.value.command // empty] + [.value.url // empty] + ((.value.env // {}) | map(.)) + ((.value.headers // {}) | map(.))) | .[] | select(type == "string" and test("\\$\\{[^}]*\\$\\{")) | "\($srv): \(.)"'

# Track every temp dir we create so the global trap can sweep them even if a
# case dies unexpectedly. The real tree never appears in here.
# Use a tracking file since array mutations inside subshells don't propagate to parent.
__TMP_DIRS_FILE="$(mktemp "${TMPDIR:-/tmp}/plugin-manifests-test-dirs.XXXXXX")" || {
  printf 'FATAL: mktemp for tracking file failed\n' >&2
  exit 2
}

cleanup_all() {
  local d
  [[ -f "$__TMP_DIRS_FILE" ]] || return 0
  while IFS= read -r d; do
    # -e, not -d: the tracking file holds copy DIRECTORIES and the cached
    # source ARCHIVE (a regular file) — both must be swept.
    [[ -n "${d:-}" && -e "$d" ]] && rm -rf "$d"
  done < "$__TMP_DIRS_FILE"
  rm -f "$__TMP_DIRS_FILE"
}
# Handle EXIT normally; INT/TERM must terminate immediately, not resume.
trap cleanup_all EXIT
trap 'cleanup_all; exit 130' INT
trap 'cleanup_all; exit 143' TERM

# --- source archive cache ---------------------------------------------------
# Created ONCE per run; every make_copy extracts from it. Input is identical
# to the previous per-case pipeline (git ls-files -z | tar -c --null -T -),
# so the copies are byte-identical to before — the git+tar-create side of the
# pipe just runs once instead of per case. The archive captures CURRENT
# WORKING TREE content at suite start; nothing mutates the source tree during
# a run (isolation contract), so the cache cannot go stale mid-run.
__SRC_TAR="$(mktemp "${TMPDIR:-/tmp}/plugin-manifests-test-src.XXXXXX")" || {
  printf 'FATAL: mktemp for source archive failed\n' >&2
  exit 2
}
printf '%s\n' "$__SRC_TAR" >> "$__TMP_DIRS_FILE"
( cd "$SRC_REPO" && git ls-files -z | tar -c --null -T - -f - ) > "$__SRC_TAR" || {
  printf 'FATAL: source archive creation failed (git ls-files or tar error)\n' >&2
  exit 2
}

# --- copy helper -------------------------------------------------------
# make_copy -> prints the path to a fresh, isolated, non-git copy of the repo.
# The caller mutates and runs scripts against the returned path.
#
# Source: the cached archive built once at suite start from git ls-files | tar
# (critical for performance on Windows where process creation is slow — the
# git+tar-create side runs once per run, extraction once per case).
#   * Lists only tracked files from the working tree's index, not committed content.
#   * Immune to untracked junk (stray directories, backup files, etc).
#   * Avoids copying .git — the copy is a detached, NON-git tree.
#   * Preserves file permissions including executable bit on *.sh scripts.
#   * Handles paths with spaces safely (NUL-delimited input to tar).
#
# The copy will contain CURRENT WORKING TREE content (uncommitted changes) as
# captured at suite start, not committed content—this is correct, as the test
# must exercise the actual files.
#
# NOTE: Requires `set -uo pipefail` so that archive-creation failures cause exit 2.
make_copy() {
  local dst
  dst="$(mktemp -d "${TMPDIR:-/tmp}/plugin-manifests-test.XXXXXX")" || {
    printf 'FATAL: mktemp failed\n' >&2
    exit 2
  }
  # Record dir in tracking file so cleanup_all (outside subshell) can sweep it.
  printf '%s\n' "$dst" >> "$__TMP_DIRS_FILE"

  # Extract the cached source archive (created once at suite start, above).
  # tar preserves parent directories, file permissions, and executable bits.
  ( cd "$dst" && tar -xf "$__SRC_TAR" ) || {
    printf 'FATAL: extraction from cached source archive failed\n' >&2
    exit 2
  }

  printf '%s\n' "$dst"
}

# --- assertion helpers -------------------------------------------------------
_pass() { TESTS_RUN=$((TESTS_RUN + 1)); TESTS_PASS=$((TESTS_PASS + 1)); printf '  %sPASS%s  %s\n' "$C_GRN" "$C_NC" "$1"; }
_fail() {
  TESTS_RUN=$((TESTS_RUN + 1)); TESTS_FAIL=$((TESTS_FAIL + 1))
  printf '  %sFAIL%s  %s\n' "$C_RED" "$C_NC" "$1"
  [[ -n "${2:-}" ]] && printf '        %s\n' "$2"
}

assert_zero() {
  local rc="$1" label="$2"
  if [[ "$rc" -eq 0 ]]; then _pass "$label"
  else _fail "$label" "expected exit 0, got $rc"; fi
}

assert_nonzero() {
  local rc="$1" label="$2"
  if [[ "$rc" -ne 0 ]]; then _pass "$label"
  else _fail "$label" "expected non-zero exit, got 0"; fi
}

assert_file_exists() {
  local path="$1" label="$2"
  if [[ -f "$path" ]]; then _pass "$label"
  else _fail "$label" "file does not exist: $path"; fi
}

# -e, not -f: callers assert the absence of directories (e.g. the retired
# mcp-plugin/ sub-plugin) as well as of files, and a leftover directory must
# not read as "absent" just because it is not a regular file.
assert_file_not_exists() {
  local path="$1" label="$2"
  if [[ ! -e "$path" ]]; then _pass "$label"
  else _fail "$label" "path should not exist: $path"; fi
}

_verify_copy() {
  local copy="$1"
  if [[ -z "$copy" || ! -d "$copy" || ! -f "$copy/scripts/validate-consistency.sh" ]]; then
    printf '%sFATAL%s copy directory invalid or empty\n' "$C_RED" "$C_NC" >&2
    exit 2
  fi
}

assert_json_field_matches() {
  local file="$1" jq_filter="$2" expected="$3" label="$4"
  local actual
  if ! command -v jq >/dev/null 2>&1; then
    _fail "$label" "jq is required but not installed"
    return
  fi
  actual="$(jq -r "$jq_filter" "$file" 2>/dev/null)" || {
    _fail "$label" "jq query failed on $file"
    return
  }
  if [[ "$actual" == "$expected" ]]; then
    _pass "$label"
  else
    _fail "$label" "expected '$expected', got '$actual'"
  fi
}

_desc_is_valid() {           # <manifest> -> 0 iff .description is a non-blank string
  local f="$1" t d
  t="$(jq -r '.description | type' "$f" 2>/dev/null)" || return 1
  [[ "$t" == "string" ]] || return 1
  d="$(jq -r '.description' "$f")"; d="${d//$'\r'/}"
  [[ $d =~ [^[:space:]] ]]
}

section() { printf '\n%s%s%s\n' "$C_CYN" "$1" "$C_NC"; }

# --- validator helper -------------------------------------------------------
# run_validate <copy-root> -> runs the COPIED validator against the copy.
#   Captures combined stdout+stderr into $RUN_OUT and the exit code into $RUN_RC.
RUN_OUT=""
RUN_RC=0
run_validate() {
  local root="$1"
  RUN_OUT="$(FRAMEWORK_ROOT="$root" "$BASH_BIN" "$root/scripts/validate-consistency.sh" 2>&1)"
  RUN_RC=$?
}

# ===========================================================================
printf '%s================================================%s\n' "$C_CYN" "$C_NC"
printf '%s  Plugin Manifest Test Harness%s\n' "$C_CYN" "$C_NC"
printf '%s  source repo: %s%s\n' "$C_CYN" "$SRC_REPO" "$C_NC"
printf '%s================================================%s\n' "$C_CYN" "$C_NC"

# --- preflight --------------------------------------------------------------
if ! command -v jq >/dev/null 2>&1; then
  printf '%sFATAL%s jq is required but not installed.\n' "$C_RED" "$C_NC" >&2
  exit 2
fi

if ! command -v git >/dev/null 2>&1; then
  printf '%sFATAL%s git is required but not installed.\n' "$C_RED" "$C_NC" >&2
  exit 2
fi

if ! command -v tar >/dev/null 2>&1; then
  printf '%sFATAL%s tar is required but not installed.\n' "$C_RED" "$C_NC" >&2
  exit 2
fi

if ! git -C "$SRC_REPO" rev-parse --git-dir >/dev/null 2>&1; then
  printf '%sFATAL%s %s is not a git checkout (required for harness operation).\n' "$C_RED" "$C_NC" "$SRC_REPO" >&2
  exit 2
fi

# Verify no tracked files are deleted but not staged
deleted_unstaged="$(git -C "$SRC_REPO" ls-files --deleted 2>/dev/null || true)"
if [[ -n "$deleted_unstaged" ]]; then
  printf '%sFATAL%s tracked files are deleted but not staged. Stage or restore them:\n' "$C_RED" "$C_NC" >&2
  printf '%s\n' "$deleted_unstaged" | while IFS= read -r f; do printf '  %s\n' "$f" >&2; done
  exit 2
fi

# ===========================================================================
# GREEN PATH: Happy path with unmodified copy
# ===========================================================================
section "[GREEN] Plugin manifest validation — happy path"

copy="$(make_copy)"
_verify_copy "$copy"
FRAMEWORK_ROOT="$copy"
export FRAMEWORK_ROOT

# --- Assertion 1: Core plugin.json name is "agentic-framework" (kebab-case) ---
{
  assert_json_field_matches "$copy/.claude-plugin/plugin.json" '.name' "agentic-framework" \
    "core plugin.json .name == 'agentic-framework'"

  # Validate kebab-case regex
  name="$(jq -r '.name' "$copy/.claude-plugin/plugin.json")"
  if [[ $name =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
    _pass "core plugin.json .name is kebab-case"
  else
    _fail "core plugin.json .name is kebab-case" "name '$name' does not match ^[a-z0-9]+(-[a-z0-9]+)*$"
  fi
}

# --- Assertion 2: the optional MCP sub-plugin directory is gone (servers are
#     bundled in the core plugin now, so nothing may live under mcp-plugin/) ---
{
  assert_file_not_exists "$copy/mcp-plugin" \
    "mcp-plugin/ does not exist (MCP servers are bundled in the core plugin)"
}

# --- Assertion 3: Version sync (claude.json, core plugin.json) ---
{
  cv="$(jq -r '.version' "$copy/claude.json")"
  cv_plugin="$(jq -r '.version' "$copy/.claude-plugin/plugin.json")"

  if [[ -n "$cv" && "$cv" == "$cv_plugin" ]]; then
    _pass "version sync: claude.json ($cv) == core plugin.json"
  else
    _fail "version sync" "claude.json=$cv, core=$cv_plugin"
  fi
}

# --- Assertion 4: marketplace.json name is kebab-case ---
{
  name="$(jq -r '.name' "$copy/.claude-plugin/marketplace.json")"
  if [[ $name =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
    _pass "marketplace.json .name is kebab-case: '$name'"
  else
    _fail "marketplace.json .name is kebab-case" "name '$name' does not match pattern"
  fi
}

# --- Assertion 5: marketplace.json plugins[].source directories exist ---
{
  rc=0
  while IFS= read -r src; do
    # Remove Windows line endings (carriage returns from jq output)
    src="${src//$'\r'/}"
    [[ -z "$src" ]] && continue
    # Normalize "./" to current directory
    if [[ "$src" == "./" ]]; then
      src_path="$copy"
    else
      src_path="$copy/$src"
    fi
    if [[ -d "$src_path" ]]; then
      : # OK
    else
      _fail "marketplace.json plugin source exists" "source '$src' does not resolve to directory"
      rc=1
    fi
  done < <(jq -r '.plugins[].source' "$copy/.claude-plugin/marketplace.json")

  if [[ "$rc" -eq 0 ]]; then
    _pass "marketplace.json plugins[].source all resolve to existing directories"
  fi
}

# --- Assertion 6: marketplace.json plugin names match plugin.json names ---
{
  # The marketplace lists exactly one plugin — the core plugin — so its name
  # must equal the core plugin.json .name.
  mp_count="$(jq '.plugins | length' "$copy/.claude-plugin/marketplace.json")"
  mp_name_1="$(jq -r '.plugins[0].name' "$copy/.claude-plugin/marketplace.json")"
  pj_name_1="$(jq -r '.name' "$copy/.claude-plugin/plugin.json")"

  if [[ "$mp_count" -eq 1 && "$mp_name_1" == "$pj_name_1" ]]; then
    _pass "marketplace.json lists exactly one plugin, whose name matches plugin.json .name"
  else
    _fail "marketplace.json plugin names" "plugins=$mp_count, mp1=$mp_name_1 (expect $pj_name_1)"
  fi
}

# --- Assertion 6a: marketplace.json has a non-empty top-level description ---
{
  if _desc_is_valid "$copy/.claude-plugin/marketplace.json"; then
    _pass "marketplace.json has a non-empty top-level .description"
  else
    _fail "marketplace.json has a non-empty top-level .description" "description is not a valid non-blank string"
  fi
}

# --- Assertion 7: hooks.json hook event names are valid ---
{
  # Valid Claude Code hook events (from hookcheck.sh)
  declare -a valid_events=(
    "PreToolUse"
    "PostToolUse"
    "UserPromptSubmit"
    "Notification"
    "Stop"
    "SubagentStop"
    "SessionStart"
    "SessionEnd"
    "PreCompact"
  )

  rc=0
  while IFS= read -r event; do
    # Remove Windows line endings
    event="${event//$'\r'/}"
    [[ -z "$event" ]] && continue
    found=0
    for ve in "${valid_events[@]}"; do
      if [[ "$event" == "$ve" ]]; then
        found=1
        break
      fi
    done
    if [[ "$found" -ne 1 ]]; then
      _fail "hooks.json event names are valid" "event '$event' is not in the valid set"
      rc=1
    fi
  done < <(jq -r '.hooks | keys[]' "$copy/hooks/hooks.json")

  if [[ "$rc" -eq 0 ]]; then
    _pass "hooks.json all event names are valid Claude Code hook events"
  fi
}

# --- Assertion 8a: hooks.json scan-based .ps1 extraction works ---
# Expected count is derived from hooks/*.ps1 on disk (same nullglob pattern as
# Assertion 9's parity check), not hardcoded, so it never needs bumping when a
# hook pair is added or removed.
{
  # Test that the scan-based extraction correctly identifies .ps1 files from command strings
  ps1_list="$(jq -r '[.hooks // {} | to_entries[] | .value[]? | .hooks[]? | .command // empty] | .[] | scan("[a-zA-Z0-9._-]+[.]ps1") | sub("^.*/"; "")' "$copy/hooks/hooks.json" | sort -u)"
  ps1_count="$(printf '%s' "$ps1_list" | grep -c . || true)"

  disk_ps1_count=0
  shopt -s nullglob
  for f in "$copy/hooks"/*.ps1; do
    disk_ps1_count=$((disk_ps1_count + 1))
  done
  shopt -u nullglob

  if [[ "$ps1_count" -eq "$disk_ps1_count" ]]; then
    _pass "scan-based .ps1 extraction finds all $disk_ps1_count registered hook scripts"
  else
    _fail "scan-based .ps1 extraction" "expected $disk_ps1_count scripts (on disk), found $ps1_count"
  fi
}

# --- Assertion 8: hooks.json registered .ps1 scripts exist on disk ---
{
  rc=0
  while IFS= read -r script; do
    # Remove Windows line endings
    script="${script//$'\r'/}"
    [[ -z "$script" ]] && continue
    if [[ -f "$copy/hooks/$script" ]]; then
      : # OK
    else
      _fail "hooks.json registered .ps1 script exists" "script '$script' not found in hooks/"
      rc=1
    fi
  done < <(jq -r '[.hooks // {} | to_entries[] | .value[]? | .hooks[]? | .command // empty] | .[] | scan("[a-zA-Z0-9._-]+[.]ps1") | sub("^.*/"; "")' "$copy/hooks/hooks.json" | sort -u)

  if [[ "$rc" -eq 0 ]]; then
    _pass "hooks.json all registered .ps1 scripts exist in hooks/ directory"
  fi
}

# --- Assertion 9: All hooks/*.ps1 files are registered (parity) ---
{
  rc=0
  registered_scripts="$(jq -r '[.hooks // {} | to_entries[] | .value[]? | .hooks[]? | .command // empty] | .[] | scan("[a-zA-Z0-9._-]+[.]ps1") | sub("^.*/"; "")' "$copy/hooks/hooks.json" | tr -d '\r' | sort -u)"

  shopt -s nullglob
  for f in "$copy/hooks"/*.ps1; do
    script="$(basename "$f")"
    if printf '%s' "$registered_scripts" | grep -qxF "$script"; then
      : # OK
    else
      _fail "all hook .ps1 scripts are registered" "script '$script' is not registered in hooks.json"
      rc=1
    fi
  done
  shopt -u nullglob

  if [[ "$rc" -eq 0 ]]; then
    _pass "all hooks/*.ps1 files are registered in hooks.json (parity)"
  fi
}

# --- Assertion 9a: dispatch.sh exists and is referenced in all chains ---
{
  if [[ -f "$copy/hooks/dispatch.sh" ]]; then
    _pass "dispatch.sh exists in hooks/ directory"
  else
    _fail "dispatch.sh exists" "dispatch.sh not found in hooks/"
  fi

  # Check that dispatch.sh is referenced in all hook command chains
  dispatch_refs="$(jq '[.hooks // {} | to_entries[] | .value[]? | .hooks[]? | .command // empty] | map(select(contains("dispatch.sh"))) | length' "$copy/hooks/hooks.json")"
  total_hooks="$(jq '[.hooks // {} | to_entries[] | .value[]? | .hooks[]? | .command // empty] | length' "$copy/hooks/hooks.json")"

  if [[ "$dispatch_refs" -eq "$total_hooks" ]]; then
    _pass "dispatch.sh is referenced in all registered hook chains"
  else
    _fail "dispatch.sh referenced in all chains" "found $dispatch_refs references, expected $total_hooks"
  fi
}

# --- Assertion 9b: Hook implementation parity (.ps1 and .sh pairs) ---
{
  rc=0
  registered_ps1="$(jq -r '[.hooks // {} | to_entries[] | .value[]? | .hooks[]? | .command // empty] | .[] | scan("[a-zA-Z0-9._-]+[.]ps1") | sub("^.*/"; "") | sub("[.]ps1$"; "")' "$copy/hooks/hooks.json" | tr -d '\r' | sort -u)"
  # Extract hook names from dispatch.sh arguments and add .sh extension (names already with .sh)
  registered_sh="$(jq -r '[.hooks // {} | to_entries[] | .value[]? | .hooks[]? | .command // empty] | .[] | scan("dispatch[.]sh[\" ] +([a-zA-Z0-9._-]+)") | .[0] + ".sh"' "$copy/hooks/hooks.json" | tr -d '\r' | sort -u)"

  # Every .ps1 hook (name without extension) must have a corresponding .sh (name with extension)
  while IFS= read -r hook_name; do
    [[ -z "$hook_name" ]] && continue
    # Append .sh to the hook name to match against registered_sh
    if ! printf '%s' "$registered_sh" | grep -qxF "$hook_name.sh"; then
      _fail "hook implementation parity" ".sh implementation missing for '$hook_name.ps1'"
      rc=1
    fi
  done <<< "$registered_ps1"

  if [[ "$rc" -eq 0 ]]; then
    _pass "all hooks registered with a pwsh arm have both .ps1 and .sh implementations"
  fi
}

# --- Assertion 10: Root .mcp.json exists (the core plugin ships the servers) ---
{
  assert_file_exists "$copy/.mcp.json" "root .mcp.json exists"
  if jq empty "$copy/.mcp.json" >/dev/null 2>&1; then
    _pass "root .mcp.json is valid JSON"
  else
    _fail "root .mcp.json is valid JSON" "jq could not parse $copy/.mcp.json"
  fi
}

# --- Assertion 11: .mcp.json has exactly 3 server keys ---
{
  count="$(jq '.mcpServers | keys | length' "$copy/.mcp.json")"
  if [[ "$count" -eq 3 ]]; then
    _pass ".mcp.json has exactly 3 mcpServers keys"
  else
    _fail ".mcp.json has exactly 3 mcpServers keys" "found $count keys"
  fi
}

# --- Assertion 12: .mcp.json has the expected 3 servers ---
{
  # Extract and sort actual servers, removing carriage returns
  actual_sorted="$(jq -r '.mcpServers | keys[]' "$copy/.mcp.json" | tr -d '\r' | LC_ALL=C sort)"

  # Define expected servers
  expected_sorted="$(printf '%s\n' "code-review-graph" "context7" "serena" | LC_ALL=C sort)"

  # Do line-by-line comparison using comm (only show lines in actual but not expected or vice versa)
  diff_lines="$(comm -3 <(printf '%s' "$expected_sorted") <(printf '%s' "$actual_sorted") | grep -c . || true)"

  if [[ "$diff_lines" -eq 0 ]]; then
    _pass ".mcp.json has exactly the expected 3 servers"
  else
    _fail ".mcp.json server keys" "expected: $expected_sorted, got: $actual_sorted"
  fi
}

# --- Assertion 13: context7 carries no baked-in credential ---
# The header must be the literal placeholder (predicate shared with RED-10).
{
  if _context7_auth_is_placeholder "$copy/.mcp.json"; then
    _pass "context7 headers.Authorization is the literal placeholder 'Bearer \${CONTEXT7_API_KEY:-}'"
  else
    _fail "context7 headers.Authorization is the literal placeholder" "got '$(jq -r '.mcpServers.context7.headers.Authorization' "$copy/.mcp.json" | tr -d '\r')'"
  fi
}

# --- Assertion 13a: the whole context7 entry is the remote HTTP shape ---
# Exact comparison: also enforces the absence of command, args and env.
{
  expected_entry='{"type":"http","url":"https://mcp.context7.com/mcp","headers":{"Authorization":"Bearer ${CONTEXT7_API_KEY:-}"}}'
  actual_entry="$(jq -c '.mcpServers.context7' "$copy/.mcp.json" | tr -d '\r')"
  if [[ "$actual_entry" == "$expected_entry" ]]; then
    _pass "context7 entry is exactly the remote HTTP definition"
  else
    _fail "context7 entry is exactly the remote HTTP definition" "got '$actual_entry'"
  fi
}

# --- Assertion 14: No D:/src or D:\src strings in .mcp.json ---
{
  content="$(cat "$copy/.mcp.json")"
  rc=0
  if printf '%s' "$content" | grep -qE 'D:/src|D:\\src'; then
    _fail ".mcp.json has no hardcoded D:/src paths" "found D:/src or D:\\src in content"
    rc=1
  else
    _pass ".mcp.json has no hardcoded D:/src paths"
  fi
}

# --- Assertion 14a: no launcher carries a version specifier ---
# Predicate: MANIFEST_VERSION_SPECIFIER_FILTER (header). A jq error is exactly
# one FAIL; the verdict branch is skipped so the assertion cannot also PASS.
{
  violation=""
  jq_ok=1
  out="$(jq -r "$MANIFEST_VERSION_SPECIFIER_FILTER" "$copy/.mcp.json" 2>&1)" || {
    _fail "no launcher carries a version specifier" "jq error: $out"
    jq_ok=0
  }
  if (( jq_ok )); then
    [[ -z "$out" ]] || violation="$(printf '%s' "$out" | head -1)"
    if [[ -z "$violation" ]]; then
      _pass "no launcher carries a version specifier"
    else
      _fail "no launcher carries a version specifier" "found: $violation"
    fi
  fi
}

rm -rf "$copy"

# --- Assertion 14b: serena launcher uses the claude-code / project-from-cwd shape ---
# REQ-006: serena must activate and auto-register the project at startup, not the
# legacy pre-rename context. Runs the real predicate (_serena_shape_violations)
# against the pristine copy and expects no violations, the same pattern RED-20
# uses for Assertion 14a.
{
  copy="$(make_copy)"
  _verify_copy "$copy"

  violations="$(_serena_shape_violations "$copy/.mcp.json")"
  if [[ -z "$violations" ]]; then
    _pass "serena launcher shape has no violations (--context claude-code, --project-from-cwd, no legacy context)"
  else
    _fail "serena launcher shape has no violations" "$(printf '%s' "$violations" | head -1)"
  fi

  rm -rf "$copy"
}

# --- Assertion 14c: no launcher argument nests a ${...} default ---
# Predicate: MANIFEST_NESTED_DEFAULT_FILTER (header). A jq error is exactly one
# FAIL; the verdict branch is skipped so the assertion cannot also PASS.
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  jq_ok=1
  out="$(jq -r "$MANIFEST_NESTED_DEFAULT_FILTER" "$copy/.mcp.json" 2>&1)" || {
    _fail "no launcher argument nests a \${...} default" "jq error: $out"
    jq_ok=0
  }
  if (( jq_ok )); then
    if [[ -z "$out" ]]; then
      _pass "no launcher argument nests a \${...} default"
    else
      _fail "no launcher argument nests a \${...} default" "found: $(printf '%s' "$out" | head -1)"
    fi
  fi
  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 6: Corrupt core plugin.json version
# ===========================================================================
section "[RED-6] Corrupt core plugin.json version (should fail version-sync check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  jq '.version = "9.9.9"' "$copy/.claude-plugin/plugin.json" > "$copy/.claude-plugin/plugin.json.tmp" \
    && mv "$copy/.claude-plugin/plugin.json.tmp" "$copy/.claude-plugin/plugin.json"

  cv="$(jq -r '.version' "$copy/claude.json")"
  cv_plugin="$(jq -r '.version' "$copy/.claude-plugin/plugin.json")"

  if [[ "$cv" != "$cv_plugin" ]]; then
    _pass "RED-6: version mismatch detected (corrupt core plugin.json)"
  else
    _fail "RED-6: version mismatch should be detected" "both versions equal"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 7: Add orphan hook script (not registered in hooks.json)
# ===========================================================================
section "[RED-7] Add orphan hook script (should fail parity check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  printf '#Requires -Version 7.0\nexit 0\n' > "$copy/hooks/zzz-orphan-unregistered.ps1"

  # Check if the new file is NOT registered (using scan-based extraction)
  if jq -r '[.hooks // {} | to_entries[] | .value[]? | .hooks[]? | .command // empty] | .[] | scan("[a-zA-Z0-9._-]+[.]ps1") | sub("^.*/"; "")' "$copy/hooks/hooks.json" 2>/dev/null | grep -qxF "zzz-orphan-unregistered.ps1"; then
    _fail "RED-7: orphan hook should not be registered" "but it is"
  else
    _pass "RED-7: orphan hook script is not registered (parity broken)"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 8: Remove a registered hook script from disk
# ===========================================================================
section "[RED-8] Remove a registered hook script (should fail parity check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  rm -f "$copy/hooks/stop-peer-review-gate.ps1"

  # Check if the removed file is still referenced (using scan-based extraction)
  if jq -r '[.hooks // {} | to_entries[] | .value[]? | .hooks[]? | .command // empty] | .[] | scan("[a-zA-Z0-9._-]+[.]ps1") | sub("^.*/"; "")' "$copy/hooks/hooks.json" 2>/dev/null | grep -qxF "stop-peer-review-gate.ps1"; then
    _pass "RED-8: missing script is still registered in hooks.json (parity broken)"
  else
    _fail "RED-8: missing script should still be registered" "but it's not in hooks.json"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 9: Fixture — delete root .mcp.json (the suite-level red behaviour
#                  is recorded in the spec's REQ-006 evidence, not re-run here)
# ===========================================================================
section "[RED-9] Fixture: delete root .mcp.json (Assertion 10's red path, verified externally)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  rm -f "$copy/.mcp.json"

  # This case verifies the FIXTURE only; it does not re-run Assertion 10. The
  # discriminating behaviour — this suite exiting 1 with "root .mcp.json exists"
  # failing on a tree whose root .mcp.json is gone — was verified by the
  # external red run recorded in the spec's REQ-006 evidence.
  if [[ ! -f "$copy/.mcp.json" ]]; then
    _pass "RED-9: fixture: root .mcp.json removed from copy"
  else
    _fail "RED-9: fixture: root .mcp.json removed from copy" "file still present"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 10: Bake a fake value into the context7 Authorization header
# ===========================================================================
section "[RED-10] Hardcode the context7 Authorization header (should fail placeholder guard)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  fv='Bearer ctx7sk-fixture'
  jq --arg v "$fv" '.mcpServers.context7.headers.Authorization = $v' \
    "$copy/.mcp.json" > "$copy/.mcp.json.tmp" \
    && mv "$copy/.mcp.json.tmp" "$copy/.mcp.json"

  baked="$(jq -r '.mcpServers.context7.headers.Authorization' "$copy/.mcp.json" | tr -d '\r')"
  if [[ "$baked" == "$fv" ]] && ! _context7_auth_is_placeholder "$copy/.mcp.json"; then
    _pass "RED-10: context7 hardcoded Authorization header is detected by the guard"
  else
    _fail "RED-10: context7 hardcoded Authorization header should be detected" "header: $baked"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 11: Non-kebab-case plugin name
# ===========================================================================
section "[RED-11] Plugin name with underscores (should fail kebab-case check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  bad_name=Agentic_Framework
  jq --arg name "$bad_name" '.name = $name' "$copy/.claude-plugin/plugin.json" \
    > "$copy/.claude-plugin/plugin.json.tmp" \
    && mv "$copy/.claude-plugin/plugin.json.tmp" "$copy/.claude-plugin/plugin.json"

  name="$(jq -r '.name' "$copy/.claude-plugin/plugin.json" | tr -d '\r')"
  if [[ $name =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
    _fail "RED-11: kebab-case validation should reject underscores" "but '$name' passed"
  else
    _pass "RED-11: non-kebab-case name '$name' correctly fails validation"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 12: Invalid hooks.json event name
# ===========================================================================
section "[RED-12] Invalid hooks.json event name (should fail event-validity check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  bad_event=OnStop
  jq --arg event "$bad_event" '.hooks[$event] = [{"hooks": []}]' "$copy/hooks/hooks.json" \
    > "$copy/hooks/hooks.json.tmp" \
    && mv "$copy/hooks/hooks.json.tmp" "$copy/hooks/hooks.json"

  # Check if the invalid event is now in the hooks
  if jq -r '.hooks | keys[]' "$copy/hooks/hooks.json" | tr -d '\r' | grep -qxF "$bad_event"; then
    _pass "RED-12: invalid event '$bad_event' added (event-validity check should fail)"
  else
    _fail "RED-12: invalid event should have been added" "but it's not in hooks.json"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 13: Nonexistent marketplace source
# ===========================================================================
section "[RED-13] Marketplace plugin source does not exist (should fail source-exists check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  nonexistent_path=./does-not-exist
  jq --arg path "$nonexistent_path" '.plugins[0].source = $path' "$copy/.claude-plugin/marketplace.json" \
    > "$copy/.claude-plugin/marketplace.json.tmp" \
    && mv "$copy/.claude-plugin/marketplace.json.tmp" "$copy/.claude-plugin/marketplace.json"

  source="$(jq -r '.plugins[0].source' "$copy/.claude-plugin/marketplace.json" | tr -d '\r')"
  src_path="$copy/$source"
  if [[ -d "$src_path" ]]; then
    _fail "RED-13: nonexistent source should not exist" "but directory was found at $src_path"
  else
    _pass "RED-13: source '$source' correctly fails to resolve to directory"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 14: Remove a .sh hook implementation (missing-sh-impl)
# ===========================================================================
section "[RED-14] Remove a .sh hook implementation (should fail parity check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  rm -f "$copy/hooks/session-start-context.sh"

  # Run the validator against the mutated copy
  run_validate "$copy"

  if [[ "$RUN_RC" -ne 0 ]] && printf '%s\n' "$RUN_OUT" | grep -q "missing-sh-impl: session-start-context.sh"; then
    _pass "RED-14: validator fails with missing-sh-impl when .sh hook is deleted"
  else
    _fail "RED-14: validator should fail with missing-sh-impl" "exit=$RUN_RC, output: $(printf '%s\n' "$RUN_OUT" | grep -E 'missing-sh-impl|check' || echo '(no matches)')"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 15: Add orphan .sh hook script (not matching a registered hook)
# ===========================================================================
section "[RED-15] Add orphan .sh hook script (should fail parity check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  printf '#!/bin/sh\nset -u\nexit 0\n' > "$copy/hooks/zzz-extra-unregistered.sh"

  # Run the validator against the mutated copy
  run_validate "$copy"

  if [[ "$RUN_RC" -ne 0 ]] && printf '%s\n' "$RUN_OUT" | grep -q "orphan-sh-script: zzz-extra-unregistered.sh"; then
    _pass "RED-15: validator fails with orphan-sh-script when unregistered .sh is added"
  else
    _fail "RED-15: validator should fail with orphan-sh-script" "exit=$RUN_RC, output: $(printf '%s\n' "$RUN_OUT" | grep -E 'orphan-sh-script|check' || echo '(no matches)')"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 16: Remove dispatch.sh (should fail dispatch presence check)
# ===========================================================================
section "[RED-16] Remove dispatch.sh (should fail dispatch presence check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  rm -f "$copy/hooks/dispatch.sh"

  # Run the validator against the mutated copy
  run_validate "$copy"

  if [[ "$RUN_RC" -ne 0 ]] && printf '%s\n' "$RUN_OUT" | grep -q "missing-dispatch-sh: dispatch.sh"; then
    _pass "RED-16: validator fails with missing-dispatch-sh when dispatch.sh is deleted"
  else
    _fail "RED-16: validator should fail with missing-dispatch-sh" "exit=$RUN_RC, output: $(printf '%s\n' "$RUN_OUT" | grep -E 'missing-dispatch-sh|check' || echo '(no matches)')"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 17: Empty marketplace description (should fail Assertion 6a)
# ===========================================================================
section "[RED-17] Empty marketplace description (should fail non-empty check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  jq '.description = ""' "$copy/.claude-plugin/marketplace.json" \
    > "$copy/.claude-plugin/marketplace.json.tmp" \
    && mv "$copy/.claude-plugin/marketplace.json.tmp" "$copy/.claude-plugin/marketplace.json"

  # Verify the helper catches empty description
  if _desc_is_valid "$copy/.claude-plugin/marketplace.json"; then
    _fail "RED-17: empty description should fail" "but helper returned success"
  else
    _pass "RED-17: empty description correctly fails the non-empty check"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 18: Non-string marketplace description (should fail type check)
# ===========================================================================
section "[RED-18] Non-string marketplace description (should fail type check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  jq '.description = 42' "$copy/.claude-plugin/marketplace.json" \
    > "$copy/.claude-plugin/marketplace.json.tmp" \
    && mv "$copy/.claude-plugin/marketplace.json.tmp" "$copy/.claude-plugin/marketplace.json"

  # Verify the helper catches non-string description
  if _desc_is_valid "$copy/.claude-plugin/marketplace.json"; then
    _fail "RED-18: numeric description should fail" "but helper returned success"
  else
    _pass "RED-18: numeric description correctly fails the type check"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 19: Fixture — recreate mcp-plugin/.mcp.json (the suite-level red
#                   behaviour is recorded in the spec's REQ-006 evidence)
# ===========================================================================
section "[RED-19] Fixture: recreate mcp-plugin/.mcp.json (Assertion 2's red path, verified externally)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  mkdir -p "$copy/mcp-plugin"
  printf '{"mcpServers":{}}\n' > "$copy/mcp-plugin/.mcp.json"

  # This case verifies the FIXTURE only; it does not re-run Assertion 2. The
  # discriminating behaviour — this suite exiting 1 with "mcp-plugin/ does not
  # exist" failing on a tree where the sub-plugin was recreated — was verified
  # by the external red run recorded in the spec's REQ-006 evidence.
  if [[ -e "$copy/mcp-plugin/.mcp.json" ]]; then
    _pass "RED-19: fixture: mcp-plugin/.mcp.json recreated in copy"
  else
    _fail "RED-19: fixture: mcp-plugin/.mcp.json recreated in copy" "file not created"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 20: Pin code-review-graph to a version specifier (Assertion 14a's
#                   red path, filter output measured 2026-12-24)
# ===========================================================================
section "[RED-20] Fixture: pin code-review-graph to a version specifier (should fail version-specifier check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  tmp_json="$(mktemp)"
  jq '.mcpServers["code-review-graph"].args = ["code-review-graph==1.0.0","serve"]' "$copy/.mcp.json" > "$tmp_json" && mv "$tmp_json" "$copy/.mcp.json"

  # Measured 2026-12-24 on a scratch copy of .mcp.json with these args: the
  # filter printed "code-review-graph: code-review-graph==1.0.0".
  violation=""
  jq_ok=1
  out="$(jq -r "$MANIFEST_VERSION_SPECIFIER_FILTER" "$copy/.mcp.json" 2>&1)" || {
    _fail "RED-20: fixture: code-review-graph args now carry a version specifier" "jq error: $out"
    jq_ok=0
  }
  if (( jq_ok )); then
    [[ -z "$out" ]] || violation="$(printf '%s' "$out" | head -1)"
    if [[ -n "$violation" ]]; then
      _pass "RED-20: fixture: code-review-graph args now carry a version specifier"
    else
      _fail "RED-20: fixture: code-review-graph args now carry a version specifier" "no version specifier found"
    fi
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 21: Re-pin serena to the legacy pre-rename context (should
#                   fail Assertion 14b's real predicate, not a restatement of
#                   the fixture). The legacy name is built at runtime, not
#                   written literally, so this file does not itself trip the
#                   repo-wide grep for it.
# ===========================================================================
section "[RED-21] Fixture: re-pin serena to legacy context (should fail serena-shape check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  legacy_ctx="ide-""assistant"
  tmp_json="$(mktemp)"
  jq --arg ctx "$legacy_ctx" '.mcpServers.serena.args = ["--from","git+https://github.com/oraios/serena","serena","start-mcp-server","--context",$ctx]' "$copy/.mcp.json" > "$tmp_json" && mv "$tmp_json" "$copy/.mcp.json"

  violations="$(_serena_shape_violations "$copy/.mcp.json")"
  # Match the stable "carries legacy" marker, not a bare substring search for
  # $legacy_ctx: the unrelated --context/claude-code violation line also dumps
  # the full args array (which itself contains the legacy string), so a bare
  # substring check here would pass even with the legacy-context check
  # disabled — this specific marker is what proves that check actually ran.
  if [[ "$violations" == *'carries legacy'* ]]; then
    _pass "RED-21: fixture: serena legacy context correctly fails the serena-shape check"
  else
    _fail "RED-21: fixture: serena legacy context should fail the serena-shape check" "violations: $violations"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 22: Remove --project-from-cwd from serena's args (should fail
#                   Assertion 14b's real predicate on the missing-flag check)
# ===========================================================================
section "[RED-22] Fixture: drop --project-from-cwd from serena args (should fail serena-shape check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  tmp_json="$(mktemp)"
  jq '.mcpServers.serena.args = ["--from","git+https://github.com/oraios/serena","serena","start-mcp-server","--context","claude-code"]' "$copy/.mcp.json" > "$tmp_json" && mv "$tmp_json" "$copy/.mcp.json"

  violations="$(_serena_shape_violations "$copy/.mcp.json")"
  if [[ "$violations" == *'missing --project-from-cwd:'* ]]; then
    _pass "RED-22: fixture: missing --project-from-cwd correctly fails the serena-shape check"
  else
    _fail "RED-22: fixture: missing --project-from-cwd should fail the serena-shape check" "violations: $violations"
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 23: Add an argument with a nested default to a launcher
#                   (should be reported by Assertion 14c's real filter)
# The fixture used the filesystem entry until 6.0.0 removed that server; it
# now appends the argument to code-review-graph, which still ships.
# ===========================================================================
section "[RED-23] Fixture: nest \${...} inside a code-review-graph argument (should fail nested-default check)"
{
  copy="$(make_copy)"
  _verify_copy "$copy"
  tmp_json="$(mktemp)"
  jq '.mcpServers["code-review-graph"].args += ["${AF_FIXTURE_ROOT:-${CLAUDE_PROJECT_DIR}}"]' "$copy/.mcp.json" > "$tmp_json" && mv "$tmp_json" "$copy/.mcp.json"

  jq_ok=1
  out="$(jq -r "$MANIFEST_NESTED_DEFAULT_FILTER" "$copy/.mcp.json" 2>&1)" || {
    _fail "RED-23: fixture: nested default in a launcher argument should fail the nested-default check" "jq error: $out"
    jq_ok=0
  }
  if (( jq_ok )); then
    if [[ "$out" == 'code-review-graph: '*'${AF_FIXTURE_ROOT:-${CLAUDE_PROJECT_DIR}}'* ]]; then
      _pass "RED-23: fixture: nested default in a launcher argument correctly fails the nested-default check"
    else
      _fail "RED-23: fixture: nested default in a launcher argument should fail the nested-default check" "violations: $out"
    fi
  fi

  rm -rf "$copy"
}

# ===========================================================================
# RED PATH CASE 24: Nest a default inside the context7 header, then its url
#                   (should be reported by Assertion 14c's real filter)
# An HTTP entry has no args and no env: its placeholders sit in headers and
# url, so the filter has to read those fields too.
# ===========================================================================
section "[RED-24] Fixture: nest \${...} inside the context7 header and url (should fail nested-default check)"
{
  for field in headers url; do
    copy="$(make_copy)"
    _verify_copy "$copy"
    tmp_json="$(mktemp)"
    if [[ "$field" == headers ]]; then
      jq '.mcpServers.context7.headers.Authorization = "Bearer ${AF_FIXTURE_KEY:-${AF_FIXTURE_FALLBACK}}"' "$copy/.mcp.json" > "$tmp_json" && mv "$tmp_json" "$copy/.mcp.json"
      want='context7: Bearer ${AF_FIXTURE_KEY:-${AF_FIXTURE_FALLBACK}}'
    else
      jq '.mcpServers.context7.url = "${AF_FIXTURE_URL:-${AF_FIXTURE_FALLBACK}}"' "$copy/.mcp.json" > "$tmp_json" && mv "$tmp_json" "$copy/.mcp.json"
      want='context7: ${AF_FIXTURE_URL:-${AF_FIXTURE_FALLBACK}}'
    fi

    jq_ok=1
    out="$(jq -r "$MANIFEST_NESTED_DEFAULT_FILTER" "$copy/.mcp.json" 2>&1)" || {
      _fail "RED-24: fixture: nested default in the context7 $field should fail the nested-default check" "jq error: $out"
      jq_ok=0
    }
    if (( jq_ok )); then
      if [[ "$out" == "$want"* ]]; then
        _pass "RED-24: fixture: nested default in the context7 $field correctly fails the nested-default check"
      else
        _fail "RED-24: fixture: nested default in the context7 $field should fail the nested-default check" "violations: $out"
      fi
    fi

    rm -rf "$copy"
  done
}

# ===========================================================================
# Summary
# ===========================================================================
printf '\n%s================================================%s\n' "$C_CYN" "$C_NC"
if [[ "$TESTS_FAIL" -eq 0 ]]; then
  printf '%s  RESULT: PASS%s  (%s/%s assertions passed, 0 failed)\n' \
    "$C_GRN" "$C_NC" "$TESTS_PASS" "$TESTS_RUN"
  printf '%s================================================%s\n' "$C_CYN" "$C_NC"
  exit 0
else
  printf '%s  RESULT: FAIL%s  (%s passed, %s failed, %s total)\n' \
    "$C_RED" "$C_NC" "$TESTS_PASS" "$TESTS_FAIL" "$TESTS_RUN"
  printf '%s================================================%s\n' "$C_CYN" "$C_NC"
  exit 1
fi
