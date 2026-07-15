# pi.nvim — Unix Domain Socket Transport (Design Doc)

Status: **Draft for implementation** — branch `feat/unix-socket-transport`
Target: replaces the existing HTTP + lock-file transport entirely.

---

## 1. Goals

1. Replace the two-process HTTP bridge (nvim callback server + pi HTTP server +
   `<port>.lock` files + curl client + bearer tokens) with a single **Unix
   domain socket** connection per nvim↔pi pair.
2. Support **multiple pi instances** (10+) with an interactive nvim picker
   (`<leader>al`) to choose which session nvim links to. Remove the old
   `auto_select` behavior entirely — linking is now always explicit via the
   picker.
3. Keep the existing _behavior_ surface identical: `PiAdd` / `PiSend` /
   `PiPrompt` / live selection tracking, and the four agent tools
   (`get_latest_selection`, `get_nvim_state`, `get_diagnostics`,
   `open_in_nvim`). This is a **transport swap**, not a product redesign.
4. Be macOS/Linux only (Windows explicitly out of scope).
5. Drop the `curl` runtime dependency and the per-call process spawn cost.

### Non-goals

- Cross-machine communication (Unix sockets are same-machine only; that's fine).
- Backward compatibility with the old HTTP path. The HTTP server, `<port>.lock`
  files, curl client, and bearer tokens are **deleted**, not kept as a
  fallback.
- Windows support.
- Changing what `add`/`send`/`prompt` _do_ on the pi side
  (`sendMessage` with `deliverAs: "nextTurn"` for context, `sendUserMessage`
  for prompts). Those semantics are preserved.

---

## 2. Decisions (locked)

| #            | Decision                                                                                                                                                                                                                                                                                                                       |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 1            | Persistent long-lived connection per nvim→pi target, with reconnect on EPIPE/close. No connect-per-call.                                                                                                                                                                                                                       |
| 2            | Single full-duplex connection shared by both directions (Option A). Both sides act as server+client over one socket; `id`-correlated messages flow both ways. One socket total per linked pair, not two.                                                                                                                       |
| 3a           | `id` is an **integer**, per-side monotonic counter starting at 1. nvim and pi each maintain their own independent counter. No collision because each side only matches replies to _its own_ outgoing ids.                                                                                                                      |
| 3b           | **Notifications** are supported: a message with **no `id`** is a notification; the receiver **must not** reply.                                                                                                                                                                                                                |
| 3c           | `handshake` / `identify` / `register-nvim` / `add` / `send` / `prompt` / tool calls (`get_nvim_state`, `get_diagnostics`, `open_in_nvim`, `get_latest_selection`) **all require replies**. **Only `selection` is a notification** (fire-and-forget, high frequency, drops acceptable).                                         |
| 4            | Protocol version is **negotiated once at handshake** (Option 4-B). No per-message version field. The handshake is the first exchange on every connection; no other messages may be sent until it completes.                                                                                                                    |
| 4-strictness | **Strict**: if the peer's highest supported version is not compatible, the connection is refused with a clear error and closed. No lenient fallback (leniency can be added when v2 exists).                                                                                                                                    |
| 5            | Socket files are named **`<pid>.sock`** (e.g. `~/.pi/agent/nvim-bridge/48213.sock`).                                                                                                                                                                                                                                           |
| 6            | A sidecar **`<pid>.sock.meta`** JSON file sits next to each socket so the picker can list sessions **without connecting**. Fields: `pid`, `startedAt`, `cwd`, `model`, `label` (optional).                                                                                                                                     |
| 7            | Session labels in the picker are derived from meta: **`pid · startedAt(age) · cwd`** (e.g. `48213 · 2m ago · ~/proj/api`). No `--name` flag on pi for now.                                                                                                                                                                     |
| 8            | Auth = **peer credentials only**. Server validates same-uid via `SO_PEERCRED` (Linux) / `LOCAL_PEERCRED` (macOS). **Bearer tokens are removed entirely.** Socket directory is `0700`.                                                                                                                                          |
| 9            | Socket directory stays **`~/.pi/agent/nvim-bridge/`** (`0700`). No `sockets/` subdir. Old `<port>.lock` files are cleaned up on sight (see §13).                                                                                                                                                                               |
| 10           | **Full replacement.** Delete: `client.lua` curl path, `server.lua` HTTP parser, `<port>.lock` handling, `utils.http`, `utils.uuid`, bearer-token code.                                                                                                                                                                         |
| 11           | `pi-extension/nvim-bridge.ts` rewrite is **in scope** (Node `net.createServer` on a `.sock`, NDJSON → length-prefixed, peer-cred auth, tool calls over the socket).                                                                                                                                                            |
| 12           | Neovim `>= 0.10` requirement unchanged. `vim.uv.new_pipe()` (libuv pipe = AF_UNIX) is available on 0.10.                                                                                                                                                                                                                       |
| 13           | `curl` dependency **removed** from README requirements and `utils.lua`.                                                                                                                                                                                                                                                        |
| 14           | Error envelope: `{"id":N,"ok":false,"error":{"code":"...","message":"..."}}`.                                                                                                                                                                                                                                                  |
| 15           | On pi shutdown / socket death: nvim **silently marks itself unlinked** and **retries on the next command**. When a user explicitly triggers a send (`PiAdd`/`PiSend`/`PiPrompt`) while unlinked, show a **small notification** ("pi session gone — use `<leader>al` to re-link") and abort that command. No auto-re-prompting. |
| 16           | `auto_select` is **removed**. Linking is **only** via the manual picker `<leader>al`. No cwd-auto-pick, no recent-auto-pick.                                                                                                                                                                                                   |

---

## 3. Architecture

```
 ┌────────────────────── Neovim process ────────────────────────────┐
 │                                                                  │
 │  plugin/pinvim.lua          lazy-load guard                      │
 │  lua/pinvim/                                                    │
 │    init.lua        setup, commands, keymaps, picker, link state  │
 │    config.lua      defaults + apply(opts)                        │
 │    sessions.lua    [NEW] glob *.sock + *.sock.meta, picker data   │
 │    socket.lua      [NEW] length-prefixed framing, conn lifecycle  │
 │    protocol.lua    [NEW] envelope encode/decode, id correlation   │
 │    bridge.lua      [NEW] the persistent connection + dispatch     │
 │    selection.lua   visual-selection extraction (unchanged)        │
 │    utils.lua       logging, json, paths (http/uuid removed)       │
 │                                                                  │
 │  state: { target_sock, conn, next_id, pending, latest_selection } │
 └──────────┬──────────────────────────────────────┬─────────────────┘
            │ (1) discover via *.sock + *.sock.meta │
            │ (2) <leader>al picker → pick .sock    │
            │ (3) connect(AF_UNIX, .sock)            │
            │ (4) handshake (version + register-nvim)│
            │                                        │
            │      ╔══════ single full-duplex ══════╗│
            │      ║  length-prefixed JSON, both    ║│
            │      ║  directions, id-correlated     ║│
            │      ╚════════════════════════════════╝│
            ▼                                       ▼
 ┌────────────────────── pi process ───────────────────────────────┐
 │  pi-extension/nvim-bridge.ts                                   │
 │    session_start:                                               │
 │      net.createServer → listen(<dir>/<pid>.sock)                │
 │      write <pid>.sock.meta { pid, startedAt, cwd, model, label }│
 │      on connection: peer-cred check (same uid)                  │
 │      handshake → store peer's role (nvim) + protocol version    │
 │    message handlers: add / send / prompt / selection(notify)    │
 │    tool handlers call back over the SAME socket:                │
 │      get_nvim_state / get_diagnostics / open_in_nvim /          │
 │      get_latest_selection (served from in-memory state)         │
 │    session_shutdown: close server, unlink .sock + .sock.meta    │
 └─────────────────────────────────────────────────────────────────┘
```

### Why one socket, not two

Because Unix streams are **full-duplex** and our protocol is `id`-correlated,
both sides can send requests and replies on the same connection without
ambiguity. Each side maintains:

- an **outgoing id counter** and a **pending map** (`id → callback`) for
  requests it sent and is awaiting replies to, and
- a **method dispatch table** for requests it receives from the peer.

Reply routing: when a message arrives with an `id` that's in _my_ pending map,
it's a reply to _my_ request → resolve the callback. If it has a `method`
field, it's a request from the peer → dispatch and send a reply with the same
`id`. (A message with `id` and `method` simultaneously is invalid; see §8.3.)

This halves the connection count and makes the "register nvim's callback
server" dance obsolete — there's no second server to register.

---

## 4. Transport — Unix domain sockets

### 4.1 Socket path

```
$PI_CODING_AGENT_DIR/nvim-bridge/<pid>.sock         (default ~/.pi/agent/nvim-bridge/)
```

- `PI_CODING_AGENT_DIR` overrides the base dir, same as today.
- The directory is created with mode `0700` by whichever side creates it first
  (pi on session_start; nvim on first listing if pi hasn't run yet).
- Path length limit: ~104 bytes on macOS, ~108 bytes on Linux. `<pid>.sock` is
  short, but a very long `$HOME` could exceed it. The implementation must
  detect `EINVAL`/`ENAMETOOLONG` on bind/connect and surface a clear error.

### 4.2 Why AF_UNIX over the alternatives

- **No network stack** — kernel buffer only, single-digit-µs setup.
- **The socket path is the discovery artifact** — existence of
  `48213.sock` means pi is (probably) alive; a failed `connect()` means it
  died. Replaces both the HTTP port and the `<port>.lock` file.
- **Kernel-validated auth** via peer credentials — replaces bearer tokens.
- First-class support both sides: Node `net.createServer`/`net.connect`, and
  Neovim `vim.uv.new_tcp()` does **not** do AF_UNIX — we use
  `vim.uv.new_pipe(false)` (libuv named pipe = AF_UNIX on Unix). Confirmed
  available on Neovim 0.10.

### 4.3 Peer credential check

The **server side** (pi, primarily, since pi owns the socket nvim connects to)
validates the peer on accept:

- **Linux**: `getsockopt(fd, SOL_SOCKET, SO_PEERCRED, ...)` → `struct ucred
{pid, uid, gid}`. Accept iff `uid === process.getuid()`.
- **macOS**: `getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, ...)` → `struct
xucred {cr_uid, ...}`. Accept iff `cr_uid === process.getuid()`.

In Node, peer creds on a unix socket require either:

- `server`'s connection socket obtained via the raw fd (Node doesn't expose
  `SO_PEERCRED` directly on `net.Socket`), or
- a small native addon / `ffi-napi`, or
- **pragmatic fallback**: rely on the `0700` directory permissions for
  same-user scoping (only the owning user can even reach the socket path) and
  treat peer-cred as defense-in-depth where available.

  → **Decision for the doc**: directory `0700` is the primary auth gate
  (sufficient on all OSes without native code). Peer-cred check is
  **best-effort**: implemented on the nvim side when validating _which pi_ we
  connected to is optional; on the pi side it's implemented if a zero-dep
  method is available, otherwise we rely on `0700`. This avoids a native
  addon dependency. **Flag: revisit if stronger auth is required.**

  Concretely, the nvim side can read peer creds on a connected `net.Socket`-
  equivalent in libuv via `uv_pipe_getpeercred`? libuv does **not** expose
  peer creds portably. So: **auth = `0700` dir + same-user OS semantics**.
  The "SO_PEERCRED/LOCAL_PEERCRED" language in the decision list is the
  _intent_; the _implementation_ uses directory permissions as the
  enforcement mechanism, with peer-cred used for logging/diagnostics where
  cheaply available. This is documented honestly in the doc and the README
  security section.

### 4.4 Connection lifecycle

- **Persistent**: one connection per linked target, kept open for the lifetime
  of the link (until pi shuts down, nvim shuts down, or user re-picks).
- **Reconnect**: on `EPIPE` / read-side EOF / write error, the bridge marks
  itself **unlinked**, drops the pending map (rejecting all in-flight
  callbacks with an error), and **does not auto-reconnect**. The next
  outbound command triggers the "small notification" (decision 15) and
  aborts. The user must re-run `<leader>al` to re-link.

  Rationale: auto-reconnect to a possibly-different pi session (pid reuse,
  re-launched pi) is dangerous — you could send context to the wrong project.
  Explicit re-link via the picker is safe and matches decision 16.

- **Keepalive**: none at the protocol level. The OS TCP/socket keepalive
  equivalents for AF_UNIX are minimal; we rely on EPIPE detection. Optional
  future: a low-frequency `ping` notification (no reply) to detect dead
  peers faster — **not in v1**.

---

## 5. Discovery & session listing

### 5.1 Artifacts on disk

For each running pi with the extension loaded, two files exist in
`~/.pi/agent/nvim-bridge/`:

```
<pid>.sock          AF_UNIX listening socket (created by pi on session_start)
<pid>.sock.meta     JSON sidecar (created by pi on session_start)
```

**`<pid>.sock.meta` schema:**

```json
{
  "pid": 48213,
  "startedAt": 1720000000000,
  "cwd": "/Users/me/proj/api",
  "model": "anthropic/claude-sonnet-4",
  "label": null
}
```

- `label` is `null`/omitted for now (decision 7: no `--name` flag yet).
  Reserved for future use.
- `model` is `"<provider>/<id>"` or `null` if unknown at meta-write time.
- The meta file is written **after** `listen()` succeeds, so a meta file
  without a live socket is a stale leftover (cleaned up — see §5.3).

### 5.2 The `<leader>al` picker flow

```
user presses <leader>al
  │
  ▼
sessions.list() → glob ~/.pi/agent/nvim-bridge/*.sock.meta
  │   for each *.sock.meta:
  │     parse JSON → { pid, startedAt, cwd, model, label }
  │     check corresponding <pid>.sock exists (stat)
  │       if not → stale: unlink .sock.meta, skip
  │     (optional, cheap) try connect + identify?  NO — decision 6: list
  │       without connecting. Meta is the source of truth for the picker.
  │
  ▼
build picker items:
  "48213 · 2m ago · ~/proj/api · anthropic/claude-sonnet-4"
  "48291 · 47s ago · ~/proj/web · openai/gpt-4o"
  ...
  │
  ▼
vim.ui.select(items, { prompt = "Link to pi session:" })  (or snacks.picker)
  │
  ▼ on pick(idx):
  target_sock = "<dir>/<pid>.sock"
  bridge.link(target_sock, meta)   → connect + handshake + register-nvim
  │
  ▼ on success:
  utils.info("Linked to pi (pid 48213 · ~/proj/api)")
```

### 5.3 Stale-file cleanup

Two cleaners, both lazy (no background timers):

1. **At list time** (nvim picker open): if a `.sock.meta` has no matching
   `.sock`, unlink the meta. If a `.sock` has no matching `.sock.meta`, skip
   it (can't identify without connecting; decision 6 forbids connecting just
   to list — but we can show "unknown (pid from filename)" as a fallback
   item, optional). **Decision: skip orphan `.sock` silently** — if pi
   didn't write a meta, we don't list it.
2. **At pi shutdown**: `session_shutdown` unlinks both `<pid>.sock` and
   `<pid>.sock.meta`. If pi crashes, cleaner #1 handles it next time the
   picker opens.
3. **Old `<port>.lock` files** (from the HTTP design): on first run of the
   new code, sweep `~/.pi/agent/nvim-bridge/*.lock` and unlink them (they're
   obsolete). Logged at `info` once.

### 5.4 What `sessions.list()` returns

```lua
---@class PiSession
---@field pid number
---@field sock_path string
---@field meta_path string
---@field startedAt number
---@field cwd string
---@field model string|nil
---@field label string|nil

---@return PiSession[]
```

---

## 6. Connection establishment & handshake

### 6.1 Sequence

```
nvim                                            pi
 │                                              │
 │  connect(AF_UNIX, <pid>.sock)                │
 │ ────────────────────────────────────────────►│  accept()
 │                                              │  (dir 0700 = auth gate)
 │  send handshake request:                     │
 │  {id:1, method:"handshake",                  │
 │   params:{v:1, client:"nvim", pid:NVIM_PID}} │
 │ ────────────────────────────────────────────►│
 │                                              │  validate version (strict)
 │                                              │  store peer = nvim
 │  ◄────────────────────────────────────────────  send handshake reply:
 │  {id:1, ok:true,                             │
 │   result:{v:1, server:"pi", pid:PI_PID,      │
 │            cwd:"...", model:"..."}}          │
 │                                              │
 │  send register-nvim request:                 │
 │  {id:2, method:"register-nvim",              │
 │   params:{pid:NVIM_PID}}                     │
 │ ────────────────────────────────────────────►│  (no-op or store pid;
 │                                              │   socket already shared)
 │  ◄────────────────────────────────────────────  {id:2, ok:true}
 │                                              │
 │  ══════════ connection ready ════════════════│
```

### 6.2 Handshake rules

- The handshake request (`method: "handshake"`) **must be the first message**
  nvim sends after connect. pi **must not** send anything before receiving it.
- pi replies with its own version. Both sides advertise `v: 1`. **Strict
  matching**: if `params.v !== 1` on either side, the receiver sends
  `{"id":<id>,"ok":false,"error":{"code":"version_mismatch","message":"..."}}
` and **closes the connection**. No further messages.
- `register-nvim` is retained as a message for symmetry/future use, but in
  the one-socket design it carries **only `pid`** (no port, no authToken —
  there's no second server). pi may store it for diagnostics. It is a
  separate request with its own `id`, sent immediately after the handshake
  reply is received.
- If the handshake fails, nvim marks the link failed, notifies the user
  ("handshake failed: version_mismatch"), and stays unlinked.

### 6.3 Connection readiness

The bridge emits a single `linked` callback (→ `utils.info`) only after the
handshake reply AND `register-nvim` reply both succeed. Until then, outbound
commands queue (see §7.3) or fail fast depending on state.

---

## 7. Wire protocol

### 7.1 Framing — length-prefixed

Every message on the wire is:

```
[ 4 bytes : big-endian uint32 payload length N ] [ N bytes : UTF-8 JSON ]
```

- The 4-byte length prefix is the **JSON byte length**, not character count.
- Max payload: **8 MiB** (`N <= 0x800000`). Larger sends (e.g. a huge file via
  `add` if we ever stream file bodies) are rejected with `payload_too_large`
  _before_ reading. For v1, `add` sends only a path reference (pi reads the
  file itself) so this limit is generous.
- A frame with `N == 0` is a valid keepalive/ping frame carrying `{}` —
  reserved, not used in v1.
- Endianness: **big-endian** (network order) for the length, as decided.
- Partial frames: the reader buffers bytes until it has 4 (for the length)
  then `N` more (for the payload), then decodes one JSON object and dispatches.
  Multiple frames may arrive in one read; a frame may span multiple reads.

### 7.2 Envelope

#### Request (has both `id` and `method`)

```json
{ "id": 1, "method": "add", "params": { "path": "foo.rs" } }
```

#### Notification (has `method`, NO `id`)

```json
{
  "method": "selection",
  "params": { "path": "...", "text": "...", "lineStart": 3, "lineEnd": 9 }
}
```

#### Success reply (has `id`, NO `method`)

```json
{ "id": 1, "ok": true, "result": {} }
```

#### Error reply (decision 14)

```json
{
  "id": 1,
  "ok": false,
  "error": { "code": "not_linked", "message": "Neovim is not linked." }
}
```

### 7.3 Routing rules

| Incoming message has…           | It is a…                 | Action                                                                                          |
| ------------------------------- | ------------------------ | ----------------------------------------------------------------------------------------------- |
| `id` + `method`                 | request                  | dispatch to method handler; send reply with same `id`                                           |
| `method`, no `id`               | notification             | dispatch to method handler; **do not reply**                                                    |
| `id`, no `method`, `ok` present | reply (success or error) | look up `id` in **my** pending map; resolve callback with `result`/`error`; remove from pending |
| `id` + `method` + `ok`          | **invalid**              | close connection with `protocol_error`                                                          |
| neither `id` nor `method`       | **invalid**              | close connection with `protocol_error`                                                          |

- **Pending map** is per-connection, per-side. Keyed by integer `id`. Value:
  `{ callback, timer }`. Timeout default **10s** (configurable via
  `config.request_timeout_ms`). On timeout, reject callback with
  `timeout` error and remove from pending. (Notifications have no pending
  entry.)
- **Outgoing id counter**: per side, starts at 1, increments by 1, wraps at
  `2^31-1` back to 1 (skip ids still in pending — in practice pending is
  tiny so no collision).
- **Queueing while connecting**: outbound requests issued before the
  handshake completes are **queued** in-order and flushed once `linked`.
  Cap queue at, say, 64 entries; beyond that, fail fast with `not_ready`.

### 7.4 Error codes (v1)

| code                | meaning                                            |
| ------------------- | -------------------------------------------------- |
| `version_mismatch`  | handshake version not mutually supported           |
| `protocol_error`    | malformed envelope / invalid routing               |
| `payload_too_large` | frame exceeded 8 MiB                               |
| `unknown_method`    | receiver doesn't implement `method`                |
| `bad_params`        | params missing/invalid for `method`                |
| `not_linked`        | nvim isn't linked (used in nvim-side tool replies) |
| `not_ready`         | connection not yet handshaked / queue full         |
| `timeout`           | request timed out waiting for reply                |
| `internal`          | handler threw; `message` has detail                |

Error replies to **notifications** are never sent (no `id` to reply with).
If a notification's handler fails, the receiver logs it and drops it.

---

## 8. Message catalog (v1)

All `params` and `result` shapes are shown as TypeScript-ish for clarity;
on the wire they're plain JSON per §7.

### 8.1 Control plane

#### `handshake` (request, reply required)

Direction: nvim → pi (first message).

```jsonc
// → request
{ "id": 1, "method": "handshake",
  "params": { "v": 1, "client": "nvim", "pid": 12345 } }

// ← success
{ "id": 1, "ok": true,
  "result": { "v": 1, "server": "pi", "pid": 48213,
              "cwd": "/Users/me/proj/api",
              "model": "anthropic/claude-sonnet-4" } }

// ← error (then connection closes)
{ "id": 1, "ok": false,
  "error": { "code": "version_mismatch",
             "message": "pi supports v1 only, client offered v2" } }
```

#### `register-nvim` (request, reply required)

Direction: nvim → pi (second message, after handshake reply).

```jsonc
// →
{ "id": 2, "method": "register-nvim", "params": { "pid": 12345 } }
// ←
{ "id": 2, "ok": true, "result": {} }
```

In the one-socket design this is nearly a no-op (the socket _is_ the
registration), but pi stores `peerPid` for diagnostics and to label the
connection in its status line.

#### `identify` (request, reply required)

Direction: nvim → pi. **Optional in v1** — meta files make this unnecessary
for listing (decision 6). Kept in the protocol for ad-hoc probing / future
"refresh" of a stale meta. Not required for the picker.

```jsonc
// →
{ "id": 3, "method": "identify", "params": {} }
// ←
{ "id": 3, "ok": true,
  "result": { "pid": 48213, "startedAt": 1720000000000,
              "cwd": "/Users/me/proj/api",
              "model": "anthropic/claude-sonnet-4", "label": null } }
```

### 8.2 nvim → pi: context/prompt

#### `add` (request, reply required) — `PiAdd`

Adds a file (or buffer) reference to pi's context. **No turn triggered.**
pi calls `sendMessage({customType:"nvim-bridge", content, display:true},
{deliverAs:"nextTurn"})` and prefills the editor with `@ref`.

```jsonc
// →
{ "id": 4, "method": "add",
  "params": { "path": "/abs/path/foo.rs",
              "lineStart": 10, "lineEnd": 40 } }   // line range optional
// ←
{ "id": 4, "ok": true, "result": {} }
```

`path` is absolute. pi relativizes against its `cwd` for display. If
`lineStart`/`lineEnd` are omitted, it's a whole-file add.

#### `send` (request, reply required) — `PiSend` (context mode)

Sends a visual selection as context (text included). **No turn triggered.**

```jsonc
// →
{ "id": 5, "method": "send",
  "params": { "path": "/abs/path/foo.rs",
              "lineStart": 10, "lineEnd": 14,
              "text": "fn main() {\n    ...\n}" } }
// ←
{ "id": 5, "ok": true, "result": {} }
```

#### `prompt` (request, reply required) — `PiPrompt` / `PiSend` (prompt mode)

Sends a user message that **triggers a turn**. pi calls `sendUserMessage`.

```jsonc
// →
{ "id": 6, "method": "prompt",
  "params": { "message": "Refactor this function",
              "path": "/abs/path/foo.rs",          // optional
              "lineStart": 10, "lineEnd": 14 } }   // optional
// ←
{ "id": 6, "ok": true, "result": {} }
```

If `path` is present, pi appends `(@ref)` to the message (current behavior).

#### `selection` (NOTIFICATION, no reply) — live tracking

Fire-and-forget. Drops are acceptable. Receiver must not reply.

```jsonc
// →
{
  "method": "selection",
  "params": {
    "path": "/abs/path/foo.rs",
    "text": "fn main() {",
    "lineStart": 10,
    "lineEnd": 10,
  },
}
```

pi stores this as `latestSelection` for the `get_latest_selection` tool.

### 8.3 pi → nvim: agent tools (requests, replies required)

These are sent **by the LLM via the extension** over the same socket. nvim is
the server for these methods. All replies are routed by `id` (pi's own
counter).

#### `get_latest_selection`

```jsonc
// ← from pi
{ "id": 1, "method": "get_latest_selection", "params": {} }
// → reply (nvim)
{ "id": 1, "ok": true,
  "result": { "path": "...", "lineStart": 10, "lineEnd": 14,
              "text": "..." } }
```

If no selection is recorded, `result` is `{ "text": "No selection available from Neovim yet." }`
(or `result: null` + `ok:true`; **decision: return `result: { selection: null }`**
and let the tool wrapper format the "no selection" text — matches today's
tool output). nvim serves this from its in-memory `latest_selection` (kept in
sync by the `selection` notification and by local visual-mode extraction).

#### `get_nvim_state`

```jsonc
// ←
{ "id": 2, "method": "get_nvim_state", "params": {} }
// →
{ "id": 2, "ok": true,
  "result": { "cwd": "...",
              "current": { "bufnr": 2, "name": "...", "filetype": "rust" },
              "buffers": [ { "bufnr":1,"name":"...","filetype":"lua","modified":false }, ... ] } }
```

#### `get_diagnostics`

```jsonc
// ←
{ "id": 3, "method": "get_diagnostics",
  "params": { "path": "/abs/path/foo.rs" } }   // optional filter
// →
{ "id": 3, "ok": true,
  "result": { "diagnostics": [ { "file":"...","severity":"Error",
                                  "message":"...","source":"rust-analyzer",
                                  "lnum":10,"col":5 } ] } }
```

`path` optional; if absent, return all. nvim reads `vim.diagnostic.get()` and
filters if `path` is given.

#### `open_in_nvim`

```jsonc
// ←
{ "id": 4, "method": "open_in_nvim",
  "params": { "path": "/abs/path/foo.rs", "line": 10, "column": 5 } }
// →
{ "id": 4, "ok": true, "result": { "success": true } }
```

nvim runs `:edit <fnameescape(path)> | call cursor(line, col or 1)` on the
main loop (`vim.schedule`).

### 8.4 Method summary

| method                 | direction | reply? | id?    | triggers turn? |
| ---------------------- | --------- | ------ | ------ | -------------- |
| `handshake`            | nvim→pi   | yes    | yes    | —              |
| `register-nvim`        | nvim→pi   | yes    | yes    | —              |
| `identify`             | nvim→pi   | yes    | yes    | —              |
| `add`                  | nvim→pi   | yes    | yes    | no             |
| `send`                 | nvim→pi   | yes    | yes    | no             |
| `prompt`               | nvim→pi   | yes    | yes    | **yes**        |
| `selection`            | nvim→pi   | **no** | **no** | no             |
| `get_latest_selection` | pi→nvim   | yes    | yes    | —              |
| `get_nvim_state`       | pi→nvim   | yes    | yes    | —              |
| `get_diagnostics`      | pi→nvim   | yes    | yes    | —              |
| `open_in_nvim`         | pi→nvim   | yes    | yes    | —              |

---

## 9. Neovim-side module layout

```
lua/pinvim/
├── init.lua          setup, commands, keymaps, <leader>al picker, lifecycle
├── config.lua        defaults + apply(opts)  (updated: remove auto_select,
│                                              add request_timeout_ms,
│                                              selection.debounce_ms kept)
├── sessions.lua      [NEW] list/glob *.sock + *.sock.meta, stale cleanup,
│                     picker item formatting, PiSession type
├── socket.lua        [NEW] vim.uv pipe: connect, read loop (length-prefix),
│                     write framed payloads, eof/error handling
├── protocol.lua      [NEW] encode/decode envelope, id counter, pending map,
│                     request/reply/notification routing, timeouts
├── bridge.lua        [NEW] owns the persistent connection; link(sock, meta);
│                     outbound API (add/send/prompt/selection); inbound
│                     dispatch (tool handlers → nvim APIs); reconnect-on-death
│                     → "unlinked" state; queueing pre-handshake
├── selection.lua     visual-selection extraction (UNCHANGED)
└── utils.lua         logging, json_encode/decode, display_path, paths
                     (http() and uuid() REMOVED)
```

### 9.1 Deleted files / code

- `lua/pinvim/client.lua` — **deleted** (replaced by `bridge.lua` + `protocol.lua`).
- `lua/pinvim/server.lua` — **deleted** (no separate nvim server; inbound
  handled on the shared connection in `bridge.lua`).
- `lua/pinvim/lockfile.lua` — **deleted** (replaced by `sessions.lua`).
- `utils.http` — **removed**.
- `utils.uuid` — **removed** (no tokens).
- `plugin/pinvim.lua` — unchanged (lazy-load guard).

### 9.2 Module responsibilities in detail

#### `sessions.lua`

```lua
local M = {}
---@return PiSession[]
function M.list() ... end              -- glob *.sock.meta, parse, clean stale
function M.pick(opts) ... end          -- vim.ui.select over formatted items
---@return PiSession|nil
function M.best_for_cwd() ... end      -- REMOVED (no auto_select). Delete.
```

(No `best_for_cwd` — decision 16 removed auto-select. Only `list` + `pick`.)

#### `socket.lua`

Low-level libuv pipe wrapper. One instance per connection.

```lua
---@class PiSocket
---@field handle uv_pipe_t
---@field on_frame fun(payload:string)  -- called per decoded frame
---@field on_eof fun()
---@field on_error fun(err:string)
function M.connect(sock_path, opts) ... end   -- async connect
function M.write(payload_str, cb) ... end     -- prepend 4-byte BE length
function M.close() ... end
```

Read loop: maintain a buffer; whenever ≥4 bytes available, read length N;
when ≥N more bytes available, slice payload, call `on_frame`, repeat. Handles
partial frames and multiple frames per read.

#### `protocol.lua`

```lua
---@class PiProto
---@field next_id fun():number
---@field pending table<number, {cb:fun, timer:uv_timer_t}>
function M.encode_request(id, method, params) ... end   -- → JSON string
function M.encode_notification(method, params) ... end
function M.encode_reply(id, result) ... end
function M.encode_error(id, code, message) ... end
function M.decode(payload_str) ... end                   -- → {kind, ...}
-- routing helper given to bridge:
function M.make_router(handlers, pending) ... end
```

#### `bridge.lua`

```lua
local M = {}
M.state = { sock = nil, proto = nil, linked = false, queue = {}, meta = nil }

---@param sock_path string
---@param meta PiSession
function M.link(sock_path, meta, on_done) ... end   -- connect+handshake+register
function M.unlink() ... end                          -- close, clear pending
function M.is_linked() ... end

-- outbound (all go through proto.request / proto.notify):
function M.add(params, cb) ... end
function M.send(params, cb) ... end
function M.prompt(params, cb) ... end
function M.notify_selection(params) ... end          -- notification, no cb

-- inbound dispatch table (pi → nvim tool calls):
local handlers = {
  get_latest_selection = function(params) ... end,
  get_nvim_state       = function(params) ... end,
  get_diagnostics      = function(params) ... end,
  open_in_nvim         = function(params) ... end,
}
```

All nvim API access in handlers runs inside `vim.schedule` (libuv callbacks
are off the main loop — same safety rule as today's `server.lua`).

#### `init.lua`

- `setup(opts)` → config, log level, commands, keymaps.
- **No `auto_start_server`** (there's no server). Config key removed.
- **No `auto_select`**. Config key removed.
- Commands:
  - `PiLink` → `sessions.list()` → `sessions.pick()` → `bridge.link()`.
    (Replaces `PiSelect`. `<leader>al` maps to `:PiLink`.)
  - `PiAdd [file]` → `bridge.add(...)` (if not linked → small notify, abort).
  - `PiSend [context|prompt]` → `bridge.send(...)` / `bridge.prompt(...)`.
  - `PiPrompt <msg>` → `bridge.prompt(...)`.
  - `PiStatus` → show linked/unlinked + target pid/cwd.
  - `PiStop` → `bridge.unlink()`.
  - `PiStart` → **removed** (no server to start). Or keep as a no-op alias
    for `PiLink`? **Decision: remove `PiStart`; `PiLink` is the entry point.**
- Selection tracking: unchanged logic (autocmds + debounce), but the push
  becomes `bridge.notify_selection(sel)` (a notification) instead of an HTTP
  POST. And it also updates a local `bridge.latest_selection` so
  `get_latest_selection` replies instantly without re-extracting.
- `VimLeavePre` → `bridge.unlink()`.

### 9.3 Config changes (`config.lua`)

```lua
M.defaults = {
  lock_dir = nil,                 -- RESOLVED same way (→ ~/.pi/agent/nvim-bridge)
  request_timeout_ms = 10000,     -- NEW (pending request timeout)
  max_payload_bytes = 8 * 1024 * 1024,  -- NEW
  send_behavior = "context",      -- kept
  default_prompt = "...",         -- kept
  selection = { track = false, debounce_ms = 150 },  -- kept
  log_level = "info",             -- kept
  -- REMOVED: server.*, auto_start_server, auto_select
}
```

`lock_dir` is renamed conceptually to `socket_dir` but the **default path is
unchanged** (`~/.pi/agent/nvim-bridge/`), so the config key stays `lock_dir`
to avoid breaking users? **Decision: rename to `socket_dir`** (clearer; it's
a breaking-change branch anyway; old `<port>.lock` files are swept). Default
resolves identically.

---

## 10. pi-extension changes (`nvim-bridge.ts`)

### 10.1 What's removed

- `import { createServer } from "node:http"` → replaced by `net.createServer`.
- `<port>.lock` writing → replaced by `<pid>.sock` + `<pid>.sock.meta`.
- `authToken` / `authorized()` bearer-token check → replaced by dir-0700
  (and best-effort peer-cred logging).
- `state.nvim` port/authToken/host fields → replaced by `state.peerPid`
  (from handshake/register-nvim); the shared socket is the channel.
- `nvimFetch()` (HTTP `fetch` to a separate nvim server) → replaced by
  sending requests over the **same** socket via the protocol layer.

### 10.2 New structure

```ts
import { createServer as createPipeServer, Socket } from "node:net";
import { Type } from "typebox";
import { mkdirSync, writeFileSync, unlinkSync, existsSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const PROTOCOL_V = 1;
const MAX_PAYLOAD = 8 * 1024 * 1024;

interface Peer {
  socket: Socket;
  role: "nvim" | null;
  pid: number | null;
  proto: ProtoConn;          // length-prefixed reader/writer + id routing
}
interface SelectionState { path: string; text: string; lineStart: number; lineEnd: number; }

const state: {
  server: net.Server | null;
  sockPath: string | null;
  metaPath: string | null;
  ctx: ExtensionContext | null;
  peer: Peer | null;          // single peer (one nvim link)
  latestSelection: SelectionState | null;
  cwd: string;
} = { ... };

// ProtoConn: per-connection class handling
//   - buffered length-prefixed reads → onMessage(json)
//   - write(payload) prepends 4-byte BE length
//   - request(method, params) → Promise<result> (id-correlated)
//   - notify(method, params) (no id)
//   - onIncomingRequest(method, params) → reply
```

### 10.3 `session_start`

```ts
pi.on("session_start", async (_event, ctx) => {
  state.ctx = ctx;
  state.cwd = ctx.cwd || process.cwd();

  const dir = lockDir();
  mkdirSync(dir, { recursive: true });
  try {
    chmodSync(dir, 0o700);
  } catch {}

  state.sockPath = join(dir, `${process.pid}.sock`);
  state.metaPath = join(dir, `${process.pid}.sock.meta`);

  // clean any stale socket file from a crashed previous run with same pid
  try {
    unlinkSync(state.sockPath);
  } catch {}

  const server = createPipeServer((sock) => onConnection(sock));
  server.on("error", (err) =>
    ctx.ui.notify(`nvim-bridge: ${err.message}`, "error"),
  );
  server.listen(state.sockPath, () => {
    writeFileSync(
      state.metaPath,
      JSON.stringify({
        pid: process.pid,
        startedAt: Date.now(),
        cwd: state.cwd,
        model: ctx.model ? `${ctx.model.provider}/${ctx.model.id}` : null,
        label: null,
      }),
    );
    ctx.ui.setStatus?.("nvim-bridge", `nvim-bridge pid=${process.pid}`);
  });
  state.server = server;
});
```

### 10.4 `onConnection`

```ts
function onConnection(sock: Socket) {
  // auth = dir 0700 (enforced by OS path access). best-effort peer-cred log.
  if (state.peer) {
    // only one nvim peer at a time; reject extras
    sock.end();
    return;
  }
  const proto = new ProtoConn(sock, MAX_PAYLOAD);
  state.peer = { socket: sock, role: null, pid: null, proto };

  proto.onMessage = (msg) => routeIncoming(proto, msg);
  proto.onEnd = () => {
    state.peer = null;
    state.ctx?.ui.setStatus?.("nvim-bridge", "nvim-bridge (unlinked)");
  };
  proto.onError = (e) => {
    state.ctx?.ui.notify(`nvim-bridge: ${e}`, "error");
    state.peer = null;
  };
}
```

**Single-peer policy**: pi serves one nvim at a time. If a second nvim tries
to connect while one is linked, reject (close socket). Rationale: a pi
session is a single conversation; multiple nvims feeding it would conflict.
(If multi-nvim-per-pi is ever wanted, use a peer _set_ keyed by pid — future
work.)

### 10.5 `routeIncoming`

```ts
async function routeIncoming(proto: ProtoConn, msg: any) {
  // reply?
  if (msg.id !== undefined && msg.method === undefined) {
    proto.resolveReply(msg);   // matches id in proto.pending
    return;
  }
  // request or notification:
  if (msg.method === undefined) { proto.sendError(...); return; }  // invalid
  try {
    switch (msg.method) {
      case "handshake":      return handleHandshake(proto, msg);
      case "register-nvim":  return handleRegister(proto, msg);
      case "identify":       return handleIdentify(proto, msg);
      case "add":            return handleAdd(proto, msg);
      case "send":           return handleSend(proto, msg);
      case "prompt":         return handlePrompt(proto, msg);
      case "selection":      return handleSelection(proto, msg);   // notify
      default:               if (msg.id !== undefined) proto.sendError(msg.id, "unknown_method", `unknown ${msg.method}`);
    }
  } catch (e) {
    if (msg.id !== undefined) proto.sendError(msg.id, "internal", String(e));
    else state.ctx?.ui.notify(`nvim-bridge handler error: ${e}`, "error");
  }
}
```

### 10.6 Handlers (semantics preserved from current code)

- `handleHandshake`: strict version check; on mismatch, send error, `sock.end()`.
  Else set `state.peer.role = "nvim"`, reply with `{v, server:"pi", pid, cwd, model}`.
- `handleRegister`: store `state.peer.pid = params.pid`; reply `{}`.
- `handleIdentify`: reply meta fields.
- `handleAdd`: `pushContext("Context from Neovim: @"+fileRef(...))`;
  `prefillEditor("@"+ref)`; `ctx.ui.notify("Added @"+ref)`; reply `{}`.
  (`pushContext`/`prefillEditor`/`fileRef` unchanged from current file.)
- `handleSend`: `pushContext("Selection from Neovim @"+ref+block)`;
  `prefillEditor`; notify; reply `{}`.
- `handlePrompt`: `piApi.sendUserMessage(full)`; notify; reply `{}`.
- `handleSelection` (notification): store `state.latestSelection`; **no reply**.

### 10.7 Tools (pi → nvim, over the same socket)

The four `pi.registerTool` calls stay registered identically. Their `execute`
bodies change from `nvimFetch(...)` (HTTP) to `state.peer?.proto.request(...)`
which sends an id-correlated request over the shared socket and awaits the
reply:

```ts
pi.registerTool({
  name: "get_nvim_state",
  parameters: Type.Object({}),
  async execute() {
    if (!state.peer) return errorContent("Neovim is not linked.");
    try {
      const data = await state.peer.proto.request("get_nvim_state", {});
      return { content: [{ type: "text", text: JSON.stringify(data) }] };
    } catch (e) {
      return errorContent(`Failed to query Neovim: ${e}`);
    }
  },
});
```

`get_latest_selection` is still served from `state.latestSelection` **without**
round-tripping to nvim (unchanged — selection notifications keep it fresh).

### 10.8 `session_shutdown`

```ts
pi.on("session_shutdown", async () => {
  if (state.peer)
    try {
      state.peer.socket.end();
    } catch {}
  state.peer = null;
  if (state.server)
    try {
      state.server.close();
    } catch {}
  if (state.sockPath)
    try {
      unlinkSync(state.sockPath);
    } catch {}
  if (state.metaPath)
    try {
      unlinkSync(state.metaPath);
    } catch {}
  state.ctx = null;
});
```

---

## 11. Cross-side framing implementation notes

### 11.1 Neovim (libuv pipe) — read loop

```lua
-- socket.lua (sketch)
local function on_read(err, chunk)
  if err or not chunk then return on_eof_or_error(err) end
  buf = buf .. chunk
  while true do
    if #buf < 4 then break end
    local n = string.unpack(">I4", buf:sub(1,4))
    if n > max_payload then return on_error("payload_too_large") end
    if #buf < 4 + n then break end
    local payload = buf:sub(5, 4 + n)
    buf = buf:sub(5 + n)
    on_frame(payload)
  end
end
handle:read_start(on_read)

-- write
local function write(payload)
  local frame = string.pack(">I4", #payload) .. payload
  handle:write(frame, cb)
end
```

`string.pack`/`unpack` with `">I4"` gives big-endian 4-byte unsigned —
exactly the framing. Available in Neovim 0.10 (Lua 5.1 / LuaJIT supports
`string.pack`? **Check**: LuaJIT does **not** support `string.pack`/`unpack`
(5.3+ feature). Neovim uses LuaJIT which lacks them.)

→ **Implementation note**: use a manual 4-byte big-endian encode/decode:

```lua
local function be32(n)           -- → 4-byte string, big-endian
  return string.char(
    math.floor(n / 0x1000000) % 0x100,
    math.floor(n / 0x10000) % 0x100,
    math.floor(n / 0x100) % 0x100,
    n % 0x100)
end
local function read_be32(s)     -- s is 4 bytes
  return s:byte(1)*0x1000000 + s:byte(2)*0x10000 + s:byte(3)*0x100 + s:byte(4)
end
```

This is the concrete framing primitive on the nvim side. (Documented here so
the implementer doesn't reach for `string.pack`.)

### 11.2 Node (pi side)

Node `Buffer` has `writeUInt32BE` / `readUInt32BE` — trivial:

```ts
const len = Buffer.alloc(4);
len.writeUInt32BE(Buffer.byteLength(json));
sock.write(Buffer.concat([len, Buffer.from(json, "utf8")]));
```

And the read loop accumulates into a Buffer and slices frames the same way.

---

## 12. Lifecycle & edge cases

| Scenario                                                  | Behavior                                                                                                                                                                                                                                           |
| --------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| nvim starts, no pi running                                | `sessions.list()` empty; `<leader>al` shows "No pi sessions found."; commands notify "not linked" on use.                                                                                                                                          |
| pi starts after nvim                                      | User runs `<leader>al` to link. No auto-link.                                                                                                                                                                                                      |
| 10 pi instances running                                   | `<leader>al` lists 10 items (pid · age · cwd · model); user picks one.                                                                                                                                                                             |
| Linked pi exits cleanly (`session_shutdown`)              | Socket EOF → bridge marks unlinked, clears pending (in-flight cbs get `internal: connection closed`). Next send → small notify + abort. Status line on pi side already cleared.                                                                    |
| Linked pi crashes                                         | Same as above (EOF/EPIPE). Stale `.sock` + `.sock.meta` remain; cleaned next time `<leader>al` runs (no matching socket? actually the socket file may remain if pi crashed without unlinking — `connect()` will fail with ECONNREFUSED → cleanup). |
| User presses `<leader>al` while already linked            | Re-link: close current connection, open picker, link to new selection. Confirm? **Decision: yes, re-link replaces silently** (no confirm prompt; keep it snappy). `PiStatus` shows the new target.                                                 |
| `selection` notification dropped                          | Fine — next cursor move sends another. `get_latest_selection` returns the last one that _did_ arrive.                                                                                                                                              |
| Tool call from pi arrives while nvim is mid-typing / busy | nvim handler runs in `vim.schedule`, so it's queued on the main loop and answered when nvim is idle. No blocking.                                                                                                                                  |
| Very large `prompt` message (> 8 MiB)                     | Reject pre-send with `payload_too_large`. (Unlikely; prompts are small.)                                                                                                                                                                           |
| Handshake version mismatch                                | pi sends error reply, closes socket. nvim marks unlinked, notifies "handshake failed: version_mismatch".                                                                                                                                           |
| Second nvim connects to same pi                           | pi rejects (single-peer policy): `sock.end()` immediately, maybe a brief error frame first. First nvim keeps its link.                                                                                                                             |
| nvim connects to wrong (stale) socket                     | `connect()` → ECONNREFUSED → bridge marks link failed, sweeps stale files, notifies.                                                                                                                                                               |
| `DirChanged` in nvim                                      | **No-op** (no auto_select). The link persists regardless of cwd. (Today `DirChanged` re-detects; that's removed.)                                                                                                                                  |
| `VimLeavePre`                                             | `bridge.unlink()` (closes socket cleanly; pi's `onEnd` clears its peer).                                                                                                                                                                           |

---

## 13. Migration & cleanup

1. **Old `<port>.lock` sweep**: on first `sessions.list()` (or in `setup()`),
   glob `~/.pi/agent/nvim-bridge/*.lock` and `unlink` them. Log once at info:
   "Cleaned up N obsolete HTTP lock files."
2. **Old `<port>.sock`** (from a previous run of the _new_ code that crashed):
   handled by connect-fail cleanup in `sessions.list()`.
3. **Config migration**: users with `auto_select = "cwd"` or `auto_start_server`
   in their setup get a **warn** on startup: "`auto_select`/`auto_start_server`
   are removed in the socket transport; use `<leader>al` to link." (Config
   keys ignored, not errored, to avoid hard crashes.)
4. **README**: rewrite Requirements (drop `curl`), How it works (socket
   diagram), Commands (`PiLink` replaces `PiStart`/`PiSelect`; `PiAdd`/`PiSend`
   /`PiPrompt`/`PiStatus`/`PiStop` remain), Configuration table, Security
   section (dir-0700, peer creds best-effort), Project layout.
5. **`dev-config.lua`**: update keymaps (`<leader>al` → `PiLink`, drop
   `PiStart`/`PiSelect`), drop removed opts.

---

## 14. Implementation order (suggested)

1. `socket.lua` — libuv pipe connect + length-prefix read/write, with a
   round-trip echo self-test (two pipe endpoints in one process).
2. `protocol.lua` — encode/decode + id routing + pending map + timeouts.
3. `bridge.lua` — wire socket + protocol; `link`/`unlink`; outbound API;
   inbound dispatch stubs (log and reply `{}`).
4. `sessions.lua` — glob meta, stale cleanup, picker.
5. `init.lua` — commands, keymaps, selection tracking via `bridge.notify_selection`.
6. `config.lua` — new keys, removed keys, migration warns.
7. `utils.lua` — remove `http`, `uuid`; keep logging/json/paths.
8. Delete `client.lua`, `server.lua`, `lockfile.lua`.
9. `pi-extension/nvim-bridge.ts` — full rewrite (server → net pipe, handlers,
   tools over socket, meta file, shutdown cleanup).
10. End-to-end manual test matrix (§15).
11. README + dev-config updates.

Each step is independently testable before moving on.

---

## 15. Test matrix (manual)

| #   | Test                                                      | Expected                                             |
| --- | --------------------------------------------------------- | ---------------------------------------------------- |
| 1   | Start 3 pi instances in 3 dirs; `<leader>al` in nvim      | 3 items with correct pid/age/cwd                     |
| 2   | Pick one; `PiStatus`                                      | shows linked pid+cwd                                 |
| 3   | `PiAdd %` then check pi TUI                               | `@rel/path` prefilled, context queued                |
| 4   | Visual select; `PiSend` (context mode)                    | selection in pi context, no turn                     |
| 5   | Visual select; `PiSend prompt`                            | turn triggers                                        |
| 6   | `PiPrompt "hello"`                                        | turn triggers                                        |
| 7   | Enable `selection.track`; move cursor                     | pi's `get_latest_selection` tool returns it          |
| 8   | Ask pi to call `get_nvim_state`                           | returns cwd + buffers                                |
| 9   | Ask pi to call `get_diagnostics` (introduce an LSP error) | returns the diag                                     |
| 10  | Ask pi to call `open_in_nvim foo.rs:42`                   | nvim opens at line 42                                |
| 11  | Kill pi (`Ctrl+C`)                                        | nvim marks unlinked; next `PiAdd` → notify "pi gone" |
| 12  | Re-run `<leader>al` after pi restart                      | stale entry cleaned, new entry listed                |
| 13  | Start 2 nvims, both link to same pi                       | second is rejected                                   |
| 14  | `PiLink` while already linked                             | silently re-links to new pick                        |
| 15  | Large 5 MiB `prompt`                                      | succeeds; 9 MiB → `payload_too_large`                |
| 16  | Old `<port>.lock` files present at startup                | swept once, logged                                   |
| 17  | pi `session_shutdown` (clean exit)                        | `.sock` + `.sock.meta` unlinked                      |

---

## 16. Open / future (out of scope for v1)

- `--name`/label on pi sessions for friendlier picker items.
- `identify`-based meta refresh (if meta drifts from live state).
- Multi-nvim-per-pi (peer set keyed by pid).
- A `ping` notification for faster dead-peer detection.
- Protocol v2 / lenient version negotiation (only when v2 exists).
- Real `SO_PEERCRED`/`LOCAL_PEERCRED` enforcement via a tiny native addon if
  dir-0700 ever feels insufficient.
- Streaming large file bodies for `add` (chunked frames) instead of
  path-reference-only.

```

```
