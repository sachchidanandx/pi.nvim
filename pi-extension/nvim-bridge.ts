/**
 * pi extension: nvim-bridge
 *
 * Run `pi` in one tmux pane and Neovim in another. This extension starts a
 * tiny localhost HTTP server inside pi, writes a lock file that the pi.nvim
 * Neovim plugin discovers, and lets Neovim push files/selections into pi's
 * context. It also registers tools so the agent can query Neovim (open files,
 * diagnostics, current selection) via the Neovim callback server.
 *
 * Lock files:  $PI_CODING_AGENT_DIR/nvim-bridge/<port>.lock
 *   { pid, port, authToken, cwd, ideName, startedAt }
 *
 * Endpoints (Authorization: Bearer <authToken>):
 *   GET  /status          -> bridge + session state
 *   POST /add             -> add a file/selection as context (no turn)
 *   POST /send            -> add a selection as context (no turn)
 *   POST /prompt          -> send a user message (triggers a turn)
 *   POST /selection       -> update latest selection (live tracking)
 *   POST /register-nvim   -> register Neovim's callback server
 *
 * Tools registered for the LLM:
 *   get_latest_selection  -> last selection nvim pushed
 *   get_nvim_state        -> open buffers / current buffer / cwd (calls nvim)
 *   get_diagnostics       -> LSP diagnostics from nvim
 *   open_in_nvim          -> open a file in nvim at an optional line
 */
