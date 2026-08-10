/**
 * pi extension: nvim-bridge (socket transport)
 *
 * Run `pi` in one tmux pane and Neovim in another. This extension listens on
 * a Unix domain socket, writes a sidecar .meta file the pi.nvim plugin uses
 * for discovery, and carries a single full-duplex connection:
 *
 *   nvim -> pi: add / send / prompt / selection (notification) / handshake
 *   pi  -> nvim: get_latest_selection / get_nvim_state / get_diagnostics /
 *                open_in_nvim   (agent tools, sent over the same socket)
 *
 * Wire framing: [4-byte big-endian length][UTF-8 JSON].
 * Envelope: { id, method, params }           request
 *           { method, params }               notification (no reply)
 *           { id, ok:true, result? }         success reply
 *           { id, ok:false, error:{code,message} }  error reply
 *
 * Auth: the socket directory is 0700; only the same user can reach the
 * socket path. (Peer-credential enforcement is best-effort where available.)
 *
 * Discovery artifacts in $PI_CODING_AGENT_DIR/nvim-bridge/:
 *   <pid>.sock        AF_UNIX listening socket
 *   <pid>.sock.meta   JSON { pid, startedAt, cwd, model, label }
 *
 * Embedded mode: when PI_NVIM_SOCK is set (pi spawned by pi.nvim v2), the
 * extension listens on that exact socket path instead and skips the meta
 * file — the spawning nvim instance already knows where to connect.
 */
import type {
  ExtensionAPI,
  ExtensionContext,
} from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import {
  createServer as createPipeServer,
  type Server,
  type Socket,
} from "node:net";
import {
  mkdirSync,
  writeFileSync,
  unlinkSync,
  chmodSync,
  existsSync,
} from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

const PROTOCOL_V = 1;
const MAX_PAYLOAD = 8 * 1024 * 1024; // 8 MiB

interface SelectionState {
  path: string;
  text: string;
  lineStart: number;
  lineEnd: number;
}

interface Peer {
  socket: Socket;
  proto: ProtoConn;
  role: "nvim" | null;
  pid: number | null;
}

interface BridgeState {
  server: Server | null;
  sockPath: string | null;
  metaPath: string | null; // null in embedded mode (PI_NVIM_SOCK set)
  ctx: ExtensionContext | null;
  peer: Peer | null;
  latestSelection: SelectionState | null;
  cwd: string;
}

const state: BridgeState = {
  server: null,
  sockPath: null,
  metaPath: null,
  ctx: null,
  peer: null,
  latestSelection: null,
  cwd: process.cwd(),
};

let piApi: ExtensionAPI | null = null;

// ---- helpers ----------------------------------------------------------

function lockDir(): string {
  const dir =
    process.env.PI_CODING_AGENT_DIR || join(homedir(), ".pi", "agent");
  return join(dir, "nvim-bridge");
}

function writeMetaFile(metaPath: string): void {
  const ctx = state.ctx;
  const content = {
    pid: process.pid,
    startedAt: Date.now(),
    cwd: state.cwd,
    model: ctx?.model ? `${ctx.model.provider}/${ctx.model.id}` : null,
    label: null,
  };
  writeFileSync(metaPath, JSON.stringify(content), { encoding: "utf8" });
}

function removeArtifacts(): void {
  if (state.sockPath && existsSync(state.sockPath)) {
    try {
      unlinkSync(state.sockPath);
    } catch {
      /* ignore */
    }
  }
  if (state.metaPath && state.metaPath !== null && existsSync(state.metaPath)) {
    try {
      unlinkSync(state.metaPath);
    } catch {
      /* ignore */
    }
  }
  state.sockPath = null;
  state.metaPath = null;
}

// ---- context push into pi --------------------------------------------

function pushContext(text: string): void {
  if (piApi && typeof (piApi as any).sendMessage === "function") {
    (piApi as any).sendMessage(
      {
        customType: "nvim-bridge",
        content: text,
        display: true,
      },
      { deliverAs: "nextTurn" },
    );
  }
}

