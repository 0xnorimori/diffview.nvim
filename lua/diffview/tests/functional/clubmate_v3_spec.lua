local helpers = require("diffview.tests.helpers")

local eq = helpers.eq
local wait_for = helpers.wait_for

vim.env.GIT_CONFIG_GLOBAL = "/dev/null"
vim.env.GIT_CONFIG_NOSYSTEM = "1"

local function capture(fn)
  local sent = {}
  local rpcnotify = vim.rpcnotify
  vim.rpcnotify = function(...)
    table.insert(sent, { ... })
  end
  local ok, err = pcall(fn, sent)
  vim.rpcnotify = rpcnotify
  if not ok then
    error(err, 0)
  end
end

local function was_sent(sent, kind, tab)
  return vim.tbl_contains(sent, function(v)
    return vim.deep_equal(v, { 7, "clubmate", { event = "review", kind = kind, tab = tab } })
  end, { predicate = true })
end

describe("diffview.clubmate v3", function()
  local clubmate, repo, tab

  local function view()
    return require("diffview.lib").tabpage_to_view(tab)
  end

  local function opened(path)
    local cur = view().cur_entry
    return cur ~= nil and cur.path == path and cur.opened
  end

  local function panel_text()
    local lines = {}
    for _, buf in ipairs(view().panel:buffers()) do
      vim.list_extend(lines, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    end
    return table.concat(lines, "\n")
  end

  before_each(function()
    vim.cmd("runtime! plugin/diffview.lua")
    require("diffview").setup({ use_icons = false })
    clubmate = require("diffview.clubmate")
    repo = helpers.make_repo()
    tab = clubmate.open({ cwd = repo, base = "HEAD" })
    wait_for(function()
      return opened("a.go")
    end)
  end)

  after_each(function()
    clubmate.close(tab)
  end)

  it("keeps the panel of a host-opened review visible", function()
    eq(5, clubmate.version)
    assert.is_truthy(view().panel:is_open())
  end)

  it("lists the open host reviews so a restarted host can adopt them", function()
    clubmate.set_layout("inline", tab)
    local other = clubmate.open({ cwd = repo, base = "HEAD", excludes = { "*_test.go" }, labels = { left = "L" }, host = { id = "rv_1" }, scope = "9.1" })
    eq({
      {
        tab = tab, cwd = vim.uv.fs_realpath(repo), base = "HEAD", excludes = {}, layout = "inline", scope = "",
        labels = { left = "HEAD", right = "Working tree" },
      },
      {
        tab = other, cwd = vim.uv.fs_realpath(repo), base = "HEAD", excludes = { "*_test.go" }, layout = "split", scope = "9.1",
        labels = { left = "L", right = "Working tree" }, host = { id = "rv_1" },
      },
    }, clubmate.reviews())
    clubmate.close(other)
    eq({ tab }, vim.tbl_map(function(r)
      return r.tab
    end, clubmate.reviews()))
  end)

  it("prints the subtitle and recipient the host sets", function()
    clubmate.set_meta(tab, { subtitle = "Claude · Missed cron", recipient = "Claude" })
    assert.truthy(panel_text():find("Review Claude · Missed cron", 1, true))
    clubmate.set_meta(tab, { subtitle = "feat ↔ main" })
    assert.truthy(panel_text():find("Review feat ↔ main", 1, true))
  end)

  it("prints the base and the changes the host sets on lines of their own", function()
    clubmate.set_meta(tab, { base = "Before turn 1 · 97a29b4", changes = "fix/review-base-changes · working tree" })
    local text = panel_text()
    assert.truthy(text:find("\n Review\n", 1, true) or text:find("^ Review\n"))
    assert.truthy(text:find(" base    Before turn 1 · 97a29b4\n", 1, true))
    assert.truthy(text:find(" changes fix/review-base-changes\n         · working tree\n", 1, true))
  end)

  it("gS sends the comments of all reviews of a card, and says when none is open", function()
    capture(function(sent)
      clubmate.subscribe(7)
      vim.api.nvim_set_current_win(view().panel.winid)
      local notify, said = vim.notify, nil
      vim.notify = function(msg)
        said = msg
      end
      vim.cmd("normal gS")
      vim.notify = notify
      eq("No open comments to send", said)
      assert.is_false(was_sent(sent, "send", tab))
      view().panel.other_comments = 2
      clubmate.set_meta(tab, { card = "#48", title = "#48.2 against #48.1", about = { "Limits" }, tab = "#48.2" })
      assert.truthy(panel_text():find(" Review #48.2 against #48.1\n Limits\n", 1, true))
      assert.truthy(panel_text():find(" 2 in other reviews of #48\n  Send 2 comments ⌘↩", 1, true))
      vim.cmd("normal gS")
      assert.is_true(was_sent(sent, "send", tab))
    end)
  end)

  it("reports and sets filters with counts", function()
    eq({
      code = { shown = true, count = 2 },
      tests = { shown = false, count = 2 },
      generated = { shown = false, count = 0 },
      reviewed = { shown = true, count = 0 },
    }, clubmate.filters(tab))
    clubmate.set_reviewed("a.go", true, tab)
    clubmate.set_filter("tests", true, tab)
    eq({ shown = true, count = 1 }, clubmate.filters(tab).reviewed)
    clubmate.set_filter("code", false, tab)
    eq({ "a_test.go", "b_test.go" }, vim.tbl_map(function(f)
      return f.path
    end, view().panel:ordered_file_list()))
    local filters = clubmate.filters(tab)
    eq({ shown = false, count = 2 }, filters.code)
    eq({ shown = true, count = 2 }, filters.tests)
    eq({ shown = true, count = 0 }, filters.reviewed)
  end)

  it("rejects an unknown filter", function()
    local ok, err = clubmate.set_filter("docs", true, tab)
    eq(nil, ok)
    assert.truthy(err:find("unknown filter", 1, true))
  end)

  it("skips hidden code files on next unreviewed", function()
    clubmate.set_filter("tests", true, tab)
    clubmate.set_filter("code", false, tab)
    eq("a_test.go", clubmate.next_unreviewed(1, tab))
  end)

  it("moves past a reviewed current file while reviewed files are hidden", function()
    clubmate.set_reviewed("a.go", true, tab)
    clubmate.set_filter("reviewed", false, tab)
    eq("new.txt", clubmate.next_unreviewed(1, tab))
  end)

  it("opens the next file to review with ]f in a diff pane", function()
    vim.api.nvim_set_current_win(view().cur_layout.b.id)
    vim.cmd("normal ]f")
    wait_for(function()
      return opened("new.txt")
    end)
    vim.api.nvim_set_current_win(view().cur_layout.b.id)
    vim.cmd("normal [f")
    wait_for(function()
      return opened("a.go")
    end)
  end)

  local function strip()
    local win = view().cur_layout.b.id
    return vim.api.nvim_eval_statusline(vim.wo[win].winbar, { winid = win, use_winbar = true }).str
  end

  local function floating(win)
    return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative ~= ""
  end

  it("closes the panel in the inline layout, keeps the tabs and draws the strip in the winbar", function()
    local show = vim.o.showtabline
    clubmate.set_layout("inline", tab)
    assert.is_falsy(view().panel:is_open())
    eq(show, vim.o.showtabline)
    assert.truthy(vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true }).str:find("Review · Working tree", 1, true))
    wait_for(function()
      return strip():find("‹ a.go 1 of 2 ›", 1, true) ~= nil
    end)
    local s = strip()
    assert.truthy(s:find("Review", 1, true))
    assert.truthy(s:find("0/2 · 0 open", 1, true))
    assert.truthy(s:find("‹ a.go 1 of 2 ›", 1, true))
    _G.DiffviewReviewStrip(2, 1, "l", "    ")
    wait_for(function()
      return opened("new.txt")
    end)
    assert.truthy(strip():find("‹ new.txt 2 of 2 ›", 1, true))
    clubmate.set_layout("split", tab)
    eq(show, vim.o.showtabline)
    assert.is_truthy(view().panel:is_open())
  end)

  it("opens the panel as a drawer over the left edge in the inline layout", function()
    clubmate.set_layout("inline", tab)
    clubmate.set_panel(true, tab)
    local p = view().panel
    assert.is_true(floating(p.winid))
    assert.is_true(floating(p.header_win))
    assert.is_true(floating(p.footer_win))
    local conf = vim.api.nvim_win_get_config(p.header_win)
    eq({ 2, 0 }, { conf.row, conf.col })
    vim.o.showtabline = 1
    vim.cmd("1tabclose")
    eq(1, vim.api.nvim_win_get_config(p.header_win).row)
    vim.cmd("tabnew")
    vim.cmd("tabprevious")
    eq(2, vim.api.nvim_win_get_config(p.header_win).row)
    vim.api.nvim_set_current_win(p.winid)
    eq(vim.api.nvim_win_get_config(p.winid).row, conf.row + conf.height)
    eq(p.winid, vim.api.nvim_get_current_win())
    local line = vim.api.nvim_buf_get_lines(p.bufid, vim.api.nvim_win_get_cursor(p.winid)[1] - 1, -1, false)[1]
    assert.truthy(line:find("a.go", 1, true))
    require("diffview.actions").toggle_files()
    assert.is_falsy(p:is_open())
    eq(false, vim.api.nvim_win_is_valid(p.header_win or -1))
    require("diffview.actions").toggle_files()
    assert.is_true(floating(p.winid))
    clubmate.set_layout("split", tab)
    assert.is_true(p:is_open())
    eq(false, floating(p.winid))
    eq(false, floating(p.header_win))
  end)
end)
