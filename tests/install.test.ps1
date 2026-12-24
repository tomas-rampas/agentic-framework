#Requires -Version 7.0
# install.test.ps1 — plain-pwsh test harness for scripts/install.ps1 (no Pester).
#
# Runs the real installer against an isolated -ClaudeHome sandbox (its sibling
# .claude.json is the user-scope MCP target) and asserts on the report output,
# the deployed files, and — critically — that the MCP merge never overwrites a
# user's existing server definition. Exit 0 = all pass.
#
# Usage: pwsh -NoProfile -File tests/install.test.ps1

$ErrorActionPreference = 'Stop'

$repoRoot  = Split-Path -Parent $PSScriptRoot
$installer = Join-Path $repoRoot 'scripts' 'install.ps1'
$failures  = 0

$workRoot   = Join-Path ([IO.Path]::GetTempPath()) ("install-test-" + [guid]::NewGuid().ToString('N'))
$sandboxDir = Join-Path $workRoot 'home'
$claudeHome = Join-Path $sandboxDir '.claude'
$claudeJson = Join-Path $sandboxDir '.claude.json'
New-Item -ItemType Directory -Force -Path $sandboxDir | Out-Null

# The installer must never see the caller's real Context7 key: every run below
# gets a sentinel instead. Built at runtime to keep the security scanner quiet.
$sentinel = 'tok-' + 'SENTINEL-' + (Get-Random -Maximum 99999).ToString('00000')
$previousContext7Key = $env:CONTEXT7_API_KEY   # restored at teardown; never printed
$env:CONTEXT7_API_KEY = $sentinel

function Invoke-Installer {
    param([string[]]$ExtraArgs = @(), [string]$Script = $installer)
    $out = pwsh -NoProfile -File $Script -ClaudeHome $claudeHome @ExtraArgs 2>&1
    return [pscustomobject]@{ Out = [string]($out -join "`n"); Code = $LASTEXITCODE }
}

function Assert {
    param([string]$Name, [bool]$Condition)
    if ($Condition) {
        Write-Host "  PASS  $Name"
    } else {
        Write-Host "  FAIL  $Name" -ForegroundColor Red
        $script:failures++
    }
}

$repoHookCount = (Get-ChildItem (Join-Path $repoRoot 'hooks') -Filter '*.ps1').Count
$repoMcpNames  = ((Get-Content (Join-Path $repoRoot '.mcp.json') -Raw | ConvertFrom-Json).mcpServers.PSObject.Properties.Name)
$repoMcpCount  = $repoMcpNames.Count

Write-Host "fresh install"

$r = Invoke-Installer
Assert 'exits 0' ($r.Code -eq 0)
Assert 'copies every hook as new' ((Get-ChildItem (Join-Path $claudeHome 'hooks') -Filter '*.ps1').Count -eq $repoHookCount -and ([regex]::Matches($r.Out, '(?m)\.ps1\s+new$')).Count -eq $repoHookCount)
Assert 'creates settings.json from template' ((Test-Path (Join-Path $claudeHome 'settings.json')) -and $r.Out -match 'created from template')
Assert 'creates state dir' (Test-Path (Join-Path $claudeHome '.state' 'peer-review'))
$cfg = Get-Content $claudeJson -Raw | ConvertFrom-Json
$addedCount = @($cfg.mcpServers.PSObject.Properties.Name | Where-Object { $_ -in $repoMcpNames }).Count
Assert 'adds every framework server and skips none' ($addedCount -eq $repoMcpCount -and $r.Out -notmatch 'skipped \(unresolved')
Assert 'context7 server added' ($cfg.mcpServers.PSObject.Properties.Name -contains 'context7')
Assert 'reports surfaces not a git clone' ($r.Out -match 'not a git clone')
# EDGE-007: exactly one shadowing warning per run when servers were added
Assert 'warns once that user-scope entries shadow the plugin servers' (([regex]::Matches(($r.Out -replace "\s+", " "), 'entries shadow the plugin')).Count -eq 1)
$shadowMsg      = [regex]::Match(($r.Out -replace "\s+", " "), 'shadow.*?\)').Value
Assert 'shadow warning names every added server' ($shadowMsg -and @($repoMcpNames | Where-Object { $shadowMsg -match ('added:[^;]*' + [regex]::Escape($_)) }).Count -eq $repoMcpCount)