function prefillEditor(text: string): void {
  const ctx = state.ctx;
  if (!ctx || ctx.mode !== "tui") return;
  try {
    const existing = (ctx.ui as any).getEditorText?.() ?? "";
    if (existing && existing.trim().length > 0) {
      (ctx.ui as any).setEditorText?.(
        existing.replace(/\s*$/, "") + " " + text + " ",
      );
    } else {
      (ctx.ui as any).setEditorText?.(text + " ");
    }
  } catch {
    /* ignore */
  }
}

function fileRef(path: string, lineStart?: number, lineEnd?: number): string {
  const cwd = state.cwd;
  let display = path;
  if (path.startsWith(cwd + "/")) {
    display = path.slice(cwd.length + 1);
  } else if (path.startsWith(cwd)) {
    display = path.slice(cwd.length);
  }
  if (lineStart != null && lineEnd != null && lineStart === lineEnd) {
    return `${display}:${lineStart}`;
  }
  if (lineStart != null && lineEnd != null) {
    return `${display}:${lineStart}-${lineEnd}`;
  }
  return display;
}

// ---- length-prefixed connection --------------------------------------
//
// ProtoConn wraps a Socket with buffered length-prefix framing and id
// correlation: request() returns a Promise resolved by the matching reply,
// notify() sends a notification (no reply), and onMessage dispatches
// incoming requests/notifications.

interface PendingEntry {
  resolve: (result: any) => void;
  reject: (err: { code: string; message: string }) => void;
  timer: NodeJS.Timeout;
}

type RequestHandler = (
  params: any,
) => Promise<any | { error: { code: string; message: string } }>;

class ProtoConn {
  socket: Socket;
  buf: Buffer = Buffer.alloc(0);
  nextId = 1;
  pending = new Map<number, PendingEntry>();
  onMessage: (msg: any) => void = () => {};
  onEnd: () => void = () => {};
  onError: (err: string) => void = () => {};

  constructor(socket: Socket) {
    this.socket = socket;
    socket.on("data", (chunk: Buffer) => this.onData(chunk));
    socket.on("end", () => this.onEnd());
    socket.on("error", (err: Error) => this.onError(err.message));
  }

  private onData(chunk: Buffer): void {
    this.buf = Buffer.concat([this.buf, chunk]);
    for (;;) {
      if (this.buf.length < 4) return;
      const n = this.buf.readUInt32BE(0);
      if (n <= 0) {
        this.onError("invalid frame length 0");
        this.close();
        return;
      }
      if (n > MAX_PAYLOAD) {
        this.onError("payload_too_large: " + n);
        this.close();
        return;
      }
      if (this.buf.length < 4 + n) return; // wait for more
      const payload = this.buf.subarray(4, 4 + n).toString("utf8");
      this.buf = this.buf.subarray(4 + n);
      let msg: any;
      try {
        msg = JSON.parse(payload);
      } catch (e) {
        this.onError("json decode failed: " + String(e));
        this.close();
        return;
      }
      this.onMessage(msg);
    }
  }

  private writeJson(obj: any): void {
    const json = JSON.stringify(obj);
    const body = Buffer.from(json, "utf8");
    const len = Buffer.alloc(4);
    len.writeUInt32BE(body.length);
    this.socket.write(Buffer.concat([len, body]));
  }

