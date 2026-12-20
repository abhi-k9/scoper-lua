-- Load this checkout and verify the runner pin before sourcing its plugin.
vim.opt.rtp:prepend(vim.fn.getcwd())
dofile(vim.fn.getcwd() .. "/tests/bootstrap.lua")()
vim.cmd("runtime plugin/plenary.vim")
