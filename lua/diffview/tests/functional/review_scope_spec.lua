local helpers = require("diffview.tests.helpers")

local eq = helpers.eq
local git = helpers.git
local nrev = helpers.nrev
local wait_for = helpers.wait_for

vim.env.GIT_CONFIG_GLOBAL = "/dev/null"
vim.env.GIT_CONFIG_NOSYSTEM = "1"

describe("reviews of the parts of a card", function()
  local clubmate, repo, tabs

  local function write(lines)
    vim.fn.writefile(lines, repo .. "/a.go")
  end

  local function commit(msg)
    git(repo, "commit", "-q", "-a", "-m", msg)
    return git(repo, "rev-parse", "HEAD")
  end

  local function view(tab)
    return require("diffview.lib").tabpage_to_view(tab)
  end

  local function open(opts)
    local tab = clubmate.open(vim.tbl_extend("force", { cwd = repo }, opts))
    tabs[#tabs + 1] = tab
    wait_for(function()
      local v = view(tab)
      return v and v.cur_entry and v.cur_entry.opened and v._nrev_synced ~= nil and v.panel.comments ~= nil
    end)
    return tab
  end

  local function shown(tab)
    vim.api.nvim_set_current_tabpage(tab)
    vim.wait(400)
    local out = {}
    local ns = vim.api.nvim_create_namespace("nrev")
    for _, win in ipairs(view(tab).cur_layout.windows) do
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(win.id), ns, 0, -1, { details = true })) do
        local text = ""
        for _, line in ipairs(m[4].virt_lines or {}) do
          for _, chunk in ipairs(line) do
            text = text .. chunk[1]
          end
        end
        out[#out + 1] = text:match("said in %S+")
      end
    end
    return out
  end

  local function add(tab, side, row, text)
    vim.api.nvim_set_current_tabpage(tab)
    local win = view(tab).cur_layout[side].id
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_cursor(win, { row, 0 })
    local input = vim.ui.input
    vim.ui.input = function(_, cb)
      cb(text)
    end
    require("nrev").add()
    vim.ui.input = input
    wait_for(function()
      return nrev(repo, "list", "--json"):find(text, 1, true) ~= nil
    end)
  end

  before_each(function()
    vim.o.columns = 170
    vim.cmd("runtime! plugin/diffview.lua")
    require("diffview").setup({ use_icons = false })
    require("nrev").setup({ bin = helpers.nrev_bin })
    clubmate = require("diffview.clubmate")
    tabs = {}
    repo = vim.fn.tempname()
    vim.fn.mkdir(repo, "p")
    git(repo, "init", "-q")
    write({ "package a" })
    git(repo, "add", ".")
    git(repo, "commit", "-q", "-m", "base")
  end)

  after_each(function()
    for _, tab in ipairs(tabs) do
      clubmate.close(tab)
    end
  end)

  helpers.nrev_it("each shows only its own comments and counts them", function()
    local base = git(repo, "rev-parse", "HEAD")
    write({ "package a", "var one = 1" })
    local first = commit("one")
    write({ "package a", "var two = 2" })
    local second = commit("two")
    write({ "package a", "var two = 2", "var after = 3" })
    local p1 = open({ base = base, head = first, scope = "9.1" })
    local p2 = open({ base = first, head = second, scope = "9.2" })
    local rest = open({ base = second, scope = "assembly" })
    local whole = open({ base = base })
    add(p1, "b", 2, "said in p1")
    add(p2, "a", 2, "said in p2")
    add(rest, "b", 2, "said in rest")
    add(whole, "b", 2, "said in whole")
    for _ = 1, 2 do
      eq({ "said in p1" }, shown(p1))
      eq({ "said in p2" }, shown(p2))
      eq({ "said in rest" }, shown(rest))
      eq({ "said in whole" }, shown(whole))
    end
    for _, tab in ipairs(tabs) do
      local panel = view(tab).panel
      wait_for(function()
        return #panel.comments == 1 and panel.other_comments == 3
      end)
      eq({ 1, 3, 1, 1 }, { #panel.comments, panel.other_comments, panel:review_progress().comments, clubmate.entries(tab)[1].comments })
    end
  end)

  helpers.nrev_it("a mark taken away in one part stays in another", function()
    local base = git(repo, "rev-parse", "HEAD")
    write({ "package a", "var one = 1" })
    local first = commit("one")
    write({ "package a", "var two = 2" })
    local second = commit("two")
    local p1 = open({ base = base, head = first, scope = "9.1" })
    clubmate.set_reviewed("a.go", true, p1)
    local p2 = open({ base = first, head = second, scope = "9.2" })
    eq(false, view(p2).files.working[1].stale)
    clubmate.set_reviewed("a.go", true, p2)
    clubmate.set_reviewed("a.go", false, p2)
    vim.wait(500)
    eq(1, #vim.split(vim.trim(nrev(repo, "reviewed", "list")), "\n"))
    local whole = open({ base = first })
    eq(true, view(whole).files.working[1].stale)
  end)
end)
