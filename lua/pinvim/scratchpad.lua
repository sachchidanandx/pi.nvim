---@brief [[
--- The pi prompt composer: a floating markdown scratch pad.
---
--- Flow:
---   <leader>.       open / focus the pad
---   <leader>ab/as   insert a file-ref / selection block into the pad (auto-open)
---   x (normal)      send the whole buffer to the linked pi as a prompt
---                    (triggers a turn), then clear + close. Aborts if not
---                    linked or the pad is empty.
---   q (normal)      hide the pad without losing its contents.
---
--- One global pad per nvim session, persisted to a file so its contents
--- survive restarts. The pad is just a markdown buffer; the user composes a
--- prompt out of @-refs and pasted selections, then presses x to fire it.
---@brief ]]
---@module 'pinvim.scratchpad'
local M = {}

local utils = require("pinvim.utils")

M.state = {
  buf = nil, -- buffer handle (nil until first open)
  win = nil, -- floating window handle
  file = nil, -- persisted file path
}

local function persist_path()
  if not M.state.file then
    M.state.file = vim.fn.stdpath("data") .. "/pinvim-prompt-scratch.md"
  end
  return M.state.file
end

-- style matches snacks.nvim's scratch window so it looks like <leader>.
local function float_config()
  local width = 100
  local height = 30
  local total_w = vim.o.columns
  local total_h = vim.o.lines
  width = math.min(width, total_w - 4)
  height = math.min(height, total_h - 4)
  return {
    relative = "editor",
    width = width,
    height = height,
    col = math.floor((total_w - width) / 2),
    row = math.floor((total_h - height) / 2),
    border = "rounded",
    title = " pi prompt ",
    title_pos = "center",
    footer = " q (hide) · x (send) · c (clear) ",
    footer_pos = "center",
    style = "minimal",
    zindex = 20,
  }
end

local function buf_valid()
  return M.state.buf ~= nil and vim.api.nvim_buf_is_valid(M.state.buf)
end

local function win_valid()
  return M.state.win ~= nil and vim.api.nvim_win_is_valid(M.state.win)
end

--- Ensure the scratch buffer exists (loaded from the persisted file).
local function ensure_buf()
  if buf_valid() then
    return M.state.buf
  end
  local path = persist_path()
  -- make sure the file exists so bufadd/bufload work
  if vim.fn.filereadable(path) == 0 then
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    vim.fn.writefile({}, path)
  end
  local buf = vim.fn.bufadd(path)
  if not vim.api.nvim_buf_is_loaded(buf) then
    vim.fn.bufload(buf)
  end
  -- scratch buffer options (match snacks.scratch)
  vim.bo[buf].buftype = ""
  vim.bo[buf].buflisted = false
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "markdown"
  -- autowrite on hide so contents survive restarts
  vim.api.nvim_create_autocmd("BufHidden", {
    group = vim.api.nvim_create_augroup("pinvim_scratch_autowrite", { clear = true }),
    buffer = buf,
    callback = function(ev)
      vim.api.nvim_buf_call(ev.buf, function()
        vim.cmd("silent! write")
      end)
    end,
  })
  M.state.buf = buf
  M._apply_keymaps(buf)
  return buf
end

--- Send the buffer contents to the linked pi as a prompt; clear + close on success.
function M._send()
  if not buf_valid() then
    return
  end
  -- require pinvim.bridge without a hard cycle at module load
  local bridge = require("pinvim.bridge")
  if not bridge.is_linked() then
    utils.warn("Not linked to a pi session. Use <leader>al (:PiLink) first.")
    return
  end
  local text = M.get_text()
  if text == "" then
    utils.warn("Prompt is empty.")
    return
  end
  bridge.prompt({ message = text }, function(ok, _result, err)
    vim.schedule(function()
      if ok then
        M.clear()
        M.close()
        utils.info("Prompt sent to pi")
      else
        utils.warn("prompt failed: " .. (err and err.message or "error"))
      end
    end)
  end)