import type {
  ExtensionAPI,
  ExtensionContext,
} from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import {
  createServer,
  type Server,
  type IncomingMessage,
  type ServerResponse,
} from "node:http";
import { mkdirSync, writeFileSync, unlinkSync, existsSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { randomUUID } from "node:crypto";

interface NvimInfo {
  port: number;
  authToken: string;
  host: string;
  pid: number;
}

interface SelectionState {
  path: string;
  text: string;
  lineStart: number;
  lineEnd: number;
}

interface BridgeState {
  server: Server | null;
  port: number | null;
  authToken: string;
  lockFile: string | null;
  ctx: ExtensionContext | null;
  nvim: NvimInfo | null;
  latestSelection: SelectionState | null;
  cwd: string;
}

const state: BridgeState = {
  server: null,
  port: null,
  authToken: "",
  lockFile: null,
  ctx: null,
  nvim: null,
  latestSelection: null,
  cwd: process.cwd(),
};

function lockDir(): string {
  const dir =
    process.env.PI_CODING_AGENT_DIR || join(homedir(), ".pi", "agent");
  return join(dir, "nvim-bridge");
}

function writeLockFile(port: number, authToken: string, cwd: string): string {
  const dir = lockDir();
  mkdirSync(dir, { recursive: true });
  const path = join(dir, `${port}.lock`);
  const content = {
    pid: process.pid,
    port,
    authToken,
    cwd,
    ideName: "Neovim",
    startedAt: Date.now(),
  };
  writeFileSync(path, JSON.stringify(content), { encoding: "utf8" });
  return path;
}

function removeLockFile(): void {
  if (state.lockFile && existsSync(state.lockFile)) {
    try {
      unlinkSync(state.lockFile);
    } catch {
      /* ignore */
    }
  }
  state.lockFile = null;
}

// --- Helpers for pushing context into pi -------------------------------

// Prefer the pi API object captured at load time.
let piApi: ExtensionAPI | null = null;

// Queue a context message for the next user prompt; does not trigger a turn.
// display:true so it shows in the TUI; custom messages are stored in the
// session and surfaced to the LLM on the next user prompt.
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
  if (!ctx) return;
  if (ctx.mode === "tui") {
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

// --- HTTP request handling ---------------------------------------------

function sendJson(res: ServerResponse, status: number, body: unknown): void {
  const json = JSON.stringify(body ?? {});
  res.writeHead(status, {
    "Content-Type": "application/json",
    "Content-Length": Buffer.byteLength(json),
    Connection: "close",
  });
  res.end(json);
}

function readBody(req: IncomingMessage): Promise<string> {
  return new Promise((resolve, reject) => {
    let data = "";
    req.on("data", (chunk) => {
      data += chunk;
      if (data.length > 5 * 1024 * 1024) {
        reject(new Error("body too large"));
        req.destroy();
      }
    });
    req.on("end", () => resolve(data));
    req.on("error", reject);
  });
}

function authorized(req: IncomingMessage): boolean {
  if (!state.authToken) return true;
  const h = req.headers["authorization"] || "";
  const m = String(h).match(/^Bearer\s+(.+)$/);
  return !!m && m[1] === state.authToken;
}

async function handle(
  req: IncomingMessage,
  res: ServerResponse,
): Promise<void> {
  const url = (req.url || "/").split("?")[0];
  const method = req.method || "GET";

  if (!authorized(req)) {
    sendJson(res, 401, { error: "unauthorized" });
    return;
  }

  if (url === "/status" && method === "GET") {
    const ctx = state.ctx;
    sendJson(res, 200, {
      ok: true,
      port: state.port,
      pid: process.pid,
      cwd: state.cwd,
      nvim: state.nvim,
      hasSelection: !!state.latestSelection,
      sessionFile: ctx?.sessionManager?.getSessionFile?.() ?? null,
      model: ctx?.model ? `${ctx.model.provider}/${ctx.model.id}` : null,
    });
    return;
  }

  if (url === "/register-nvim" && method === "POST") {
    const body = JSON.parse((await readBody(req)) || "{}");
    state.nvim = {
      port: Number(body.port),
      authToken: String(body.authToken || ""),
      host: String(body.host || "127.0.0.1"),
      pid: Number(body.pid || 0),
    };
    state.ctx?.ui.notify?.("Neovim linked", "info");
    sendJson(res, 200, { ok: true });
    return;
  }

  if (url === "/selection" && method === "POST") {
    const body = JSON.parse((await readBody(req)) || "{}");
    state.latestSelection = {
      path: String(body.path || ""),
      text: String(body.text || ""),
      lineStart: Number(body.lineStart || 0),
      lineEnd: Number(body.lineEnd || 0),
    };
    sendJson(res, 200, { ok: true });
    return;
  }

  if (url === "/add" && method === "POST") {
    const body = JSON.parse((await readBody(req)) || "{}");
    const path = String(body.path || "");
    if (!path) {
      sendJson(res, 400, { error: "path required" });
      return;
    }
    const ref = fileRef(path, body.lineStart, body.lineEnd);
    pushContext(`Context from Neovim: @${ref}`);
    prefillEditor(`@${ref}`);
    state.ctx?.ui.notify?.(`Added @${ref} to context`, "info");
    sendJson(res, 200, { ok: true });
    return;
  }

  if (url === "/send" && method === "POST") {
    const body = JSON.parse((await readBody(req)) || "{}");
    const path = String(body.path || "");
    const text = String(body.text || "");
    const ref = fileRef(path, body.lineStart, body.lineEnd);
    const block = text ? `\n\n\`\`\`\n${text}\n\`\`\`\n` : "";
    pushContext(`Selection from Neovim @${ref}:${block}`);
    prefillEditor(`@${ref} `);
    state.ctx?.ui.notify?.(`Sent selection @${ref} to context`, "info");
    sendJson(res, 200, { ok: true });
    return;
  }

  if (url === "/prompt" && method === "POST") {
    const body = JSON.parse((await readBody(req)) || "{}");
    const message = String(body.message || "");
    if (!message) {
      sendJson(res, 400, { error: "message required" });
      return;
    }
    const ref = body.path
      ? fileRef(String(body.path), body.lineStart, body.lineEnd)
      : null;
    const full = ref ? `${message}\n\n(@${ref})` : message;
    if (piApi && typeof (piApi as any).sendUserMessage === "function") {
      (piApi as any).sendUserMessage(full);
      state.ctx?.ui.notify?.("Prompt sent from Neovim", "info");
      sendJson(res, 200, { ok: true });
    } else {
      sendJson(res, 503, { error: "agent api not ready" });
    }
    return;
  }

  sendJson(res, 404, { error: "not found" });
}

// --- Call back into Neovim (for tools) ---------------------------------

async function nvimFetch(pathname: string, init?: RequestInit): Promise<any> {
  if (!state.nvim) {
    throw new Error(
      "Neovim is not linked. Use :PiStart in Neovim after starting pi.",
    );
  }
  const url = `http://${state.nvim.host}:${state.nvim.port}${pathname}`;
  const headers: Record<string, string> = {};
  if (state.nvim.authToken) {
    headers["Authorization"] = `Bearer ${state.nvim.authToken}`;
  }
  if (init?.body) {
    headers["Content-Type"] = "application/json";
  }
  const res = await fetch(url, {
    method: init?.method || "GET",
    headers,
    body: init?.body,
    signal: init?.signal,
  });
  if (!res.ok) {
    const text = await res.text().catch(() => "");
    throw new Error(`nvim ${pathname} -> ${res.status}: ${text}`);
  }
  return res.json();
}

// --- Extension factory -------------------------------------------------

export default function (pi: ExtensionAPI) {
  piApi = pi;

  pi.on("session_start", async (_event, ctx) => {
    state.ctx = ctx;
    state.cwd = ctx.cwd || process.cwd();
    state.authToken = randomUUID();

    const server = createServer((req, res) => {
      handle(req, res).catch((err) => {
        try {
          sendJson(res, 500, { error: String(err) });
        } catch {
          /* ignore */
        }
      });
    });

    server.on("error", (err) => {
      ctx.ui.notify(`nvim-bridge server error: ${err.message}`, "error");
    });

    server.listen(0, "127.0.0.1", () => {
      const addr = server.address();
      if (addr && typeof addr === "object") {
        state.port = addr.port;
        try {
          state.lockFile = writeLockFile(
            state.port,
            state.authToken,
            state.cwd,
          );
          ctx.ui.setStatus?.("nvim-bridge", `nvim-bridge :${state.port}`);
        } catch (err) {
          ctx.ui.notify(
            `nvim-bridge lock file failed: ${String(err)}`,
            "error",
          );
        }
      }
    });

    state.server = server;
  });

  pi.on("session_shutdown", async () => {
    if (state.server) {
      try {
        state.server.close();
      } catch {
        /* ignore */
      }
      state.server = null;
    }
    removeLockFile();
    state.ctx = null;
    state.port = null;
    state.nvim = null;
  });

  // --- Tools: let the agent query Neovim ------------------------------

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
      return {
        content: [
          {
            type: "text",
            text: JSON.stringify({
              path: s.path,
              lineStart: s.lineStart,
              lineEnd: s.lineEnd,
              text: s.text,
            }),
          },
        ],
      };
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
      try {
        const data = await nvimFetch("/state");
        return { content: [{ type: "text", text: JSON.stringify(data) }] };
      } catch (err) {
        return {
          content: [
            { type: "text", text: `Failed to query Neovim: ${String(err)}` },
          ],
          isError: true,
        };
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
      try {
        const data = await nvimFetch("/diagnostics");
        let diags = (data as any)?.diagnostics || [];
        if (params.path) {
          diags = diags.filter((d: any) => d.file === params.path);
        }
        return {
          content: [
            { type: "text", text: JSON.stringify({ diagnostics: diags }) },
          ],
        };
      } catch (err) {
        return {
          content: [
            {
              type: "text",
              text: `Failed to query Neovim diagnostics: ${String(err)}`,
            },
          ],
          isError: true,
        };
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
      try {
        await nvimFetch("/open", {
          method: "POST",
          body: JSON.stringify({
            path: params.path,
            line: params.line,
            col: params.column,
          }),
        });
        return {
          content: [{ type: "text", text: `Opened ${params.path} in Neovim.` }],
        };
      } catch (err) {
        return {
          content: [
            { type: "text", text: `Failed to open in Neovim: ${String(err)}` },
          ],
          isError: true,
        };
      }
    },
  });
}
