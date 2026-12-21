-- One explicitly requested snapshot. Open before dispatch so a late result
-- can never take focus. Wiping the float releases the only retained commands.
local api = vim.api
local Text = require("scoper.inspection_text")
local Cdb = require("scoper.cdb")
local M = {}
local active

function M.close()
  if active then active.close() end
end

function M.open(path)
  M.close()
  -- Reconcile a silent global cwd change before registering the new float.
  require("scoper.state").root()
  local source, origin = api.nvim_get_current_buf(), api.nvim_get_current_win()
  path = path or api.nvim_buf_get_name(source)
  local buf, win = require("scoper.ui").show_lines({}, "Scoper — compilation", nil, nil, {
    expand = true,
    footer = " [c / ]c command   / search   yc copy   r refresh   q close ",
  })
  vim.bo[buf].modeline = false
  vim.bo[buf].undolevels = -1
  vim.wo[win].wrap = false
  local group = api.nvim_create_augroup("scoper_inspection", { clear = true })
  local view, report, cancel, poll = {}, nil, nil, nil
  local selected = 1
  active = view

  local function clear()
    if cancel then cancel() end
    if poll and not poll:is_closing() then poll:close() end
    cancel, poll, report = nil, nil, nil
  end

  local function release()
    if active ~= view then return end
    active = nil
    clear()
    api.nvim_del_augroup_by_id(group)
  end
  function view.close()
    if active ~= view then return end
    release()
    if api.nvim_win_is_valid(win) then api.nvim_win_close(win, true) end
  end

  local function render(message)
    if active ~= view or not api.nvim_win_is_valid(win) or api.nvim_win_get_buf(win) ~= buf then
      return
    end
    local lines = message and { message } or Text.lines(report, selected)
    vim.bo[buf].readonly = false
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.bo[buf].readonly = true
    api.nvim_win_set_cursor(win, { 1, 0 })
  end
  local function invalidate()
    clear()
    render("Snapshot changed. Press r to inspect again.")
  end

  -- Watch just the displayed file identities. No selection callback, scan,
  -- rebuild or automatic refresh runs while the user reads the panel.
  local function watch()
    local stamp = report.source_stamp
    poll = vim.uv.new_timer()
    poll:start(
      1000,
      1000,
      vim.schedule_wrap(function()
        if active ~= view or not report or stamp ~= report.source_stamp then return end
        if
          not Cdb.same_stamp(stamp, Cdb.stamp(report.database))
          or (
            report.effective_stamp
            and not Cdb.same_stamp(report.effective_stamp, Cdb.stamp(report.effective_database))
          )
        then
          invalidate()
        end
      end)
    )
  end
  local function refresh()
    clear()
    render("Reading compilation database…")
    cancel = require("scoper").compile_info(path, function(result, err)
      if active ~= view then return end
      cancel = nil
      if err then return render(err.message .. "  r refresh   q close") end
      report = result
      selected = math.max(1, math.min(selected, report.count))
      render()
      watch()
    end)
  end
  local function move(step)
    if not report or report.count < 2 then return end
    selected = (selected + step - 1) % report.count + 1
    render()
  end
  local function map(key, fn, desc)
    vim.keymap.set("n", key, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
  end
  map("r", refresh, "Refresh compilation snapshot")
  map("]c", function()
    move(1)
  end, "Next recorded command")
  map("[c", function()
    move(-1)
  end, "Previous recorded command")
  map("yc", function()
    local entry = report and report.entries[selected]
    if entry then
      -- argv has no trustworthy shell quoting. Copy a JSON array verbatim.
      vim.fn.setreg('"', entry.arguments and vim.json.encode(entry.arguments) or entry.command, "v")
    end
  end, "Copy selected invocation to unnamed register")

  api.nvim_create_autocmd("BufWipeout", { group = group, buffer = buf, callback = release })
  api.nvim_create_autocmd(
    "User",
    { group = group, pattern = "ScoperChanged", callback = invalidate }
  )
  local function close_later()
    clear()
    vim.schedule(view.close)
  end
  api.nvim_create_autocmd(
    { "BufDelete", "BufWipeout" },
    { group = group, buffer = source, callback = close_later }
  )
  api.nvim_create_autocmd(
    "WinClosed",
    { group = group, pattern = tostring(origin), callback = close_later }
  )
  api.nvim_create_autocmd("TabLeave", { group = group, callback = close_later })
  refresh()
end
return M
