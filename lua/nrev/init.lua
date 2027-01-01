local utils = require("diffview.utils")

local M = {}

local ns = vim.api.nvim_create_namespace("nrev")
local icons = { issue = "●", suggestion = "◆", question = "?", note = "·", praise = "+" }
local RULE = "▌"
local RULE_DRIFT = "╏"
local RULE_RESOLVED = "▏"
local AUTHORS = { agent = "agent", user = "you" }
local DEFAULT_WIDTH = 80
local MAX_INDENT = 16
local MIN_TEXT = 32
local MIN_REPLY = 24
local EXEC_TIMEOUT = 10000

local function resolved_hl(name)
  return vim.api.nvim_get_hl(0, { name = name, link = false })
end

function M.define_highlights()
  local band = resolved_hl("DiagnosticVirtualTextWarn")
  local bg = band.bg or resolved_hl("CursorLine").bg
  local warn = resolved_hl("DiagnosticWarn").fg or band.fg
  local fg = resolved_hl("Normal").fg
  local muted = resolved_hl("Comment").fg
  local groups = {
    NrevBand = { bg = bg },
    NrevRule = { fg = warn, bg = bg },
    NrevTitle = { fg = warn, bg = bg, bold = true },
    NrevBody = { fg = fg, bg = bg },
    NrevReplyAuthor = { fg = fg, bg = bg, bold = true },
    NrevResolution = { fg = muted, bg = bg, italic = true },
    NrevKeys = { fg = muted, bg = bg },
    NrevDrift = { fg = warn, bg = bg, bold = true },
    NrevResolved = { fg = muted, italic = true },
    NrevSign = { fg = warn },
    NrevSignResolved = { fg = muted },
    NrevNr = { fg = warn, bold = true },
  }
  for name, spec in pairs(groups) do
    spec.default = true
    vim.api.nvim_set_hl(0, name, spec)
  end
end

function M.indent_width(line, tabstop)
  local col = 0
  for ch in (line:match("^[ \t]*") or ""):gmatch(".") do
    col = ch == "\t" and col + tabstop - col % tabstop or col + 1
  end
  return col
end

local config = { bin = nil }
local warned = false

local APP_BIN = "/Applications/Clubmate.app/Contents/Resources/tools/nrev"

---The nrev binary, looked for at every call: Clubmate names its own only after it connected.
---@return string?
function M.bin()
  for _, b in ipairs({ vim.g.clubmate_nrev or "", config.bin or "", "nrev", APP_BIN }) do
    if b ~= "" and vim.fn.executable(b) == 1 then
      return b
    end
  end
end

local function bin()
  local b = M.bin()
  if not b and not warned then
    warned = true
    vim.notify("nrev was not found. Install Clubmate, or put nrev in PATH.", vim.log.levels.WARN)
  end
  return b
end

local queue = {}
local running = false

local function process_queue()
  if running or #queue == 0 then
    return
  end
  running = true
  local item = table.remove(queue, 1)
  local ok, err = pcall(vim.system, item.cmd, { cwd = item.cwd, text = true }, function(out)
    running = false
    vim.schedule(function()
      if item.cb then
        local cb_ok, cb_err = pcall(item.cb, out)
        if not cb_ok then
          vim.notify("nrev: " .. tostring(cb_err), vim.log.levels.ERROR)
        end
      end
      process_queue()
    end)
  end)
  if not ok then
    running = false
    vim.notify("nrev: " .. tostring(err), vim.log.levels.ERROR)
    vim.schedule(process_queue)
  end
end

function M.run(args, cwd, cb)
  local b = bin()
  if not b then
    return
  end
  local cmd = { b }
  vim.list_extend(cmd, args)
  table.insert(queue, { cmd = cmd, cwd = cwd, cb = cb })
  process_queue()
end

function M.exec(args, cwd, cb)
  local b = bin()
  local done = vim.schedule_wrap(cb)
  if not b then
    done({ code = -1, stdout = "", stderr = "nrev binary not found" })
    return
  end
  local ok, err = pcall(vim.system, vim.list_extend({ b }, args), { cwd = cwd, text = true, timeout = EXEC_TIMEOUT }, done)
  if not ok then
    done({ code = -1, stdout = "", stderr = tostring(err) })
  end
end

local toplevel_cache = {}

