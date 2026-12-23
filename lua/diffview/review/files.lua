local RevType = require("diffview.vcs.rev").RevType
local classify = require("diffview.review.classify")

local logger = DiffviewGlobal.logger

local M = {}

M.SCHEMA = 1

local function args_for(view)
  local filters = require("diffview.config").get_config().file_panel.filters
  local args = { "files", "--json", "--base", view.left.commit }
  if view.right.type == RevType.COMMIT then
    vim.list_extend(args, { "--head", view.right.commit })
  end
  for flag, list in pairs({ generated = filters.generated.extend, tests = filters.tests.extend }) do
    for _, glob in ipairs(list or {}) do
      vim.list_extend(args, { "--" .. flag, glob })
    end
  end
  return args
end

local function readable(view)
  return view.nrev_host
    and view.left.type == RevType.COMMIT
    and (view.right.type == RevType.COMMIT or view.right.type == RevType.LOCAL)
end

local function parse(out)
  if out.code ~= 0 then
    return nil, vim.trim(out.stderr or "")
  end
  local ok, reply = pcall(vim.json.decode, out.stdout or "")
  if not ok or type(reply) ~= "table" then
    return nil, "no JSON in the reply"
  end
  if reply.schema ~= M.SCHEMA then
    return nil, ("schema %s, want %d"):format(tostring(reply.schema), M.SCHEMA)
  end
  local rows = {}
  for _, row in ipairs(reply.files or {}) do
    rows[row.path] = row
  end
  return rows
end

---@param view DiffView
---@param files FileEntry[]
---@param cb fun()
function M.load(view, files, cb)
  if not readable(view) then
    classify.apply(view.adapter, files, cb)
    return
  end
  require("nrev").exec(args_for(view), view.adapter.ctx.toplevel, function(out)
    local rows, err = parse(out)
    view.nrev_files = rows
    if not rows then
      logger:warn("[review] nrev files: " .. err)
      classify.apply(view.adapter, files, cb)
      return
    end
    local missing = {}
    for _, file in ipairs(files) do
      local row = rows[file.path]
      if row then
        file.review_kind = row.category
      else
        missing[#missing + 1] = file
      end
    end
    if #missing == 0 then
      cb()
      return
    end
    logger:warn(("[review] nrev files: %d paths are not in the reply, first %s"):format(#missing, missing[1].path))
    classify.apply(view.adapter, missing, cb)
  end)
end

---@param view DiffView
---@param files FileEntry[]
---@param cb fun(ids: table<FileEntry, string>)
function M.content_ids(view, files, cb)
  local marks = require("diffview.review.marks")
  local rows = view.nrev_files
  if not rows then
    marks.content_ids(view.adapter, files, cb)
    return
  end
  local ids, missing = {}, {}
  for _, file in ipairs(files) do
    local row = rows[file.path]
    if row and row.contentId ~= "" then
      ids[file] = row.contentId
    elseif not row then
      missing[#missing + 1] = file
    end
  end
  if #missing == 0 then
    cb(ids)
    return
  end
  marks.content_ids(view.adapter, missing, function(more)
    cb(vim.tbl_extend("force", ids, more))
  end)
end

return M
