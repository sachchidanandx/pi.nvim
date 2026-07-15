---@brief [[
--- The bridge owns the persistent full-duplex connection to a linked pi
--- session and drives the wire protocol in both directions:
---
---   outbound (nvim -> pi): add / send / prompt / selection(notify)
---   inbound  (pi -> nvim): get_latest_selection / get_nvim_state /
---                           get_diagnostics / open_in_nvim
---
--- All nvim API access in inbound handlers runs inside vim.schedule because
--- libuv read callbacks fire off the main loop.
---@brief ]]
---@module 'pinvim.bridge'
local M = {}

local utils = require("pinvim.utils")
local socket_mod = require("pinvim.socket")
local protocol = require("pinvim.protocol")

---@class PiBridgeState
---@field cfg PiNvimConfig
---@field sock PiSocket|nil
---@field proto PiProto|nil
---@field linked boolean
---@field handshake_done boolean
---@field queue string[]           frames waiting for handshake to flush
---@field meta PiSession|nil       the session we linked to
---@field latest_selection table|nil
---@field link_cb fun(ok:boolean, err?:string)|nil

M.state = {
  cfg = nil,
  sock = nil,
  proto = nil,
  linked = false,
  handshake_done = false,
  queue = {},
  meta = nil,
  latest_selection = nil,
  link_cb = nil,
}

function M.is_linked()
  return M.state.linked and M.state.sock ~= nil
end

function M.target_info()
  if not M.state.meta then
    return nil
  end
  return M.state.meta
end

-- ---- inbound handlers (pi -> nvim) -------------------------------------
-- Each runs in vim.schedule (the read callback already schedules the frame
-- dispatch, but these handlers touch nvim APIs so they must be on main loop).

local function sched(fn)
  return function(params, reply)
    vim.schedule(function()
      local ok, result, err = pcall(fn, params)
      if ok then
        reply(true, result)
      else
        reply(false, nil, { code = "internal", message = tostring(result) })
      end
    end)
  end
end

local handlers = {
  get_latest_selection = sched(function(_params)
    local sel = M.state.latest_selection
    if not sel then
      return { selection = nil }
    end
    return {
      selection = {
        path = sel.path,
        lineStart = sel.lineStart,
        lineEnd = sel.lineEnd,
        text = sel.text,
      },
    }
  end),

  get_nvim_state = sched(function(_params)
    local bufs = {}
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(b) then
        table.insert(bufs, {
          bufnr = b,
          name = vim.api.nvim_buf_get_name(b),
          filetype = vim.bo[b].filetype,
          modified = vim.bo[b].modified,
        })
      end
    end
    local cur = vim.api.nvim_get_current_buf()
    return {
      cwd = vim.fn.getcwd(),
      current = {
        bufnr = cur,
        name = vim.api.nvim_buf_get_name(cur),
        filetype = vim.bo[cur].filetype,
      },
      buffers = bufs,
    }
  end),

  get_diagnostics = sched(function(params)
    local diags = vim.diagnostic.get()
    local by_file = {}
    for _, d in ipairs(diags) do
      local name = vim.api.nvim_buf_get_name(d.bufnr)
      local sev = vim.diagnostic.severity[d.severity] or "Unknown"
      table.insert(by_file, {
        file = name,
        severity = sev,
        message = d.message,
        source = d.source,
        lnum = d.lnum + 1,
        col = d.col + 1,
      })
    end
    if params and params.path then
      local filtered = {}
      for _, d in ipairs(by_file) do
        if d.file == params.path then
          table.insert(filtered, d)
        end
      end
      by_file = filtered
    end
    return { diagnostics = by_file }
  end),

  open_in_nvim = sched(function(params)
    local path = params and params.path
    if not path or path == "" then
      return nil, { code = "bad_params", message = "path required" }
    end
    local cmd = "edit " .. vim.fn.fnameescape(path)
    if params.line then
      cmd = cmd
        .. " | call cursor(" .. tonumber(params.line) .. ", " .. tonumber(params.column or 1) .. ")"
    end
    vim.cmd(cmd)
    return { success = true }
  end),
}

-- ---- frame dispatch (incoming from pi) ---------------------------------

local function send_frame(json)
  local sock = M.state.sock
  if not sock then
    return false
  end
  sock:write(json, function(err)
    if err then
      utils.debug("write error: " .. err)
    end
  end)
  return true
end

local function reply_ok(id, result)
  send_frame(protocol.encode_reply(id, result))
end

local function reply_err(id, code, message)
  send_frame(protocol.encode_error(id, code, message))
end

local function on_frame(payload)
  local frame, err = protocol.decode(payload)
  if not frame then
    utils.warn("dropping malformed frame: " .. tostring(err))
    return
  end

  if frame.kind == "reply" or frame.kind == "error" then
    if M.state.proto then
      M.state.proto:resolve_reply(frame)
    end
    return
  end

  if frame.kind == "invalid" then
    utils.warn("invalid envelope; closing connection")
    M._unlink("protocol_error", "invalid envelope")
    return
  end

  if frame.kind == "request" then
    local id = frame.id
    local handler = handlers[frame.method]
    if not handler then
      reply_err(id, "unknown_method", "unknown method: " .. tostring(frame.method))
      return
    end
    -- reply closure captures id
    local function reply(ok, result, e)
      if ok then
        reply_ok(id, result)
      else
        reply_err(id, (e and e.code) or "internal", (e and e.message) or "error")
      end
    end
    handler(frame.params, reply)
    return
  end

  if frame.kind == "notification" then
    -- We don't currently expect notifications from pi in v1; log and drop.
    utils.debug("ignoring notification from pi: " .. tostring(frame.method))
    return
  end
