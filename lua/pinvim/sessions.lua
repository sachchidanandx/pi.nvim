---@brief [[
--- Discover pi sessions from the socket directory.
---
--- Each running pi (with the nvim-bridge extension) writes:
---   <pid>.sock        AF_UNIX listening socket
---   <pid>.sock.meta   JSON { pid, startedAt, cwd, model, label }
---
--- The picker lists from the .meta files without connecting, and cleans up
--- stale artifacts (meta with no matching socket, obsolete HTTP <port>.lock
--- files).
---@brief ]]
---@module 'pinvim.sessions'
local M = {}

local utils = require("pinvim.utils")

---@class PiSession
---@field pid number
---@field sock_path string
---@field meta_path string
---@field startedAt number
---@field cwd string
---@field model string|nil
---@field label string|nil

--- Format a startedAt timestamp as a short "Nm ago" / "Ns ago" string.
---@param startedAt number  ms since epoch
---@return string
local function age(startedAt)
  if not startedAt then
    return "?"
  end
  local secs = math.floor((os.time() - math.floor(startedAt / 1000)))
  if secs < 60 then
    return secs .. "s ago"
  elseif secs < 3600 then
    return math.floor(secs / 60) .. "m ago"
  elseif secs < 86400 then
    return math.floor(secs / 3600) .. "h ago"
  else
    return math.floor(secs / 86400) .. "d ago"
  end
end

local function shorten_home(p)
  if not p then
    return "?"
  end
  local home = vim.fn.expand("~")
  if home ~= "" and p:sub(1, #home) == home then
    return "~" .. p:sub(#home + 1)
  end
  return p
end

--- Format a session for the picker.
---@param s PiSession
---@return string
function M.format_item(s)
  local parts = {
    tostring(s.pid),
    age(s.startedAt),
    shorten_home(s.cwd or "?"),
  }
  if s.model then
    table.insert(parts, s.model)
  end
  if s.label then
    table.insert(parts, 1, s.label)
  end
  return table.concat(parts, " · ")
end

--- Parse a .sock.meta file into a PiSession (or nil if invalid/incomplete).
---@param meta_path string
---@param sock_path string
---@return PiSession|nil
local function parse_meta(meta_path, sock_path)
  local content = vim.fn.readfile(meta_path)
  if not content or #content == 0 then
    return nil
  end
  local data, err = utils.json_decode(table.concat(content, "\n"))
  if not data or not data.pid then
    utils.debug("bad meta " .. meta_path .. ": " .. tostring(err))
    return nil
  end
  -- vim.json.decode turns JSON null into vim.NIL (userdata); normalise to nil
  -- so truthiness checks and table.concat work downstream.
  local function norm(v)
    if v == nil or v == vim.NIL then
      return nil
    end
    return v
  end
  return {
    pid = data.pid,
    sock_path = sock_path,
    meta_path = meta_path,
    startedAt = data.startedAt,
    cwd = data.cwd,
    model = norm(data.model),
    label = norm(data.label),
  }
end

--- Check whether a unix socket path is currently connectable.
--- (Cheaper than a full connect: we trust file existence + that it's a socket.
--- A crashed pi may leave a stale .sock; the real connect in bridge.link will
--- fail and clean up. We avoid touching every session on list.)
---@param sock_path string
---@return boolean
local function socket_exists(sock_path)
  local stat = vim.uv.fs_stat(sock_path)
  return stat ~= nil
end

--- List live pi sessions from the socket directory. Also performs lazy stale
--- cleanup: meta files without a matching socket are unlinked.
---@param socket_dir string
---@return PiSession[]
function M.list(socket_dir)
  local res = {}
  if vim.fn.isdirectory(socket_dir) == 0 then
    return res
  end

  local entries = vim.fn.readdir(socket_dir)
  -- index meta and sock names
  local metas = {}
  for _, f in ipairs(entries) do
    if f:match("%.sock%.meta$") then
      metas[f] = true
    end
  end

  for _, f in ipairs(entries) do
    -- a .sock.meta file
    if f:match("%.sock%.meta$") then
      local base = f:gsub("%.meta$", "") -- <pid>.sock
      local sock_path = socket_dir .. "/" .. base
      if socket_exists(sock_path) then
        local s = parse_meta(socket_dir .. "/" .. f, sock_path)
        if s then
          table.insert(res, s)
        end
      else
        -- stale meta: socket gone -> remove meta
        pcall(function()
          vim.fn.delete(socket_dir .. "/" .. f)
        end)
      end
    end
  end

  -- oldest startedAt first for stable display
  table.sort(res, function(a, b)
    return (a.startedAt or 0) < (b.startedAt or 0)
  end)
  return res
end

--- One-time sweep of obsolete HTTP <port>.lock files. Idempotent.
---@param socket_dir string
function M.sweep_old_locks(socket_dir)
  if vim.fn.isdirectory(socket_dir) == 0 then
    return 0
  end
  local n = 0
  for _, f in ipairs(vim.fn.readdir(socket_dir)) do
    if f:match("%.lock$") then
      pcall(function()
        vim.fn.delete(socket_dir .. "/" .. f)
      end)
      n = n + 1
    end
  end
  if n > 0 then
    utils.info("Cleaned up " .. n .. " obsolete HTTP lock file(s).")
  end
  return n
end

--- Interactive picker over live sessions. Calls on_pick(session) on selection.
---@param socket_dir string
---@param on_pick fun(session:PiSession|nil)
function M.pick(socket_dir, on_pick)
  local sessions = M.list(socket_dir)
  if #sessions == 0 then
    utils.warn("No pi sessions found in " .. socket_dir .. ". Start pi (with the nvim-bridge extension) first.")
    on_pick(nil)
    return
  end
  local items = {}
  for _, s in ipairs(sessions) do
    table.insert(items, M.format_item(s))
  end
  vim.ui.select(items, { prompt = "Link to pi session:" }, function(_, idx)
    if not idx then
      on_pick(nil)
      return
    end
    on_pick(sessions[idx])
  end)
end

return M
