---@brief [[
--- HTTP client that talks to the running pi nvim-bridge extension.
---@brief ]]
---@module 'pinvim.client'
local M = {}

local utils = require("pinvim.utils")

---@class PiBridgeTarget
---@field port number
---@field authToken string
---@field host string

---@param target PiBridgeTarget
---@param path string
---@return string
local function url(target, path)
	return ("http://%s:%d%s"):format(target.host or "127.0.0.1", target.port, path)
end

---@param target PiBridgeTarget
---@return table
local function headers(target)
	return {
		["Authorization"] = "Bearer " .. target.authToken,
		["Content-Type"] = "application/json",
	}
end

--- Send a JSON request to pi. Async by default.
---@param target PiBridgeTarget
---@param method string
---@param path string
---@param body table|nil
---@param opts {on_done?:fun(ok:boolean, resp:table|nil, status:number), sync?:boolean, timeout?:number}
---@return boolean ok, table|nil resp, number status
function M.request(target, method, path, body, opts)
	opts = opts or {}
	local payload = body and utils.json_encode(body) or nil
	local function handle(ok, text, status)
		if not ok then
			if opts.on_done then
				opts.on_done(false, nil, status)
			end
			return false, nil, status
		end
		local resp
		if text and #text > 0 then
			resp = utils.json_decode(text)
		end
		if opts.on_done then
			opts.on_done(true, resp, status)
		end
		return true, resp, status
	end
	return utils.http(method, url(target, path), {
		headers = headers(target),
		body = payload,
		timeout = opts.timeout or 5,
		sync = opts.sync,
		on_done = function(ok, text, status)
			handle(ok, text, status)
		end,
	})
end

---@param target PiBridgeTarget
---@param opts {on_done?:fun(ok:boolean, resp:table|nil)}|nil
---@return boolean ok, table|nil resp
function M.status(target, opts)
	return M.request(target, "GET", "/status", nil, {
		timeout = 2,
		sync = opts and opts.sync or nil,
		on_done = opts and opts.on_done,
	})
end

--- Add a file/selection as context to pi (no turn).
---@param target PiBridgeTarget
---@param params {path:string, lineStart?:number, lineEnd?:number, text?:string}
---@param opts {on_done?:fun(ok:boolean)}|nil
function M.add(target, params, opts)
	M.request(target, "POST", "/add", params, {
		on_done = function(ok)
			if opts and opts.on_done then
				opts.on_done(ok)
			end
		end,
	})
end

--- Send a selection as context (no turn) — claudecode at_mention parity.
---@param target PiBridgeTarget
---@param params {path:string, lineStart?:number, lineEnd?:number, text:string}
---@param opts {on_done?:fun(ok:boolean)}|nil
function M.send_context(target, params, opts)
	M.request(target, "POST", "/send", params, {
		on_done = function(ok)
			if opts and opts.on_done then
				opts.on_done(ok)
			end
		end,
	})
end

--- Trigger a turn in pi with a user message.
---@param target PiBridgeTarget
---@param params {message:string, path?:string, lineStart?:number, lineEnd?:number, images?:table}
---@param opts {on_done?:fun(ok:boolean)}|nil
function M.prompt(target, params, opts)
	M.request(target, "POST", "/prompt", params, {
		on_done = function(ok)
			if opts and opts.on_done then
				opts.on_done(ok)
			end
		end,
	})
end

--- Push current selection (live tracking) to pi.
---@param target PiBridgeTarget
---@param params {path:string, text:string, lineStart:number, lineEnd:number}
function M.selection(target, params)
	M.request(target, "POST", "/selection", params, {})
end

--- Register nvim's callback server with pi so pi tools can call back.
---@param target PiBridgeTarget
---@param params {port:number, authToken:string, pid:number}
function M.register_nvim(target, params)
	M.request(target, "POST", "/register-nvim", params, {})
end

return M
