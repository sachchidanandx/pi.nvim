---@brief [[
--- Low-level Unix domain socket (libuv pipe) transport with length-prefixed
--- framing: every frame is [4-byte big-endian length][JSON payload].
---
--- This is a thin wrapper around vim.uv.new_pipe() providing:
---   - async connect to a .sock path
---   - a buffered read loop that decodes frames and calls on_frame(payload)
---   - write(payload) that prepends the 4-byte length prefix
---   - eof / error callbacks
---@brief ]]
---@module 'pinvim.socket'
local M = {}

local utils = require("pinvim.utils")

---@class PiSocket
---@field handle uv_pipe_t|nil
---@field buf string               accumulated read bytes
---@field max_payload number
---@field on_frame fun(payload:string)
---@field on_eof fun()
---@field on_error fun(err:string)

local PiSocket = {}
PiSocket.__index = PiSocket

--- Create a new (unconnected) PiSocket.
---@param opts {max_payload?:number, on_frame:fun(string), on_eof:fun(), on_error:fun(string)}
---@return PiSocket
function M.new(opts)
  return setmetatable({
    handle = nil,
    buf = "",
    max_payload = opts.max_payload or (8 * 1024 * 1024),
    on_frame = opts.on_frame,
    on_eof = opts.on_eof,
    on_error = opts.on_error,
  }, PiSocket)
end

--- Asynchronously connect to a unix socket path.
---@param sock_path string
---@param on_connect fun(ok:boolean, err?:string)
function PiSocket:connect(sock_path, on_connect)
  on_connect = on_connect or function() end
  if self.handle then
    on_connect(false, "already connected")
    return
  end
  local pipe = vim.uv.new_pipe(false)
  if not pipe then
    on_connect(false, "no pipe")
    return
  end
  self.handle = pipe
  pipe:connect(sock_path, function(err)
    if err then
      local msg = tostring(err)
      self:close()
      on_connect(false, msg)
      return
    end
    self:_start_read()
    on_connect(true)
  end)
end

--- Start the read loop.
function PiSocket:_start_read()
  local handle = self.handle
  if not handle then
    return
  end
  handle:read_start(function(err, chunk)
    if err then
      self.on_error(tostring(err))
      self:close()
      return
    end
    if chunk == nil then
      -- EOF
      self.on_eof()
      self:close()
      return
    end
    self.buf = self.buf .. chunk
    self:_drain()
  end)
end

--- Decode as many complete frames as the buffer holds.
function PiSocket:_drain()
  while true do
    if #self.buf < 4 then
      return
    end
    local n = utils.be32_decode(self.buf:sub(1, 4))
    if n <= 0 then
      self.on_error("invalid frame length 0")
      self:close()
      return
    end
    if n > self.max_payload then
      self.on_error("payload_too_large: " .. tostring(n))
      self:close()
      return
    end
    if #self.buf < 4 + n then
      return -- wait for more bytes
    end
    local payload = self.buf:sub(5, 4 + n)
    self.buf = self.buf:sub(5 + n)
    -- run the frame callback in schedule so nvim API use is safe downstream
    vim.schedule(function()
      self.on_frame(payload)
    end)
  end
end

--- Write a payload (string) with a 4-byte big-endian length prefix.
---@param payload string
---@param cb? fun(err?:string)
function PiSocket:write(payload, cb)
  local handle = self.handle
  if not handle then
    if cb then
      cb("not connected")
    end
    return
  end
  local frame = utils.be32_encode(#payload) .. payload
  handle:write(frame, function(err)
    if cb then
      cb(err and tostring(err) or nil)
    end
  end)
end

--- Close the socket. Safe to call multiple times.
function PiSocket:close()
  local handle = self.handle
  self.handle = nil
  self.buf = ""
  if handle then
    pcall(function()
      handle:read_stop()
    end)
    pcall(function()
      handle:close()
    end)
  end
end

return M