Write-Host "idempotent re-run"

$r = Invoke-Installer -ExtraArgs @('-Force')
Assert 'exits 0' ($r.Code -eq 0)
Assert 'all hooks unchanged' (([regex]::Matches($r.Out, '(?m)\.ps1\s+unchanged$')).Count -eq $repoHookCount)
Assert 'every server already present (identical)' (([regex]::Matches($r.Out, 'already present \(identical\)')).Count -eq $repoMcpCount -and $r.Out -notmatch 'skipped \(unresolved')
Assert 'does not rewrite .claude.json' ($r.Out -match 'nothing to add' -and -not (Get-ChildItem $sandboxDir -Filter '.claude.json.bak-*'))
# EDGE-007 (amended): an already-identical user-scope entry shadows the plugin's copy too
Assert 'warns once about shadowing on the idempotent re-run' (([regex]::Matches(($r.Out -replace "\s+", " "), 'entries shadow the plugin')).Count -eq 1)
$idemShadowMsg   = [regex]::Match(($r.Out -replace "\s+", " "), 'shadow.*?\)').Value
Assert 'shadow warning names every identical server' ($idemShadowMsg -and @($repoMcpNames | Where-Object { $idemShadowMsg -match ('identical:[^)]*' + [regex]::Escape($_)) }).Count -eq $repoMcpCount)

Write-Host "MCP merge never clobbers user definitions"

# A user config with a personal server plus a conflicting definition for a
# framework server name.
$userCfg = [pscustomobject]@{
    someUserState = [pscustomobject]@{ keep = $true }
    mcpServers    = [pscustomobject]@{
        github = [pscustomobject]@{ command = 'my-github-mcp'; args = @('--token', 'SECRET') }
        'code-review-graph' = [pscustomobject]@{ command = 'my-custom-graph'; args = @() }
    }
}
$userCfg | ConvertTo-Json -Depth 16 | Set-Content $claudeJson -NoNewline

$r = Invoke-Installer
$cfg = Get-Content $claudeJson -Raw | ConvertFrom-Json
Assert 'exits 0' ($r.Code -eq 0)
# Every repo server except code-review-graph (the user's) must be added.
Assert 'adds the missing framework servers (code-review-graph kept)' ((@($cfg.mcpServers.PSObject.Properties.Name | Where-Object { $_ -in $repoMcpNames -and $_ -ne 'code-review-graph' }).Count -eq ($repoMcpCount - 1)) -and $cfg.mcpServers.'code-review-graph'.command -eq 'my-custom-graph')
Assert 'reports the conflicting server as kept' ($r.Out -match 'code-review-graph\s+kept yours')
Assert 'user definition of conflicting server survives' ($cfg.mcpServers.'code-review-graph'.command -eq 'my-custom-graph')
Assert 'personal (non-framework) server survives' ($cfg.mcpServers.github.command -eq 'my-github-mcp')
Assert 'unrelated user state survives the round-trip' ($cfg.someUserState.keep -eq $true)
Assert 'backup written before modifying an existing file' ((Get-ChildItem $sandboxDir -Filter '.claude.json.bak-*').Count -ge 1)
# EDGE-007 (amended): the kept branch shadows the plugin's copy too - one warning naming the kept server
Assert 'warns once about shadowing when a server was kept' (([regex]::Matches(($r.Out -replace "\s+", " "), 'entries shadow the plugin')).Count -eq 1)
$keptShadowMsg = [regex]::Match(($r.Out -replace "\s+", " "), 'shadow.*?\)').Value
Assert 'shadow warning names the kept server' ($keptShadowMsg -match 'kept:[^)]*code-review-graph')