end

--- Apply buffer-local keymaps (x = send+clear+close, q = hide, c = clear).
function M._apply_keymaps(buf)
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, desc = desc })
  end
  map("x", function()
    M._send()
  end, "Send prompt to pi and clear")
  map("q", function()
    M.close()
  end, "Hide prompt pad")
  map("c", function()
    M.clear()
  end, "Clear prompt pad")
end

--- Open the pad (create buffer + float) or focus it if already open.
function M.open()
  local buf = ensure_buf()
  if win_valid() then
    vim.api.nvim_set_current_win(M.state.win)
    return
  end
  local win = vim.api.nvim_open_win(buf, true, float_config())
  -- match snacks highlight
  vim.wo[win].winhighlight = "NormalFloat:Normal"
  M.state.win = win
  -- jump to end so the user sees freshly inserted content
  vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
  vim.cmd("stopinsert")
end

--- Close (hide) the window; keep the buffer and its contents.
function M.close()
  if win_valid() then
    vim.api.nvim_win_close(M.state.win, false)
  end
  M.state.win = nil
end

function M.is_open()
  return win_valid()
end

--- Return the buffer contents as a single string (trailing whitespace trimmed).
function M.get_text()
  if not buf_valid() then
    return ""
  end
  local lines = vim.api.nvim_buf_get_lines(M.state.buf, 0, -1, false)
  return vim.trim(table.concat(lines, "\n"))
end

--- Clear all buffer contents.
function M.clear()
  if buf_valid() then
    vim.api.nvim_buf_set_lines(M.state.buf, 0, -1, false, {})
  end
end

--- Insert text at the end of the pad, opening it first if needed.
--- A blank separator is added when the pad is non-empty.
---@param text string  may contain newlines
function M.insert(text)
  if not text or text == "" then
    return
  end
  local buf = ensure_buf()
  local line_count = vim.api.nvim_buf_line_count(buf)
  local last_line = ""
  if line_count > 0 then
    local last = vim.api.nvim_buf_get_lines(buf, line_count - 1, line_count, false)
    last_line = last and last[1] or ""
  end
  local new_lines = vim.split(text, "\n", { plain = true })
  -- ensure a blank separator between existing content and the new block
  if vim.trim(last_line) ~= "" then
    table.insert(new_lines, 1, "")
  end
  local start = line_count
  -- if the last line is empty, append after it so we don't accumulate trailing blanks oddly
  vim.api.nvim_buf_set_lines(buf, start, start, false, new_lines)
  -- open / focus and move cursor to the end so the user sees the insert
  if not win_valid() then
    M.open()
  else
    vim.api.nvim_set_current_win(M.state.win)
    local n = vim.api.nvim_buf_line_count(buf)
    vim.api.nvim_win_set_cursor(M.state.win, { n, 0 })
  end
end

--- Insert a file @-reference (used by PiAdd).
---@param path string  absolute path
---@param line_start? number
---@param line_end? number
function M.insert_file_ref(path, line_start, line_end)
  local ref = utils.display_path(path)
  if line_start and line_end then
    if line_start == line_end then
      ref = ref .. ":" .. line_start
    else
      ref = ref .. ":" .. line_start .. "-" .. line_end
    end
  end
  M.insert("@" .. ref)
end

--- Insert a selection block: an @-ref line plus a fenced code block.
---@param path string
---@param text string
---@param line_start number
---@param line_end number
---@param filetype? string  for the code fence language
function M.insert_selection(path, text, line_start, line_end, filetype)
  local ref = utils.display_path(path)
  if line_start == line_end then
    ref = ref .. ":" .. line_start
  else
    ref = ref .. ":" .. line_start .. "-" .. line_end
  end
  local lang = filetype or ""
  local block = "@" .. ref .. "\n```" .. lang .. "\n" .. text .. "\n```"
  M.insert(block)
end

return M
