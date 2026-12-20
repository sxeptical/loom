# loom

Zero-dependency, pure-Lua AI coding assistant for Neovim (`>= 0.10`), bringing three complementary workflows directly into your buffers without external plugins or background servers:

1. **Copilot-style Inline Ghost Text** — Debounced fill-in-the-middle (FIM) completions streamed as virtual text at the cursor, with full, word-by-word, or line-by-line acceptance.
2. **Live Streaming Prompt-to-Edit** — Select lines (or stay on the current line), describe a change in a cursor-anchored floating prompt, and watch the edit stream live into your buffer with inline diff review (`ga` accept, `gr` reject, `gf` refine).
3. **Interactive Multi-File Agent Mode** — A right-hand chat sidebar (`loom://chat` + `loom://input`) backed by an iterative tool-calling loop that reads unsaved buffers, searches your workspace, inspects live Neovim diagnostics, stages inline diffs across files, and runs shell commands with explicit confirmation.

Preconfigured out of the box for **OpenCode Go** (`deepseek-v4.1-flash`), with first-class adapters for **OpenAI**, **Anthropic**, **Gemini**, and local **Ollama**.

---

## Requirements

- Neovim `>= 0.10`
- `curl` available in `PATH` (for HTTP & SSE streaming)
- Optional: `rg` ([ripgrep](https://github.com/BurntSushi/ripgrep)) for faster agent `grep` searches (falls back automatically to pure Lua)

---

## Quickstart with OpenCode Go

`loom` defaults to **OpenCode Go** (`https://opencode.ai/inference/go/openai/v1`), using `deepseek-v4.1-flash` for edits and agent chat, and `deepseek-v4.1-flash-fast` for low-latency inline ghost completions.

1. Authenticate with OpenCode Go using any of:
   - **Inside Neovim**: run `:LoomAuth` (saves your key locally to `stdpath("data")/loom/auth.json` with `0600` permissions).
   - **OpenCode CLI**: if you are already logged in via the OpenCode CLI (`~/.local/share/opencode/auth.json`), `loom` auto-detects it for `opencode_go` with zero extra setup.
   - **Environment variable**:

```sh
export OPENCODE_API_KEY="your-opencode-api-key"
```

2. Try `loom` immediately without touching your existing Neovim config using the bundled standalone init script:

```sh
cd /Users/steventok/documents/code/lua/loom
nvim -u scripts/minimal_init.lua README.md
```

3. Inside Neovim:
   - Run `:LoomStatus` to verify the active provider, models, and API key status.
   - Run `:LoomModels` (or `:LoomModels completion` / `:LoomModels all`) to fetch live models from `https://opencode.ai/inference/go/v1/models` and switch on the fly in an interactive floating model picker (highlighting the active model with `LoomActiveModel`, with `j`/`k` navigation and `/` filtering). Selections are automatically persisted across Neovim restarts in `stdpath("data")/loom/state.json`.
   - Start typing in Insert mode to receive ghost-text suggestions (`<Tab>` to accept, `<M-Right>` next word, `<M-Down>` next line, `<C-e>` dismiss).
   - Visually select lines and press `<leader>ae` (or run `:LoomEdit`) to stream an inline edit (with `LoomSelection` keeping your range highlighted while prompting), then press `ga` to accept, `gr` to reject, or `gf` to refine; or run `:'<,'>LoomComplete` to autocomplete a selected stub/comment directly.
   - Press `<leader>ac` in Normal mode (or `:LoomChat`) to open the multi-file agent sidebar, or press `<leader>ac` in Visual mode (`:'<,'>LoomChat [prompt]`) to attach the highlighted selection and its diagnostics to your chat prompt.

---

## Installation

### `lazy.nvim`

Standard GitHub spec:

```lua
{
  "your-org/loom",
  event = "VeryLazy",
  opts = {
    -- Defaults to OpenCode Go (OPENCODE_API_KEY).
    -- Override provider/models/keymaps here if desired.
  },
}
```

Local checkout (for immediate testing):

```lua
{
  dir = "/Users/steventok/documents/code/lua/loom",
  name = "loom",
  event = "VeryLazy",
  opts = {},
}
```

### `vim.pack` (Neovim 0.12+)

```lua
vim.pack.add({
  "https://github.com/your-org/loom",
})

require("loom").setup({})
```

---

## Configuration & Providers

Calling `require("loom").setup(opts)` deep-merges your overrides onto the defaults below. Localhost endpoints (`localhost`, `127.0.0.1`, `0.0.0.0`, `[::1]`, `*.local`) do not require an API key.

### Authentication & API Key Resolution

`loom` resolves a provider's API key in the following precedence order:

1. **Explicit config (`config`)** — `providers.<name>.api_key` (a `function()` returning a key, or a string).
2. **Local `loom` auth file (`auth_file`)** — saved via `:LoomAuth` at `stdpath("data")/loom/auth.json` (parent directory `0700`, file `0600`; override path with `auth_file`). Takes precedence over shell environment variables so `:LoomAuth` takes effect immediately.
3. **Environment variable (`env`)** — `vim.env[providers.<name>.api_key_env]`.
4. **OpenCode CLI fallback (`opencode_cli`)** — for `opencode_go`, automatically reads `$XDG_DATA_HOME/opencode/auth.json` (default `~/.local/share/opencode/auth.json`; override path with `opencode_auth_file`).

All resolved and saved keys are automatically sanitized (stripping bracketed-paste / ANSI escapes, BOM/zero-width chars, surrounding quotes, and an accidental `Bearer ` prefix) and validated against control characters or internal whitespace.

Manage local credentials directly from Neovim without putting secrets in your dotfiles:

- `:LoomAuth` — pick a configured provider via `vim.ui.select` and enter the key securely via `inputsecret()`, printing a masked confirmation (`prefix...suffix (N chars)`).
- `:LoomAuth <provider>` — prompt for and store a key for `<provider>` (normalizes hyphens to underscores, e.g. `:LoomAuth opencode-go` -> `opencode_go`).
- `:LoomAuth status` — show each provider's auth status and source (`config`, `auth_file`, `env`, `opencode_cli`) without ever printing raw keys.
- `:LoomAuth logout [provider]` — remove the stored key for `[provider]` (defaults to the active provider), falling back to `env` or `opencode_cli` if present.
- `:LoomAuth clear [provider|all]` — remove a provider's stored key, or `all` to clear every entry in `auth.json`.

### Model Selection Persistence

Model selections made via `:LoomModels` (or `require("loom.config").set_model()`) are automatically persisted across Neovim restarts to `stdpath("data")/loom/state.json`:

- Override the file path with top-level `state_file = "/path/to/state.json"`, or set `state_file = false` to disable loading and saving persisted state.
- Any `providers.<name>.model` or `providers.<name>.completion_model` explicitly set in `require("loom").setup(opts)` takes precedence over the persisted value for that field.

### OpenCode Go (default)

```lua
require("loom").setup({
  provider = "opencode_go",
  providers = {
    opencode_go = {
      adapter = "openai",
      base_url = "https://opencode.ai/inference/go/openai/v1",
      models_url = "https://opencode.ai/inference/go/v1/models",
      api_key_env = "OPENCODE_API_KEY",
      model = "deepseek-v4.1-flash",
      completion_model = "deepseek-v4.1-flash-fast",
    },
  },
})
```

### OpenAI

```lua
-- export OPENAI_API_KEY="sk-..."
require("loom").setup({
  provider = "openai",
  providers = {
    openai = {
      adapter = "openai",
      base_url = "https://api.openai.com/v1",
      api_key_env = "OPENAI_API_KEY",
      model = "gpt-4o",
      completion_model = "gpt-4o-mini",
    },
  },
})
```

### Anthropic

```lua
-- export ANTHROPIC_API_KEY="sk-ant-..."
require("loom").setup({
  provider = "anthropic",
  providers = {
    anthropic = {
      adapter = "anthropic",
      base_url = "https://api.anthropic.com/v1",
      api_key_env = "ANTHROPIC_API_KEY",
      model = "claude-sonnet-4-20250514",
      completion_model = "claude-haiku-4-5-20251001",
    },
  },
})
```

### Gemini

```lua
-- export GEMINI_API_KEY="..."
require("loom").setup({
  provider = "gemini",
  providers = {
    gemini = {
      adapter = "gemini",
      base_url = "https://generativelanguage.googleapis.com/v1beta",
      api_key_env = "GEMINI_API_KEY",
      model = "gemini-2.5-pro",
      completion_model = "gemini-2.5-flash",
    },
  },
})
```

### Local Ollama (no API key needed)

```lua
require("loom").setup({
  provider = "ollama",
  providers = {
    ollama = {
      adapter = "openai",
      base_url = "http://localhost:11434/v1",
      model = "qwen2.5-coder:14b",
      completion_model = "qwen2.5-coder:3b",
    },
  },
})
```

### Full Default Options

```lua
require("loom").setup({
  provider = "opencode_go",
  providers = {
    opencode_go = {
      adapter = "openai",
      base_url = "https://opencode.ai/inference/go/openai/v1",
      models_url = "https://opencode.ai/inference/go/v1/models",
      api_key_env = "OPENCODE_API_KEY",
      model = "deepseek-v4.1-flash",
      completion_model = "deepseek-v4.1-flash-fast",
    },
    openai = {
      adapter = "openai",
      base_url = "https://api.openai.com/v1",
      api_key_env = "OPENAI_API_KEY",
      model = "gpt-4o",
      completion_model = "gpt-4o-mini",
    },
    anthropic = {
      adapter = "anthropic",
      base_url = "https://api.anthropic.com/v1",
      api_key_env = "ANTHROPIC_API_KEY",
      model = "claude-sonnet-4-20250514",
      completion_model = "claude-haiku-4-5-20251001",
    },
    gemini = {
      adapter = "gemini",
      base_url = "https://generativelanguage.googleapis.com/v1beta",
      api_key_env = "GEMINI_API_KEY",
      model = "gemini-2.5-pro",
      completion_model = "gemini-2.5-flash",
    },
  },
  ghost = {
    enabled = true,
    debounce_ms = 150,
    max_prefix_lines = 60,
    max_suffix_lines = 20,
    max_tokens = 128,
    keymaps = {
      accept = "<Tab>",
      accept_word = "<M-Right>",
      accept_line = "<M-Down>",
      dismiss = "<C-e>",
      trigger = "<M-\\>",
    },
  },
  inline_edit = {
    keymaps = {
      prompt = "<leader>ae",
      accept = "ga",
      reject = "gr",
      refine = "gf",
    },
  },
  agent = {
    width = 50,
    auto_approve = true,      -- enabled by default; set false to require confirmation
    keymaps = {
      toggle = "<leader>ac",
    },
  },
  timeout_ms = 60000,
  auth_file = nil,          -- defaults to stdpath("data")/loom/auth.json
  opencode_auth_file = nil, -- defaults to $XDG_DATA_HOME/opencode/auth.json
  state_file = nil,         -- defaults to stdpath("data")/loom/state.json (false to disable)
  debug = false,
})
```

---

## Commands

| Command | Arguments | Description |
| --- | --- | --- |
| `:LoomAuth` | `[provider\|status\|logout\|clear] [provider\|all]` | Manage locally stored API keys (`0600` `auth.json`), check auth status (`status`), or remove keys (`logout`/`clear`). |
| `:LoomModels` | `[chat\|completion\|all]` | Fetch available models from the active provider, open the floating model picker (`j`/`k` navigation, `/` filtering), and persist selections across restarts to `stdpath("data")/loom/state.json` (defaults to `chat`). |
| `:LoomStatus` | — | Display active provider, adapter, models, base URL, API key status & source, and subsystem states. |
| `:LoomToggleGhost` | — | Toggle inline ghost-text autocomplete on or off. |
| `:LoomComplete` | `[range]` | Manually trigger inline ghost-text completion at the cursor, or autocomplete a visual range via live streaming inline edit. |
| `:LoomEdit` | `[range] [prompt]` | Run inline prompt-to-edit on the current line or visual range; opens the floating prompt if `[prompt]` is omitted. |
| `:LoomAccept` | — | Accept the active inline edit diff in the current buffer. |
| `:LoomReject` | — | Reject the active inline edit diff and restore the original lines. |
| `:LoomRefine` | — | Open a follow-up prompt to refine the active inline edit. |
| `:LoomChat` | `[range] [prompt]` | Toggle the agent chat sidebar, send `[prompt]` directly, or attach a visual range (code + diagnostics) to the next prompt. |
| `:LoomChatReset` | — | Reset the agent chat session and clear the transcript. |
| `:LoomChatStop` | — | Stop the active agent generation. |
| `:LoomAuto` | `[on\|off\|toggle\|status]` | Toggle or inspect agent auto-approve mode (defaults to `toggle`; enabled by default via `agent.auto_approve = true`). When enabled, `run_command` skips confirmation and `edit_buffer` applies edits live (undoable via `u`). Disable via `:LoomAuto off`, `A` in chat, or `agent = { auto_approve = false }`. |

---

## Keymaps

### Ghost Text (Insert Mode)

`<Tab>`, `<M-Right>`, `<M-Down>`, and `<C-e>` fall through cleanly to their normal Neovim behavior when no ghost suggestion is active.

| Keymap | Mode | Action | Config Key |
| --- | --- | --- | --- |
| `<Tab>` | `i` | Accept full ghost suggestion | `ghost.keymaps.accept` |
| `<M-Right>` | `i` | Accept next word of ghost suggestion | `ghost.keymaps.accept_word` |
| `<M-Down>` | `i` | Accept next line of ghost suggestion | `ghost.keymaps.accept_line` |
| `<C-e>` | `i` | Dismiss suggestion / cancel pending request | `ghost.keymaps.dismiss` |
| `<M-\>` | `i` | Manually trigger ghost completion | `ghost.keymaps.trigger` |

### Inline Edit & Diff Review

Diff review keymaps (`ga`, `gr`, `gf`) are attached buffer-locally while an edit is streaming or under review, and any previous buffer-local mappings are restored automatically once accepted or rejected. Once streaming finishes, a color-coded inline review indicator (`✓ Loom: Yes [ga] │ ✗ No [gr] │ ↻ Refine [gf]`) stays displayed above the edited region until accepted or rejected.

| Keymap | Mode | Scope | Action | Config Key |
| --- | --- | --- | --- | --- |
| `<leader>ae` | `n`, `x` | Global | Open inline edit prompt for line or visual selection | `inline_edit.keymaps.prompt` |
| `ga` | `n` | Buffer (review) | Accept inline edit diff | `inline_edit.keymaps.accept` |
| `gr` | `n` | Buffer (review) | Reject inline edit diff and restore original lines | `inline_edit.keymaps.reject` |
| `gf` | `n` | Buffer (review) | Refine active inline edit with a follow-up prompt | `inline_edit.keymaps.refine` |

### Floating Prompt Window

| Keymap | Mode | Action |
| --- | --- | --- |
| `<CR>` | `n`, `i` | Submit prompt |
| `<S-CR>` / `<C-j>` | `i` | Insert newline |
| `<Esc>` / `q` | `n` | Cancel and close prompt |
| `<C-c>` | `n`, `i` | Cancel and close prompt |
| `<Up>` / `<Down>` | `n` | Previous / next prompt history entry |
| `<C-p>` / `<C-n>` | `i` | Previous / next prompt history entry |

### Floating Model Picker (`:LoomModels`)

Opens centered with the active model highlighted (`● <model>  [active]` via `LoomActiveModel`) and pre-focused.

| Keymap | Mode | Action |
| --- | --- | --- |
| `j` / `k` / `<Down>` / `<Up>` | `n` | Move selection |
| `/` / `f` | `n` | Filter models (case-insensitive substring match) |
| `c` / `<BS>` | `n` | Clear active filter and return cursor to active model |
| `<CR>` | `n` | Select highlighted model |
| `<Esc>` | `n` | Clear active filter if filtered, otherwise close picker |
| `q` / `<C-c>` | `n` | Close picker without changing model |

### Agent Chat Sidebar

| Keymap | Mode | Scope | Action | Config Key |
| --- | --- | --- | --- | --- |
| `<leader>ac` | `n` | Global | Toggle agent chat sidebar | `agent.keymaps.toggle` |
| `<leader>ac` | `x` | Global | Open agent chat with visual selection attached | `agent.keymaps.toggle` |
| `<CR>` | `n`, `i` | `loom://input` | Send prompt to agent | — |
| `<S-CR>` / `<C-j>` | `i` | `loom://input` | Insert newline in prompt | — |
| `<C-c>` | `n`, `i` | `loom://input` | Stop active agent generation | — |
| `q` | `n` | `loom://input` | Close sidebar | — |
| `q` | `n` | `loom://chat` | Close sidebar | — |
| `R` | `n` | `loom://chat` | Reset agent session and clear transcript | — |
| `A` | `n` | `loom://chat` | Toggle agent auto-approve mode | — |
| `i` / `a` / `I` / `o` / `O` / `<CR>` | `n` | `loom://chat` | Jump to `loom://input` and enter Insert mode | — |
| `<C-c>` | `n` | `loom://chat` | Stop active agent generation | — |

---

## Built-in Agent Tools

All file and command tools enforce workspace containment relative to the active Neovim working directory.

| Tool | Parameters | Description |
| --- | --- | --- |
| `read_file` | `path` (required), `start_line`, `end_line` | Reads unsaved Neovim buffers first, then disk; returns 1-indexed numbered lines (capped at 300 lines per call by default). |
| `list_files` | `dir` (default `.`), `max_depth` (default `10`) | Lists workspace files recursively, skipping `.git`, `node_modules`, and `.DS_Store` (capped at 200 entries by default). |
| `grep` | `pattern` (required), `path` (default `.`) | Searches workspace files via `rg` (with pure-Lua fallback) and returns `relpath:lnum:line` matches (capped at 100 matches). |
| `get_diagnostics` | `path` (optional) | Reads live Neovim diagnostics for a specific file buffer or across all loaded normal buffers. |
| `edit_buffer` | `path`, `start_line`, `end_line`, `new_content` | Applies edits live immediately when Auto Mode (`:LoomAuto` / `agent.auto_approve`, **on by default**) is enabled (still undoable via `u`), or stages a live inline diff on a file buffer in Neovim for review (`ga` accept / `gr` reject) when disabled via `agent = { auto_approve = false }`, `:LoomAuto off`, or `A` in chat. Set `end_line = start_line - 1` for pure insertion or `new_content = ""` for deletion. |
| `run_command` | `command` (required), `cwd` (optional) | Runs a shell command via `sh -c` immediately without prompting when Auto Mode (`:LoomAuto` / `agent.auto_approve`, **on by default**) is enabled, or after explicit user confirmation (`vim.fn.confirm`) when disabled via `agent = { auto_approve = false }`, `:LoomAuto off`, or `A` in chat, with a 30s timeout and 8 KiB output cap. |

---

## Highlight Groups

All highlight groups are defined with `default = true` and re-applied on `ColorScheme`, so your colorscheme or custom `nvim_set_hl` calls override them cleanly.

| Highlight Group | Default Link | Usage |
| --- | --- | --- |
| `LoomGhost` | `Comment` | Inline ghost-text completion virtual text |
| `LoomDiffAdd` | `DiffAdd` | Added or modified lines in inline diff review |
| `LoomDiffDelete` | `DiffDelete` | Deleted original lines rendered as virtual lines |
| `LoomStatus` | `StatusLine` | Inline status indicator virtual text |
| `LoomPromptBorder` | `FloatBorder` | Border of the floating prompt and picker windows |
| `LoomPromptTitle` | `Title` | Title of the floating prompt and picker windows |
| `LoomActiveModel` | `DiagnosticOk` | Active model line in the floating `:LoomModels` picker |
| `LoomActiveBadge` | `DiagnosticOk` | Active badge (`[active]`) in the floating `:LoomModels` picker |
| `LoomPickerFilter` | `Search` | Matched filter substring in the floating `:LoomModels` picker |
| `LoomSelection` | `Visual` | Highlighted target lines while the floating inline edit prompt is open |
| `LoomReviewAccept` | `DiagnosticOk` | `Yes [<key>]` action in the inline diff review indicator |
| `LoomReviewReject` | `DiagnosticError` | `✗ No [<key>]` action in the inline diff review indicator |
| `LoomReviewRefine` | `DiagnosticInfo` | `↻ Refine [<key>]` action in the inline diff review indicator |
| `LoomChatNormal` | `NormalFloat` | Background and text of the agent chat and input sidebar panes |
| `LoomChatWinbar` | `Title` | Title accent in the chat header and prompt divider winbars |
| `LoomChatUser` | `Function` | User role header (`## You`) and shortcut keys in the chat sidebar |
| `LoomChatAssistant` | `DiagnosticOk` | Assistant role header (`## Loom`) and thinking indicator |
| `LoomChatTool` | `Comment` | Tool call log lines (`> Tool: ...`) in the chat transcript |
| `LoomChatToolOk` | `DiagnosticOk` | Success checkmark (`✓`) on completed tool call lines |
| `LoomChatToolErr` | `DiagnosticError` | Failure icon (`✗`) and error lines in the chat transcript |
| `LoomChatDivider` | `FloatBorder` | Horizontal turn and welcome-card dividers in the chat sidebar |
| `LoomChatPlaceholder` | `Comment` | Virtual placeholder text in the empty chat prompt input pane |
| `LoomChatAutoBadge` | `DiagnosticWarn` | `[AUTO]` mode badge, selection badge, and running tool indicator |

---

## Statusline & `lualine.nvim` Integration

`require("loom").status()` returns a concise single-line string safe for statuslines (e.g. `loom: opencode_go/deepseek-v4.1-flash [ghost:idle, key:configured]`, appending `edit:streaming`/`edit:review`, `agent:running`/`agent:tool`, and `auto:on` while active).

### `lualine.nvim`

```lua
require("lualine").setup({
  sections = {
    lualine_x = {
      {
        function()
          return require("loom").status()
        end,
        cond = function()
          return package.loaded["loom"] ~= nil
        end,
      },
      "encoding",
      "fileformat",
      "filetype",
    },
  },
})
```

### Native `'statusline'`

```lua
vim.o.statusline = "%f %m %= %{v:lua.require('loom').status()} %l:%c"
```

---

## Running Tests & Help Tags

Run the headless test suite (all specs run offline with deterministic fakes):

```sh
make test
```

Run a specific spec file:

```sh
make test FILES=tests/agent_tools_spec.lua
```

Regenerate Vimdoc help tags:

```sh
make helptags
```

Inside Neovim, open the built-in documentation with `:help loom.txt`.
