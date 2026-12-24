---
description: Configure the optional Context7 API key for the agentic-framework MCP servers
argument-hint: (no arguments)
---

# /agentic-framework:setup — Configure MCP Environment

## Overview

This command configures one environment variable for the agentic-framework MCP servers:
- **CONTEXT7_API_KEY** — API key for the context7 documentation server (optional; keyless operation is supported). context7 is a hosted server: when the key is set, the plugin sends it to `https://mcp.context7.com/mcp` as an `Authorization: Bearer` header.

`MCP_FS_ROOT` is no longer used; if you set it earlier, you can delete it.

**Important:** This command is part of the agentic-framework plugin, whose MCP servers are built in. Execute all shell commands directly in your own terminal using your Bash or PowerShell tooling — do not delegate to agents.

---

## Flow

### Step 1: Detect platform and check existing CONTEXT7_API_KEY

**On Windows (PowerShell):**

Run these commands in PowerShell:

```powershell
# Check process environment: prints 'set (<first 4 characters>..., length <n>)' or 'unset'
$v = $env:CONTEXT7_API_KEY; if ($v) { 'set ({0}..., length {1})' -f $v.Substring(0, [Math]::Min(4, $v.Length)), $v.Length } else { 'unset' }

# Check user-scope registry (survives terminal restarts): same output
$v = [Environment]::GetEnvironmentVariable('CONTEXT7_API_KEY','User'); if ($v) { 'set ({0}..., length {1})' -f $v.Substring(0, [Math]::Min(4, $v.Length)), $v.Length } else { 'unset' }
```

**On macOS/Linux:**

```bash
# Check environment variable: prints 'set (<first 4 characters>..., length <n>)' or 'unset'
v="${CONTEXT7_API_KEY:-}"; if [ -n "$v" ]; then printf 'set (%s..., length %s)\n' "$(printf %s "$v" | cut -c1-4)" "${#v}"; else echo unset; fi

# Check your shell profiles: prints the file name only, never the matching line
grep -Eq '^export CONTEXT7_API_KEY=.?[A-Za-z0-9_-]' ~/.zshrc 2>/dev/null && echo 'present in ~/.zshrc'
grep -Eq '^export CONTEXT7_API_KEY=.?[A-Za-z0-9_-]' ~/.bashrc 2>/dev/null && echo 'present in ~/.bashrc'
grep -Eq '^export CONTEXT7_API_KEY=.?[A-Za-z0-9_-]' ~/.bash_profile 2>/dev/null && echo 'present in ~/.bash_profile'; true
```

If any check prints `set` or `present in`: **proceed to Step 7 (Summary)**. Report that CONTEXT7_API_KEY is configured, quoting the line the command printed. The commands above already return the masked form; do not run any other command that reads the value. One exception to skipping ahead: if the user says context7 calls fail with `Invalid API key`, the stored key is wrong, and `set` does not mean it works. The wrong key has to go before anything else helps. Windows: Options B and C overwrite the stored value, so continue with Step 2; for keyless use, remove the variable with the Windows command in the undo block of Step 7 instead, then restart Claude Code. macOS/Linux and fish: the snippets in Steps 3 and 4 keep an existing key and still report success, so they cannot replace one. Have the user delete the `export CONTEXT7_API_KEY=` line from `~/.zshrc`, `~/.bashrc` and `~/.bash_profile` in an editor (fish: the command in the undo block of Step 7) and open a new terminal. After a Claude Code restart, context7 works without a key; to store a new key, continue with Step 2.

If no check prints `set` or `present in`: proceed to Step 2.

---

### Step 2: Present three options for CONTEXT7_API_KEY setup

Ask the user which option they prefer:

**Option A: Keyless (default, skip setup)**
> The context7 server works without an API key at lower rate limits. A key can be added later by re-running this command. Proceed to Step 7 (Summary).

**Option B: Manual setup (privacy-preserving, recommended)**
> The assistant will print one-liner commands for you to run in your own terminal, so the token never enters this conversation. The setup persists to your system and survives terminal restarts. Proceed to Step 3 (Option B).

**Option C: Provide it now (transcript-aware)**
> You provide the token to this conversation. **WARNING:** The token will pass through this conversation and be stored in the session transcript. Option B avoids this by having you enter the token in your own terminal instead. If you choose this option anyway, proceed to Step 4 (Option C).

---

### Step 3: Handle option B — print interactive snippet (recommended approach)

**Only if the user chooses Option B:**

