---@brief [[
--- A minimal HTTP/1.1 server (vim.uv TCP) that lets the pi agent call back
--- into Neovim. This mirrors claudecode.nvim's bidirectional MCP tools:
---   GET  /state       -> open buffers, current buf, cwd
---   GET  /selection   -> latest visual selection
---   GET  /diagnostics -> LSP diagnostics
---   POST /open        -> open a file (optionally at line/col)
---   POST /notify      -> show a vim.notify
--- Auth: Bearer <token>, localhost only.
---@brief ]]
---@module 'pinvim.server'
local M = {}

local utils = require("pinvim.utils")

M.state = {
  server = nil,
  port = nil,
  auth_token = nil,
  host = "127.0.0.1",
  latest_selection = nil,
}

local function parse_request(data)
  -- Split headers / body at \r\n\r\n
  local header_end = data:find("\r\n\r\n", 1, true)
  if not header_end then
    return nil
  end
  local head = data:sub(1, header_end - 1)
  local body = data:sub(header_end + 4)
  local lines = vim.split(head, "\r\n")
  local request_line = lines[1] or ""
  local method, path, proto = request_line:match("^(%S+)%s+(%S+)%s+(%S+)$")
  local headers = {}
  for i = 2, #lines do
    local k, v = lines[i]:match("^(.-):%s*(.*)$")
    if k then
      headers[k:lower()] = v
    end
  end
  return {
    method = method,
    path = path,
    proto = proto,
    headers = headers,
    body = body,
  }
end

local function respond(handle, status, body_table)
  local body = body_table and utils.json_encode(body_table) or ""
  local lines = {
    "HTTP/1.1 " .. status,
    "Content-Type: application/json",
    "Content-Length: " .. #body,
    "Connection: close",
    "",
  }
  local head = table.concat(lines, "\r\n") .. "\r\n"
  handle:write(head .. body, function()
    pcall(function() handle:shutdown() end)
    pcall(function() handle:close() end)
  end)
end

local function auth_ok(req, token)
  if not token then
    return true
  end
  local h = req.headers["authorization"]
  if not h then
    return false
  end
  local t = h:match("^Bearer%s+(.+)$")
  return t == token
end

-- Wrap nvim API access in vim.schedule so it's safe from libuv thread.
local function on_nvim(fn, handle)
  vim.schedule(function()
    local ok, res = pcall(fn)
    if ok then
      respond(handle, "200 OK", res)
    else
      respond(handle, "500 Internal Server Error", { error = tostring(res) })
    end
  end)
end

local function get_state()
  local bufs = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) then
      local name = vim.api.nvim_buf_get_name(b)
      local ft = vim.bo[b].filetype
      local modified = vim.bo[b].modified
      table.insert(bufs, { bufnr = b, name = name, filetype = ft, modified = modified })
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
end

local function get_diagnostics()
  local diags = vim.diagnostic.get()
  local by_file = {}
  for _, d in ipairs(diags) do
    local buf = d.bufnr
    local name = vim.api.nvim_buf_get_name(buf)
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
  return { diagnostics = by_file }
end

local function handle_open(req, handle)
  local data = utils.json_decode(req.body) or {}
  local path = data.path
  if not path or path == "" then
    respond(handle, "400 Bad Request", { error = "path required" })
    return
  end
  vim.schedule(function()
    local ok, err = pcall(function()
      local cmd = "edit " .. vim.fn.fnameescape(path)
      if data.line then
        cmd = cmd .. " | call cursor(" .. tonumber(data.line) .. ", " .. tonumber(data.col or 1) .. ")"
      end
      vim.cmd(cmd)
    end)
    if ok then
      respond(handle, "200 OK", { success = true })
    else
      respond(handle, "500 Internal Server Error", { error = tostring(err) })
    end
  end)
end

local function handle_notify(req, handle)
  local data = utils.json_decode(req.body) or {}
  vim.schedule(function()
    utils.info(tostring(data.message or ""))
    respond(handle, "200 OK", { success = true })
  end)
end

local function route(req, handle)
  if not auth_ok(req, M.state.auth_token) then
    respond(handle, "401 Unauthorized", { error = "bad token" })
    return
  end
  local path = req.path:match("^([^%?]*)")
  if path == "/state" and req.method == "GET" then
    on_nvim(get_state, handle)
  elseif path == "/selection" and req.method == "GET" then
    on_nvim(function()
      return { selection = M.state.latest_selection }
    end, handle)
  elseif path == "/diagnostics" and req.method == "GET" then
    on_nvim(get_diagnostics, handle)
  elseif path == "/open" and req.method == "POST" then
    handle_open(req, handle)
  elseif path == "/notify" and req.method == "POST" then
    handle_notify(req, handle)
  else
    respond(handle, "404 Not Found", { error = "unknown route" })
  end
end

--- @param config table  {host?:string, port?:number}
--- @return boolean ok, number|string port_or_err
function M.start(config)
  config = config or {}
  if M.state.server then
    return false, "already running"
  end
  local host = config.host or "127.0.0.1"
  local tcp = vim.uv.new_tcp()
  if not tcp then
    return false, "no tcp"
  end
  local ok, err = pcall(function()
    tcp:bind(host, config.port or 0)
  end)
  if not ok then
    return false, tostring(err)
  end
  local sockname = tcp:getsockname()
  local port = sockname and sockname.port or 0

  tcp:listen(128, function()
    local client = vim.uv.new_tcp()
    tcp:accept(client)
    local chunks = {}
    client:read_start(function(err2, data)
      if err2 or not data then
        if type(data) == "string" then
          table.insert(chunks, data)
        end
        return
      end
      table.insert(chunks, data)
      local full = table.concat(chunks)
      if full:find("\r\n\r\n", 1, true) then
        local req = parse_request(full)
        client:read_stop()
        if req then
          route(req, client)
        else
          respond(client, "400 Bad Request", { error = "bad request" })
        end
      end
    end)
  end)

  M.state.server = tcp
  M.state.host = host
  M.state.port = port
  M.state.auth_token = utils.uuid()
  return true, port
end

function M.stop()
  if M.state.server then
    pcall(function() M.state.server:close() end)
    M.state.server = nil
  end
  M.state.port = nil
end

function M.is_running()
    return M.state.server ~= nil
end

function M.set_selection(sel)
  M.state.latest_selection = sel
end

function M.server_info()
  return {
    port = M.state.port,
    authToken = M.state.auth_token,
    host = M.state.host,
    pid = vim.fn.getpid(),
  }
end

return M
