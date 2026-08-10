---@brief [[
--- pi.nvim — embedded pi session for Neovim (v2 design).
---
--- Each nvim instance spawns and owns exactly one pi process in a terminal
--- window (float by default; left/right/bottom splits configurable). The
--- terminal shows the genuine pi TUI — no emulation. Context flows straight
--- into pi's own editor over a private Unix socket (nvim-bridge extension,
--- auto-loaded at spawn), so the flow is:
---
---   <leader>as   send visual selection (or current buffer in normal mode,
---                or the file under the cursor in the snacks explorer) —
---                the pi terminal pops up with the context prefilled
---   <leader>ac   resume the last pi session (pi --continue)
---   <leader>an   start a new pi session
---   <C-/>        hide the pi terminal / toggle the regular floating terminal
---                (see the keymaps recipe in the README)
---
--- Escape hatches that fire a turn immediately instead of prefilling:
---   :PiSend!     send the visual selection as a prompt
---   :PiPrompt <msg>  send an arbitrary message as a prompt
---@brief ]]
---@module 'pinvim'
local M = {}

local config = require("pinvim.config")
local utils = require("pinvim.utils")
local terminal = require("pinvim.terminal")
local bridge = require("pinvim.bridge")
local selection = require("pinvim.selection")

---@type PiNvimConfig
M.cfg = nil

M.state = {
  selection_timer = nil,
  tracking = false,
}

-- ---- terminal / session API ---------------------------------------------

--- Toggle the pi terminal (spawns a new pi session on first use).
function M.toggle()
  terminal.toggle()
end

--- Show the pi terminal (spawn if needed) without stealing focus.
function M.show()
  terminal.show({ focus = false })
end

--- Hide the pi terminal window; the pi session keeps running.
function M.hide()
  terminal.hide()
end

--- Show the pi terminal and enter it.
function M.focus()
  terminal.show({ focus = true })
end

--- Is the pi terminal window currently visible?
function M.is_visible()
  return terminal.is_visible()
end

--- Resume: bring the pi terminal up, spawning pi with --continue if needed.
function M.resume()
  if terminal.state.alive then
    terminal.show({ focus = true })
  else
    terminal.spawn({ continue = true, focus = true })
  end
end

--- Start a brand-new pi session (restarts the job if one is running).
function M.new_session()
  bridge.stop()
  terminal.restart({ continue = false, focus = true })
end

--- Restart the embedded pi process with the same mode (new/continue).
function M.restart()
  bridge.stop()
  terminal.restart({ continue = terminal.state.continue, focus = true })
end

-- ---- context flow --------------------------------------------------------

--- After context is handed to the bridge, surface the pi terminal.
local function reveal_terminal()
  if M.cfg.focus_on_send then
    terminal.show({ focus = true })
  else
    terminal.show({ focus = false })
  end
end

--- Run an outbound bridge call, waiting for the connection if pi is still
--- booting (the terminal is shown either way; pi's editor accumulates the
--- context as soon as the bridge comes up).
---@param fn fun()
local function with_bridge(fn)
  if bridge.is_connected() then
    fn()
    return
  end
  bridge.when_connected(fn)
  if not terminal.state.alive then
    utils.info("pi is starting; context will be delivered when ready")
  end
end

--- Add a file to pi's editor as an @-ref and reveal the terminal.
---@param file_path string|nil  defaults to the current buffer
function M.add(file_path)
  local path = file_path
  if not path or path == "" then
    path = selection.current_file()
  else
    path = vim.fn.fnamemodify(vim.fn.expand(path), ":p")
  end
  if not path then
    utils.warn("No file to add (buffer has no path or file unreadable).")
    return
  end
  reveal_terminal()
  with_bridge(function()
    bridge.add({ path = path }, function(ok, _r, err)
      if not ok and err then
        vim.schedule(function()
          utils.warn("add failed: " .. err.message)
        end)
      end
    end)
  end)
end

--- Send the visual selection to pi (prefills pi's editor with @path:lines
--- plus a fenced block) and reveal the terminal.
---@param sel {path:string, text:string, lineStart:number, lineEnd:number}
---@param behavior? "context"|"prompt"
local function send_selection(sel, behavior)
  if behavior == "prompt" then
    -- escape hatch: fire a turn immediately
    with_bridge(function()
      local prompt_text =
        string.format("Here is a selection from %s (lines %d-%d). Help me with it:",
          utils.display_path(sel.path), sel.lineStart, sel.lineEnd)
      bridge.prompt({
        message = prompt_text .. "\n\n```\n" .. sel.text .. "\n```",
        path = sel.path,
        lineStart = sel.lineStart,
        lineEnd = sel.lineEnd,
      }, function(ok, _r, err)
        vim.schedule(function()
          if ok then
            utils.info("Sent selection to pi (prompt)")
          elseif err then
            utils.warn("prompt failed: " .. err.message)
          end
        end)
      end)
    end)
    reveal_terminal()
  else
    reveal_terminal()
    with_bridge(function()
      bridge.send(sel, function(ok, _r, err)
        if not ok and err then
          vim.schedule(function()
            utils.warn("send failed: " .. err.message)
          end)
        end
      end)
    end)
  end
end