Display this instruction and copy-paste the appropriate snippet into YOUR OWN TERMINAL — do not run it here:

**On Windows (PowerShell):** — EXAMPLE code snippet

```powershell
# EXAMPLE: Copy and paste this into YOUR OWN PowerShell terminal:
$secureToken = Read-Host -Prompt 'Paste your Context7 API key' -AsSecureString
$ptr = [Runtime.InteropServices.Marshal]::SecureStringToCoTaskMemAlloc($secureToken)
try {
  $plainToken = [Runtime.InteropServices.Marshal]::PtrToStringAuto($ptr)
  if ($plainToken -notmatch '^[A-Za-z0-9_-]+$') {
    Write-Host "ERROR: API key contains invalid characters. Must match ^[A-Za-z0-9_-]+`$" -ForegroundColor Red
  } else {
    [Environment]::SetEnvironmentVariable('CONTEXT7_API_KEY', $plainToken, 'User')
    Write-Host "Saved CONTEXT7_API_KEY to the user environment. Step 5 verifies it."
  }
} finally {
  [Runtime.InteropServices.Marshal]::ZeroFreeCoTaskMemUnicode($ptr)
  Remove-Variable -Name plainToken, secureToken -ErrorAction SilentlyContinue
}
```

**On macOS/Linux (bash):** — EXAMPLE code snippet

```bash
# EXAMPLE: Copy and paste this into YOUR OWN terminal:
# EXAMPLE: Secure token capture and persistence (works on bash and zsh; read -s is a shell extension, not POSIX — dash/ash don't support it; note ksh's -s means "save to history", not silence — so this snippet is NOT safe under ksh)
printf 'Paste your Context7 API key: '
read -r -s C7KEY
printf '\n'
if ! printf '%s\n' "$C7KEY" | grep -E '^[A-Za-z0-9_-]+$' > /dev/null; then
  echo "ERROR: API key contains invalid characters. Must match ^[A-Za-z0-9_-]+ without spaces or special chars" >&2
else
  SHELL_NAME=$(basename "$SHELL")
  case "$SHELL_NAME" in
    zsh)
      grep -q "^export CONTEXT7_API_KEY=" ~/.zshrc || printf 'export CONTEXT7_API_KEY="%s"\n' "$C7KEY" >> ~/.zshrc  # EXAMPLE: setup
      echo "Added to ~/.zshrc"
      ;;
    bash)
      grep -q "^export CONTEXT7_API_KEY=" ~/.bashrc || printf 'export CONTEXT7_API_KEY="%s"\n' "$C7KEY" >> ~/.bashrc  # EXAMPLE: setup
      grep -q "^export CONTEXT7_API_KEY=" ~/.bash_profile || printf 'export CONTEXT7_API_KEY="%s"\n' "$C7KEY" >> ~/.bash_profile  # EXAMPLE: setup
      echo "Added to ~/.bashrc and ~/.bash_profile"
      ;;
    *)
      echo "ERROR: Unknown shell: $SHELL_NAME" >&2
      echo 'Manually add this line to your shell profile, with your key in place of <your-key>: export CONTEXT7_API_KEY=<your-key>' >&2
      ;;
  esac
fi
# Clear the variable from memory
unset C7KEY
```

**On macOS/Linux (fish):** — EXAMPLE code snippet

```fish
# EXAMPLE: Copy and paste this into YOUR OWN fish terminal:
# EXAMPLE: Secure token capture and persistence
set -l c7key (read -s -P 'Paste your Context7 API key: ')
if printf '%s\n' "$c7key" | grep -E '^[A-Za-z0-9_-]+$' > /dev/null 2>&1
  if not set -q CONTEXT7_API_KEY; set -Ux CONTEXT7_API_KEY "$c7key"; end  # EXAMPLE: setup
  echo "Added to fish configuration"
else
  echo "ERROR: API key contains invalid characters. Must match ^[A-Za-z0-9_-]+ without spaces or special chars" >&2
