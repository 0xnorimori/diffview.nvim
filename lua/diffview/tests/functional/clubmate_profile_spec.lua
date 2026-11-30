local helpers = require("diffview.tests.helpers")

local eq = helpers.eq

vim.env.GIT_CONFIG_GLOBAL = "/dev/null"
vim.env.GIT_CONFIG_NOSYSTEM = "1"

local git = helpers.git
local wait_for = helpers.wait_for

describe("diffview.clubmate review profile", function()
  local clubmate, repo, tab

  local function view()
    return require("diffview.lib").tabpage_to_view(tab)
  end

  local function opened(v, path)
    local cur = v.cur_entry
    return cur ~= nil and cur.path == path and cur.opened
  end

  local function open_review()
    tab = clubmate.open({ cwd = repo, base = "HEAD" })
    wait_for(function()
      return opened(view(), "a.go")
    end)
  end

  before_each(function()
    vim.cmd("runtime! plugin/diffview.lua")
    require("diffview").setup({ use_icons = false, enhanced_diff_hl = true })
    clubmate = require("diffview.clubmate")
    repo = helpers.make_repo()
    open_review()
  end)

  after_each(function()
    clubmate.close(tab)
  end)

  local function diff_wins()
    return vim.tbl_filter(function(w)
      return vim.wo[w].diff
    end, vim.api.nvim_tabpage_list_wins(tab))
  end

  local function bar_text(win)
    return (vim.wo[win].winbar:gsub("%%#[^#]*#", ""))
  end

  it("review tab keeps the tabline and drops relative numbers", function()
    clubmate.close(tab)
    vim.o.showtabline = 1
    vim.o.relativenumber = true
    vim.cmd("edit " .. repo .. "/a_test.go")
    open_review()
    eq(1, vim.o.showtabline)
    local tabs = vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true }).str
    eq(" a_test.go  Review · Working tree ", tabs)
    eq(2, #diff_wins())
    for _, w in ipairs(diff_wins()) do
      eq({ true, false }, { vim.wo[w].number, vim.wo[w].relativenumber })
    end
    vim.o.relativenumber = false

    clubmate.close(tab)
    wait_for(function()
      return vim.o.tabline == ""
    end)
    open_review()
  end)

  it("winbar leads with label and tag", function()
    clubmate.close(tab)
    local cp = git(repo, "commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "clubmate checkpoint 0b1c turn 3")
    tab = clubmate.open({ cwd = repo, base = cp })
    wait_for(function()
      return opened(view(), "a.go")
    end)
    local layout = view().cur_layout
    local left, right = bar_text(layout.a.id), bar_text(layout.b.id)
    eq("Before turn 3  checkpoint " .. cp:sub(1, 7) .. "  %<a.go", vim.trim(left))
    eq("Working tree  editable  %<a.go", vim.trim(right))
    eq("Before turn 3", clubmate.info(tab).labels.left)
  end)

  it("tags a branch tip read-only and its base as the merge-base", function()
    clubmate.close(tab)
    local base = git(repo, "rev-parse", "HEAD")
    git(repo, "add", "a.go")
    git(repo, "branch", "feat", git(repo, "commit-tree", git(repo, "write-tree"), "-p", "HEAD", "-m", "feat"))
    git(repo, "reset", "-q")
    tab = clubmate.open({ cwd = repo, base = "HEAD", head = "feat", labels = { left = "main" } })
    wait_for(function()
      return opened(view(), "a.go")
    end)
    local layout = view().cur_layout
    eq("main  merge-base " .. base:sub(1, 7) .. "  %<a.go", vim.trim(bar_text(layout.a.id)))
    eq("feat  read-only  %<a.go", vim.trim(bar_text(layout.b.id)))
  end)

  local function select(path)
    clubmate.select(path, tab)
    wait_for(function()
      local cur = view().cur_entry
      return cur and cur.path == path and cur.opened
    end)
  end

  local function diff_hl(win)
    local out = {}
    vim.api.nvim_win_call(win, function()
      for i = 1, vim.api.nvim_buf_line_count(0) do
        out[i] = vim.fn.synIDattr(vim.fn.diff_hlID(i, 1), "name")
      end
    end)
    return out
  end

  local function message(win)
    local float = require("diffview.review.fill").float(win)
    if float then
      return vim.trim(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(float), 0, 1, false)[1])
    end
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(win), -1, 0, -1, { details = true })) do
      if m[4].virt_text then
        return vim.trim(m[4].virt_text[1][1])
      end
    end
  end

  local function inline_added(win)
    local ns = vim.api.nvim_create_namespace("diffview_inline")
    local n = 0
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(win), ns, 0, -1, { details = true })) do
      if m[4].line_hl_group == "DiffAdd" then
        n = n + 1
      end
    end
    return n
  end

  it("new file shows one pane with every line added", function()
    select("new.txt")
    local layout = view().cur_layout
    eq(1, #layout.windows)
    local win = layout.b.id
    wait_for(function()
      return inline_added(win) == 3
    end)
    eq(nil, message(win))
    eq("Working tree  new file · 3 lines  %<new.txt", vim.trim(bar_text(win)))
    assert.is_truthy(vim.wo[win].winbar:find("%#DiffviewWinBarTagAdded# new file · 3 lines %#", 1, true))
    eq("DiffviewReviewChipNew", vim.api.nvim_get_hl(0, { name = "DiffviewWinBarTagAdded" }).link)

    select("a.go")
    eq(2, #diff_wins())
  end)

  it("keeps the layout the user cycled to on a refresh", function()
    require("diffview.actions").cycle_layout()
    local cycled = view().cur_entry.layout.class
    assert.is_truthy(cycled ~= view().default_layout)
    local updated = false
    view().emitter:once("files_updated", function()
      updated = true
    end)
    view():update_files()
    wait_for(function()
      return updated
    end)
    eq(cycled, view().cur_entry.layout.class)
  end)

  it("opens a review whose first file is new in one pane", function()
    clubmate.close(tab)
    for _, f in ipairs({ "a.go", "a_test.go", "b_test.go" }) do
      git(repo, "add", f)
    end
    git(repo, "commit", "-q", "-m", "all but new")
    tab = clubmate.open({ cwd = repo, base = "HEAD" })
    wait_for(function()
      local l = view().cur_layout
      return opened(view(), "new.txt") and #l.windows == 1 and inline_added(l.b.id) == 3
    end)

    git(repo, "add", "new.txt")
    git(repo, "commit", "-q", "-m", "new")
    vim.fn.writefile({ "one", "2", "three" }, repo .. "/new.txt")
    clubmate.close(tab)
    tab = clubmate.open({ cwd = repo, base = "HEAD" })
    wait_for(function()
      return opened(view(), "new.txt") and #diff_wins() == 2
    end)
  end)

  it("centres the deleted file message in the hatching and drops it for a modified file", function()
    clubmate.close(tab)
    vim.fn.delete(repo .. "/a_test.go")
    open_review()
    select("a_test.go")
    local right = view().cur_layout.b.id
    local fill = require("diffview.review.fill")
    local float = fill.float(right)
    local info = vim.fn.getwininfo(right)[1]
    local width = math.min(vim.fn.strdisplaywidth(" Deleted in the working tree "), info.width - info.textoff)
    local conf = vim.api.nvim_win_get_config(float)
    eq({ "win", right, 1, info.textoff + math.floor((info.width - info.textoff - width) / 2), false },
      { conf.relative, conf.win, conf.row, conf.col, conf.focusable })

    select("a.go")
    eq(nil, fill.float(right))
    eq(false, vim.api.nvim_win_is_valid(float))
  end)

  it("deleted file mirrors it", function()
    clubmate.close(tab)
    vim.fn.delete(repo .. "/a.go")
    tab = clubmate.open({ cwd = repo, base = "HEAD" })
    wait_for(function()
      return opened(view(), "a.go")
    end)
    local layout = view().cur_layout
    local left, right = layout.a.id, layout.b.id
    eq("Deleted in the working tree", message(right))
    eq({ "DiffAdd", "DiffAdd" }, diff_hl(left))
    eq("Working tree  deleted  %<a.go", vim.trim(bar_text(right)))
  end)

  it("puts the cursor on the old side of a deleted file", function()
    clubmate.close(tab)
    vim.fn.delete(repo .. "/a_test.go")
    open_review()
    clubmate.select("a_test.go", tab)
    wait_for(function()
      return opened(view(), "a_test.go")
    end)
    eq(view().cur_layout.a.id, vim.api.nvim_get_current_win())
  end)

  it("keeps a colour scheme's own DiffviewDiffAddAsDelete", function()
    local function scheme(own)
      vim.cmd("hi clear")
      vim.api.nvim_set_hl(0, "DiffDelete", { fg = 0xa54c43, bg = 0x382722 })
      if own then
        vim.api.nvim_set_hl(0, "DiffviewDiffAddAsDelete", { bg = 0x382722 })
      end
      vim.api.nvim_exec_autocmds("ColorScheme", {})
      local h = vim.api.nvim_get_hl(0, { name = "DiffviewInlineDeleted", link = false })
      return { h.fg, h.bg }
    end
    eq({ nil, 0x382722 }, scheme(true))
    eq({ 0xa54c43, 0x382722 }, scheme(false))
  end)

  it("keeps the winbar of a plain diffview on the filler side", function()
    clubmate.close(tab)
    require("diffview").setup({ use_icons = false, view = { default = { winbar_info = true } } })
    git(repo, "add", "new.txt")
    require("diffview").open({ "-C" .. repo, "HEAD" })
    local lib = require("diffview.lib")
    local plain = lib.get_current_view()
    wait_for(function()
      return plain.cur_entry ~= nil and plain.cur_entry.opened
    end)
    plain:set_file_by_path("new.txt")
    wait_for(function()
      return plain.cur_entry.path == "new.txt" and plain.cur_entry.opened
    end)
    local left = plain.cur_layout.a.id
    assert.is_truthy(message(left) ~= nil)
    assert.is_truthy(vim.wo[left].winbar ~= "")
    plain:close()
    lib.dispose_view(plain)
    tab = clubmate.open({ cwd = repo, base = "HEAD" })
  end)

  it("keeps the filler message out of other review tabs", function()
    clubmate.close(tab)
    vim.fn.delete(repo .. "/a_test.go")
    open_review()
    local first = tab
    select("a_test.go")
    local first_right = view().cur_layout.b.id
    tab = clubmate.open({ cwd = repo, base = "HEAD" })
    wait_for(function()
      local cur = view().cur_entry
      return cur ~= nil and cur.opened
    end)
    select("a.go")
    eq(nil, message(view().cur_layout.b.id))
    eq("Deleted in the working tree", message(first_right))
    clubmate.close(first)
  end)

  local function inline_marks(win)
    local ns = vim.api.nvim_create_namespace("diffview_inline")
    return vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(win), ns, 0, -1, { details = true })
  end

  it("set_layout inline shows one pane with removed above added", function()
    local columns = vim.o.columns
    clubmate.set_layout("inline", tab)
    wait_for(function()
      local l = view().cur_layout
      return #l.windows == 1 and #inline_marks(l.windows[1].id) > 0
    end)
    local win = view().cur_layout.windows[1].id
    local removed, added = {}, {}
    for _, m in ipairs(inline_marks(win)) do
      local d = m[4]
      for _, line in ipairs(d.virt_lines or {}) do
        local chunk = line[#line]
        table.insert(removed, { m[2], d.virt_lines_above, vim.trim(chunk[1]), chunk[2] })
      end
      if d.line_hl_group then
        table.insert(added, { m[2], d.line_hl_group })
      end
    end
    eq({ { 1, true, "func A() {}", "DiffviewInlineDeleted" } }, removed)
    local deleted = vim.api.nvim_get_hl(0, { name = "DiffviewInlineDeleted", link = false })
    eq(vim.api.nvim_get_hl(0, { name = "DiffDelete" }).bg, deleted.bg)
    eq({ { 1, "DiffAdd" }, { 2, "DiffAdd" } }, added)
    eq(false, vim.wo[win].diff)
    local bar = vim.api.nvim_eval_statusline(vim.wo[win].winbar, { winid = win, use_winbar = true }).str
    assert.truthy(bar:find("‹ a.go 1 of ", 1, true))

    clubmate.set_layout("split", tab)
    wait_for(function()
      return #view().cur_layout.windows == 2
    end)
    vim.o.columns = 200
    vim.wait(100)
    local layout = view().cur_layout
    eq({}, inline_marks(layout.b.id))
    local a, b = vim.api.nvim_win_get_width(layout.a.id), vim.api.nvim_win_get_width(layout.b.id)
    vim.o.columns = columns
    assert.is_true(math.abs(a - b) <= 1, ("pane widths %d and %d"):format(a, b))
  end)

  it("keeps inline for files that open later and for deleted files", function()
    clubmate.close(tab)
    vim.fn.delete(repo .. "/a_test.go")
    open_review()
    clubmate.set_layout("inline", tab)
    select("a_test.go")
    local win = view().cur_layout.windows[1].id
    wait_for(function()
      return #view().cur_layout.windows == 1 and #inline_marks(win) > 0
    end)
    local lines = {}
    for _, m in ipairs(inline_marks(win)) do
      for _, line in ipairs(m[4].virt_lines or {}) do
        table.insert(lines, vim.trim(line[#line][1]))
      end
    end
    eq({ "package a" }, lines)
  end)
end)

