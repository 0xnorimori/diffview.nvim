local RevType = require("diffview.vcs.rev").RevType

local M = {}

M.DELETED = "deleted"
M.DIRECTORY = "directory"

local function run(cmd, cwd, stdin, cb)
  local ok = pcall(vim.system, cmd, { cwd = cwd, stdin = stdin, text = true }, function(out)
    vim.schedule(function()
      cb(out)
    end)
  end)
  if not ok then
    cb({ code = -1, stdout = "" })
  end
end

local function lines(stdout)
  return vim.split(vim.trim(stdout or ""), "\n", { plain = true, trimempty = true })
end

local hashed = {}

local function stamp(stat, started)
  if stat.type ~= "file" or stat.mtime.sec >= started then
    return nil
  end
  return table.concat({
    stat.size, stat.ino, stat.mtime.sec, stat.mtime.nsec, stat.ctime.sec, stat.ctime.nsec,
  }, ":")
end

---@param adapter VCSAdapter
---@param files FileEntry[]
---@param cb fun(ids: table<FileEntry, string>)
function M.content_ids(adapter, files, cb)
  local top = adapter.ctx.toplevel
  local ids = {}
  local locals, objects, stamps = {}, {}, {}
  local started = os.time()
  for _, file in ipairs(files) do
    local rev = file.revs and file.revs.b
    if rev and rev.type == RevType.LOCAL then
      local stat = vim.uv.fs_lstat(top .. "/" .. file.path)
      local cached = stat and hashed[top .. "\0" .. file.path]
      if not stat then
        ids[file] = M.DELETED
      elseif stat.type == "directory" then
        ids[file] = M.DIRECTORY
      elseif cached and cached.stamp == stamp(stat, started) then
        ids[file] = cached.id
      else
        locals[#locals + 1] = file
        stamps[file] = stamp(stat, started)
      end
    elseif rev and rev.type == RevType.STAGE then
      objects[#objects + 1] = { file, ":" .. file.path }
    elseif rev and rev.type == RevType.COMMIT then
      objects[#objects + 1] = { file, rev.commit .. ":" .. file.path }
    end
  end

  local pending = 2
  local function done()
    pending = pending - 1
    if pending == 0 then
      cb(ids)
    end
  end

  local function remember(file, id)
    ids[file] = id
    local k = top .. "\0" .. file.path
    hashed[k] = stamps[file] and { stamp = stamps[file], id = id } or nil
  end

  local function hash_each()
    local left = #locals
    for _, file in ipairs(locals) do
      run({ "git", "hash-object", "--", file.path }, top, nil, function(out)
        if out.code == 0 then
          remember(file, lines(out.stdout)[1])
        end
        left = left - 1
        if left == 0 then
          done()
        end
      end)
    end
  end

  if #locals == 0 then
    done()
  else
    local paths = vim.tbl_map(function(f)
      return f.path
    end, locals)
    run({ "git", "hash-object", "--stdin-paths" }, top, table.concat(paths, "\n") .. "\n", function(out)
      if out.code ~= 0 then
        hash_each()
        return
      end
      for i, sha in ipairs(lines(out.stdout)) do
        if locals[i] then
          remember(locals[i], sha)
        end
      end
      done()
    end)
  end

  if #objects == 0 then
    done()
  else
    local specs = vim.tbl_map(function(o)
      return o[2]
    end, objects)
    run({ "git", "cat-file", "--batch-check" }, top, table.concat(specs, "\n") .. "\n", function(out)
      if out.code == 0 then
        for i, line in ipairs(lines(out.stdout)) do
          if objects[i] then
            ids[objects[i][1]] = line:match("^(%x+) ") or M.DELETED
          end
        end
      end
      done()
    end)
  end
end

local function view_is_open(view)
  local ok, lib = pcall(require, "diffview.lib")
  return ok and vim.tbl_contains(lib.views, view)
end

local function key(file)
  return file.kind .. "\0" .. file.path
end

local function entries(view)
  local out = {}
  for _, file in view.files:iter() do
    if file.kind ~= "conflicting" then
      out[#out + 1] = file
    end
  end
  return out
end

local function parse_rows(out)
  local rows = {}
  if out.code ~= 0 then
    return rows
  end
  for _, line in ipairs(lines(out.stdout)) do
    local path, id = line:match("^(.*)\t(.*)$")
    if path then
      rows[path] = rows[path] or {}
      rows[path][id] = true
    end
  end
  return rows
end

local function parse_comments(out, scope)
  local counts, list, others = {}, {}, 0
  if out.code ~= 0 or not out.stdout or out.stdout == "" then
    return counts, nil
  end
  local ok, comments = pcall(vim.json.decode, out.stdout)
  if ok and type(comments) == "table" then
    for _, c in ipairs(comments) do
      local own = (c.scope or "") == (scope or "")
      if own then
        list[#list + 1] = c
      end
      if c.status == "open" and own then
        counts[c.file] = (counts[c.file] or 0) + 1
      elseif c.status == "open" then
        others = others + 1
      end
    end
  end
  return counts, list, others
end

local function show_comments(panel, list, others)
  if list then
    panel.comments, panel.other_comments = list, others
  end
end

local function read_only(view)
  return view.right.type == RevType.COMMIT
end

local function cwd(view)
  return view.adapter.ctx.toplevel
end

function M.refresh(view)
  local nrev = require("nrev")
  view._nrev_gen = (view._nrev_gen or 0) + 1
  local gen = view._nrev_gen
  nrev.run({ "reviewed", "list" }, cwd(view), function(out)
    local rows = parse_rows(out)
    nrev.run({ "list", "--json", "--status", "all" }, cwd(view), function(cout)
      local counts, list, others = parse_comments(cout, view.nrev_scope)
      local files = entries(view)
      require("diffview.review.files").content_ids(view, files, function(ids)
        if not view_is_open(view) or view._nrev_gen ~= gen then
          return
        end
        local toggled = {}
        for k, t in pairs(view._nrev_toggled or {}) do
          if not t.sent or t.gen == gen then
            toggled[k] = t
          end
        end
        view._nrev_toggled = {}
        local flags = {}
        for _, file in ipairs(files) do
          local id = ids[file]
          local versions = rows[file.path]
          file.content_id = id
          file.reviewed = (versions and id and versions[id]) or false
          file.stale = id ~= nil and versions ~= nil and not file.reviewed and not read_only(view)
          file.comments = counts[file.path] or 0
          flags[key(file)] = file.reviewed
        end
        view._nrev_rows = rows
        view._nrev_synced = flags
        for _, file in ipairs(files) do
          local t = toggled[key(file)]
          if t and t.flag ~= file.reviewed and (not t.id or t.id == file.content_id) then
            file.reviewed = t.flag
            file.stale = false
          end
        end
        M.sync(view)
        if view.panel then
          show_comments(view.panel, list, others)
          view.panel:refresh_review()
        end
        vim.api.nvim_exec_autocmds("User", {
          pattern = "NrevReviewedRestored",
          data = { tabpage = view.tabpage },
        })
      end)
    end)
  end)
end

local function kept_ids(view, file)
  local kept = {}
  for _, other in ipairs(entries(view)) do
    if other ~= file and other.path == file.path and other.reviewed and other.content_id then
      kept[other.content_id] = true
    end
  end
  return kept
end

local function written(view)
  return function(out)
    if out.code == 0 then
      return
    end
    vim.notify("nrev: " .. vim.trim(out.stderr or "") .. " — reviewed mark not saved", vim.log.levels.ERROR)
    if view_is_open(view) then
      M.refresh(view)
    end
  end
end

function M.sync(view)
  local nrev = require("nrev")
  local snapshot = view._nrev_synced or {}
  local rows = view._nrev_rows or {}
  view._nrev_toggled = view._nrev_toggled or {}
  for _, file in ipairs(entries(view)) do
    local k = key(file)
    local flag = file.reviewed and true or false
    if (snapshot[k] or false) ~= flag then
      view._nrev_toggled[k] = { flag = flag, gen = view._nrev_gen, sent = file.content_id ~= nil, id = file.content_id }
      if file.content_id then
        if flag then
          nrev.run({ "reviewed", "set", file.path, "--content-id", file.content_id }, cwd(view), written(view))
          rows[file.path] = rows[file.path] or {}
          rows[file.path][file.content_id] = true
        else
          local kept = kept_ids(view, file)
          local versions = read_only(view) and { [file.content_id] = true } or rows[file.path] or {}
          for id in pairs(versions) do
            if not kept[id] then
              nrev.run({ "reviewed", "unset", file.path, "--content-id", id }, cwd(view), written(view))
              if rows[file.path] then
                rows[file.path][id] = nil
              end
            end
          end
        end
        snapshot[k] = flag
      end
      file.stale = false
    end
  end
  view._nrev_rows = rows
  view._nrev_synced = snapshot
end

function M.counts(view)
  require("nrev").run({ "list", "--json", "--status", "all" }, cwd(view), function(out)
    if not view_is_open(view) then
      return
    end
    local counts, list, others = parse_comments(out, view.nrev_scope)
    for _, file in ipairs(entries(view)) do
      file.comments = counts[file.path] or 0
    end
    if view.panel then
      show_comments(view.panel, list, others)
      view.panel:render()
      view.panel:redraw()
    end
  end)
end

return M