end
set -e c7key
```

**After you run the snippet in your own terminal:**

- **On Windows:** Proceed directly to Step 5 (Verify the persisted value).
- **On macOS/Linux:** Open a new terminal tab and proceed to Step 5. Your current shell won't see the variable until re-sourced.

---

### Step 4: Handle option C — capture and persist the token

**Only if the user chooses Option C:**

Display this warning verbatim:

> **⚠ SECURITY WARNING ⚠**
>
> The token you provide will:
> - Pass through this conversation
> - Be stored in the session transcript
> - Be visible in tool-command logs and process listings during persistence
> - Be visible to anyone with access to this conversation history
>
> **STRONGLY RECOMMENDED:** Choose Option B instead — it avoids putting your token in a transcript. The one-liner is designed to be run once in your own terminal, keeping the token out of this conversation.
>
> If you understand and still wish to proceed, provide your Context7 API key.

If the user provides the token:

1. **Validate the token format** — token must match `^[A-Za-z0-9_-]+$` (letters, digits, underscore, hyphen only). If validation fails:
   - Print: `ERROR: API key contains invalid characters. Must match ^[A-Za-z0-9_-]+$ without spaces or special chars.`
   - Do NOT persist. Stop here.

2. **Persist it to user-scope environment (Windows):** — EXAMPLE code

```powershell
# EXAMPLE: Validate and persist
# Validate first
$plainToken = Read-Host -Prompt 'Paste your Context7 API key' -AsSecureString
$ptr = [Runtime.InteropServices.Marshal]::SecureStringToCoTaskMemAlloc($plainToken)
try {
  $tokenValue = [Runtime.InteropServices.Marshal]::PtrToStringAuto($ptr)
  if ($tokenValue -notmatch '^[A-Za-z0-9_-]+$') {
    Write-Host "ERROR: API key contains invalid characters. Must match ^[A-Za-z0-9_-]+`$ without spaces or special chars." -ForegroundColor Red
  } else {
    [Environment]::SetEnvironmentVariable('CONTEXT7_API_KEY', $tokenValue, 'User')
    Write-Host "Saved CONTEXT7_API_KEY to the user environment. Step 5 verifies it."
  }
} finally {
  [Runtime.InteropServices.Marshal]::ZeroFreeCoTaskMemUnicode($ptr)
  Remove-Variable -Name tokenValue, plainToken -ErrorAction SilentlyContinue
}
```

**Critical:** Use `SetEnvironmentVariable` with scope `'User'`, NOT `setx` — `setx` truncates values longer than 1024 characters.

3. **Persist it to user-scope environment (macOS/Linux):** — EXAMPLE code

Detect the user's login shell and append to its profile (with guard to prevent duplicates):

```bash
# EXAMPLE: Option C - Validate and persist token (user provides in chat)
# EXAMPLE: Secure token capture and persistence (works on bash and zsh; read -s is a shell extension, not POSIX — dash/ash don't support it; note ksh's -s means "save to history", not silence — so this snippet is NOT safe under ksh)
printf 'Paste your Context7 API key: '
read -r -s C7KEY
printf '\n'
if ! printf '%s\n' "$C7KEY" | grep -E '^[A-Za-z0-9_-]+$' > /dev/null; then
  echo "ERROR: API key contains invalid characters. Must match ^[A-Za-z0-9_-]+$ without spaces or special chars." >&2
else
  SHELL_NAME=$(basename "$SHELL")
  case "$SHELL_NAME" in
    zsh)
      grep -q "^export CONTEXT7_API_KEY=" ~/.zshrc || printf 'export CONTEXT7_API_KEY="%s"\n' "$C7KEY" >> ~/.zshrc  # EXAMPLE: setup
      echo "Added to ~/.zshrc"
      ;;
    bash)
      grep -q "^export CONTEXT7_API_KEY=" ~/.bashrc || printf 'export CONTEXT7_API_KEY="%s"\n' "$C7KEY" >> ~/.bashrc  # EXAMPLE: setup
      grep -q "^export CONTEXT7_API_KEY=" ~/.bash_profile || printf 'export CONTEXT7_API_KEY="%s"\n' "$C7KEY" >> ~/.bash_profile  # EXAMPLE: setup
      echo "Added to ~/.bashrc and ~/.bash_profile"
      ;;
    *)
      echo "ERROR: Unknown shell: $SHELL_NAME. Manually add to your shell profile:" >&2
      echo 'export CONTEXT7_API_KEY=<your-key>   (replace <your-key> with your key)' >&2
      ;;
  esac
fi
unset C7KEY
```

**On macOS/Linux (fish):** — EXAMPLE code

```fish
# EXAMPLE: Option C - Validate and persist token (fish shell)
# EXAMPLE: Secure token capture and persistence
set -l c7key (read -s -P 'Paste your Context7 API key: ')
if printf '%s\n' "$c7key" | grep -E '^[A-Za-z0-9_-]+$' > /dev/null 2>&1
  if not set -q CONTEXT7_API_KEY; set -Ux CONTEXT7_API_KEY "$c7key"; end  # EXAMPLE: setup
  echo "Added to fish configuration"
