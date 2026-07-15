---@brief [[
--- Small utilities for pi.nvim: logging, json, http client (via curl).
---@brief ]]
---@module 'pinvim.utils'
local M = {}

local config = require("pinvim.config")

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

--- Generate a random UUID v4.
---@return string
function M.uuid()
  local template = "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx"
  local bytes = {}
  for i = 1, 32 do
    bytes[i] = math.random(0, 15)
  end
  local bi = 1
  return (template:gsub("[xy]", function(c)
    local v
    if c == "x" then
      v = bytes[bi]
    else
      v = bit.band(bit.bor(bytes[bi], 0x8), 0xb)
    end
    bi = bi + 1
    return string.format("%x", v)
  end))
end

--- HTTP POST/GET using curl (async via vim.system).
--- @param method string  "GET"|"POST"
--- @param url string
--- @param opts {headers?:table, body?:string, timeout?:number, on_done?:fun(ok:boolean, body:string, status:number), sync?:boolean}
--- @return boolean ok, string body, number status  (only meaningful when sync)
function M.http(method, url, opts)
  opts = opts or {}
  local args = { "-sS", "-X", method, "-m", tostring(opts.timeout or 5) }
  -- write body to a temp file to avoid shell escaping issues
  local body_file
  if opts.body then
    body_file = vim.fn.tempname()
    local f = io.open(body_file, "w")
    if f then
      f:write(opts.body)
      f:close()
    end
    vim.list_extend(args, { "--data-binary", "@" .. body_file })
  end
  if opts.headers then
    for k, v in pairs(opts.headers) do
      vim.list_extend(args, { "-H", k .. ": " .. v })
    end
  end
  args[#args + 1] = url
  if opts.sync then
    local out = vim.system({ "curl", unpack(args) }, { text = true }):wait()
    if body_file then pcall(os.remove, body_file) end
    local code = out.code or 0
    local ok = code == 0
    -- curl exit code 0 means success; we don't get http status cheaply in sync path
    return ok, out.stdout or "", ok and 200 or 0
  end
  vim.system({ "curl", unpack(args) }, { text = true }, function(out)
    if body_file then pcall(os.remove, body_file) end
    vim.schedule(function()
      local ok = (out.code or 1) == 0
      if opts.on_done then
        opts.on_done(ok, out.stdout or "", ok and 200 or 0)
      end
    end)
  end)
  return true, "", 200
end

--- Make a relative path from cwd when possible (nicer for prompt text).
---@param path string
---@return string
function M.display_path(path)
  local cwd = vim.fn.getcwd()
  if path and path:sub(1, #cwd) == cwd then
    local rel = path:sub(#cwd + 1)
    if rel:sub(1, 1) == "/" then rel = rel:sub(2) end
    if rel == "" then rel = "./" end
    return rel
  end
  return path or ""
end

return M
