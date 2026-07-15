---@brief [[
--- Wire protocol for pi.nvim: length-prefix framing lives in socket.lua; this
--- module handles the JSON envelope, id correlation, and request/reply routing.
---
--- Envelope shapes:
---   request:       { id, method, params? }
---   notification:  { method, params? }            (no id, no reply)
---   success reply: { id, ok:true, result? }
---   error reply:   { id, ok:false, error:{code,message} }
---
--- Routing on a received frame:
---   id + method        -> request -> dispatch handler -> reply with same id
---   method, no id      -> notification -> dispatch handler, NO reply
---   id, no method, ok  -> reply -> resolve pending[id] callback
---   anything else      -> protocol_error (caller closes connection)
---@brief ]]
---@module 'pinvim.protocol'
local M = {}

local utils = require("pinvim.utils")

---@class PiProto
---@field next_id number
---@field pending table<number, {cb:fun(ok:boolean, result?:table, err?:{code:string,message:string}), timer:uv_timer_t}>
---@field timeout_ms number

local PiProto = {}
PiProto.__index = PiProto

---@param opts {timeout_ms?:number}
---@return PiProto
function M.new(opts)
  return setmetatable({
    next_id = 1,
    pending = {},
    timeout_ms = opts.timeout_ms or 10000,
  }, PiProto)
end

-- ---- encode helpers ----------------------------------------------------

---@param id number
---@param method string
---@param params table|nil
---@return string json
function M.encode_request(id, method, params)
  local obj = { id = id, method = method }
  if params ~= nil then
    obj.params = params
  end
  return utils.json_encode(obj)
end

---@param method string
---@param params table|nil
---@return string json
function M.encode_notification(method, params)
  local obj = { method = method }
  if params ~= nil then
    obj.params = params
  end
  return utils.json_encode(obj)
end

---@param id number
---@param result table|nil
---@return string json
function M.encode_reply(id, result)
  local obj = { id = id, ok = true }
  if result ~= nil then
    obj.result = result
  end
  return utils.json_encode(obj)
end

---@param id number
---@param code string
---@param message string
---@return string json
function M.encode_error(id, code, message)
  return utils.json_encode({ id = id, ok = false, error = { code = code, message = message } })
end

-- ---- PiProto instance methods ------------------------------------------

--- Allocate the next outgoing id (skips ids still pending).
---@return number
function PiProto:alloc_id()
  local id = self.next_id
  self.next_id = id + 1
  if self.next_id >= 0x7fffffff then
    self.next_id = 1
  end
  -- skip ids that are somehow still pending (very unlikely)
  while self.pending[id] do
    id = self.next_id
    self.next_id = id + 1
  end
  return id
end

--- Register a pending request and return its id + the json wire string.
--- The callback is invoked exactly once: either on reply, on timeout, or on
--- drop (via :drop_pending).
---@param method string
---@param params table|nil
---@param cb fun(ok:boolean, result?:table, err?:{code:string,message:string})
---@return number id, string json
function PiProto:request(method, params, cb)
  local id = self:alloc_id()
  local timer = vim.uv.new_timer()
  self.pending[id] = { cb = cb, timer = timer }
  if timer then
    timer:start(self.timeout_ms, 0, function()
      vim.schedule(function()
        local entry = self.pending[id]
        if not entry then
          return
        end
        self.pending[id] = nil
        if entry.timer then
          entry.timer:stop()
          entry.timer:close()
        end
        entry.cb(false, nil, { code = "timeout", message = "request " .. method .. " timed out" })
      end)
    end)
  end
  return id, M.encode_request(id, method, params)
end

--- Reject all pending requests with the given error and clear the map.
--- Called when the connection dies or is unlinked.
---@param code string
---@param message string
function PiProto:drop_pending(code, message)
  local pending = self.pending
  self.pending = {}
  for id, entry in pairs(pending) do
    if entry.timer then
      entry.timer:stop()
      entry.timer:close()
    end
    entry.cb(false, nil, { code = code, message = message })
  end
end

--- Resolve a reply frame (called by the connection reader for incoming
--- replies). Returns true if the reply matched a pending request.
---@param msg table  decoded reply: { id, ok, result?, error? }
---@return boolean matched
function PiProto:resolve_reply(msg)
  local id = msg.id
  if id == nil then
    return false
  end
  local entry = self.pending[id]
  if not entry then
    return false
  end
  self.pending[id] = nil
  if entry.timer then
    entry.timer:stop()
    entry.timer:close()
  end
  if msg.ok then
    entry.cb(true, msg.result, nil)
  else
    -- decode() stores the error object in .err; accept both for safety
    entry.cb(false, nil, msg.err or msg.error or { code = "internal", message = "unknown error" })
  end
  return true
end

-- ---- decode + classify -------------------------------------------------

---@class PiFrame
---@field kind "request"|"notification"|"reply"|"error"|"invalid"
---@field id number|nil
---@field method string|nil
---@field params table|nil
---@field ok boolean|nil
---@field result table|nil
---@field err {code:string,message:string}|nil

--- Decode a raw JSON payload into a classified frame.
---@param payload string
---@return PiFrame|nil, string|nil err
function M.decode(payload)
  if payload == "" then
    return { kind = "invalid" }, "empty payload"
  end
  local obj, err = utils.json_decode(payload)
  if not obj then
    return nil, "json decode failed: " .. tostring(err)
  end
  local has_id = obj.id ~= nil
  local has_method = obj.method ~= nil
  local has_ok = obj.ok ~= nil

  if has_id and has_method and not has_ok then
    return { kind = "request", id = obj.id, method = obj.method, params = obj.params }
  end
  if has_method and not has_id then
    return { kind = "notification", method = obj.method, params = obj.params }
  end
  if has_id and not has_method and has_ok then
    if obj.ok then
      return { kind = "reply", id = obj.id, ok = true, result = obj.result }
    else
      return { kind = "error", id = obj.id, ok = false, err = obj.error }
    end
  end
  return { kind = "invalid" }, "ambiguous envelope"
end

return M