else
  echo "ERROR: API key contains invalid characters. Must match ^[A-Za-z0-9_-]+ without spaces or special chars" >&2
end
set -e c7key
```

4. **SECURITY RULE:** After persisting, immediately proceed to Step 5. Never echo the token back in full — mask it to 4 leading characters only when confirming.

---

### Step 5: Verify the persisted value

**On Windows:**

```powershell
# Prints 'set (<first 4 characters>..., length <n>)' or 'unset'
$v = [Environment]::GetEnvironmentVariable('CONTEXT7_API_KEY','User'); if ($v) { 'set ({0}..., length {1})' -f $v.Substring(0, [Math]::Min(4, $v.Length)), $v.Length } else { 'unset' }
```

`unset` means the key was not found in user scope: check the command in Step 3 or Step 4.

**On macOS/Linux:**

Open a new terminal (do not use the current one — it won't see the new variable yet), then:

```bash
v="${CONTEXT7_API_KEY:-}"; if [ -n "$v" ]; then printf 'set (%s..., length %s)\n' "$(printf %s "$v" | cut -c1-4)" "${#v}"; else echo unset; fi
# 'set (...)' means verification passed.
# If it prints 'unset', check your shell profile and re-source it: source ~/.bashrc
# The line above is POSIX sh syntax. In fish, use: if set -q CONTEXT7_API_KEY; echo set; else; echo unset; end
```

Report verification with the line the command printed: the first 4 characters and the length, or `unset`.

---

### Step 6: Restart requirement

State clearly to the user:

> **A NEW TERMINAL AND A CLAUDE CODE RESTART are required before the context7 MCP server receives the new key.** Environment variables are captured when a process starts. Close your current terminal, open a fresh one, restart Claude Code, and the setup will take effect.

---

### Step 7: Summary and completion

Provide a short summary:

> **Setup Complete**
>
> **CONTEXT7_API_KEY:** [if set: set (first 4 characters and length, as the check printed them); if skipped: not set — keyless mode active]
>
> **Next steps:**
> 1. **Close your current terminal and open a new one** — environment variables are captured at process start.
> 2. **Restart Claude Code** — it reads the variable at start and sends it to `mcp.context7.com`.
>
> **To undo (remove this setting):**
>
> **Windows:**
> ```powershell
> [Environment]::SetEnvironmentVariable('CONTEXT7_API_KEY', $null, 'User')
> ```
>
> **macOS/Linux (bash/zsh):** — EXAMPLE undo commands
> ```bash
> # EXAMPLE: Remove the export lines from profile files (portable method)
> grep -v '^export CONTEXT7_API_KEY=' ~/.bashrc > ~/.bashrc.tmp && mv ~/.bashrc.tmp ~/.bashrc
> grep -v '^export CONTEXT7_API_KEY=' ~/.bash_profile > ~/.bash_profile.tmp && mv ~/.bash_profile.tmp ~/.bash_profile
> grep -v '^export CONTEXT7_API_KEY=' ~/.zshrc > ~/.zshrc.tmp && mv ~/.zshrc.tmp ~/.zshrc
> ```
>
> **Fish:** — EXAMPLE undo commands
> ```fish
> # EXAMPLE: Remove environment variables
> set -e CONTEXT7_API_KEY
> ```

---

## Security rules (non-negotiable)

- **Validate all inputs before persistence:**
  - **CONTEXT7_API_KEY token:** Must match `^[A-Za-z0-9_-]+$` (alphanumeric, underscore, hyphen only). Reject any token containing spaces, special characters, or metacharacters. Refuse persistence and display an error message if validation fails.
- **Never** print a found token in full. The check commands compute the mask (first 4 characters and length) themselves; never run a command that prints the value.
- **Never** persist tokens or secrets to any file in any project directory.
- **Never** write tokens to `settings.json`, `.mcp.json`, or configuration files.
- **Never** put tokens in Claude Code's session without explicit warning — warn the user first if Option C is chosen.
- **Prevent duplicate lines** in shell profiles by checking if the export line already exists before appending (using grep with `||` guard).
- **Clean up sensitive buffers:** On Windows, wrap SecureString marshalling in try/finally and call `Marshal.ZeroFreeCoTaskMemUnicode` or clear the variable with `Remove-Variable`.
- The plugin config references `CONTEXT7_API_KEY` by name only; the variable's **value** must live in the system's user-scope environment store (Windows registry or shell profile).
