---@brief [[
--- Default configuration for pi.nvim (socket transport).
---@brief ]]
---@module 'pinvim.config'
local M = {}

---@class PiNvimConfig
---@field socket_dir? string        Directory holding pi *.sock + *.sock.meta
---@field request_timeout_ms? number  Pending request timeout (ms)
---@field max_payload_bytes? number   Max frame payload size
---@field send_behavior? "context"|"prompt"  What PiSend does (default "context")
---@field default_prompt? string      Wrapping text used when send_behavior="prompt"
---@field selection? PiNvimSelectionConfig
---@field log_level? "debug"|"info"|"warn"|"error"

---@class PiNvimSelectionConfig
---@field track? boolean       Push live selection changes to pi
---@field debounce_ms? number

M.defaults = {
  socket_dir = nil, -- resolved in apply() to ~/.pi/agent/nvim-bridge
  request_timeout_ms = 10000,
  max_payload_bytes = 8 * 1024 * 1024, -- 8 MiB
  send_behavior = "context",
  default_prompt = "Here is a selection from %s (lines %d-%d). Help me with it:",
  selection = {
    track = false,
    debounce_ms = 150,
  },
  log_level = "info",
}

--- Keys removed by the socket transport; warn if a user still passes them.
local removed_keys = {
  auto_select = "auto_select is removed; use :PiLink (<leader>al) to link a pi session.",
  auto_start_server = "auto_start_server is removed; there is no nvim server (single socket).",
  lock_dir = "lock_dir is renamed to socket_dir (default path unchanged).",
  server = "server.* is removed; the socket is a single full-duplex connection.",
}

---@param opts table|nil
---@return PiNvimConfig
function M.apply(opts)
  opts = opts or {}

  for k, msg in pairs(removed_keys) do
    if opts[k] ~= nil then
      vim.schedule(function()
        vim.notify("[pi.nvim] " .. msg, vim.log.levels.WARN)
      end)
    end
  end
  -- migrate the old lock_dir key if the user still uses it
  if opts.lock_dir ~= nil and opts.socket_dir == nil then
    opts.socket_dir = opts.lock_dir
    opts.lock_dir = nil
  end

  local cfg = vim.deepcopy(M.defaults)
  cfg = vim.tbl_deep_extend("force", cfg, opts)
  if cfg.socket_dir == nil then
    local utils = require("pinvim.utils")
    cfg.socket_dir = utils.default_socket_dir()
  end
  return cfg
end

return M
