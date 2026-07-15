# pi.nvim

Neovim integration for the [pi](https://pi.dev) coding agent — a direct
replacement for the [claudecode.nvim](https://github.com/coder/claudecode.nvim)
workflow you already love.

> Run **pi in one tmux pane** and **Neovim in another**. `pi.nvim` links them so
> you can push files, buffers, and visual selections straight into pi's context
> **without leaving Neovim or using pi's `@` fuzzy finder.**

```
 ┌─────────────────┐    lock file + HTTP     ┌─────────────────┐
 │     Neovim      │ ──────────────────────► │       pi        │
 │  (pi.nvim)      │   add / send / prompt   │ (nvim-bridge    │
 │                 │ ◄──────────────────────  │   extension)    │
 │  callback server│   tools query nvim      │                 │
 └─────────────────┘                          └─────────────────┘
```

## How it works

1. **`pi`** runs in its own tmux pane with the `nvim-bridge` extension loaded.
   The extension starts a localhost HTTP server and writes a discovery lock
   file to `~/.pi/agent/nvim-bridge/<port>.lock`.
2. **Neovim** runs in another pane with `pi.nvim`. On startup it reads the lock
   file, links to pi, and starts its own tiny callback server so pi's agent
   tools can query Neovim (open files, diagnostics, current selection).
3. You press `<leader>ab` in Neovim → the current buffer is pushed into pi's
   context. Press `<leader>as` in visual mode → the selection is pushed. Then
   type your question in pi.

This mirrors claudecode.nvim's `provider = "none"` mode (external terminal,
lock-file discovery) but speaks idiomatic pi instead of Claude's WebSocket MCP
variant.

## Requirements

- [pi](https://pi.dev) `>= 0.80` (`npm i -g @earendil-works/pi-coding-agent`)
- Neovim `>= 0.10` (uses `vim.uv`, `vim.system`, `vim.json`)
- `curl` on `$PATH` (used for the nvim → pi HTTP client)

## Setup

### 1. Install the pi extension

Symlink (or copy) the extension into pi's extensions directory so pi
auto-discovers it:

```bash
mkdir -p ~/.pi/agent/extensions
ln -sfn /path/to/pi.nvim/pi-extension/nvim-bridge.ts \
        ~/.pi/agent/extensions/nvim-bridge.ts
```

Verify it loads:

```bash
pi --mode rpc --no-session --verbose   # then Ctrl+C
# you should see: {"method":"setStatus","statusKey":"nvim-bridge","statusText":"nvim-bridge :<port>"}
ls ~/.pi/agent/nvim-bridge/
```

### 2. Install the Neovim plugin

With your plugin manager (lazy.nvim example, see [`dev-config.lua`](dev-config.lua)):

```lua
return {
  "sachchidanandx/pi.nvim",
  opts = {
    send_behavior = "context",  -- "context" (no turn) or "prompt" (triggers a turn)
    auto_start_server = true,
    auto_select = "cwd",
  },
  keys = {
    { "<leader>a", "", desc = "+ai", mode = { "n", "v" } },
    { "<leader>ac", "<cmd>PiStatus<cr>", desc = "pi Status" },
    { "<leader>ab", "<cmd>PiAdd %<cr>", desc = "Add current buffer to pi" },
    { "<leader>as", "<cmd>PiSend<cr>", mode = "v", desc = "Send selection to pi" },
    { "<leader>aP", "<cmd>PiSelect<cr>", desc = "Select pi session" },
  },
}
```

### 3. Use it

1. Start `pi` in a tmux pane (any project).
2. Open Neovim in another pane in the same directory.
3. `<leader>ab` adds the current buffer to pi; `<leader>as` sends a selection.
4. Switch to pi and type your question — the context is already there.

## Commands

| Command        | Description                                                    |
| -------------- | -------------------------------------------------------------- |
| `PiStart`      | Start the nvim callback server and link to pi                  |
| `PiStop`       | Stop the bridge                                                |
| `PiStatus`     | Show link + server status                                      |
| `PiSelect`     | Pick which pi session to link (when multiple are running)      |
| `PiAdd [file]` | Add a file/buffer to pi's context (no turn)                    |
| `PiSend`       | (Visual) Send selection to pi. Optional arg `context`/`prompt` |
| `PiPrompt`     | Send a message to pi that triggers a turn                      |

## Configuration

| Key                     | Default                                                         | Description                                         |
| ----------------------- | --------------------------------------------------------------- | --------------------------------------------------- |
| `send_behavior`         | `"context"`                                                     | `PiSend` behavior: `context` (no turn) or `prompt`  |
| `auto_start_server`     | `true`                                                          | Start nvim callback server on setup                 |
| `auto_select`           | `"cwd"`                                                         | Auto-pick pi session: `"cwd"`, `"recent"`, or `nil` |
| `lock_dir`              | `~/.pi/agent/nvim-bridge` or `$PI_CODING_AGENT_DIR/nvim-bridge` | Lock file dir                                       |
| `server.enabled`        | `true`                                                          | Run the nvim callback server (for pi tools)         |
| `server.port`           | `0`                                                             | `0` = random port                                   |
| `selection.track`       | `false`                                                         | Push live cursor/selection changes to pi            |
| `selection.debounce_ms` | `150`                                                           | Debounce for selection tracking                     |
| `default_prompt`        | see config                                                      | Wrapping text used when `send_behavior = "prompt"`  |
| `log_level`             | `"info"`                                                        | `debug`/`info`/`warn`/`error`                       |

## Agent tools (pi side)

The extension registers these tools so the LLM can reach into Neovim:

- **`get_latest_selection`** — the most recent selection the user made in nvim.
- **`get_nvim_state`** — cwd, active buffer, and all open buffers.
- **`get_diagnostics`** — LSP diagnostics currently shown in nvim.
- **`open_in_nvim`** — open a file in nvim at an optional line/column.

These require Neovim's callback server to be running (`PiStart` / auto-start) and
registered with pi (happens automatically on link).

## Multiple pi sessions

If you run several pi instances (e.g. different projects), each writes its own
`<port>.lock`. Use `:PiSelect` to choose which one Neovim links to, or set
`auto_select = "cwd"` to auto-link the one matching Neovim's working directory.

## Security

- Both servers bind to `127.0.0.1` only.
- Every request is authenticated with a random bearer token written to the
  lock file (pi → nvim) / generated in nvim (nvim → pi).

## Project layout

```
pi.nvim/
├── lua/pinvim/
│   ├── init.lua        # setup, commands, keymaps, selection tracking
│   ├── config.lua      # defaults + apply()
│   ├── client.lua      # HTTP client -> pi (curl)
│   ├── lockfile.lua    # read ~/.pi/agent/nvim-bridge/*.lock
│   ├── server.lua      # vim.uv HTTP server (pi tools call back into nvim)
│   ├── selection.lua   # visual selection extraction
│   └── utils.lua       # logging, json, uuid, http, paths
├── plugin/pinvim.lua   # lazy-load guard
├── pi-extension/
│   └── nvim-bridge.ts  # the pi extension (HTTP server + tools + lock file)
└── dev-config.lua      # example lazy.nvim config
```

## Differences from claudecode.nvim

| claudecode.nvim                        | pi.nvim                                             |
| -------------------------------------- | --------------------------------------------------- |
| WebSocket server + Claude lock file    | HTTP server + `~/.pi/agent/nvim-bridge/` lock files |
| Claude's WebSocket MCP variant         | Plain HTTP JSON + pi extension tools                |
| `at_mentioned` / `selection_changed`   | `/add`, `/send`, `/selection` endpoints             |
| Diff accept/deny (`openDiff` blocking) | Use pi's native review; `open_in_nvim` to jump      |
| `terminal.provider = "none"`           | No terminal provider — you run pi yourself          |

## License

MIT
