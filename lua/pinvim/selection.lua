---@brief [[
--- Visual selection extraction for pi.nvim.
---@brief ]]
---@module 'pinvim.selection'
local M = {}

--- Get the current visual selection (works while in visual mode or from marks).
---@return {text:string, path:string, lineStart:number, lineEnd:number}|nil
function M.get_visual()
  local buf = vim.api.nvim_get_current_buf()
  local path = vim.api.nvim_buf_get_name(buf)
  if path == "" then
    return nil
  end

  local mode = vim.fn.mode()
  local start_line, end_line
  if mode == "v" or mode == "V" or mode == "\22" then
    local sl = vim.fn.line("v")
    local el = vim.fn.line(".")
    if sl <= el then
      start_line, end_line = sl, el
    else
      start_line, end_line = el, sl
    end
  else
    -- use last visual marks
    start_line = vim.fn.line("'<")
    end_line = vim.fn.line("'>")
    if start_line == 0 or end_line == 0 then
      return nil
    end
    if start_line > end_line then
      start_line, end_line = end_line, start_line
    end
  end

  if start_line < 1 or end_line < 1 then
    return nil
  end

  local lines = vim.api.nvim_buf_get_lines(buf, start_line - 1, end_line, false)
  if not lines or #lines == 0 then
    return nil
  end

  return {
    text = table.concat(lines, "\n"),
    path = path,
    lineStart = start_line,
    lineEnd = end_line,
  }
end

--- Get the current buffer's full path (expand %).
---@return string|nil
function M.current_file()
  local path = vim.api.nvim_buf_get_name(0)
  if path == "" then
    return nil
  end
  if vim.fn.filereadable(path) == 0 and vim.fn.isdirectory(path) == 0 then
    return nil
  end
  return path
end

return M
