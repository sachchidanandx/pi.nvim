# pi.nvim

Neovim integration for the [pi](https://pi.dev) coding agent — **embedded
edition**. Every Neovim instance spawns and owns **one pi session** (1:1)
running as a real terminal job inside Neovim. No tmux pane juggling, no
session picker, no context switching.

> The terminal shows the **genuine pi TUI** — pi.nvim never emulates or
> re-implements pi's interface. A private Unix socket carries context from
> Neovim straight into pi's own editor.

```
 ┌──────────────────────── Neovim ────────────────────────┐
 │  ┌────────────── pi terminal (float/split) ──────────┐ │
 │  │  pi --extension nvim-bridge.ts                    │ │
 │  │     ▲                                             │ │
 │  │     │ PI_NVIM_SOCK (private unix socket)          │ │
 │  └─────┼─────────────────────────────────────────────┘ │
 │   pinvim.bridge: add / send / prompt ─► pi's editor    │
 │                  ◄── agent tools (selection, state,    │
 │                       diagnostics, open_in_nvim)       │
 └──────────────────────────────────────────────────────────┘
```

## Workflow

1. **`<leader>as`** on a visual selection — the pi terminal pops up (float,
   or your configured split) with `@file:lines` + a fenced block prefilled
   in pi's editor. In normal mode it sends the current buffer; from the
   snacks explorer it sends the file under the cursor.
2. Finish typing your prompt in **real pi**, hit enter.
3. **`<C-/>`** hides the pi terminal. **`<leader>ac`** brings it back.
4. **`<leader>ac`** resumes the last session (`pi --continue`) when pi isn't
   running yet; **`<leader>an`** starts a fresh session.

The suggested `<C-/>` flow (see your `config/keymaps.lua` recipe below):

```
<leader>ac → open pi          <C-/> → hide pi
<C-/>     → open regular floating terminal
<C-/>     → hide it           <leader>ac → bring pi back
```

## Requirements

- [pi](https://pi.dev) `>= 0.80` (`npm i -g @earendil-works/pi-coding-agent`)
- Neovim `>= 0.10` (uses `vim.uv`, `vim.system`, `vim.json`)
- **macOS or Linux** (Unix domain sockets; Windows is not supported)
- No extension install needed — the plugin spawns pi with the bundled
  `pi-extension/nvim-bridge.ts` via `--extension`.

## Setup (lazy.nvim)

```lua
return {
  "sachchidanandx/pi.nvim",
  cmd = { "PiToggle", "PiResume", "PiNew", "PiRestart", "PiAdd", "PiSend", "PiPrompt", "PiStatus" },
  opts = {
    position = "float", -- "float" | "left" | "right" | "bottom" | "buffer"
  },
  keys = {
    { "<leader>a", "", desc = "+ai", mode = { "n", "v" } },
    { "<leader>ac", "<cmd>PiResume<cr>", desc = "pi: resume last session" },
    { "<leader>an", "<cmd>PiNew<cr>", desc = "pi: new session" },
    { "<leader>as", function() require("pinvim").send() end, mode = { "n", "v" }, desc = "pi: send selection / buffer" },
    { "<leader>ao", "<cmd>PiToggle<cr>", desc = "pi: toggle terminal" },
    { "<leader>ap", "<cmd>PiSend!<cr>", mode = "v", desc = "pi: prompt with selection (immediate turn)" },
    -- send the file under the cursor in a snacks.explorer picker
    {
      "<leader>as",
      function()
        if not Snacks then return end
        local p = Snacks.picker.get({ source = "explorer" })[1]
        local item = p and p.list:current()
        if item and item.file then require("pinvim").add(item.file) end
      end,
      desc = "pi: send file",
      ft = "snacks_picker_list",
    },
  },
}
```

See [`dev-config.lua`](dev-config.lua) for a full annotated example.

### `<C-/>` recipe (LazyVim `config/keymaps.lua`)

Hide the pi terminal if visible, otherwise toggle a regular floating
terminal:

```lua
local function hide_visible_floating_terminal()
  local ok, pinvim = pcall(require, "pinvim")
  if ok and pinvim.is_visible() then
    pinvim.hide()
    return true
  end
  for _, term in ipairs(Snacks.terminal.list()) do
    if term:is_floating() then
      term:hide()
      return true
    end
  end
  return false
end

vim.keymap.set({ "n", "t" }, "<c-/>", function()
  if not hide_visible_floating_terminal() then
    Snacks.terminal(nil, {
      cwd = LazyVim.root(),
      win = { position = "float", border = "rounded", backdrop = false },
    })
  end
end, { desc = "Terminal (Float Toggle)" })
```

## Commands

| Command       | Description                                                        |
| ------------- | ------------------------------------------------------------------ |
| `PiToggle`    | Toggle the pi terminal (spawns a new session on first use)         |
| `PiResume`    | Bring pi up, spawning with `--continue` if it's not running        |
| `PiNew`       | Start a brand-new pi session (restarts the job if running)         |
| `PiRestart`   | Restart the embedded pi process (same new/continue mode)           |
| `PiStatus`    | Show terminal + bridge status                                      |
| `PiAdd [file]`| Add a file to pi's editor as an `@ref` and reveal the terminal     |
| `PiSend[!]`   | Visual: send the selection (bang fires a turn). Normal: send buffer |
| `PiPrompt`    | Send a message directly to pi (triggers a turn)                    |

## Configuration

| Key                 | Default                                  | Description                                       |
| ------------------- | ---------------------------------------- | ------------------------------------------------- |
| `cmd`               | `"pi"`                                   | pi executable                                     |
| `pi_args`           | `{}`                                     | extra args appended to the pi command             |
| `cwd`               | LazyVim root / `getcwd()`                | working directory for pi (function)               |
| `position`          | `"float"`                                | `float` / `left` / `right` / `bottom` / `buffer`  |
| `float`             | `{ width=.85, height=.85, border=… }`    | float geometry (fractions of the editor)          |
| `split_size`        | `0.35`                                   | split width/height fraction for non-float layouts |
| `auto_start`        | `false`                                  | spawn pi (hidden) at `setup()`                    |
| `focus_on_send`     | `true`                                   | enter the pi terminal after sending context       |
| `start_in_insert`   | `true`                                   | terminal-insert mode when focusing pi             |
| `kill_on_exit`      | `true`                                   | stop the pi job on `VimLeavePre`                  |
| `request_timeout_ms`| `10000`                                  | timeout for a request awaiting a reply            |
| `max_payload_bytes` | `8388608` (8 MiB)                        | max frame payload size                            |
| `selection.track`   | `false`                                  | push live cursor/selection changes to pi          |
| `selection.debounce_ms` | `150`                                | debounce for selection tracking                   |
| `log_level`         | `"info"`                                 | `debug`/`info`/`warn`/`error`                     |

> The v1 keys `send_behavior`, `default_prompt`, `socket_dir`, `lock_dir`,
> `auto_select`, `auto_start_server`, `server.*` are removed; passing them
> logs a warning.

## Agent tools (pi side)

The bundled extension registers these tools so the LLM can reach into
Neovim over the same socket:

- **`get_latest_selection`** — the most recent selection you made in nvim.
- **`get_nvim_state`** — cwd, active buffer, and all open buffers.
- **`get_diagnostics`** — LSP diagnostics currently shown in nvim.
- **`open_in_nvim`** — open a file in nvim at an optional line/column.

### `position = "buffer"`

pi takes over a full window like any other file buffer — switch to and
away from it with your normal buffer navigation (`<S-h>`/`<S-l>`,
`<leader>bb`, …). `<leader>ac` / `<leader>as` jump you into the pi buffer;
`<C-/>` (or `:hide`-style `require("pinvim").hide()`) switches the window
back to the alternate buffer. Splits and floats work as usual — the pi
buffer behaves exactly like a file buffer.

## How the connection works

- pi is spawned with `PI_NVIM_SOCK=<stdpath(state)>/pinvim/nvim-<pid>.sock`;
  the extension listens there instead of writing discovery files.
- The bridge retries connecting every 500 ms until pi's extension is up, so
  context sent while pi is still booting is delivered as soon as it's ready
  (pi's editor accumulates it).
- Wire protocol is unchanged from v1: length-prefixed JSON envelopes with
  id correlation. See [`docs/socket-transport-design.md`](docs/socket-transport-design.md).
- The v1 "external tmux pane" workflow still works: run pi manually with
  the extension and it falls back to `<pid>.sock` + `.meta` discovery —
  but pi.nvim v2 itself no longer links to external sessions.

## Project layout

```
pi.nvim/
├── lua/pinvim/
│   ├── init.lua        # setup, commands, public API (toggle/resume/new/send)
│   ├── config.lua      # defaults + apply()
│   ├── terminal.lua    # termopen(pi) + float/split window management
│   ├── bridge.lua      # socket auto-connect/retry + both-direction dispatch
│   ├── socket.lua      # vim.uv pipe: length-prefixed framing
│   ├── protocol.lua    # envelope encode/decode, id correlation, timeouts
│   ├── selection.lua   # visual selection extraction
│   └── utils.lua       # logging, json, paths, framing helpers
├── plugin/pinvim.lua   # lazy-load guard
├── pi-extension/
│   └── nvim-bridge.ts  # the pi extension (socket server + tools)
├── docs/
│   ├── embedded-design.md           # v2 design notes
│   └── socket-transport-design.md   # wire protocol spec
└── dev-config.lua      # example lazy.nvim config
```

## License

MIT
