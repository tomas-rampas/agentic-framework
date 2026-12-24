#Requires -Version 7.3
# 7.3 minimum: the MCP merge depends on ConvertFrom-Json -AsHashtable returning
# a case-sensitive, ORDER-PRESERVING OrderedHashtable (7.3+). On older 7.x the
# unordered hashtable would break the round-trip verification's determinism.
<#
.SYNOPSIS
  Installs or updates the framework's runtime surface into ~/.claude.

.DESCRIPTION
  - Copies hooks/*.ps1 to ~/.claude/hooks/ (skipped when the repo IS ~/.claude),
    reporting per-script whether it was new, updated, or unchanged.
  - Creates ~/.claude/settings.json from settings.template.json, or merges the
    "hooks" block into an existing settings.json (refuses to overwrite an
    existing hooks block unless -Force is given).
  - Rewrites the "$HOME/.claude/hooks" prefix in hook commands to the resolved
    absolute path (forward slashes) so commands work regardless of which shell
    Claude Code uses to invoke hooks on this platform.
  - Merges the framework's MCP servers (.mcp.json) into the user-scope
    ~/.claude.json "mcpServers" block: missing servers are ADDED, existing
    definitions are NEVER overwritten (yours always wins, even with -Force).
    For each server: env entries containing ${...} placeholders are NOT baked
    (the server inherits from your OS environment at launch); header entries
    containing ${...} placeholders are NOT baked either (nothing is inherited,
    so an HTTP server's user-scope copy runs without that header);
    ${VAR:-default} placeholders in args are expanded from the environment at install time
    (servers with empty args after expansion are skipped with a warning; a
    session-relative default such as "." for an unset variable counts as
    empty, so such a server is skipped unless its variable is set).
    A timestamped backup is written before any change. -SkipMcp skips
    this step entirely.
  - Reports whether ~/.claude is a git clone of this framework and, if so,
    whether its checkout (commands/, agents/, skills/) is behind this repo —
    the installer does NOT sync those surfaces; `git -C ~/.claude pull` does.
  - Creates the ~/.claude/.state/peer-review/ session-state directory.

.EXAMPLE
  pwsh -NoProfile -File scripts/install.ps1
  pwsh -NoProfile -File scripts/install.ps1 -Force
  pwsh -NoProfile -File scripts/install.ps1 -ClaudeHome C:\sandbox\.claude   # isolated (tests)
#>
param(
    [switch]$Force,
    [switch]$SkipMcp,
    [string]$ClaudeHome = (Join-Path $HOME '.claude')
)

$ErrorActionPreference = 'Stop'
# Native commands (git) signal via exit codes we inspect; never let a future
# PowerShell default promote their non-zero exits to terminating errors.
$PSNativeCommandUseErrorActionPreference = $false

$repoRoot   = Split-Path -Parent $PSScriptRoot
$claudeHome = $ClaudeHome
# User-scope Claude Code config (where `claude mcp add --scope user` writes):
# the .claude.json sibling of the .claude directory.
$claudeJsonPath = Join-Path (Split-Path $claudeHome -Parent) '.claude.json'

# ── Deprecation Banner ─────────────────────────────────────────────────────────
Write-Host ''
Write-Host '╔════════════════════════════════════════════════════════════════════════╗'
Write-Host '║                      DEPRECATION NOTICE                                ║'
Write-Host '║                                                                        ║'
Write-Host '║ This installer is DEPRECATED and will be removed in the next release. ║'
Write-Host '║                                                                        ║'
Write-Host '║ The supported path is the plugin pipeline:                             ║'
Write-Host '║   /plugin marketplace add tomas-rampas/agentic-framework              ║'
Write-Host '║   /plugin install agentic-framework@agentic-framework                 ║'
Write-Host '║   (optional) /agentic-framework:setup                                 ║'
Write-Host '║   (MCP servers ship inside the plugin)                                ║'
Write-Host '║                                                                        ║'
Write-Host '║ For migration of existing installs, see the migration section in      ║'
Write-Host '║ README.md                                                              ║'
Write-Host '╚════════════════════════════════════════════════════════════════════════╝'
Write-Host ''

Write-Host "Framework repo : $repoRoot"
Write-Host "Claude home    : $claudeHome"

# ── Helpers ────────────────────────────────────────────────────────────────────

# Canonical JSON (sorted object keys, compact) so two definitions can be
# compared semantically regardless of property order.
function Get-CanonJson($node) {
    if ($null -eq $node) { return 'null' }
    if ($node -is [System.Collections.IDictionary]) {
        # Sort-Object ties case-variant keys (stable sort keeps input order), so
        # this is canonical only when both operands enumerate colliding keys in
        # the same order - true for our round-trip use; not an order-independent
        # identity for arbitrary colliding-key data.
        $parts = @($node.Keys) | Sort-Object | ForEach-Object {
            (ConvertTo-Json ([string]$_) -Compress) + ':' + (Get-CanonJson $node[$_])
        }
        return '{' + ($parts -join ',') + '}'
    }
    if ($node -is [System.Management.Automation.PSCustomObject]) {
        $parts = $node.PSObject.Properties | Sort-Object Name | ForEach-Object {
            (ConvertTo-Json $_.Name -Compress) + ':' + (Get-CanonJson $_.Value)
        }
        return '{' + ($parts -join ',') + '}'
    }
    if ($node -is [System.Collections.IEnumerable] -and $node -isnot [string]) {
        $parts = @($node) | ForEach-Object { Get-CanonJson $_ }
        return '[' + ($parts -join ',') + ']'
    }
    return (ConvertTo-Json $node -Compress -Depth 2)
}

# Expand ${VAR} / ${VAR:-default} from the current environment (the syntax the
# repo's .mcp.json uses). Nested defaults like ${VAR1:-${VAR2}} also work: it
# expands innermost-first via repeated passes until no placeholders remain (max 10 iterations).
# Applied at install time so the merged user-scope definition is self-contained.
# A session-relative default (., .., ./... or ..\...) for an unset variable means "whatever
# directory the session starts in". Baked into the user-scope ~/.claude.json it
# would follow the user into every directory and shadow the plugin's copy, so it
# is treated as unresolved: it expands to an empty string, and the caller skips the
# server when the placeholder was the whole argument.
function Expand-EnvPlaceholder([string]$s) {
    $maxIterations = 10
    for ($i = 0; $i -lt $maxIterations; $i++) {
        $result = [regex]::Replace($s, '\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^${}]*))?\}', {
            param($m)
            $v = [Environment]::GetEnvironmentVariable($m.Groups[1].Value)
            if ($null -ne $v -and $v -ne '') { return $v }
            $default = $m.Groups[2].Value
            if ($default -match '^\.\.?([\\/].*)?$') { return '' }
            $default
        })
        if ($result -eq $s) { break }  # No more replacements - done
        $s = $result
    }
    return $s
}

# Remove env and headers entries that contain ${...} placeholders (never expand
# secrets/env vars). If an env or headers dict becomes empty after removal, drop
# the entire key.
function Remove-EnvPlaceholders($node) {
    if ($node -is [System.Collections.IDictionary]) {
        $out = [ordered]@{}
        foreach ($k in $node.Keys) {
            if ($k -in 'env', 'headers' -and $node[$k] -is [System.Collections.IDictionary]) {
                $filteredEnv = [ordered]@{}
                foreach ($ek in $node[$k].Keys) {
                    $ev = [string]$node[$k][$ek]
                    if ($ev -notmatch '\$\{') {
                        $filteredEnv[$ek] = $ev
                    }
                }
                if ($filteredEnv.Count -gt 0) {
                    $out[$k] = $filteredEnv
                }
            } else {
                $out[$k] = Remove-EnvPlaceholders $node[$k]
            }
        }
        return $out
    }
    if ($node -is [System.Management.Automation.PSCustomObject]) {
        $out = [ordered]@{}
        foreach ($p in $node.PSObject.Properties) {
            if ($p.Name -in 'env', 'headers' -and $p.Value -is [System.Collections.IDictionary]) {
                $filteredEnv = [ordered]@{}
                foreach ($ek in $p.Value.Keys) {
                    $ev = [string]$p.Value[$ek]
                    if ($ev -notmatch '\$\{') {
                        $filteredEnv[$ek] = $ev
                    }
                }
                if ($filteredEnv.Count -gt 0) {
                    $out[$p.Name] = $filteredEnv
                }
            } else {
                $out[$p.Name] = Remove-EnvPlaceholders $p.Value
            }
        }
        return [pscustomobject]$out
    }
    if ($node -is [System.Collections.IEnumerable] -and $node -isnot [string]) {
        return @(@($node) | ForEach-Object { Remove-EnvPlaceholders $_ })
    }
    return $node
}

function Expand-ServerDef($node) {
    if ($node -is [string]) { return (Expand-EnvPlaceholder $node) }
    if ($node -is [System.Collections.IDictionary]) {
        $out = [ordered]@{}
        foreach ($k in $node.Keys) { $out[$k] = Expand-ServerDef $node[$k] }
        return $out
    }
    if ($node -is [System.Management.Automation.PSCustomObject]) {
        $out = [ordered]@{}
        foreach ($p in $node.PSObject.Properties) { $out[$p.Name] = Expand-ServerDef $p.Value }
        return [pscustomobject]$out
    }
    if ($node -is [System.Collections.IEnumerable] -and $node -isnot [string]) {
        return @(@($node) | ForEach-Object { Expand-ServerDef $_ })
    }
    return $node
}

# ── Prerequisites ──────────────────────────────────────────────────────────────
if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'git is required but was not found on PATH.'
}
if (-not (Get-Command jq -ErrorAction SilentlyContinue)) {
    Write-Warning 'jq not found on PATH (jq is needed for the validation scripts).'
}
if (-not (Get-Command uvx -ErrorAction SilentlyContinue)) {
    Write-Warning 'uvx (uv) not found on PATH - the serena and code-review-graph MCP servers will not start without it.'
}

$summary = [ordered]@{}

# ── Hooks ──────────────────────────────────────────────────────────────────────
Write-Host ''
Write-Host '== Hooks =='
$targetHooks = Join-Path $claudeHome 'hooks'
New-Item -ItemType Directory -Force -Path $targetHooks | Out-Null

$repoResolved   = (Resolve-Path $repoRoot).Path.TrimEnd('\', '/')
$claudeResolved = if (Test-Path $claudeHome) { (Resolve-Path $claudeHome).Path.TrimEnd('\', '/') } else { $claudeHome }
if ($repoResolved -ne $claudeResolved) {
    $hookNew = 0; $hookUpd = 0; $hookSame = 0
    foreach ($src in Get-ChildItem (Join-Path $repoRoot 'hooks') -Filter '*.ps1') {
        $dst = Join-Path $targetHooks $src.Name
        if (-not (Test-Path $dst)) {
            Copy-Item $src.FullName $dst -Force
            Write-Host ("  {0,-34} new" -f $src.Name); $hookNew++
        } elseif ((Get-FileHash $dst).Hash -ne (Get-FileHash $src.FullName).Hash) {
            Copy-Item $src.FullName $dst -Force
            Write-Host ("  {0,-34} updated" -f $src.Name); $hookUpd++
        } else {
            Write-Host ("  {0,-34} unchanged" -f $src.Name); $hookSame++
        }
    }
    $summary['hooks'] = "$hookNew new, $hookUpd updated, $hookSame unchanged"
} else {
    Write-Host '  repo is ~/.claude itself - hook scripts already in place.'
    $summary['hooks'] = 'in place (repo is ~/.claude)'
}

# ── settings.json ──────────────────────────────────────────────────────────────
Write-Host ''
Write-Host "== settings.json ($(Join-Path $claudeHome 'settings.json')) =="
$templatePath = Join-Path $repoRoot 'settings.template.json'
$template     = Get-Content $templatePath -Raw

# Hard-wire the hooks directory path so hook commands do not depend on the
# invoking shell expanding $HOME (cmd.exe on Windows would not).
$hooksPathForJson = ($targetHooks -replace '\\', '/')
$template = $template.Replace('$HOME/.claude/hooks', $hooksPathForJson)

$settingsPath = Join-Path $claudeHome 'settings.json'
if (-not (Test-Path $settingsPath)) {
    New-Item -ItemType Directory -Force -Path $claudeHome | Out-Null
    Set-Content -Path $settingsPath -Value $template -NoNewline
    Write-Host '  created from template.'
    $summary['settings'] = 'created'
} else {
    $current = Get-Content $settingsPath -Raw | ConvertFrom-Json
    $tpl     = $template | ConvertFrom-Json

    # Plugin-era: if template has no "hooks" key, skip all hooks merging
    if (-not $tpl.PSObject.Properties['hooks']) {
        Write-Host '  hook registration now ships with the agentic-framework plugin (hooks/hooks.json); settings.json hooks merge skipped'
        $summary['settings'] = 'skipped (plugin-era)'
    } elseif ($current.PSObject.Properties['hooks'] -and -not $Force) {
        Write-Warning "A 'hooks' block already exists in $settingsPath - settings NOT modified."
        Write-Warning 'Re-run with -Force to replace the hooks block with the framework version.'
        $summary['settings'] = 'left untouched (hooks block exists; use -Force)'
    } else {
        $had = [bool]$current.PSObject.Properties['hooks']
        if ($had) {
            $current.hooks = $tpl.hooks
        } else {
            $current | Add-Member -NotePropertyName 'hooks' -NotePropertyValue $tpl.hooks
        }
        # -Depth 64: far above any realistic settings nesting, so the
        # round-trip can never silently truncate a user's existing keys.
        $current | ConvertTo-Json -Depth 64 | Set-Content -Path $settingsPath -NoNewline
        $events = ($tpl.hooks.PSObject.Properties.Name | Sort-Object) -join ', '
        Write-Host ("  hooks block {0}; events registered: {1}" -f ($had ? 'replaced (-Force)' : 'merged'), $events)
        $summary['settings'] = $had ? 'hooks block replaced' : 'hooks block merged'
    }
}

# ── MCP servers -> user-scope ~/.claude.json ───────────────────────────────────
Write-Host ''
Write-Host "== MCP servers ($claudeJsonPath) =="
if ($SkipMcp) {
    Write-Host '  skipped (-SkipMcp).'
    $summary['mcp'] = 'skipped'
} else {
    $mcpSourcePath = Join-Path $repoRoot '.mcp.json'
    $frameworkMcp  = (Get-Content $mcpSourcePath -Raw | ConvertFrom-Json -AsHashtable).mcpServers

    # -AsHashtable everywhere in this section: real-world ~/.claude.json files
    # contain keys differing only by case (e.g. "d:/repo" and "D:/repo" in the
    # projects map on Windows) that the case-insensitive PSCustomObject
    # conversion rejects as "not valid JSON".
    $userConfig = $null
    $mcpOk = $true
    if (Test-Path $claudeJsonPath) {
        try {
            $userConfig = Get-Content $claudeJsonPath -Raw | ConvertFrom-Json -AsHashtable
        } catch {
            Write-Warning "  $claudeJsonPath exists but is not valid JSON - MCP step skipped, file untouched."
            $summary['mcp'] = 'skipped (existing file unparseable)'
            $mcpOk = $false
        }
    } else {
        $userConfig = [ordered]@{}
        Write-Host '  no existing file - a minimal one will be created.'
    }

    if ($mcpOk) {
        # Absent OR present-but-not-a-map (e.g. "mcpServers": null after a
        # config reset) both mean "no usable server map" - re-initialise rather
        # than crash indexing into null. Fail-open, like the malformed-file path.
        # ([ordered]@{} is a case-INSENSITIVE OrderedDictionary while the parsed
        # shape is a case-SENSITIVE OrderedHashtable - harmless here because the
        # reinit starts empty and name matching below is explicit.)
        if (-not ($userConfig['mcpServers'] -is [System.Collections.IDictionary])) {
            $userConfig['mcpServers'] = [ordered]@{}
        }
        $added = 0; $identical = 0; $kept = 0; $skipped = 0
        $envPlaceholderServers = @()
        $headerPlaceholderServers = @()
        $addedNames = @(); $keptNames = @(); $identicalNames = @()
        foreach ($entry in $frameworkMcp.GetEnumerator()) {
            $name     = [string]$entry.Key
            # Remove env/headers entries containing placeholders BEFORE expansion
            $filtered = Remove-EnvPlaceholders $entry.Value
            $resolved = Expand-ServerDef $filtered

            # Track servers where env or header placeholders were removed
            if ((Get-CanonJson $filtered['env']) -ne (Get-CanonJson $entry.Value['env'])) {
                $envPlaceholderServers += $name
            }
            if ((Get-CanonJson $filtered['headers']) -ne (Get-CanonJson $entry.Value['headers'])) {
                $headerPlaceholderServers += $name
            }

            # Check for empty args after expansion
            $hasEmptyArg = $false
            $emptyArgName = ''
            if ($null -ne $resolved.args) {
                if ($resolved.args -is [string]) {
                    if ([string]$resolved.args -eq '') {
                        $hasEmptyArg = $true
                    }
                } elseif ($resolved.args -is [System.Collections.IEnumerable]) {
                    $resolved.args | ForEach-Object {
                        if ([string]$_ -eq '') { $hasEmptyArg = $true }
                    }
                }
            }

            if ($hasEmptyArg) {
                Write-Host ("  {0,-22} skipped (unresolved env var - see warning below)" -f $name)
                $skipped++
                continue
            }

            # Case-INSENSITIVE name match: a user's "Serena" counts as the
            # framework's "serena" - never add a case-variant duplicate server.
            $userKey = @($userConfig['mcpServers'].Keys) | Where-Object { [string]$_ -ieq $name } | Select-Object -First 1
            if ($null -eq $userKey) {
                $userConfig['mcpServers'][$name] = $resolved
                Write-Host ("  {0,-22} added" -f $name); $added++; $addedNames += $name
            } elseif ((Get-CanonJson $userConfig['mcpServers'][$userKey]) -eq (Get-CanonJson $resolved)) {
                Write-Host ("  {0,-22} already present (identical)" -f $name); $identical++; $identicalNames += $name
            } else {
                Write-Host ("  {0,-22} kept yours (differs from framework definition - never overwritten)" -f $name); $kept++; $keptNames += $name
            }
        }

        # The core plugin now ships these same servers in its own .mcp.json.
        # Claude Code drops a plugin's server when a user-scope server has the same
        # command line or URL, whatever its name: an entry this run added, or found
        # already identical, SHADOWS the plugin's copy. A kept entry is the user's
        # own and differs: with another command line or URL it runs BESIDE the
        # plugin's copy (measured 2026-12-24 on Claude Code 2.1.358).
        if ($added -gt 0 -or $kept -gt 0 -or $identical -gt 0) {
            $addedList     = $addedNames.Count     ? ($addedNames     -join ', ') : 'none'
            $keptList      = $keptNames.Count      ? ($keptNames      -join ', ') : 'none'
            $identicalList = $identicalNames.Count ? ($identicalNames -join ', ') : 'none'
            Write-Warning "user-scope entries shadow the plugin's MCP servers when their command line or URL is the same, and run beside them when it differs (added: $addedList; kept: $keptList; identical: $identicalList) - delete them from ~/.claude.json to use only the plugin's copies."
        }

        # Report env placeholder removals once per affected server
        foreach ($srvName in $envPlaceholderServers) {
            Write-Host ("  $srvName`: env placeholders not baked — the server inherits from OS environment at launch")
        }
        # An HTTP server inherits no header from the environment: say so. Only the
        # framework's context7 ships a header, hence the variable named here.
        # A kept or skipped server was not written by this run, so claim nothing about it.
        foreach ($srvName in @($headerPlaceholderServers | Where-Object { $_ -in $addedNames -or $_ -in $identicalNames })) {
            Write-Host ("  $srvName`: header placeholders not baked — an HTTP server does not inherit headers from the OS environment, so this user-scope copy runs without a key; the plugin's own copy sends CONTEXT7_API_KEY")
        }
        if ($skipped -gt 0 -and $added -eq 0) {
            # Skipped servers without any additions - print warning but don't modify config
            Write-Host ""
            Write-Host "  WARNING: $skipped server(s) skipped due to unresolved env variables:"
            foreach ($entry in $frameworkMcp.GetEnumerator()) {
                $name     = [string]$entry.Key
                $filtered = Remove-EnvPlaceholders $entry.Value
                $resolved = Expand-ServerDef $filtered
                $hasEmptyArg = $false

                # Check for empty args (same logic as in main loop)
                if ($null -ne $resolved.args) {
                    if ($resolved.args -is [string]) {
                        if ([string]$resolved.args -eq '') {
                            $hasEmptyArg = $true
                        }
                    } elseif ($resolved.args -is [System.Collections.IEnumerable]) {
                        foreach ($arg in $resolved.args) {
                            if ([string]$arg -eq '') {
                                $hasEmptyArg = $true
                                break
                            }
                        }
                    }
                }

                if ($hasEmptyArg) {
                    # Try to find the original placeholder variable name
                    $origArgs = $entry.Value.args
                    $emptyArgVar = ''
                    if ($origArgs -is [string]) {
                        if ($origArgs -match '\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-[^}]*)?\}') {
                            $emptyArgVar = $Matches[1]
                        }
                    } elseif ($origArgs -is [System.Collections.IEnumerable]) {
                        foreach ($origArg in $origArgs) {
                            if ([string]$origArg -match '\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-[^}]*)?\}') {
                                $emptyArgVar = $Matches[1]
                                break
                            }
                        }
                    }
                    $varToSet = if ($emptyArgVar) { $emptyArgVar } else { 'MISSING_VAR' }
                    Write-Host "    $name skipped: $varToSet is not set (no usable install-time value) — set $varToSet and re-run, or use the plugin pipeline"
                }
            }
            Write-Host ""
            Write-Host '  nothing to add - file untouched.'
        } elseif ($added -gt 0) {
            if ($skipped -gt 0) {
                Write-Host ""
                Write-Host "  WARNING: $skipped server(s) skipped due to unresolved env variables:"
                foreach ($entry in $frameworkMcp.GetEnumerator()) {
                    $name     = [string]$entry.Key
                    $filtered = Remove-EnvPlaceholders $entry.Value
                    $resolved = Expand-ServerDef $filtered
                    $hasEmptyArg = $false
                    $emptyArgVar = ''

                    # Check for empty args (same logic as in main loop)
                    if ($null -ne $resolved.args) {
                        if ($resolved.args -is [string]) {
                            if ([string]$resolved.args -eq '') {
                                $hasEmptyArg = $true
                            }
                        } elseif ($resolved.args -is [System.Collections.IEnumerable]) {
                            foreach ($arg in $resolved.args) {
                                if ([string]$arg -eq '') {
                                    $hasEmptyArg = $true
                                    break
                                }
                            }
                        }
                    }

                    if ($hasEmptyArg) {
                        # Try to find the original placeholder variable name
                        $origArgs = $entry.Value.args
                        if ($origArgs -is [string]) {
                            if ($origArgs -match '\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-[^}]*)?\}') {
                                $emptyArgVar = $Matches[1]
                            }
                        } elseif ($origArgs -is [System.Collections.IEnumerable]) {
                            foreach ($origArg in $origArgs) {
                                if ([string]$origArg -match '\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-[^}]*)?\}') {
                                    $emptyArgVar = $Matches[1]
                                    break
                                }
                            }
                        }
                        $varToSet = if ($emptyArgVar) { $emptyArgVar } else { 'MISSING_VAR' }
                        Write-Host "    $name skipped: $varToSet is not set (no usable install-time value) — set $varToSet and re-run, or use the plugin pipeline"
                    }
                }
                Write-Host ""
            }

            if (Test-Path $claudeJsonPath) {
                $backup = "$claudeJsonPath.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
                Copy-Item $claudeJsonPath $backup -Force
                Write-Host "  backup: $backup"
            }
            # Atomic replace: serialize to a temp file, verify the round-trip is
            # lossless (catches any silent depth truncation - -Depth 100 is the
            # ConvertTo-Json maximum and ~/.claude.json holds deep Claude Code
            # state), then move into place. The original is untouched until the
            # verified move, so a failure can never corrupt it; the finally
            # guarantees no stray temp file survives any failure path.
            $tmp = "$claudeJsonPath.tmp-$PID"
            try {
                $userConfig | ConvertTo-Json -Depth 100 | Set-Content -Path $tmp -NoNewline
                $reparsed = Get-Content $tmp -Raw | ConvertFrom-Json -AsHashtable
                if ((Get-CanonJson $reparsed) -ne (Get-CanonJson $userConfig)) {
                    throw "Round-trip verification failed for $claudeJsonPath - original left untouched."
                }
                Move-Item $tmp $claudeJsonPath -Force
            } finally {
                if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
            }
            Write-Host "  wrote $claudeJsonPath (re-serialized; formatting of untouched content may normalize)"
        } else {
            Write-Host '  nothing to add - file untouched.'
        }
        $summaryText = "$added added, $identical identical, $kept kept yours"
        if ($skipped -gt 0) { $summaryText += ", $skipped skipped (unresolved)" }
        $summary['mcp'] = $summaryText
    }
}

# ── Framework surfaces (commands / agents / skills) ────────────────────────────
Write-Host ''
Write-Host '== Framework surfaces (commands / agents / skills) =='
if ($repoResolved -eq $claudeResolved) {
    Write-Host '  repo is ~/.claude itself - surfaces are this checkout.'
    $summary['surfaces'] = 'this checkout'
} elseif (Test-Path (Join-Path $claudeHome '.git')) {
    $claudeHead = git -C $claudeHome rev-parse --short HEAD 2>$null
    $repoHead   = git -C $repoRoot   rev-parse --short HEAD 2>$null
    if ($claudeHead -and $repoHead) {
        if ($claudeHead -eq $repoHead) {
            Write-Host "  ~/.claude is a git checkout at $claudeHead - in sync with this repo."
            $summary['surfaces'] = 'in sync'
        } else {
            git -C $repoRoot merge-base --is-ancestor $claudeHead HEAD 2>$null
            if ($LASTEXITCODE -eq 0) {
                $behind = git -C $repoRoot rev-list --count "$claudeHead..HEAD" 2>$null
                Write-Warning ("  ~/.claude checkout ($claudeHead) is BEHIND this repo ($repoHead) by $behind commit(s).")
                Write-Warning ("  Its commands/, agents/ and skills/ are stale - this installer does not sync them. Run:")
                Write-Warning ("    git -C `"$claudeHome`" pull")
                $summary['surfaces'] = "BEHIND by $behind commit(s) - run git pull in ~/.claude"
            } else {
                Write-Warning ("  ~/.claude checkout ($claudeHead) differs from this repo ($repoHead) and is not an ancestor - inspect manually.")
                $summary['surfaces'] = 'diverged - inspect manually'
            }
        }
    } else {
        Write-Host '  could not read git state - skipped.'
        $summary['surfaces'] = 'unknown (git state unreadable)'
    }
} else {
    Write-Host '  ~/.claude is not a git clone - commands/agents/skills are not managed by this installer.'
    $summary['surfaces'] = 'not a git clone'
}

# ── Session-state directory ────────────────────────────────────────────────────
$stateDir = Join-Path $claudeHome '.state' 'peer-review'
$stateExisted = Test-Path $stateDir
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
$summary['state dir'] = $stateExisted ? 'exists' : 'created'

# ── Summary ────────────────────────────────────────────────────────────────────
Write-Host ''
Write-Host '== Summary =='
foreach ($k in $summary.Keys) { Write-Host ("  {0,-10} {1}" -f "$($k):", $summary[$k]) }
Write-Host ''
Write-Host 'Reminders:'
Write-Host '  - Best run with no Claude Code session active: ~/.claude.json is Claude Code''s'
Write-Host '    live config, and a session writing it concurrently could lose the merge.'
Write-Host '  - The core plugin now ships these same MCP servers in its own .mcp.json.'
Write-Host '    They have the same command line or URL, so the user-scope copies'
Write-Host '    this installer merges shadow the plugin''s servers - delete them from'
Write-Host '    ~/.claude.json to use the plugin''s copies, and run /agentic-framework:setup'
Write-Host '    for the optional env vars (CONTEXT7_API_KEY).'
Write-Host '  - Servers whose args have unresolved env variables (a session-relative'
Write-Host '    default such as "." counts as unresolved) are skipped; set the missing'
Write-Host '    variables and re-run, or use the plugin pipeline for automated setup.'
Write-Host '  - Env and header entries containing placeholders are never baked into mcpServers.'
Write-Host '    Local servers inherit env vars from your OS environment at launch; HTTP servers'
Write-Host '    do not inherit headers, so a user-scope context7 written by this installer runs without a key.'
Write-Host '  - Restart any running Claude Code session to pick up new hooks and commands.'
