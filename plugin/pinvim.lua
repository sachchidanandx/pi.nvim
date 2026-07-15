-- plugin/pinvim.lua — lazy-load guard for pi.nvim.
-- Safe to source on startup; does nothing until :PiStart or setup() runs.
if vim.g.pinvim_loaded then
  return
end
vim.g.pinvim_loaded = true
