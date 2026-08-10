# Embedded design (v2)

pi.nvim v2 replaces the v1 "external tmux pane + session picker" design with
an **embedded** model: every Neovim instance spawns and owns exactly one pi
process (1:1), shown in a terminal window inside Neovim.

## Goals

- No context switching between terminals; pi lives inside the editor.
- No session discovery or linking — the socket path is known upfront.
- The pi terminal is the **real pi TUI**; the plugin never re-implements it.
- pi's own editor is the prompt composer: context sent from nvim is
  prefilled into pi's editor (`setEditorText`) and accumulates across sends.

## Spawning

`terminal.lua` spawns pi lazily on first use:

```
pi --extension <plugin>/pi-extension/nvim-bridge.ts [--continue] <pi_args...>
```

with environment:

```
PI_NVIM_SOCK=<stdpath(state)>/pinvim/nvim-<nvim-pid>.sock
```

- `<leader>ac` / `:PiResume` spawns with `--continue` (resume last session).
- `<leader>an` / `:PiNew` restarts without `--continue` (fresh session).
- The stale socket file is unlinked before spawn; the extension also
  unlinks before listening.

## Window management

One terminal buffer per nvim instance, displayed at the configured
`position`:

- `float` (default): `nvim_open_win` with fractional width/height, border,
  title.
- `left` / `right`: `topleft`/`botright vsplit` sized to
  `columns * split_size`.
- `bottom`: `botright split` sized to `lines * split_size`.
- `buffer`: pi takes over the current window like any other file buffer.
  "Hide" switches each window showing the pi buffer to its alternate
  buffer (or a new empty one); "show"/focus jumps the current window to
  the pi buffer. Visibility is tracked via `bufwinid()` since the user
  navigates buffers freely.

Hiding closes only the window; the buffer (`bufhidden=hide`) and job stay
alive. `on_exit` marks the session dead — the next toggle respawns pi with
the last used mode (new/continue).

## Bridge connection

`bridge.lua` connects to `PI_NVIM_SOCK` (passed to `bridge.start()` by the
terminal's `on_spawn` hook) and retries every 500 ms until pi's extension
listens. Outbound frames written before the handshake completes are queued
and flushed on connect; user-facing sends issued while pi boots are held in
`when_connected()` one-shot callbacks, so `<leader>as` "just works" even on
a cold start.

Disconnect (pi exit/restart) tears down the connection; the terminal's
`on_exit` hook stops the connect loop, and the next spawn restarts it.

The wire protocol is unchanged — see
[`socket-transport-design.md`](socket-transport-design.md).

## Context flow

| Trigger                              | Bridge message | pi side                                  |
| ------------------------------------ | -------------- | ---------------------------------------- |
| `<leader>as` (visual) / `:PiSend`    | `send`         | `@path:lines` prefilled + fenced block queued as context (`nextTurn`) |
| `<leader>as` (normal) / `:PiAdd`     | `add`          | `@path` prefilled + queued as context    |
| `<leader>as` in snacks explorer      | `add`          | same, for the file under the cursor      |
| `:PiSend!` / `<leader>ap`            | `prompt`       | immediate turn                           |
| `:PiPrompt <msg>`                    | `prompt`       | immediate turn                           |

After a context send the terminal is revealed; `focus_on_send` (default
true) moves the cursor into pi's editor so the user can finish the prompt
and hit enter.

## Extension changes vs v1

`nvim-bridge.ts` reads `PI_NVIM_SOCK`:

- set → listen on that exact path, skip the `.sock.meta` discovery file;
- unset → v1 behavior (`<pid>.sock` + `.meta` under
  `$PI_CODING_AGENT_DIR/nvim-bridge`), so the external tmux workflow still
  functions for anyone running pi manually.

## Removed from v1

- `sessions.lua` (socket discovery, picker) — no external sessions.
- `scratchpad.lua` (prompt pad) — pi's editor is the composer.
- Commands `PiLink` / `PiStop` / `PiScratch` — replaced by
  `PiToggle` / `PiResume` / `PiNew` / `PiRestart`.
