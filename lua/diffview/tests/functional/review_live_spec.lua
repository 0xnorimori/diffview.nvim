local helpers = require("diffview.tests.helpers")

local eq = helpers.eq
local git = helpers.git
local wait_for = helpers.wait_for

vim.env.GIT_CONFIG_GLOBAL = "/dev/null"
vim.env.GIT_CONFIG_NOSYSTEM = "1"

describe("a review of the working tree", function()
  local clubmate, repo, tab

  local function view()
    return require("diffview.lib").tabpage_to_view(tab)
  end

  local function shell(script)
    vim.system({ "sh", "-c", script }, { cwd = repo }):wait()
  end

  local function paths()
    local out = {}
    for _, file in view().files:iter() do
      out[#out + 1] = file.path
    end
    table.sort(out)
    return out
  end

  local function lists(want)
    wait_for(function()
      return vim.deep_equal(want, paths())
    end)
  end

  before_each(function()
    vim.o.columns, vim.o.lines = 170, 60
    vim.cmd("runtime! plugin/diffview.lua")
    require("diffview").setup({ use_icons = false })
    require("nrev").setup({ bin = helpers.nrev_bin })
    clubmate = require("diffview.clubmate")
    repo = vim.fn.tempname()
    vim.fn.mkdir(repo, "p")
    git(repo, "init", "-q")
    shell("for i in $(seq 60); do echo $i; done > a.go; echo b > b.go; echo out/ > .gitignore")
    git(repo, "add", ".")
    git(repo, "commit", "-q", "-m", "base")
    shell("sed '12s/$/ changed/' a.go > a && mv a a.go")
    tab = clubmate.open({ cwd = repo, base = "HEAD" })
    wait_for(function()
      local v = view()
      return v and v.cur_entry and v.cur_entry.opened and v._nrev_synced ~= nil and v.ready
    end)
    vim.wait(500)
  end)

  after_each(function()
    clubmate.close(tab)
  end)

  helpers.nrev_it("lists a file that a shell adds, changes or removes and keeps the place", function()
    clubmate.set_reviewed("a.go", true, tab)
    local win = view().cur_layout.b.id
    vim.api.nvim_set_current_win(win)
    vim.o.scrolloff = 20
    vim.api.nvim_win_set_cursor(win, { 9, 0 })
    vim.cmd("redraw")
    local before = vim.api.nvim_win_call(win, vim.fn.winsaveview)
    shell("mkdir -p 'new dir'; echo x > 'new dir/файл.go'")
    lists({ "a.go", "new dir/файл.go" })
    shell("echo y >> b.go")
    lists({ "a.go", "b.go", "new dir/файл.go" })
    shell("rm -r 'new dir'")
    lists({ "a.go", "b.go" })
    vim.wait(500)
    eq("a.go", view().cur_entry.path)
    eq(win, vim.api.nvim_get_current_win())
    eq(before, vim.api.nvim_win_call(win, vim.fn.winsaveview))
    eq(true, clubmate.entries(tab)[1].reviewed)
  end)
end)