  request(method: string, params?: any, timeoutMs = 10000): Promise<any> {
    return new Promise((resolve, reject) => {
      const id = this.nextId++;
      const timer = setTimeout(() => {
        if (this.pending.delete(id)) {
          reject({ code: "timeout", message: `${method} timed out` });
        }
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      this.writeJson({ id, method, params });
    });
  }

  notify(method: string, params?: any): void {
    this.writeJson({ method, params });
  }

  replyOk(id: number, result?: any): void {
    this.writeJson({ id, ok: true, result: result ?? {} });
  }

  replyErr(id: number, code: string, message: string): void {
    this.writeJson({ id, ok: false, error: { code, message } });
  }

  resolveReply(msg: any): boolean {
    const id = msg.id;
    const entry = this.pending.get(id);
    if (!entry) return false;
    this.pending.delete(id);
    clearTimeout(entry.timer);
    if (msg.ok) {
      entry.resolve(msg.result);
    } else {
      entry.reject(msg.error || { code: "internal", message: "unknown" });
    }
    return true;
  }

  close(): void {
    for (const [, entry] of this.pending) {
      clearTimeout(entry.timer);
      entry.reject({ code: "connection_closed", message: "connection closed" });
    }
    this.pending.clear();
    try {
      this.socket.destroy();
    } catch {
      /* ignore */
    }
  }
}

// ---- request handlers (nvim -> pi) -----------------------------------

async function handleHandshake(proto: ProtoConn, msg: any): Promise<void> {
  const v = msg.params?.v;
  if (v !== PROTOCOL_V) {
    proto.replyErr(
      msg.id,
      "version_mismatch",
      `pi supports v${PROTOCOL_V} only, client offered v${v}`,
    );
    proto.close();
    return;
  }
  state.peer = state.peer
    ? { ...state.peer, proto, role: "nvim", pid: msg.params?.pid ?? null }
    : {
        socket: proto.socket,
        proto,
        role: "nvim",
        pid: msg.params?.pid ?? null,
      };
  const ctx = state.ctx;
  proto.replyOk(msg.id, {
    v: PROTOCOL_V,
    server: "pi",
    pid: process.pid,
    cwd: state.cwd,
    model: ctx?.model ? `${ctx.model.provider}/${ctx.model.id}` : null,
  });
}

async function handleRegister(proto: ProtoConn, msg: any): Promise<void> {
  if (state.peer) {
    state.peer.pid = msg.params?.pid ?? state.peer.pid;
  }
  proto.replyOk(msg.id, {});
}

async function handleIdentify(proto: ProtoConn, msg: any): Promise<void> {
  const ctx = state.ctx;
  proto.replyOk(msg.id, {
    pid: process.pid,
    startedAt: Math.floor(Date.now()),
    cwd: state.cwd,
    model: ctx?.model ? `${ctx.model.provider}/${ctx.model.id}` : null,
    label: null,
  });
}

async function handleAdd(proto: ProtoConn, msg: any): Promise<void> {
  const path = String(msg.params?.path || "");
  if (!path) {
    proto.replyErr(msg.id, "bad_params", "path required");
    return;
  }
  const ref = fileRef(path, msg.params?.lineStart, msg.params?.lineEnd);
  pushContext(`Context from Neovim: @${ref}`);
  prefillEditor(`@${ref}`);
  state.ctx?.ui.notify?.(`Added @${ref} to context`, "info");
  proto.replyOk(msg.id, {});
}

async function handleSend(proto: ProtoConn, msg: any): Promise<void> {
  const path = String(msg.params?.path || "");
  const text = String(msg.params?.text || "");
  const ref = fileRef(path, msg.params?.lineStart, msg.params?.lineEnd);
  const block = text ? `\n\n\`\`\`\n${text}\n\`\`\`\n` : "";
  pushContext(`Selection from Neovim @${ref}:${block}`);
  prefillEditor(`@${ref} `);
  state.ctx?.ui.notify?.(`Sent selection @${ref} to context`, "info");
  proto.replyOk(msg.id, {});
}

async function handlePrompt(proto: ProtoConn, msg: any): Promise<void> {
  const message = String(msg.params?.message || "");
  if (!message) {
    proto.replyErr(msg.id, "bad_params", "message required");
    return;
  }
  const ref = msg.params?.path
    ? fileRef(
        String(msg.params.path),
        msg.params?.lineStart,
        msg.params?.lineEnd,
      )
    : null;
  const full = ref ? `${message}\n\n(@${ref})` : message;
  if (piApi && typeof (piApi as any).sendUserMessage === "function") {
    (piApi as any).sendUserMessage(full);
    state.ctx?.ui.notify?.("Prompt sent from Neovim", "info");
    proto.replyOk(msg.id, {});
  } else {
    proto.replyErr(msg.id, "internal", "agent api not ready");
  }
}

function handleSelection(proto: ProtoConn, msg: any): void {
  // notification: no reply
  state.latestSelection = {
    path: String(msg.params?.path || ""),
    text: String(msg.params?.text || ""),
    lineStart: Number(msg.params?.lineStart || 0),
    lineEnd: Number(msg.params?.lineEnd || 0),
  };
}

// ---- dispatch --------------------------------------------------------

async function routeIncoming(proto: ProtoConn, msg: any): Promise<void> {
  // reply?
  if (msg.id !== undefined && msg.method === undefined) {
    proto.resolveReply(msg);
    return;
  }
  if (msg.method === undefined) {
    proto.replyErr(msg.id, "protocol_error", "ambiguous envelope");
    return;
  }
  try {
    switch (msg.method) {
      case "handshake":
        await handleHandshake(proto, msg);
        return;
      case "register-nvim":
        await handleRegister(proto, msg);
        return;
      case "identify":
        await handleIdentify(proto, msg);
        return;
      case "add":
        await handleAdd(proto, msg);
        return;
      case "send":
        await handleSend(proto, msg);
        return;
      case "prompt":
        await handlePrompt(proto, msg);
        return;
      case "selection":
        handleSelection(proto, msg);
        return;
      default:
        if (msg.id !== undefined) {
          proto.replyErr(
            msg.id,
            "unknown_method",
            `unknown method: ${msg.method}`,
          );
        }
    }
  } catch (e) {
    if (msg.id !== undefined) {
      proto.replyErr(msg.id, "internal", String(e));
    } else {
      state.ctx?.ui.notify?.(
        `nvim-bridge handler error: ${String(e)}`,
        "error",
      );
    }
  }
}

// ---- connection accept ----------------------------------------------

function onConnection(sock: Socket): void {
  // single-peer policy: one nvim at a time
  if (state.peer && state.peer.socket && !state.peer.socket.destroyed) {
    try {
      sock.end();
    } catch {
      /* ignore */
    }
    return;
  }
  const proto = new ProtoConn(sock);
  proto.onMessage = (msg) => {
    routeIncoming(proto, msg).catch((err) => {
      try {
        proto.replyErr(msg?.id, "internal", `route error: ${String(err)}`);
      } catch {
        /* ignore */
      }
    });
  };
  proto.onEnd = () => {
    if (state.peer && state.peer.proto === proto) {
      state.peer = null;
      state.ctx?.ui.setStatus?.("nvim-bridge", "nvim-bridge (unlinked)");
    }
  };
  proto.onError = (err) => {
    if (state.peer && state.peer.proto === proto) {
      state.peer = null;
    }
    state.ctx?.ui.notify?.(`nvim-bridge: ${err}`, "error");
  };
  state.peer = { socket: sock, proto, role: null, pid: null };
}

// ---- extension factory ----------------------------------------------

export default function (pi: ExtensionAPI) {
  piApi = pi;

  pi.on("session_start", async (_event, ctx) => {
    state.ctx = ctx;
    state.cwd = ctx.cwd || process.cwd();

    const embeddedSock = process.env.PI_NVIM_SOCK;
    if (embeddedSock) {
      // embedded mode: pi.nvim spawned us and told us where to listen
      state.sockPath = embeddedSock;
      state.metaPath = null;
      mkdirSync(dirname(embeddedSock), { recursive: true });
    } else {
      const dir = lockDir();
      mkdirSync(dir, { recursive: true });
      try {
        chmodSync(dir, 0o700);
      } catch {
        /* ignore */
      }
      state.sockPath = join(dir, `${process.pid}.sock`);
      state.metaPath = join(dir, `${process.pid}.sock.meta`);
    }

    // remove any stale socket file from a previous crashed run with same pid
    try {
      unlinkSync(state.sockPath);
    } catch {
      /* ignore */
    }

    const server = createPipeServer((sock) => onConnection(sock));
    server.on("error", (err) => {
      ctx.ui.notify(`nvim-bridge server error: ${err.message}`, "error");
    });
    server.listen(state.sockPath, () => {
      try {
        if (state.metaPath) {
          writeMetaFile(state.metaPath);
        }
        ctx.ui.setStatus?.("nvim-bridge", `nvim-bridge pid=${process.pid}`);
      } catch (err) {
        ctx.ui.notify(`nvim-bridge meta file failed: ${String(err)}`, "error");
      }
    });
    state.server = server;
  });

  pi.on("session_shutdown", async () => {
    if (state.peer) {
      try {
        state.peer.proto.close();
      } catch {
        /* ignore */
      }
      state.peer = null;
    }
    if (state.server) {
      try {
        state.server.close();
      } catch {
        /* ignore */
      }
      state.server = null;
    }
    removeArtifacts();
    state.ctx = null;
  });

  // ---- tools: agent calls back into Neovim over the same socket ----

  function errorContent(text: string) {
    return { content: [{ type: "text", text }], isError: true };
  }

  function okContent(data: any) {
    return { content: [{ type: "text", text: JSON.stringify(data) }] };
  }

  pi.registerTool({
    name: "get_latest_selection",
    label: "Get Latest Selection",
    description:
      "Get the most recent text selection that the user made in Neovim, " +
      "including the file path, line range, and selected text. Use this when " +
      "the user refers to 'this' or 'the selection' and you need the exact " +
      "code they are looking at.",
    parameters: Type.Object({}),
    async execute() {
      if (!state.latestSelection) {
        return {
          content: [
            { type: "text", text: "No selection available from Neovim yet." },
          ],
        };
      }
      const s = state.latestSelection;
      return okContent({
        path: s.path,
        lineStart: s.lineStart,
        lineEnd: s.lineEnd,
        text: s.text,
      });
    },
  });

  pi.registerTool({
    name: "get_nvim_state",
    label: "Get Neovim State",
    description:
      "Query the linked Neovim instance for its current state: the working " +
      "directory, the active buffer, and all open buffers (name, filetype, " +
      "modified). Use this to understand what the user has open in their editor.",
    parameters: Type.Object({}),
    async execute(_id, _params, _signal) {
      if (!state.peer) {
        return errorContent(
          "Neovim is not linked. Use :PiLink in Neovim after starting pi.",
        );
      }
      try {
        const data = await state.peer.proto.request("get_nvim_state", {});
        return okContent(data);
      } catch (err: any) {
        return errorContent(
          `Failed to query Neovim: ${String(err?.message || err)}`,
        );
      }
    },
  });

  pi.registerTool({
    name: "get_diagnostics",
    label: "Get Neovim Diagnostics",
    description:
      "Get LSP diagnostics currently reported in the linked Neovim instance " +
      "(file, severity, message, source, line, column). Use this to find " +
      "errors/warnings the user sees in their editor.",
    parameters: Type.Object({
      path: Type.Optional(
        Type.String({
          description: "Optional file path to filter diagnostics by.",
        }),
      ),
    }),
    async execute(_id, params, _signal) {
      if (!state.peer) {
        return errorContent("Neovim is not linked.");
      }
      try {
        const data: any = await state.peer.proto.request("get_diagnostics", {});
        let diags = data?.diagnostics || [];
        if (params.path) {
          diags = diags.filter((d: any) => d.file === params.path);
        }
        return okContent({ diagnostics: diags });
      } catch (err: any) {
        return errorContent(
          `Failed to query Neovim diagnostics: ${String(err?.message || err)}`,
        );
      }
    },
  });

  pi.registerTool({
    name: "open_in_nvim",
    label: "Open in Neovim",
    description:
      "Open a file in the linked Neovim instance, optionally jumping to a " +
      "specific line and column. Use this to show the user a file or location " +
      "you are working on so they can see it in their editor.",
    parameters: Type.Object({
      path: Type.String({
        description: "Absolute or cwd-relative file path to open.",
      }),
      line: Type.Optional(
        Type.Number({ description: "Line number to jump to (1-indexed)." }),
      ),
      column: Type.Optional(
        Type.Number({ description: "Column number to jump to (1-indexed)." }),
      ),
    }),
    async execute(_id, params, _signal) {
      if (!state.peer) {
        return errorContent("Neovim is not linked.");
      }
      try {
        await state.peer.proto.request("open_in_nvim", {
          path: params.path,
          line: params.line,
          column: params.column,
        });
        return okContent({ success: true, path: params.path });
      } catch (err: any) {
        return errorContent(
          `Failed to open in Neovim: ${String(err?.message || err)}`,
        );
      }
    },
  });
}
