---@brief [[
--- Default configuration for pi.nvim.
---@brief ]]
---@module 'pinvim.config'
local M = {}

---@class PiNvimConfig
---@field lock_dir? string           Directory where pi writes bridge lock files
---@field server? PiNvimServerConfig  nvim-side callback server (for pi tools)
---@field selection? PiNvimSelectionConfig
---@field send_behavior? "context"|"prompt"  What PiSend does (default "context")
---@field default_prompt? string      Wrapping text used when send_behavior="prompt"
---@field auto_start_server? boolean  Start nvim callback server on setup
---@field auto_select? "cwd"|"recent"|nil  How to auto-pick a pi session
---@field log_level? "debug"|"info"|"warn"|"error"

---@class PiNvimServerConfig
---@field enabled? boolean
---@field host? string
---@field port? number   0 = random

---@class PiNvimSelectionConfig
---@field track? boolean       Push live selection changes to pi
---@field debounce_ms? number

M.defaults = {
  lock_dir = nil, -- resolved in init to ~/.pi/agent/nvim-bridge or $PI_CODING_AGENT_DIR/nvim-bridge
  server = {
    enabled = true,
    host = "127.0.0.1",
    port = 0,
  },
  selection = {
    track = false,
    debounce_ms = 150,
  },
  send_behavior = "context",
  default_prompt = "Here is a selection from %s (lines %d-%d). Help me with it:",
  auto_start_server = true,
  auto_select = "cwd",
  log_level = "info",
}

---@param opts table|nil
---@return PiNvimConfig
function M.apply(opts)
  opts = opts or {}
  local cfg = vim.deepcopy(M.defaults)
  cfg = vim.tbl_deep_extend("force", cfg, opts)
  if cfg.lock_dir == nil then
    local dir = os.getenv("PI_CODING_AGENT_DIR")
    if dir == nil or dir == "" then
      dir = vim.fn.expand("~/.pi/agent")
    end
    cfg.lock_dir = dir .. "/nvim-bridge"
  end
  return cfg
end

return M
