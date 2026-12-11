-- The editor owns one session and its notifications, dirty overlays and events.
return require("scoper.session").new({
  notify = function(message, level)
    vim.notify(message, level)
  end,
  changed = function(data)
    vim.api.nvim_exec_autocmds("User", { pattern = "ScoperChanged", modeline = false, data = data })
  end,
})