--- Smart send: visual selection if one is active (or a cmdline range was
--- given), otherwise the current buffer.
---@param behavior? "context"|"prompt"
---@param has_range? boolean  true when invoked as :'<,'>PiSend
function M.send(behavior, has_range)
  local mode = vim.fn.mode()
  local is_visual = mode == "v" or mode == "V" or mode == "\22" or has_range == true
  if is_visual then
    local sel = selection.get_visual()
    if not sel then
      utils.warn("No visual selection to send.")
      return
    end
    send_selection(sel, behavior)
  else
    if behavior == "prompt" then
      local path = selection.current_file()
      if not path then
        utils.warn("Current buffer has no file to reference.")
        return
      end
      with_bridge(function()
        bridge.prompt({ message = "Help me with this file:", path = path }, function(ok, _r, err)
          vim.schedule(function()
            if ok then
              utils.info("Sent buffer to pi (prompt)")
            elseif err then
              utils.warn("prompt failed: " .. err.message)
            end
          end)
        end)
      end)
      reveal_terminal()
    else
      M.add(nil)
    end
  end
end

--- Send an arbitrary prompt directly to pi (triggers a turn).
---@param msg string
function M.prompt(msg)
  if not msg or msg == "" then
    utils.warn("Empty prompt.")
    return
  end
  reveal_terminal()
  with_bridge(function()
    bridge.prompt({ message = msg }, function(ok, _r, err)
      vim.schedule(function()
        if ok then
          utils.info("Prompt sent to pi")
        elseif err then
          utils.warn("prompt failed: " .. err.message)
        end
      end)
    end)
  end)
end

-- ---- selection tracking --------------------------------------------------

local function start_tracking()
  if M.state.tracking then
    return
  end
  M.state.tracking = true
  local group = vim.api.nvim_create_augroup("PiNvimSelection", { clear = true })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "BufEnter", "ModeChanged" }, {
    group = group,
    callback = function()
      if M.state.selection_timer then
        M.state.selection_timer:stop()
      end
      M.state.selection_timer = vim.defer_fn(function()
        if not bridge.is_connected() then
          return
        end
        local mode = vim.fn.mode()
        local sel
        if mode == "v" or mode == "V" or mode == "\22" then
          sel = selection.get_visual()
        else
          local buf = vim.api.nvim_get_current_buf()
          local path = vim.api.nvim_buf_get_name(buf)
          if path ~= "" then
            local cur = vim.api.nvim_win_get_cursor(0)
            sel = { path = path, text = "", lineStart = cur[1], lineEnd = cur[1] }
          end
        end
        if sel then
          -- keep local copy for instant tool replies + push notify to pi
          bridge.set_selection(sel)
          bridge.notify_selection(sel)
        end
      end, M.cfg.selection.debounce_ms)
    end,
  })
end

local function stop_tracking()
  M.state.tracking = false
  pcall(function()
    vim.api.nvim_clear_autocmds({ group = "PiNvimSelection" })
  end)
  if M.state.selection_timer then
    M.state.selection_timer:stop()
    M.state.selection_timer = nil
  end
end

-- ---- lifecycle -----------------------------------------------------------

function M.status()
  local alive = terminal.state.alive
  local info = bridge.target_info()
  local parts = {
    "pi terminal: " .. (alive and "running" or "not running"),
    "bridge: " .. (bridge.is_connected() and "connected" or "not connected"),
  }
  if info then
    table.insert(parts, "pid " .. tostring(info.pid or "?"))
    table.insert(parts, utils.display_path(info.cwd or ""))
    if info.model then
      table.insert(parts, info.model)
    end
  end
  utils.info(table.concat(parts, " · "))
end

function M.stop()
  stop_tracking()
  bridge.stop()
  if M.cfg.kill_on_exit then
    terminal.stop()
  end
end

-- ---- commands ------------------------------------------------------------

local function create_commands()
  vim.api.nvim_create_user_command("PiToggle", function()
    M.toggle()
  end, { desc = "Toggle the embedded pi terminal" })
  vim.api.nvim_create_user_command("PiResume", function()
    M.resume()
  end, { desc = "Resume the last pi session (pi --continue)" })
  vim.api.nvim_create_user_command("PiNew", function()
    M.new_session()
  end, { desc = "Start a new pi session" })
  vim.api.nvim_create_user_command("PiRestart", function()
    M.restart()
  end, { desc = "Restart the embedded pi process" })
  vim.api.nvim_create_user_command("PiStatus", function()
    M.status()
  end, { desc = "Show pi.nvim status" })
  vim.api.nvim_create_user_command("PiAdd", function(opts)
    M.add(opts.args ~= "" and opts.args or nil)
  end, { nargs = "?", complete = "file", desc = "Add a file to pi's editor as an @-ref" })
  vim.api.nvim_create_user_command("PiSend", function(opts)
    local behavior = opts.bang and "prompt" or (opts.args ~= "" and opts.args or nil)
    M.send(behavior, opts.range > 0)
  end, {
    nargs = "?",
    bang = true,
    range = true,
    desc = "Send visual selection / current buffer to pi (bang fires a turn)",
  })
  vim.api.nvim_create_user_command("PiPrompt", function(opts)
    M.prompt(opts.args)
  end, { nargs = "*", desc = "Send a prompt to pi directly (triggers a turn)" })
end

-- ---- setup ---------------------------------------------------------------

---@param opts table|nil
function M.setup(opts)
  M.cfg = config.apply(opts)
  terminal.state.cfg = M.cfg
  bridge.state.cfg = M.cfg
  utils.set_log_level(M.cfg.log_level)

  -- wire the bridge to the terminal's pi process
  terminal.state.on_spawn = function()
    bridge.start(terminal.socket_path())
  end
  terminal.state.on_exit_cb = function()
    bridge.stop()
  end

  create_commands()

  if M.cfg.selection.track then
    start_tracking()
  end

  if M.cfg.auto_start then
    vim.schedule(function()
      terminal.spawn({ focus = false })
      terminal.hide()
    end)
  end

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("PiNvimShutdown", { clear = true }),
    callback = function()
      M.stop()
    end,
  })

  return M
end

return M
