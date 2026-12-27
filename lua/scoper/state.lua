-- The editor owns one session and its notifications, dirty overlays and events.
local resolved
local state = require("scoper.session").new({
  notify = function(message, level)
    vim.notify(message, level)
  end,
  changed = function(data)
    resolved = nil
    vim.api.nvim_exec_autocmds("User", { pattern = "ScoperChanged", modeline = false, data = data })
  end,
})

-- Observe only at the editor boundary. A snapshot or a multi-step mutation
-- must finish against one session, even if a notification changes directory.
-- Keep legacy fields and low-level store operations on the original session.
local editor = setmetatable({}, { __index = state, __newindex = state })
local boundaries = {
  "root",
  "project_key",
  "snapshot",
  "context",
  "query",
  "matcher",
  "is_in_scope",
  "active_name",
  "active_scope",
  "scope",
  "scope_names",
  "active_dirs",
  "is_enabled",
  "database",
  "set_database",
  "add_paths",
  "remove_paths",
  "add_excludes",
  "remove_excludes",
  "clear_active",
  "new_scope",
  "delete_scope",
  "set_active",
  "set_enabled",
  "toggle",
}

function state._set_project_observer(observe)
  for _, name in ipairs(boundaries) do
    local operation = state[name]
    -- Without setup (or after disposal) retain the plain session API.
    rawset(editor, name, observe and function(...)
      observe()
      return operation(...)
    end or nil)
  end
end

-- Redraw must never trigger project observation, discovery or user resolvers.
-- A resolution is a display hint only. Every operation resolves afresh.
function state.note_selection(path)
  resolved = path
end

function state.build_selection()
  return state.database(), resolved
end

return editor