local function toplevel_for(gitdir)
  local cached = toplevel_cache[gitdir]
  if cached ~= nil then
    return cached
  end
  local top = gitdir:match("^(.*)/%.git$")
  if not top then
    local f = io.open(gitdir .. "/gitdir", "r")
    if f then
      local line = f:read("*l")
      f:close()
      if line and line ~= "" then
        top = vim.fs.dirname(line)
      end
    end
  end
  toplevel_cache[gitdir] = top or false
  return top or false
end

function M.buf_info(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return nil
  end
  local gitdir, rest = name:match("^diffview://(.-/%.git)(/.*)$")
  if gitdir then
    local wt = rest:match("^(/worktrees/[^/]+)/")
    if wt then
      gitdir = gitdir .. wt
      rest = rest:sub(#wt + 1)
    end
    local rev, rel = rest:match("^/([^/]+)/(.+)$")
    local rev_ok = rev and ((rev:match("^%x+$") and #rev >= 7 and #rev <= 40) or rev:match("^:%d:$"))
    if rev_ok then
      local top = toplevel_for(gitdir)
      if top then
        return { file = rel, cwd = top, side = "old", rev = rev }
      end
    end
    return nil
  end
  if name:match("^%w+://") or vim.bo[bufnr].buftype ~= "" or vim.fn.filereadable(name) == 0 then
    return nil
  end
  return { file = name, cwd = vim.fs.dirname(name), side = "new", rev = "WORKING" }
end

local buf_info = M.buf_info

local function comments_changed()
  vim.api.nvim_exec_autocmds("User", { pattern = "NrevCommentsChanged" })
end

local rendered = {}

local function pane_width(bufnr)
  local wins = vim.tbl_filter(function(win)
    return vim.api.nvim_win_get_tabpage(win) == vim.api.nvim_get_current_tabpage()
  end, vim.fn.win_findbuf(bufnr))
  if #wins == 0 then
    wins = vim.fn.win_findbuf(bufnr)
  end
  local width
  for _, win in ipairs(wins) do
    local info = vim.fn.getwininfo(win)[1]
    local w = vim.api.nvim_win_get_width(win) - (info and info.textoff or 0)
    width = width and math.min(width, w) or w
  end
  return width or DEFAULT_WIDTH
end

---The start of `text` that fits in `width` columns, at least one character.
local function head_of(text, width)
  local n = vim.fn.strchars(text)
  while n > 1 and vim.fn.strdisplaywidth(vim.fn.strcharpart(text, 0, n)) > width do
    n = n - 1
  end
  return vim.fn.strcharpart(text, 0, n)
end

---The lines of `text`, at most `width` columns wide. The first one can have a width of its own.
---@param text string
---@param width integer
---@param first? integer
---@return string[]
local function wrap(text, width, first)
  local out = {}
  local function room()
    return #out == 0 and first or width
  end
  for _, para in ipairs(vim.split(text, "\n", { plain = true })) do
    local line = ""
    for word in para:gmatch("%S+") do
      local candidate = line == "" and word or (line .. " " .. word)
      if vim.fn.strdisplaywidth(candidate) <= room() then
        line = candidate
      else
        if line ~= "" then
          table.insert(out, line)
        end
        while vim.fn.strdisplaywidth(word) > room() do
          local part = head_of(word, room())
          if part == word then
            break
          end
          table.insert(out, part)
          word = word:sub(#part + 1)
        end
        line = word
      end
    end
    table.insert(out, line)
  end
  return out
end

local function cut(text, width)
  if vim.fn.strdisplaywidth(text) <= width then
    return text
  end
  local n = vim.fn.strchars(text)
  while n > 0 and vim.fn.strdisplaywidth(vim.fn.strcharpart(text, 0, n)) > width - 1 do
    n = n - 1
  end
  return vim.fn.strcharpart(text, 0, n) .. "…"
end

local function chunks_width(chunks)
  local n = 0
  for _, chunk in ipairs(chunks) do
    n = n + vim.fn.strdisplaywidth(chunk[1])
  end
  return n
end

---The indent of a comment in a pane of `width` columns: the one of its line of code, less when the
---text would be too narrow to read.
---@param want integer
---@param width integer
---@return integer
function M.indent(want, width)
  return math.max(math.min(want, MAX_INDENT, width - 3 - MIN_TEXT), 0)
end

local function keys_hint()
  local key = utils.leader_key
  return ("%s reply · %s resolve · %s delete"):format(key("rr"), key("rx"), key("rd"))
end

function M.comment_lines(c, drifted, width, opts)
  opts = opts or {}
  local indent = M.indent(opts.indent or 0, width)
  local pad = { string.rep(" ", indent) }
  if c.status == "resolved" then
    local sent = (c.sent or "") ~= ""
    local state = sent and ("sent to " .. c.sent) or "resolved"
    local summary = ("%s ✓ %s · %s · %s"):format(RULE_RESOLVED, c.type, state, (c.text or ""):match("[^\n]*"))
    return { { pad, { cut(summary, math.max(width - indent, 1)), "NrevResolved" } } }
  end
  local rule = { drifted and RULE_DRIFT or RULE, "NrevRule" }
  local inner = math.max(width - indent - 3, 1)
  local function band(chunks)
    local line = { pad, rule, { " ", "NrevBand" } }
    vim.list_extend(line, chunks)
    local rest = width - chunks_width(line)
    if rest > 0 then
      table.insert(line, { string.rep(" ", rest), "NrevBand" })
    end
    return line
  end
  local title = ("%s %s"):format(icons[c.type] or "●", c.type)
  local head = { { title, "NrevTitle" } }
  if drifted then
    table.insert(head, { "  ⚠ code changed", "NrevDrift" })
  end
  if opts.keys then
    local keys = keys_hint()
    local gap = width - indent - 2 - chunks_width(head) - vim.fn.strdisplaywidth(keys) - 1
    if gap >= 2 then
      vim.list_extend(head, { { string.rep(" ", gap), "NrevBand" }, { keys, "NrevKeys" } })
    end
  end
  local virt = { band(head) }
  for _, line in ipairs(wrap(c.text, inner)) do
    table.insert(virt, band({ { line, "NrevBody" } }))
  end
  for _, reply in ipairs(type(c.replies) == "table" and c.replies or {}) do
    local name = "↳ " .. (AUTHORS[reply.author] or reply.author)
    local who = name .. " · "
    local paras = vim.split(reply.text or "", "\n", { plain = true })
    local beside = inner - vim.fn.strdisplaywidth(who)
    local rest = {}
    if beside < MIN_REPLY then
      table.insert(virt, band({ { cut(name, inner), "NrevReplyAuthor" } }))
    else
      local lines = wrap(paras[1], math.max(inner - 2, 1), beside)
      rest = vim.list_slice(lines, 2)
      table.insert(virt, band({ { who, "NrevReplyAuthor" }, { lines[1], "NrevBody" } }))
    end
    for i = beside < MIN_REPLY and 1 or 2, #paras do
      vim.list_extend(rest, wrap(paras[i], math.max(inner - 2, 1)))
    end
    for _, line in ipairs(rest) do
      table.insert(virt, band({ { "  " .. line, "NrevBody" } }))
    end
  end
  if c.resolution and c.resolution ~= vim.NIL then
    for i, line in ipairs(wrap(c.resolution, math.max(inner - 2, 1))) do
      table.insert(virt, band({ { (i == 1 and "↳ " or "  ") .. line, "NrevResolution" } }))
    end
  end
  return virt
end

local active = {}

local function cursor_row(bufnr)
  local win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_buf(win) ~= bufnr then
    return nil
  end
  return vim.api.nvim_win_get_cursor(win)[1]
end

local function live_row(bufnr, r)
  if r.mark then
    local pos = vim.api.nvim_buf_get_extmark_by_id(bufnr, ns, r.mark, {})
    if pos and pos[1] then
      return pos[1] + 1
    end
  end
  return r.row
end

local function row_at(bufnr, rows, line)
  if not line then
    return nil
  end
  for _, r in ipairs(rows) do
    local row = live_row(bufnr, r)
    if row <= line and line <= row + (r.row_end - r.row) then
      return r
    end
  end
end

local function place(bufnr, r, width, keys)
  local open = r.comment.status ~= "resolved"
  local row = live_row(bufnr, r)
  local line = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1] or ""
  r.drifted = open and line ~= r.comment.line_text
  local sign = not open and "✓" or (r.drifted and "⚠" or "✎")
  local virt = M.comment_lines(r.comment, r.drifted, width, { indent = r.indent, keys = keys })
  return vim.api.nvim_buf_set_extmark(bufnr, ns, row - 1, 0, {
    id = r.mark,
    sign_text = sign,
    sign_hl_group = open and "NrevSign" or "NrevSignResolved",
    number_hl_group = open and "NrevNr" or nil,
    virt_lines = virt,
  }), #virt
end

function M.update_keys(bufnr, leaving)
  local rows = vim.b[bufnr].nrev_comments and rendered[bufnr] and active[bufnr]
  if not rows then
    return
  end
  local hit = not leaving and row_at(bufnr, rows.list, cursor_row(bufnr))
  local id = hit and hit.id
  if id == rows.id then
    return
  end
  local width = pane_width(bufnr)
  for _, r in ipairs(rows.list) do
    if r.id == rows.id or r.id == id then
      place(bufnr, r, width, r.id == id)
    end
  end
  rows.id = id
end

function M.in_scope(comments, scope)
  return vim.tbl_filter(function(c)
    return (c.scope or "") == scope
  end, comments)
end

local function render(bufnr, all)
  rendered[bufnr] = all
  local comments = M.in_scope(all, require("nrev.diffview").buf_scope(bufnr))
  vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
  local count = vim.api.nvim_buf_line_count(bufnr)
  local width = pane_width(bufnr)
  local tabstop = vim.bo[bufnr].tabstop
  local rows = {}
  local list = {}
  local placed = {}
  for _, c in ipairs(comments) do
    local row = math.min(c.line_start, count)
    local line = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1] or ""
    local indent = M.indent_width(line, tabstop)
    table.insert(list, {
      row = row,
      row_end = math.min(c.line_end, count),
      id = c.id,
      comment = c,
      indent = indent,
    })
  end
  local hit = row_at(bufnr, list, cursor_row(bufnr))
  for _, r in ipairs(list) do
    local lines
    r.mark, lines = place(bufnr, r, width, hit == r)
    table.insert(placed, {
      row = r.row,
      lines = lines,
      indent = r.indent,
      resolved = r.comment.status == "resolved",
    })
    table.insert(rows, { row = r.row, row_end = r.row_end, id = r.id, status = r.comment.status, mark = r.mark })
  end
  active[bufnr] = { list = list, id = hit and hit.id, width = width }
  vim.b[bufnr].nrev_comments = rows
  require("nrev.diffview").fill(bufnr, placed)
end

function M.rerender(bufnr)
  if rendered[bufnr] and vim.api.nvim_buf_is_valid(bufnr) then
    render(bufnr, rendered[bufnr])
  end
end

local drawn = {}

---The first sign makes the sign column, and only the end of the next redraw has it in the width of the text.
local width_check = {
  on_win = function(_, _, bufnr)
    drawn[bufnr] = active[bufnr]
    return false
  end,
  on_end = function()
    for bufnr, shown in pairs(drawn) do
      if active[bufnr] == shown and shown.width ~= pane_width(bufnr) then
        vim.schedule(function()
          if active[bufnr] == shown then
            M.rerender(bufnr)
          end
        end)
      end
    end
    drawn = {}
  end,
}

function M.list(info, cb)
  M.run({ "list", "--json", "--status", "all", "--file", info.file }, info.cwd, function(out)
    if out.code ~= 0 or not out.stdout or out.stdout == "" then
      return
    end
    local ok, comments = pcall(vim.json.decode, out.stdout)
    if not ok then
      return
    end
    local visible = {}
    for _, c in ipairs(comments) do
      if (info.side == "new" and c.side == "new") or (info.side == "old" and c.side == "old" and c.rev == info.rev) then
        table.insert(visible, c)
      end
    end
    cb(visible)
  end)
end

function M.refresh(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local info = buf_info(bufnr)
  if not info then
    return
  end
  M.list(info, function(visible)
    if vim.api.nvim_buf_is_valid(bufnr) then
      render(bufnr, visible)
    end
  end)
end

function M.add()
  local bufnr = vim.api.nvim_get_current_buf()
  local info = buf_info(bufnr)
  if not info then
    return
  end
  local s, e = vim.fn.line("."), vim.fn.line(".")
  local mode = vim.fn.mode()
  if mode == "v" or mode == "V" or mode == "\22" then
    s, e = vim.fn.line("v"), vim.fn.line(".")
    if s > e then
      s, e = e, s
    end
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  end
  local scope, drawn = require("nrev.diffview").win_scope(vim.api.nvim_get_current_win())
  vim.ui.input({ prompt = "Comment: " }, function(text)
    if not text or text == "" then
      return
    end
    local line_text = vim.api.nvim_buf_get_lines(bufnr, s - 1, s, false)[1] or ""
    M.run({
      "add",
      "--file", info.file,
      "--line-start", tostring(s),
      "--line-end", tostring(e),
      "--side", info.side,
      "--rev", info.rev,
      "--line-text", line_text,
      "--type", "note",
      "--text", text,
      "--scope", scope,
    }, info.cwd, function(out)
      if out.code ~= 0 then
        vim.notify("nrev add failed: " .. (out.stderr or ""), vim.log.levels.ERROR)
        return
      end
      if not drawn then
        vim.notify("nrev: added outside this review")
      end
      comments_changed()
      M.refresh(bufnr)
    end)
  end)
end

local function jump(dir)
  local bufnr = vim.api.nvim_get_current_buf()
  local rows = vim.b.nrev_comments or {}
  if #rows == 0 then
    return
  end
  local cur = vim.fn.line(".")
  local sorted = {}
  for _, r in ipairs(rows) do
    table.insert(sorted, { row = live_row(bufnr, r) })
  end
  table.sort(sorted, function(a, b)
    return a.row < b.row
  end)
  local target
  if dir > 0 then
    for _, r in ipairs(sorted) do
      if r.row > cur then
        target = r
        break
      end
    end
    target = target or sorted[1]
  else
    for i = #sorted, 1, -1 do
      if sorted[i].row < cur then
        target = sorted[i]
        break
      end
    end
    target = target or sorted[#sorted]
  end
  vim.api.nvim_win_set_cursor(0, { target.row, 0 })
end

function M.next()
  jump(1)
end

function M.prev()
  jump(-1)
end

local function comment_at_cursor()
  local bufnr = vim.api.nvim_get_current_buf()
  local cur = vim.fn.line(".")
  for _, r in ipairs(vim.b.nrev_comments or {}) do
    local row = live_row(bufnr, r)
    local row_end = row + (r.row_end - r.row)
    if row <= cur and cur <= row_end then
      return r
    end
  end
  vim.notify("nrev: no comment under cursor", vim.log.levels.INFO)
end

function M.toggle_resolve()
  local r = comment_at_cursor()
  if not r then
    return
  end
  local bufnr = vim.api.nvim_get_current_buf()
  local info = buf_info(bufnr)
  local cwd = info and info.cwd or vim.uv.cwd()
  local cmd = r.status == "resolved" and { "reopen", tostring(r.id) } or { "resolve", tostring(r.id) }
  M.run(cmd, cwd, function()
    comments_changed()
    M.refresh(bufnr)
  end)
end

function M.reply()
  local r = comment_at_cursor()
  if not r then
    return
  end
  local bufnr = vim.api.nvim_get_current_buf()
  local info = buf_info(bufnr)
  local cwd = info and info.cwd or vim.uv.cwd()
  vim.ui.input({ prompt = "Reply: " }, function(text)
    if not text or vim.trim(text) == "" then
      return
    end
    M.run({ "reply", tostring(r.id), "--author", "user", "--text", text }, cwd, function(out)
      if out.code ~= 0 then
        vim.notify("nrev reply failed: " .. (out.stderr or ""), vim.log.levels.ERROR)
        return
      end
      comments_changed()
      M.refresh(bufnr)
    end)
  end)
end

function M.delete()
  local r = comment_at_cursor()
  if not r then
    return
  end
  local bufnr = vim.api.nvim_get_current_buf()
  local info = buf_info(bufnr)
  local cwd = info and info.cwd or vim.uv.cwd()
  M.run({ "delete", tostring(r.id) }, cwd, function()
    comments_changed()
    M.refresh(bufnr)
  end)
end

function M.export(dir)
  local info = not dir and buf_info(vim.api.nvim_get_current_buf())
  local cwd = dir or info and info.cwd or vim.uv.cwd()
  local scope = require("nrev.diffview").tab_scope()
  M.run({ "list", "--md", "--status", "open", "--scope", scope }, cwd, function(out)
    if out.code ~= 0 then
      return
    end
    vim.fn.setreg("+", out.stdout or "")
    vim.notify("nrev: open comments copied to clipboard")
  end)
end

function M.pick()
  local ok, fzf = pcall(require, "fzf-lua")
  if not ok then
    vim.notify("nrev: fzf-lua not available", vim.log.levels.WARN)
    return
  end
  local info = buf_info(vim.api.nvim_get_current_buf())
  local cwd = info and info.cwd or vim.uv.cwd()
  local scope = require("nrev.diffview").tab_scope()
  M.run({ "list", "--json", "--status", "all", "--scope", scope }, cwd, function(out)
    if out.code ~= 0 then
      return
    end
    local okj, comments = pcall(vim.json.decode, out.stdout)
    if not okj then
      return
    end
    local entries = {}
    for _, c in ipairs(comments) do
      table.insert(entries, ("%s:%d [%s/%s] %s"):format(c.file, c.line_start, c.type, (c.sent or "") ~= "" and "sent" or c.status, c.text))
    end
    fzf.fzf_exec(entries, {
      prompt = "review> ",
      actions = {
        ["default"] = function(selected)
          local file, line = selected[1]:match("^(.-):(%d+)")
          if file then
            local out = vim.system({ "git", "-C", cwd, "rev-parse", "--show-toplevel" }, { text = true }):wait()
            local top = out.code == 0 and vim.trim(out.stdout or "") or cwd
            vim.cmd("edit " .. vim.fn.fnameescape(top .. "/" .. file))
            vim.api.nvim_win_set_cursor(0, { tonumber(line), 0 })
          end
        end,
      },
    })
  end)
end

function M.setup(opts)
  config = vim.tbl_extend("force", config, opts or {})
  M.enabled = true
  M.define_highlights()
  local group = vim.api.nvim_create_augroup("nrev", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = M.define_highlights,
  })
  vim.api.nvim_create_autocmd({ "CursorMoved", "BufEnter" }, {
    group = group,
    callback = function(ev)
      M.update_keys(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd({ "WinLeave", "BufLeave" }, {
    group = group,
    callback = function(ev)
      M.update_keys(ev.buf, true)
    end,
  })
  vim.api.nvim_create_autocmd("BufReadPost", {
    group = group,
    callback = function(ev)
      M.refresh(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd("FocusGained", {
    group = group,
    callback = function()
      local seen = {}
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local buf = vim.api.nvim_win_get_buf(win)
        if not seen[buf] then
          seen[buf] = true
          M.refresh(buf)
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    pattern = "diffview://*",
    callback = function(ev)
      M.refresh(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd("WinResized", {
    group = group,
    callback = function()
      local seen = {}
      for _, win in ipairs(vim.v.event.windows or {}) do
        local buf = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win)
        if buf and not seen[buf] then
          seen[buf] = true
          M.rerender(buf)
        end
      end
    end,
  })
  vim.api.nvim_set_decoration_provider(vim.api.nvim_create_namespace("nrev_width"), width_check)
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(ev)
      rendered[ev.buf] = nil
      active[ev.buf] = nil
    end,
  })
  vim.api.nvim_create_user_command("NrevRefresh", function()
    M.refresh()
  end, {})
  vim.keymap.set({ "n", "v" }, "<leader>rc", M.add, { desc = "Review: add comment" })
  vim.keymap.set("n", "]a", M.next, { desc = "Next review comment" })
  vim.keymap.set("n", "[a", M.prev, { desc = "Prev review comment" })
  vim.keymap.set("n", "<leader>rl", M.pick, { desc = "Review: list comments" })
  vim.keymap.set("n", "<leader>rr", M.reply, { desc = "Review: reply to comment" })
  vim.keymap.set("n", "<leader>rx", M.toggle_resolve, { desc = "Review: resolve/reopen" })
  vim.keymap.set("n", "<leader>rd", M.delete, { desc = "Review: delete comment" })
  vim.keymap.set("n", "<leader>re", M.export, { desc = "Review: export to clipboard" })
  require("nrev.diffview").setup()
  vim.schedule(function()
    M.refresh()
  end)
end

return M