end

-- ---- connection lifecycle ----------------------------------------------

local function on_eof()
  utils.debug("socket eof")
  M._unlink("connection_closed", "pi closed the connection")
end

local function on_error(err)
  utils.debug("socket error: " .. tostring(err))
  M._unlink("connection_closed", tostring(err))
end

--- Internal: tear down the current link and notify waiters.
---@param code string
---@param message string
function M._unlink(code, message)
  local was_linked = M.state.linked
  M.state.linked = false
  M.state.handshake_done = false
  M.state.queue = {}
  M.state.meta = nil
  if M.state.proto then
    M.state.proto:drop_pending(code, message)
    M.state.proto = nil
  end
  if M.state.sock then
    M.state.sock:close()
    M.state.sock = nil
  end
  if M.state.link_cb then
    M.state.link_cb(false, message)
    M.state.link_cb = nil
  end
  if was_linked then
    vim.schedule(function()
      utils.info("Unlinked from pi (" .. message .. ")")
    end)
  end
end

--- Link to a pi session by its socket path.
---@param sock_path string
---@param meta PiSession
---@param on_done fun(ok:boolean, err?:string)
function M.link(sock_path, meta, on_done)
  -- tear down any existing link first
  if M.state.sock then
    M._unlink("relink", "re-linking")
  end

  local cfg = M.state.cfg
  M.state.meta = meta
  M.state.link_cb = on_done
  M.state.handshake_done = false
  M.state.queue = {}

  local proto = protocol.new({ timeout_ms = cfg.request_timeout_ms })
  M.state.proto = proto

  local sock = socket_mod.new({
    max_payload = cfg.max_payload_bytes,
    on_frame = on_frame,
    on_eof = on_eof,
    on_error = on_error,
  })
  M.state.sock = sock

  sock:connect(sock_path, function(ok, err)
    if not ok then
      M._unlink("connect_failed", "connect failed: " .. tostring(err))
      return
    end
    -- send handshake
    local _id, json = proto:request("handshake", {
      v = 1,
      client = "nvim",
      pid = vim.fn.getpid(),
    }, function(hs_ok, result, hs_err)
      if not hs_ok then
        M._unlink("handshake_failed", (hs_err and hs_err.message) or "handshake failed")
        return
      end
      -- strict version check
      if not result or result.v ~= 1 then
        M._unlink("version_mismatch", "pi protocol version unsupported")
        return
      end
      -- send register-nvim
      local _id2, json2 = proto:request("register-nvim", {
        pid = vim.fn.getpid(),
      }, function(reg_ok, _result, reg_err)
        M.state.handshake_done = true
        M.state.linked = true
        -- flush queued frames
        for _, frame in ipairs(M.state.queue) do
          send_frame(frame)
        end
        M.state.queue = {}
        if reg_ok then
          M.state.link_cb = nil
          on_done(true)
        else
          M._unlink("register_failed", (reg_err and reg_err.message) or "register-nvim failed")
        end
      end)
      send_frame(json2)
    end)
    send_frame(json)
  end)
end

--- Unlink explicitly (user :PiStop / VimLeavePre).
function M.unlink()
  M._unlink("unlinked", "stopped")
end

-- ---- outbound queueing helper ------------------------------------------

local function enqueue_or_send(json)
  if M.state.handshake_done then
    return send_frame(json)
  end
  if #M.state.queue < 64 then
    table.insert(M.state.queue, json)
    return true
  end
  return false
end

-- ---- outbound API (nvim -> pi) -----------------------------------------

local function request(method, params, cb)
  if not M.state.proto or not M.state.sock then
    if cb then
      cb(false, nil, { code = "not_linked", message = "Not linked to a pi session." })
    end
    return false
  end
  local _id, json = M.state.proto:request(method, params, function(ok, result, err)
    if cb then
      cb(ok, result, err)
    end
  end)
  return enqueue_or_send(json)
end

local function notify(method, params)
  if not M.state.sock then
    return false
  end
  return enqueue_or_send(protocol.encode_notification(method, params))
end

--- Add a file/selection as context (no turn).
---@param params {path:string, lineStart?:number, lineEnd?:number}
---@param cb? fun(ok:boolean, result?:table, err?:{code:string,message:string})
function M.add(params, cb)
  return request("add", params, cb)
end

--- Send a visual selection as context (no turn).
---@param params {path:string, lineStart?:number, lineEnd?:number, text:string}
---@param cb? fun(ok:boolean, result?:table, err?:{code:string,message:string})
function M.send(params, cb)
  return request("send", params, cb)
end

--- Send a user message (triggers a turn).
---@param params {message:string, path?:string, lineStart?:number, lineEnd?:number}
---@param cb? fun(ok:boolean, result?:table, err?:{code:string,message:string})
function M.prompt(params, cb)
  return request("prompt", params, cb)
end

--- Push the latest selection to pi (notification, no reply, drops ok).
---@param params {path:string, text:string, lineStart:number, lineEnd:number}
function M.notify_selection(params)
  M.state.latest_selection = params
  return notify("selection", params)
end

--- Set the latest selection locally (without pushing) so tool replies are fast.
function M.set_selection(sel)
  M.state.latest_selection = sel
end

return M
