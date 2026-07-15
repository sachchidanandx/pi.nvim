# pi.nvim

Neovim integration for the [pi](https://pi.dev) coding agent — a direct
replacement for the [claudecode.nvim](https://github.com/coder/claudecode.nvim)
workflow you already love.

> Run **pi in one tmux pane** and **Neovim in another**. `pi.nvim` links them
> over a **Unix domain socket** so you can push files, buffers, and visual
> selections straight into pi's context **without leaving Neovim or using pi's
> `@` fuzzy finder.**

```
 ┌─────────────────┐    Unix domain socket     ┌─────────────────┐
 │     Neovim      │ ─────────────────────────► │       pi        │
 │  (pi.nvim)      │   add / send / prompt      │ (nvim-bridge    │
 │                 │ ◄─────────────────────────  │   extension)    │
 │                 │   agent tools query nvim   │                 │
 └─────────────────┘  (single full-duplex conn) └─────────────────┘
```

## How it works

1. **`pi`** runs in its own tmux pane with the `nvim-bridge` extension loaded.
   The extension listens on a Unix domain socket at
   `~/.pi/agent/nvim-bridge/<pid>.sock` and writes a sidecar
   `<pid>.sock.meta` JSON file (`{ pid, startedAt, cwd, model, label }`).
2. **Neovim** runs in another pane with `pi.nvim`. Press **`<leader>al`**
   (`:PiLink`) to list all running pi sessions and pick one. nvim connects to
   that socket and runs a short handshake; the single connection then carries
   traffic in **both** directions.
3. You press `<leader>ab` in Neovim → the current buffer is pushed into pi's
   context. Press `<leader>as` in visual mode → the selection is pushed. Then
   type your question in pi.

This mirrors claudecode.nvim's "external terminal" workflow but uses a single
lightweight socket instead of two HTTP servers + lock files + bearer tokens.

## Requirements

- [pi](https://pi.dev) `>= 0.80` (`npm i -g @earendil-works/pi-coding-agent`)
- Neovim `>= 0.10` (uses `vim.uv`, `vim.system`, `vim.json`)
- **macOS or Linux** (Unix domain sockets; Windows is not supported)
- No `curl` needed — communication is over a socket.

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
# you should see: {"method":"setStatus","statusKey":"nvim-bridge","statusText":"nvim-bridge pid=..."}
ls ~/.pi/agent/nvim-bridge/
# <pid>.sock  <pid>.sock.meta
```

### 2. Install the Neovim plugin

With your plugin manager (lazy.nvim example, see [`dev-config.lua`](dev-config.lua)):

```lua
return {
  "sachchidanandx/pi.nvim",
  opts = {
    send_behavior = "context",  -- "context" (no turn) or "prompt" (triggers a turn)
    selection = { track = false, debounce_ms = 150 },
  },
  keys = {
    { "<leader>a", "", desc = "+ai", mode = { "n", "v" } },
    { "<leader>al", "<cmd>PiLink<cr>", desc = "Link to a pi session" },
    { "<leader>ac", "<cmd>PiStatus<cr>", desc = "pi Status" },
    { "<leader>ab", "<cmd>PiAdd %<cr>", desc = "Add current buffer to pi" },
    { "<leader>as", "<cmd>PiSend<cr>", mode = "v", desc = "Send selection to pi" },
    { "<leader>ap", "<cmd>PiPrompt<cr>", mode = "v", desc = "Prompt pi with selection" },
  },
}
```

### 3. Use it

1. Start `pi` in a tmux pane (any project).
2. Open Neovim in another pane.
3. Press **`<leader>al`** and pick the pi session to link to.
4. `<leader>ab` adds the current buffer to pi; `<leader>as` sends a selection.
5. Switch to pi and type your question — the context is already there.

## Commands

| Command        | Description                                                    |
| -------------- | -------------------------------------------------------------- |
| `PiLink`       | Pick a running pi session and link to it (the entry point)     |
| `PiStop`       | Unlink from pi                                                 |
| `PiStatus`     | Show link status                                               |
| `PiAdd [file]` | Add a file/buffer to pi's context (no turn)                    |
| `PiSend`       | (Visual) Send selection to pi. Optional arg `context`/`prompt` |
| `PiPrompt`     | Send a message to pi that triggers a turn                      |

## Configuration

| Key                     | Default                                                         | Description                                         |
| ----------------------- | --------------------------------------------------------------- | --------------------------------------------------- |
| `send_behavior`         | `"context"`                                                     | `PiSend` behavior: `context` (no turn) or `prompt`  |
| `socket_dir`            | `~/.pi/agent/nvim-bridge` or `$PI_CODING_AGENT_DIR/nvim-bridge` | Directory holding pi `*.sock` + `*.sock.meta`       |
| `request_timeout_ms`    | `10000`                                                         | Timeout for a request awaiting a reply              |
| `max_payload_bytes`     | `8388608` (8 MiB)                                               | Max frame payload size                              |
| `selection.track`       | `false`                                                         | Push live cursor/selection changes to pi            |
| `selection.debounce_ms` | `150`                                                           | Debounce for selection tracking                     |
| `default_prompt`        | see config                                                      | Wrapping text used when `send_behavior = "prompt"`  |
| `log_level`             | `"info"`                                                        | `debug`/`info`/`warn`/`error`                       |

> The old `auto_select`, `auto_start_server`, `server.*`, and `lock_dir` keys
> are removed by the socket transport. Passing them logs a warning. `lock_dir`
> is silently migrated to `socket_dir`.

## Agent tools (pi side)

The extension registers these tools so the LLM can reach into Neovim over the
**same socket**:

- **`get_latest_selection`** — the most recent selection the user made in nvim.
- **`get_nvim_state`** — cwd, active buffer, and all open buffers.
- **`get_diagnostics`** — LSP diagnostics currently shown in nvim.
- **`open_in_nvim`** — open a file in nvim at an optional line/column.

These require a linked Neovim (`:PiLink`).

## Multiple pi sessions

If you run several pi instances (e.g. different projects), each writes its own
`<pid>.sock` + `<pid>.sock.meta`. Use **`:PiLink` (`<leader>al`)** to list and
pick which one Neovim links to. Stale socket/meta files from crashed sessions
are cleaned up lazily when the picker opens.

## Security

- Sockets bind to the filesystem only (`AF_UNIX`); no network exposure.
- The socket directory is `0700`; only the same OS user can reach the socket
  path. Peer-credential checks (`SO_PEERCRED` / `LOCAL_PEERCRED`) are applied
  best-effort where available.
- No bearer tokens — the socket directory permissions are the auth gate.

## Project layout

```
pi.nvim/
├── lua/pinvim/
│   ├── init.lua        # setup, commands, keymaps, selection tracking
│   ├── config.lua      # defaults + apply()
│   ├── sessions.lua    # discover *.sock + *.sock.meta, picker
│   ├── socket.lua      # vim.uv pipe: length-prefixed framing
│   ├── protocol.lua    # envelope encode/decode, id correlation, timeouts
│   ├── bridge.lua      # persistent connection + both-direction dispatch
│   ├── selection.lua   # visual selection extraction
│   └── utils.lua       # logging, json, paths, big-endian framing helpers
├── plugin/pinvim.lua   # lazy-load guard
├── pi-extension/
│   └── nvim-bridge.ts  # the pi extension (socket server + tools + meta file)
├── docs/
│   └── socket-transport-design.md   # full design doc
└── dev-config.lua      # example lazy.nvim config
```

## Wire protocol (summary)

Length-prefixed frames: `[4-byte big-endian length][UTF-8 JSON]`. Envelopes:

```
{"id":1,"method":"add","params":{...}}          request
{"method":"selection","params":{...}}           notification (no reply)
{"id":1,"ok":true,"result":{...}}               success reply
{"id":1,"ok":false,"error":{"code":"...","message":"..."}}   error reply
```

Version is negotiated once at handshake (strict; mismatch closes the
connection). See [`docs/socket-transport-design.md`](docs/socket-transport-design.md)
for the full specification.

## Differences from claudecode.nvim

| claudecode.nvim                        | pi.nvim                                             |
| -------------------------------------- | --------------------------------------------------- |
| WebSocket server + Claude lock file    | Unix domain socket + `*.sock`/`*.sock.meta` files   |
| Claude's WebSocket MCP variant         | Plain length-prefixed JSON over one full-duplex socket |
| `at_mentioned` / `selection_changed`   | `add` / `send` / `selection` messages               |
| Diff accept/deny (`openDiff` blocking) | Use pi's native review; `open_in_nvim` to jump      |
| `terminal.provider = "none"`           | No terminal provider — you run pi yourself          |

## License

MIT