# The headline guarantee: existing definitions are never overwritten EVEN WITH
# -Force. Seed a config that is simultaneously MISSING one framework server and
# CONFLICTING on another, so the -Force run performs a real write (add) while
# the conflict must survive it — a future -Force branch in the MCP path cannot
# silently break the promise without failing here.
$cfg = Get-Content $claudeJson -Raw | ConvertFrom-Json
$cfg.mcpServers.PSObject.Properties.Remove('serena')
$cfg | ConvertTo-Json -Depth 32 | Set-Content $claudeJson -NoNewline
$r = Invoke-Installer -ExtraArgs @('-Force')
$cfg = Get-Content $claudeJson -Raw | ConvertFrom-Json
Assert '-Force run performs a real add (missing server restored)' ($r.Out -match 'serena\s+added' -and $null -ne $cfg.mcpServers.serena)
Assert '-Force still reports conflicting server as kept' ($r.Out -match 'code-review-graph\s+kept yours')
Assert '-Force write never clobbers the user definition' ($cfg.mcpServers.'code-review-graph'.command -eq 'my-custom-graph')

Write-Host "mcpServers present but null (post-reset shape)"

[pscustomobject]@{ userKey = 42; mcpServers = $null } | ConvertTo-Json -Depth 4 | Set-Content $claudeJson -NoNewline
$r = Invoke-Installer
$cfg = Get-Content $claudeJson -Raw | ConvertFrom-Json
Assert 'null mcpServers: exit 0, no crash' ($r.Code -eq 0)
Assert 'null mcpServers: re-initialized and every framework server added' (@($cfg.mcpServers.PSObject.Properties.Name | Where-Object { $_ -in $repoMcpNames }).Count -eq $repoMcpCount)
Assert 'null mcpServers: unrelated user state survives' ($cfg.userKey -eq 42)

Write-Host "case-colliding keys (real-world Windows projects map)"

# Claude Code's own config can hold keys differing only by case; the default
# (case-insensitive) ConvertFrom-Json rejects the whole file. The installer
# must parse case-sensitively, merge, and preserve both keys byte-faithfully.
Set-Content $claudeJson -Value '{"projects":{"d:/repo":{"n":1},"D:/repo":{"n":2}},"mcpServers":{}}' -NoNewline
$r = Invoke-Installer
$rawOut = Get-Content $claudeJson -Raw
$cfgHt = $rawOut | ConvertFrom-Json -AsHashtable
Assert 'case-colliding keys: exit 0 and merge performed' ($r.Code -eq 0 -and $r.Out -match 'wrote ')
# Count derived from the root .mcp.json.
Assert 'case-colliding keys: every framework server added' (@($repoMcpNames | Where-Object { $cfgHt['mcpServers'].Contains($_) }).Count -eq $repoMcpCount)
Assert 'both case-variant keys survive with their values' ($cfgHt['projects']['d:/repo']['n'] -eq 1 -and $cfgHt['projects']['D:/repo']['n'] -eq 2)

# Server-name matching is case-INSENSITIVE: a user's "Serena" counts as the
# framework's "serena" - kept, never duplicated as a case-variant sibling.
Set-Content $claudeJson -Value '{"mcpServers":{"Serena":{"command":"my-cased-serena"}}}' -NoNewline
$r = Invoke-Installer
$cfgHt = Get-Content $claudeJson -Raw | ConvertFrom-Json -AsHashtable
Assert 'case-variant server name reported kept' ($r.Out -cmatch 'serena\s+kept yours')
Assert 'no case-variant duplicate added' (-not $cfgHt['mcpServers'].Contains('serena') -and $cfgHt['mcpServers']['Serena'].command -eq 'my-cased-serena')

Write-Host "settings.json hooks-block safety"

$s = Get-Content (Join-Path $claudeHome 'settings.json') -Raw | ConvertFrom-Json
$s | Add-Member -NotePropertyName 'userKey' -NotePropertyValue 'keep-me' -Force
$s | Add-Member -NotePropertyName 'hooks' -NotePropertyValue ([pscustomobject]@{ Stop = @() }) -Force   # user-customized hooks block
$s | ConvertTo-Json -Depth 32 | Set-Content (Join-Path $claudeHome 'settings.json') -NoNewline

$r = Invoke-Installer
$s = Get-Content (Join-Path $claudeHome 'settings.json') -Raw | ConvertFrom-Json
# Plugin-era: template has no hooks key, so merge is skipped with plugin-era notice; pre-existing hooks remain untouched
Assert 'without -Force: existing hooks block untouched (plugin-era skip)' ($r.Out -match 'plugin-era' -and @($s.hooks.PSObject.Properties.Name).Count -eq 1 -and $s.hooks.Stop.Count -eq 0)

