---@brief [[
--- pi.nvim — Neovim integration for the pi coding agent (socket transport).
---
--- Run pi in one tmux pane and Neovim in another. This plugin links them over
--- a Unix domain socket: push files, buffers, and visual selections from
--- Neovim straight into pi's context without leaving Neovim or using pi's
--- fuzzy finder. Use <leader>al (PiLink) to pick which running pi session to
--- link to.
---@brief ]]
---@module 'pinvim'
local M = {}

local config = require("pinvim.config")
local utils = require("pinvim.utils")
local sessions = require("pinvim.sessions")
local bridge = require("pinvim.bridge")
local selection = require("pinvim.selection")

---@type PiNvimConfig
M.cfg = nil

M.state = {
	selection_timer = nil,
	tracking = false,
}

-- ---- linking -----------------------------------------------------------

--- Open the session picker and link on selection.
function M.link()
	sessions.pick(M.cfg.socket_dir, function(session)
		if not session then
			return
		end
		utils.info("Linking to pi (pid " .. session.pid .. ")...")
		bridge.link(session.sock_path, session, function(ok, err)
			if ok then
				local s = bridge.target_info()
				utils.info("Linked to pi (pid " .. (s and s.pid or "?") .. " · " .. utils.display_path(s and s.cwd or "") .. ")")
			else
				utils.warn("Link failed: " .. tostring(err))
			end
		end)
	end)
end

local function with_link(fn)
	if not bridge.is_linked() then
		utils.warn("Not linked to a pi session. Use <leader>al (:PiLink) first.")
		return
	end
	fn()
end

-- ---- outbound commands -------------------------------------------------

--- Add a file (or current buffer) to pi's context. No turn is triggered.
---@param file_path string|nil
function M.add(file_path)
	local path = file_path
	if not path or path == "" then
		path = selection.current_file()
	else
		path = vim.fn.expand(path)
	end
	if not path then
		utils.warn("No file to add (buffer has no path or file unreadable).")
		return
	end
	with_link(function()
		utils.info("Adding " .. utils.display_path(path) .. " to pi context")
		bridge.add({ path = path }, function(ok, _result, err)
			if ok then
				utils.debug("pi acknowledged add")
			elseif err then
				utils.warn("add failed: " .. err.message)
			end
		end)
	end)
end

--- Send the current visual selection to pi.
---@param behavior? "context"|"prompt"
function M.send(behavior)
	local sel = selection.get_visual()
	if not sel then
		utils.warn("No visual selection to send.")
		return
	end
	local mode = behavior or M.cfg.send_behavior
	with_link(function()
		if mode == "prompt" then
			local prompt_text = M.cfg.default_prompt:format(utils.display_path(sel.path), sel.lineStart, sel.lineEnd)
			bridge.prompt({
				message = prompt_text,
				path = sel.path,
				lineStart = sel.lineStart,
				lineEnd = sel.lineEnd,
			}, function(ok, _result, err)
				if ok then
					utils.info("Sent selection to pi (prompt)")
				elseif err then
					utils.warn("prompt failed: " .. err.message)
				end
			end)
		else
			utils.info("Sending selection from " .. utils.display_path(sel.path) .. " to pi context")
			bridge.send({
				path = sel.path,
				lineStart = sel.lineStart,
				lineEnd = sel.lineEnd,
				text = sel.text,
			}, function(ok, _result, err)
				if ok then
					utils.debug("pi acknowledged selection")
				elseif err then
					utils.warn("send failed: " .. err.message)
				end
			end)
		end
	end)
end

--- Send an arbitrary prompt to pi (triggers a turn).
---@param msg string
function M.prompt(msg)
	if not msg or msg == "" then
		utils.warn("Empty prompt.")
		return
	end
	with_link(function()
		bridge.prompt({ message = msg }, function(ok, _result, err)
			if ok then
				utils.info("Prompt sent to pi")
			elseif err then
				utils.warn("prompt failed: " .. err.message)
			end
		end)
	end)
end

-- ---- selection tracking ------------------------------------------------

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
				if not bridge.is_linked() then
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

-- ---- lifecycle ---------------------------------------------------------

function M.stop()
	stop_tracking()
	bridge.unlink()
	utils.info("pi.nvim bridge stopped")
end

function M.status()
	local info = bridge.target_info()
	local link = info and ("linked (pid " .. info.pid .. " · " .. utils.display_path(info.cwd or "") .. ")") or "not linked"
	utils.info("pi: " .. link)
end

-- ---- commands ----------------------------------------------------------

local function create_commands()
	vim.api.nvim_create_user_command("PiLink", function()
		M.link()
	end, { desc = "Pick a pi session and link to it" })
	vim.api.nvim_create_user_command("PiStop", function()
		M.stop()
	end, { desc = "Unlink from pi" })
	vim.api.nvim_create_user_command("PiStatus", function()
		M.status()
	end, { desc = "Show pi.nvim link status" })
	vim.api.nvim_create_user_command("PiAdd", function(opts)
		M.add(opts.args ~= "" and opts.args or nil)
	end, { nargs = "?", complete = "file", desc = "Add file/buffer to pi context" })
	vim.api.nvim_create_user_command("PiSend", function(opts)
		local behavior = opts.args and opts.args ~= "" and opts.args or nil
		M.send(behavior)
	end, { nargs = "?", range = true, desc = "Send visual selection to pi (context|prompt)" })
	vim.api.nvim_create_user_command("PiPrompt", function(opts)
		M.prompt(opts.args)
	end, { nargs = "*", desc = "Send a prompt to pi (triggers a turn)" })
end

-- ---- setup -------------------------------------------------------------

---@param opts table|nil
function M.setup(opts)
	M.cfg = config.apply(opts)
	bridge.state.cfg = M.cfg
	utils.set_log_level(M.cfg.log_level)

	-- one-time sweep of obsolete HTTP lock files
	sessions.sweep_old_locks(M.cfg.socket_dir)

	create_commands()

	if M.cfg.selection.track then
		start_tracking()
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
