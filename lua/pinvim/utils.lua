---@brief [[
--- Small utilities for pi.nvim: logging, json, paths.
--- (HTTP/curl and uuid helpers were removed with the socket transport.)
---@brief ]]
---@module 'pinvim.utils'
local M = {}

M.level_num = { debug = 1, info = 2, warn = 3, error = 4 }

local function level_enabled(level)
  local want = M._log_level or "info"
  return (M.level_num[level] or 2) >= (M.level_num[want] or 2)
end

function M.log(level, msg)
  if not level_enabled(level) then
    return
  end
  local prefix = "[pi.nvim] "
  if level == "error" then
    vim.notify(prefix .. msg, vim.log.levels.ERROR)
  elseif level == "warn" then
    vim.notify(prefix .. msg, vim.log.levels.WARN)
  elseif level == "info" then
    vim.notify(prefix .. msg, vim.log.levels.INFO)
  else
    vim.schedule(function()
      vim.api.nvim_out_write(prefix .. msg .. "\n")
    end)
  end
end

function M.debug(msg) M.log("debug", msg) end
function M.info(msg) M.log("info", msg) end
function M.warn(msg) M.log("warn", msg) end
function M.error(msg) M.log("error", msg) end

function M.set_log_level(level) M._log_level = level end

---@param obj table
---@return string
function M.json_encode(obj)
  return vim.json.encode(obj)
end

---@param str string
---@return table|nil, string|nil
function M.json_decode(str)
  local ok, res = pcall(vim.json.decode, str)
  if not ok then
    return nil, res
  end
  return res, nil
end

--- 4-byte big-endian uint32 encode (LuaJIT has no string.pack).
---@param n number
---@return string
function M.be32_encode(n)
  return string.char(
    math.floor(n / 0x1000000) % 0x100,
    math.floor(n / 0x10000) % 0x100,
    math.floor(n / 0x100) % 0x100,
    n % 0x100
  )
end

--- 4-byte big-endian uint32 decode (s must be exactly 4 bytes).
---@param s string
---@return number
function M.be32_decode(s)
  return s:byte(1) * 0x1000000
    + s:byte(2) * 0x10000
    + s:byte(3) * 0x100
    + s:byte(4)
end

--- Project root for spawning pi: LazyVim root when available, else cwd.
---@return string
function M.root_dir()
  local ok, lv = pcall(require, "lazyvim.util")
  if ok and lv and lv.root then
    local root = type(lv.root) == "function" and lv.root() or (lv.root.get and lv.root.get())
    if type(root) == "string" and root ~= "" then
      return root
    end
  end
  return vim.fn.getcwd()
end

--- Make a relative path from cwd when possible (nicer for prompt text).
---@param path string
---@return string
function M.display_path(path)
  local cwd = vim.fn.getcwd()
  if path and path:sub(1, #cwd) == cwd then
    local rel = path:sub(#cwd + 1)
    if rel:sub(1, 1) == "/" then
      rel = rel:sub(2)
    end
    if rel == "" then
      rel = "./"
    end
    return rel
  end
  return path or ""
end

return M
