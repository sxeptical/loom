-- Standalone minimal Neovim init for trying loom.nvim without touching your config.
-- Usage:
--   export OPENCODE_API_KEY="your-key"
--   nvim -u scripts/minimal_init.lua [file]

local source = debug.getinfo(1, "S").source
if source:sub(1, 1) == "@" then
  source = source:sub(2)
end
local root = vim.fn.fnamemodify(source, ":p:h:h")

vim.opt.rtp:prepend(root)

-- Basic interactive ergonomics
vim.g.mapleader = " "
vim.g.maplocalleader = " "
vim.opt.termguicolors = true
vim.opt.number = true
vim.opt.relativenumber = true
vim.opt.signcolumn = "yes"
vim.opt.updatetime = 250

require("loom").setup({})

if #vim.api.nvim_list_uis() > 0 then
  vim.schedule(function()
    local status = require("loom").status()
    vim.notify(
      table.concat({
        "loom.nvim ready (" .. status .. ")",
        "Tips: :LoomStatus | :LoomModels | <leader>ae inline edit | <leader>ac agent chat | <Tab> accept ghost",
      }, "\n"),
      vim.log.levels.INFO
    )
  end)
end