$r = Invoke-Installer -ExtraArgs @('-Force')
$s = Get-Content (Join-Path $claudeHome 'settings.json') -Raw | ConvertFrom-Json
# Plugin-era: with hook-less template, -Force skips hooks merge with a plugin-era notice, leaving pre-existing hooks untouched
Assert 'with -Force: hooks merge skipped (plugin-era), pre-existing hooks untouched' ($r.Out -match 'plugin-era' -and @($s.hooks.PSObject.Properties.Name).Count -eq 1 -and $s.hooks.Stop.Count -eq 0)
Assert 'with -Force: user keys preserved' ($s.userKey -eq 'keep-me')

Write-Host "placeholder blocking (env/headers entries with placeholders NOT baked)"

# A fresh config, so context7 is really written rather than reported as kept.
Remove-Item -Force $claudeJson -ErrorAction SilentlyContinue
$r = Invoke-Installer
$raw = Get-Content $claudeJson -Raw
$ctx = ($raw | ConvertFrom-Json -AsHashtable)['mcpServers']['context7']
Assert 'exits 0 with CONTEXT7_API_KEY sentinel set' ($r.Code -eq 0)
Assert 'sentinel never appears in installer output' ($r.Out -notmatch $sentinel)
Assert 'sentinel never appears in merged claude.json' ($raw -notmatch $sentinel)
Assert 'context7 merged with type http and the remote url' ($ctx['type'] -ceq 'http' -and $ctx['url'] -ceq 'https://mcp.context7.com/mcp')
Assert 'context7 has no Authorization header and no headers key' (-not $ctx.Contains('headers'))
Assert 'context7 entry is exactly type + url' ((@($ctx.Keys) -join ',') -ceq 'type,url')
Assert 'report says the user-scope copy runs without a key' (($r.Out -replace '\s+', ' ') -match 'context7: header placeholders not baked.*without a key.*plugin''s own copy sends CONTEXT7_API_KEY')

# A kept user definition was not written by the installer, so nothing about its
# headers may be claimed.
Set-Content $claudeJson -Value '{"mcpServers":{"context7":{"type":"http","url":"https://mcp.context7.com/mcp","headers":{"Authorization":"Bearer mine"}}}}' -NoNewline
$r = Invoke-Installer
Assert 'kept context7 gets no header note' ($r.Code -eq 0 -and $r.Out -match 'context7\s+kept yours' -and $r.Out -notmatch 'context7: header placeholders not baked')

Write-Host "fixture manifest (empty-arg skip, env placeholders)"

# No server of the real manifest has an argument placeholder or an env block, so
# these run a sandbox copy of the installer (it derives its repo root from its own
# location) against a fixture .mcp.json.
$fixture = Join-Path $workRoot 'fixture-repo'
New-Item -ItemType Directory -Force -Path (Join-Path $fixture 'scripts'), (Join-Path $fixture 'hooks') | Out-Null
Copy-Item $installer (Join-Path $fixture 'scripts')
Copy-Item (Join-Path $repoRoot 'settings.template.json') $fixture
Set-Content (Join-Path $fixture '.mcp.json') -Value @'
{"mcpServers":{
  "rooted":{"command":"rooted-mcp","args":["serve","${AF_TEST_ROOT:-${CLAUDE_PROJECT_DIR}}"]},
  "plain":{"command":"plain-mcp","args":["serve"],"env":{"AF_LITERAL":"literal","AF_FROM_ENV":"${CONTEXT7_API_KEY:-}"}},
  "dotted":{"command":"dotted-mcp","args":["-y","af-fixture-pkg","${AF_TEST_DOT:-.}"]},
  "remote":{"type":"http","url":"https://example.invalid/mcp","headers":{"X-Lit":"literal","Authorization":"Bearer ${CONTEXT7_API_KEY:-}"}}
}}
'@
$fixtureInstaller = Join-Path $fixture 'scripts' 'install.ps1'
$env:CLAUDE_PROJECT_DIR = $null   # the placeholder's default must be unresolvable

