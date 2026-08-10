---@brief [[
--- The embedded pi terminal: one pi process per nvim instance (1:1).
---
--- pi runs as a real terminal job (vim.fn.termopen) — the genuine pi TUI,
--- no emulation. The terminal buffer is shown in a configurable window
--- position: "float" (default), "left", "right", "bottom" or "buffer"
--- (pi takes over a full window like any other file buffer). Hiding the
--- window keeps the job (and the pi session) alive.
---
--- Spawn command:
---   pi --extension <plugin>/pi-extension/nvim-bridge.ts [--continue] <pi_args>
--- with env PI_NVIM_SOCK=<private socket path> so the bridge extension
--- listens on a deterministic socket this nvim instance connects to.
---@brief ]]
---@module 'pinvim.terminal'
local M = {}

local utils = require("pinvim.utils")

---@class PiTerminalState
---@field cfg PiNvimConfig|nil
---@field buf integer|nil      terminal buffer handle
---@field win integer|nil      window handle (nil when hidden)
---@field job integer|nil      nvim job id
---@field alive boolean        pi process is running
---@field sock_path string|nil private bridge socket path
---@field continue boolean     spawn mode of the current/last job (-c)
---@field on_spawn fun()|nil   called after each successful spawn
---@field on_exit_cb fun()|nil called when the pi process exits
M.state = {
  cfg = nil,
  buf = nil,
  win = nil,
  job = nil,
  alive = false,
  sock_path = nil,
  continue = false,
  on_spawn = nil,
  on_exit_cb = nil,
}

-- ---- paths -----------------------------------------------------------

--- Plugin root (…/pi.nvim) derived from this file's location.
---@return string
local function plugin_root()
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then
    src = src:sub(2)
  end
  return vim.fn.fnamemodify(src, ":h:h:h")
end

--- Absolute path of the bundled nvim-bridge pi extension.
---@return string
function M.extension_path()
  return plugin_root() .. "/pi-extension/nvim-bridge.ts"
end

--- Private socket path of the current/last pi spawn.
--- A fresh path is generated per spawn (see spawn()) so a dying pi process
--- can never unlink the socket file of its replacement.
---@return string
function M.socket_path()
  if not M.state.sock_path then
    local dir = vim.fn.stdpath("state") .. "/pinvim"
    vim.fn.mkdir(dir, "p")
    M.state.sock_path = dir .. "/nvim-" .. vim.fn.getpid() .. ".sock"
  end
  return M.state.sock_path
end

local spawn_counter = 0

--- Generate a fresh unique socket path for the next spawn.
---@return string
local function fresh_socket_path()
  spawn_counter = spawn_counter + 1
  local dir = vim.fn.stdpath("state") .. "/pinvim"
  vim.fn.mkdir(dir, "p")
  M.state.sock_path = dir .. "/nvim-" .. vim.fn.getpid() .. "-" .. spawn_counter .. ".sock"
  return M.state.sock_path
end

-- ---- window management ------------------------------------------------

local function buf_valid()
  return M.state.buf ~= nil and vim.api.nvim_buf_is_valid(M.state.buf)
end

local function win_valid()
  return M.state.win ~= nil and vim.api.nvim_win_is_valid(M.state.win)
end

function M.is_visible()
  if M.state.cfg and M.state.cfg.position == "buffer" then
    return buf_valid() and vim.fn.bufwinid(M.state.buf) ~= -1
  end
  return win_valid()
end

local function float_config()
  local cfg = M.state.cfg
  local f = cfg.float or {}
  local width = math.floor(vim.o.columns * (f.width or 0.85))
  local height = math.floor(vim.o.lines * (f.height or 0.85))
  return {
    relative = "editor",
    width = math.max(width, 20),
    height = math.max(height, 5),
    col = math.floor((vim.o.columns - width) / 2),
    row = math.floor((vim.o.lines - height) / 2) - 1,
    border = f.border or "rounded",
    title = f.title or " pi ",
    title_pos = "center",
    style = "minimal",
  }
end

--- Open a window for buf at the configured position.
---@param buf integer
---@param enter boolean
---@return integer win
local function open_win(buf, enter)
  local cfg = M.state.cfg
  local pos = cfg.position or "float"
  if pos == "float" then
    local win = vim.api.nvim_open_win(buf, enter, float_config())
    vim.wo[win].winhighlight = "NormalFloat:Normal"
    return win
  end

  local prev = vim.api.nvim_get_current_win()
  local size = math.floor(
    (pos == "bottom" and vim.o.lines or vim.o.columns) * (cfg.split_size or 0.35)
  )
  if pos == "left" then
    vim.cmd("topleft vsplit")
  elseif pos == "right" then
    vim.cmd("botright vsplit")
  else -- bottom
    vim.cmd("botright split")
  end
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  if pos == "bottom" then
    vim.api.nvim_win_set_height(win, math.max(size, 3))
  else
    vim.api.nvim_win_set_width(win, math.max(size, 20))
  end
  if not enter then
    vim.api.nvim_set_current_win(prev)
  end
  return win
end

--- Hide the pi terminal window; the buffer and job stay alive.
function M.hide()
  if M.state.cfg and M.state.cfg.position == "buffer" then
    -- full-buffer mode: switch every window showing the pi buffer away
    if buf_valid() then
      for _, w in ipairs(vim.fn.win_findbuf(M.state.buf)) do
        vim.api.nvim_win_call(w, function()
          local alt = vim.fn.bufnr("#")
          if alt > 0 and alt ~= M.state.buf and vim.api.nvim_buf_is_loaded(alt) then
            vim.cmd("buffer #")
          else
            vim.cmd("enew")
          end
        end)
      end
    end
    M.state.win = nil
    return
  end
  if win_valid() then
    vim.api.nvim_win_close(M.state.win, false)
  end
  M.state.win = nil
