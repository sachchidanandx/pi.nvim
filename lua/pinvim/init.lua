---@brief [[
--- pi.nvim — Neovim integration for the pi coding agent.
---
--- Run pi in one tmux pane and Neovim in another. This plugin "links" them:
--- push files, buffers, and visual selections from Neovim straight into pi's
--- context without leaving Neovim or using pi's fuzzy finder.
---
--- Mirrors the workflow of claudecode.nvim (provider="none") but speaks to pi
--- via the nvim-bridge pi extension.
---@brief ]]
---@module 'pinvim'
local M = {}

local config = require("pinvim.config")
local utils = require("pinvim.utils")
local lockfile = require("pinvim.lockfile")
local client = require("pinvim.client")
local server = require("pinvim.server")
local selection = require("pinvim.selection")

---@type PiNvimConfig
M.cfg = nil

M.state = {
	target = nil, -- current PiBridgeTarget
	selection_timer = nil,
	tracking = false,
}

--- Resolve and store the active pi bridge target from lock files.
---@param notify? boolean
---@return boolean ok
function M.detect(notify)
	local lock = lockfile.pick(M.cfg.lock_dir, M.cfg.auto_select)
	if not lock then
		if notify then
			utils.warn(
				"No pi bridge found in " .. M.cfg.lock_dir .. ". Start pi (with the nvim-bridge extension) first."
			)
		end
		M.state.target = nil
		return false
	end
	M.state.target = {
		port = lock.port,
		authToken = lock.authToken,
		host = "127.0.0.1",
	}
	utils.debug("Linked to pi bridge on port " .. lock.port .. " (cwd=" .. (lock.cwd or "?") .. ")")
	-- Register our callback server with pi so its tools can query nvim.
	if server.is_running() then
		client.register_nvim(M.state.target, server.server_info())
	end
	return true
end

local function with_target(fn)
	if not M.state.target then
		if not M.detect(true) then
			return
		end
	end
	fn(M.state.target)
end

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
	with_target(function(target)
		utils.info("Adding " .. utils.display_path(path) .. " to pi context")
		client.add(target, { path = path }, {
			on_done = function(ok)
				if ok then
					utils.debug("pi acknowledged add")
				end
			end,
		})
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
	with_target(function(target)
		if mode == "prompt" then
			local prompt_text = M.cfg.default_prompt:format(utils.display_path(sel.path), sel.lineStart, sel.lineEnd)
			client.prompt(target, {
				message = prompt_text,
				path = sel.path,
				lineStart = sel.lineStart,
				lineEnd = sel.lineEnd,
			}, {
				on_done = function(ok)
					if ok then
						utils.info("Sent selection to pi (prompt)")
					end
				end,
			})
		else
			utils.info("Sending selection from " .. utils.display_path(sel.path) .. " to pi context")
			client.send_context(target, {
				path = sel.path,
				lineStart = sel.lineStart,
				lineEnd = sel.lineEnd,
				text = sel.text,
			}, {
				on_done = function(ok)
					if ok then
						utils.debug("pi acknowledged selection")
					end
				end,
			})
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
	with_target(function(target)
		client.prompt(target, { message = msg }, {
			on_done = function(ok)
				if ok then
					utils.info("Prompt sent to pi")
				end
			end,
		})
	end)
end

--- Selection tracking: push live selection updates to pi.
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
				if not M.state.target then
					return
				end
				local mode = vim.fn.mode()
				local sel
				if mode == "v" or mode == "V" or mode == "\22" then
					sel = selection.get_visual()
				else
					-- cursor position as an "empty" selection
					local buf = vim.api.nvim_get_current_buf()
					local path = vim.api.nvim_buf_get_name(buf)
					if path ~= "" then
						local cur = vim.api.nvim_win_get_cursor(0)
						sel = { path = path, text = "", lineStart = cur[1], lineEnd = cur[1] }
					end
				end
				if sel then
					server.set_selection(sel)
					client.selection(M.state.target, sel)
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

--- Start the nvim callback server and (re)detect pi.
function M.start()
	if M.cfg.server.enabled and not server.is_running() then
		local ok, port = server.start({ host = M.cfg.server.host, port = M.cfg.server.port })
		if not ok then
			utils.error("Failed to start nvim callback server: " .. tostring(port))
		else
			utils.debug("nvim callback server on port " .. port)
		end
	end
	M.detect(true)
	if M.cfg.selection.track then
		start_tracking()
	end
end

function M.stop()
	stop_tracking()
	server.stop()
	M.state.target = nil
	utils.info("pi.nvim bridge stopped")
end

function M.status()
	local lock = M.state.target and ("linked (port " .. M.state.target.port .. ")") or "not linked"
	local srv = server.is_running() and ("running (port " .. server.state.port .. ")") or "stopped"
	utils.info("pi: " .. lock .. " | nvim server: " .. srv)
end

--- Pick a pi session from available lock files (when multiple are running).
function M.select_session()
	local locks = lockfile.list(M.cfg.lock_dir)
	if #locks == 0 then
		utils.warn("No pi bridge found in " .. M.cfg.lock_dir)
		return
	end
	local items = {}
	for _, l in ipairs(locks) do
		table.insert(items, ("port %d  cwd=%s"):format(l.port, l.cwd or "?"))
	end
	vim.ui.select(items, { prompt = "Select pi session:" }, function(_, idx)
		if not idx then
			return
		end
		local l = locks[idx]
		M.state.target = { port = l.port, authToken = l.authToken, host = "127.0.0.1" }
		utils.info("Linked to pi on port " .. l.port)
		if server.is_running() then
			client.register_nvim(M.state.target, server.server_info())
		end
	end)
end

--- Setup user commands.
local function create_commands()
	vim.api.nvim_create_user_command("PiStart", function()
		M.start()
	end, { desc = "Start pi.nvim bridge" })
	vim.api.nvim_create_user_command("PiStop", function()
		M.stop()
	end, { desc = "Stop pi.nvim bridge" })
	vim.api.nvim_create_user_command("PiStatus", function()
		M.status()
	end, { desc = "Show pi.nvim bridge status" })
	vim.api.nvim_create_user_command("PiSelect", function()
		M.select_session()
	end, { desc = "Select a pi session to link" })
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

--- @param opts table|nil
function M.setup(opts)
	M.cfg = config.apply(opts)
	utils.set_log_level(M.cfg.log_level)
	math.randomseed(os.time() + vim.fn.getpid() + (vim.uv.hrtime() % 1000000))
	for _ = 1, 10 do
		math.random()
	end

	create_commands()

	if M.cfg.auto_start_server then
		M.start()
	end

	-- Re-detect pi when changing directory (cwd-based auto-select).
	vim.api.nvim_create_autocmd("DirChanged", {
		group = vim.api.nvim_create_augroup("PiNvimDirChanged", { clear = true }),
		callback = function()
			if M.cfg.auto_select and not M.state.target then
				M.detect(false)
			end
		end,
	})

	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = vim.api.nvim_create_augroup("PiNvimShutdown", { clear = true }),
		callback = function()
			M.stop()
		end,
	})

	return M
end

return M
