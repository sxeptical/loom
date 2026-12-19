if vim.g.loaded_loom then
  return
end
vim.g.loaded_loom = 1

if vim.fn.has("nvim-0.10") == 0 then
  vim.notify("loom.nvim requires Neovim >= 0.10", vim.log.levels.ERROR)
  return
end

local loom = require("loom")
loom._setup_highlights()
loom._register_commands()