end

-- ---- spawn / stop ------------------------------------------------------

--- Build the pi command line.
---@param cont boolean  pass --continue
---@return string[]
local function build_cmd(cont)
  local cfg = M.state.cfg
  local cmd = { cfg.cmd or "pi", "--extension", M.extension_path() }
  if cont then
    table.insert(cmd, "--continue")
  end
  vim.list_extend(cmd, cfg.pi_args or {})
  return cmd
end

--- Spawn the pi process in a fresh terminal buffer and show it.
--- No-op if pi is already running (call stop() / new_session() to restart).
---@param opts {continue?:boolean, focus?:boolean}|nil
---@return boolean ok
function M.spawn(opts)
  opts = opts or {}
  local cfg = M.state.cfg
  if M.state.alive then
    M.show({ focus = opts.focus })
    return true
  end

  local exe = (cfg.cmd or "pi")
  if vim.fn.executable(exe) ~= 1 then
    utils.error("pi executable not found: " .. exe .. " (install pi or set cmd)")
    return false
  end

  -- fresh terminal buffer
  if buf_valid() then
    pcall(vim.api.nvim_buf_delete, M.state.buf, { force = true })
  end
  local buf = vim.api.nvim_create_buf(false, true)
  M.state.buf = buf

  -- the window must exist for the terminal to size itself correctly
  local prev = vim.api.nvim_get_current_win()
  local prev_buf = vim.api.nvim_get_current_buf()
  local win
  if cfg.position == "buffer" then
    -- full-buffer mode: take over the current window
    vim.api.nvim_set_current_buf(buf)
    win = vim.api.nvim_get_current_win()
  else
    win = open_win(buf, true)
  end
  M.state.win = win

  local cwd = (cfg.cwd and cfg.cwd()) or utils.root_dir()
  local cont = opts.continue == true
  M.state.continue = cont
  local sock = fresh_socket_path()
  -- remove a stale socket file (e.g. from a crashed run that reused the path)
  pcall(vim.uv.fs_unlink, sock)

  local job = vim.fn.termopen(build_cmd(cont), {
    cwd = cwd,
    env = { PI_NVIM_SOCK = sock },
    on_exit = function(job_id, code)
      -- ignore exits of jobs that have already been replaced (restart/new)
      if job_id ~= M.state.job then
        return
      end
      M.state.alive = false
      M.state.job = nil
      if M.state.on_exit_cb then
        vim.schedule(M.state.on_exit_cb)
      end
      vim.schedule(function()
        utils.info("pi exited (code " .. tostring(code) .. "). :PiToggle or <leader>an to start again.")
      end)
    end,
  })
  if job <= 0 then
    utils.error("failed to start pi (job id " .. tostring(job) .. ")")
    M.hide()
    return false
  end
  M.state.job = job
  M.state.alive = true

  vim.bo[buf].buflisted = false
  vim.bo[buf].bufhidden = "hide"

  if M.state.on_spawn then
    M.state.on_spawn()
  end

  if opts.focus == false then
    -- restore whatever the user was looking at
    if cfg.position == "buffer" then
      if vim.api.nvim_get_current_buf() == buf and vim.api.nvim_buf_is_valid(prev_buf) then
        vim.api.nvim_set_current_buf(prev_buf)
      end
    elseif vim.api.nvim_win_is_valid(prev) then
      vim.api.nvim_set_current_win(prev)
    end
  elseif cfg.start_in_insert ~= false then
    vim.cmd("startinsert")
  end
  return true
end

--- Stop the pi job (SIGTERM) and mark the session dead.
function M.stop()
  if M.state.job then
    pcall(vim.fn.jobstop, M.state.job)
  end
  M.state.job = nil
  M.state.alive = false
end

--- Kill the current session (if any) and start a brand-new one.
---@param opts {continue?:boolean, focus?:boolean}|nil
function M.restart(opts)
  opts = opts or {}
  M.stop()
  M.spawn({ continue = opts.continue == true, focus = opts.focus })
end

-- ---- show / toggle -----------------------------------------------------

--- Show the pi terminal, spawning it on first use.
---@param opts {focus?:boolean, continue?:boolean}|nil
function M.show(opts)
  opts = opts or {}
  if not M.state.alive or not buf_valid() then
    M.spawn({ continue = opts.continue == true, focus = opts.focus })
    return
  end
  if M.state.cfg.position == "buffer" then
    -- full-buffer mode: nothing to "open"; jump to the buffer when focusing
    if opts.focus and vim.api.nvim_get_current_buf() ~= M.state.buf then
      vim.api.nvim_set_current_buf(M.state.buf)
    end
  elseif not win_valid() then
    M.state.win = open_win(M.state.buf, opts.focus == true)
  elseif opts.focus then
    vim.api.nvim_set_current_win(M.state.win)
  end
  if opts.focus and M.state.cfg.start_in_insert ~= false then
    vim.cmd("startinsert")
  end
end

--- Toggle visibility. Spawns pi (new session) on first use.
function M.toggle()
  if M.is_visible() then
    M.hide()
  else
    M.show({ focus = true })
  end
end

return M
