---@brief [[
--- Default configuration for pi.nvim (embedded design).
---@brief ]]
---@module 'pinvim.config'
local M = {}

---@class PiNvimConfig
---@field cmd? string                       pi executable (default "pi")
---@field pi_args? string[]                 extra args appended to the pi command
---@field cwd? fun():string                 working directory for pi (default: LazyVim root or getcwd)
---@field position? "float"|"left"|"right"|"bottom"|"buffer"  where the pi terminal opens
---@field float? PiNvimFloatConfig
---@field split_size? number                width (left/right) or height (bottom) as a fraction of the editor
---@field auto_start? boolean               spawn pi (hidden) at setup()
---@field focus_on_send? boolean            enter the pi terminal after sending context
---@field start_in_insert? boolean          enter terminal-insert mode when focusing the pi terminal
---@field kill_on_exit? boolean             stop the pi job when nvim exits
---@field request_timeout_ms? number        pending request timeout (ms)
---@field max_payload_bytes? number         max frame payload size
---@field selection? PiNvimSelectionConfig
---@field log_level? "debug"|"info"|"warn"|"error"

---@class PiNvimFloatConfig
---@field width? number    fraction of editor columns (0-1)
---@field height? number   fraction of editor lines (0-1)
---@field border? string   nvim_open_win border
---@field title? string

---@class PiNvimSelectionConfig
---@field track? boolean       push live selection changes to pi
---@field debounce_ms? number

M.defaults = {
  cmd = "pi",
  pi_args = {},
  cwd = nil,
  position = "float",
  float = {
    width = 0.85,
    height = 0.85,
    border = "rounded",
    title = " pi ",
  },
  split_size = 0.35,
  auto_start = false,
  focus_on_send = true,
  start_in_insert = true,
  kill_on_exit = true,
  request_timeout_ms = 10000,
  max_payload_bytes = 8 * 1024 * 1024, -- 8 MiB
  selection = {
    track = false,
    debounce_ms = 150,
  },
  log_level = "info",
}

--- Keys removed by the embedded design; warn if a user still passes them.
local removed_keys = {
  send_behavior = "send_behavior is removed; PiSend now injects context into the embedded pi editor.",
  default_prompt = "default_prompt is removed; use :PiSend! / :PiPrompt for immediate turns.",
  socket_dir = "socket_dir is removed; the embedded pi session uses a private socket.",
  auto_select = "auto_select is removed; there is no session picker (1 nvim : 1 pi).",
  auto_start_server = "auto_start_server is removed; there is no nvim server (single socket).",
  lock_dir = "lock_dir is removed; the embedded pi session uses a private socket.",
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

  local cfg = vim.deepcopy(M.defaults)
  cfg = vim.tbl_deep_extend("force", cfg, opts)
  return cfg
end

return M
