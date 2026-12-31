-- Clubmate sets CLUBMATE_NVIM in its terminals: the file connects this nvim to the app.
local start = vim.env.CLUBMATE_NVIM
if not start or not vim.uv or not vim.uv.fs_stat(start) then
  return
end
local ok, err = pcall(dofile, start)
if not ok then
  vim.notify("Clubmate: " .. tostring(err), vim.log.levels.ERROR)
end