$env:AF_TEST_ROOT = $null
$previousTestDot = $env:AF_TEST_DOT
$env:AF_TEST_DOT = $null   # "dotted" then falls back to its session-relative default
Remove-Item -Force $claudeJson -ErrorAction SilentlyContinue
$r = Invoke-Installer -Script $fixtureInstaller
$raw = Get-Content $claudeJson -Raw
$cfg = $raw | ConvertFrom-Json -AsHashtable
Assert 'exits 0 with AF_TEST_ROOT unset' ($r.Code -eq 0)
Assert 'server skipped (AF_TEST_ROOT unset)' (-not $cfg['mcpServers'].Contains('rooted') -and $r.Out -match 'rooted\s+skipped')
Assert 'warning message names the unresolved variable' ($r.Out -match 'AF_TEST_ROOT is not set')
Assert 'other server added' ($cfg['mcpServers'].Contains('plain'))
Assert 'env placeholder entry dropped, literal entry kept' ((@($cfg['mcpServers']['plain']['env'].Keys) -join ',') -ceq 'AF_LITERAL' -and $raw -notmatch $sentinel -and $r.Out -match 'plain: env placeholders not baked')
Assert 'literal header kept, placeholder header dropped' ($cfg['mcpServers'].Contains('remote') -and (@($cfg['mcpServers']['remote']['headers'].Keys) -join ',') -ceq 'X-Lit' -and $cfg['mcpServers']['remote']['headers']['X-Lit'] -ceq 'literal' -and $raw -notmatch $sentinel)
Assert 'session-relative default: server skipped (AF_TEST_DOT unset)' (-not $cfg['mcpServers'].Contains('dotted') -and $r.Out -match 'dotted.*skipped')
Assert 'session-relative default: warning names AF_TEST_DOT' ($r.Out -match 'AF_TEST_DOT is not set')
# A session-relative default (.) must never be baked into user scope: it would follow the user into every directory
Assert 'no server in user scope has a bare . argument (session-relative default not baked)' (@($cfg['mcpServers'].Values | Where-Object { @($_['args']) -contains '.' }).Count -eq 0)

$env:AF_TEST_ROOT = Join-Path $workRoot 'test-root'
$env:AF_TEST_DOT  = $sandboxDir
Remove-Item -Force $claudeJson
$r = Invoke-Installer -Script $fixtureInstaller
$cfg = Get-Content $claudeJson -Raw | ConvertFrom-Json -AsHashtable
Assert 'exits 0 with AF_TEST_ROOT set' ($r.Code -eq 0)
Assert 'server added' ($r.Out -match 'rooted\s+added' -and $cfg['mcpServers'].Contains('rooted'))
Assert 'server args carry the root path' (@($cfg['mcpServers']['rooted']['args'])[-1] -ceq $env:AF_TEST_ROOT)
Assert 'session-relative default: server added (AF_TEST_DOT set)' ($r.Out -match 'dotted\s+added' -and $cfg['mcpServers'].Contains('dotted'))
Assert 'session-relative default: last arg is the AF_TEST_DOT value' (@($cfg['mcpServers']['dotted']['args'])[-1] -ceq $env:AF_TEST_DOT)
$env:AF_TEST_ROOT = $null
$env:AF_TEST_DOT  = $previousTestDot

Write-Host "resilience"

Set-Content $claudeJson -Value '{ not valid json' -NoNewline
$r = Invoke-Installer
Assert 'malformed .claude.json: MCP skipped, exit 0' ($r.Code -eq 0 -and $r.Out -match 'not valid JSON')
Assert 'malformed .claude.json left untouched' ((Get-Content $claudeJson -Raw) -eq '{ not valid json')

$r = Invoke-Installer -ExtraArgs @('-SkipMcp')
Assert '-SkipMcp skips the MCP step' ($r.Code -eq 0 -and $r.Out -match 'skipped \(-SkipMcp\)')

# ── Teardown ───────────────────────────────────────────────────────────────────
Remove-Item -Recurse -Force $workRoot -ErrorAction SilentlyContinue
# Assigning $null removes the variable, which covers "was not set before".
$env:CONTEXT7_API_KEY = $previousContext7Key

Write-Host ''
if ($failures -gt 0) {
    Write-Host "RESULT: FAIL ($failures assertion(s) failed)" -ForegroundColor Red
    exit 1
}
Write-Host 'RESULT: PASS (all installer assertions passed)'
exit 0
