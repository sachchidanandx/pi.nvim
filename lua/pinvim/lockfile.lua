---@brief [[
--- Reads pi bridge lock files written by the nvim-bridge pi extension.
--- Each lock file: ~/.pi/agent/nvim-bridge/<port>.lock
--- { pid, port, authToken, cwd, ideName, startedAt }
---@brief ]]
---@module 'pinvim.lockfile'
local M = {}

local utils = require("pinvim.utils")

---@class PiBridgeLock
---@field pid number
---@field port number
---@field authToken string
---@field cwd string
---@field ideName string
---@field startedAt number

---@param lock_dir string
---@return PiBridgeLock[]
function M.list(lock_dir)
  local res = {}
  if vim.fn.isdirectory(lock_dir) == 0 then
    return res
  end
  for _, f in ipairs(vim.fn.readdir(lock_dir)) do
    if f:match("%.lock$") then
      local path = lock_dir .. "/" .. f
      local content = vim.fn.readfile(path)
      if content and #content > 0 then
        local data, err = utils.json_decode(table.concat(content, "\n"))
        if data and data.port and data.authToken then
          data.file = path
          table.insert(res, data)
        elseif err then
          utils.debug("Failed to parse lock " .. path .. ": " .. tostring(err))
        end
      end
    end
  end
  return res
end

--- Pick a lock file by strategy.
---@param lock_dir string
---@param strategy "cwd"|"recent"|nil
---@return PiBridgeLock|nil
function M.pick(lock_dir, strategy)
  local locks = M.list(lock_dir)
  if #locks == 0 then
    return nil
  end
  if strategy == "cwd" then
    local cwd = vim.fn.getcwd()
    for _, l in ipairs(locks) do
      if l.cwd == cwd then
        return l
      end
    end
  end
  -- recent: highest startedAt, fall back to highest port
  table.sort(locks, function(a, b)
    return (a.startedAt or 0) > (b.startedAt or 0)
  end)
  return locks[1]
end

return M
