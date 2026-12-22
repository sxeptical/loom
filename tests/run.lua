-- Zero-dependency headless Neovim test runner for loom
-- Usage: nvim --headless -u NONE -l tests/run.lua [spec_files...]

local function script_dir()
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then
    src = src:sub(2)
  end
  return vim.fn.fnamemodify(src, ":p:h")
end

local tests_dir = script_dir()
local root_dir = vim.fn.fnamemodify(tests_dir, ":h")

-- Prepend project lua/ to package.path and repo root to rtp
package.path = table.concat({
  root_dir .. "/lua/?.lua",
  root_dir .. "/lua/?/init.lua",
  tests_dir .. "/?.lua",
  package.path,
}, ";")
vim.opt.rtp:prepend(root_dir)

local M = {}

local suite_stack = {}
local stats = {
  passed = 0,
  failed = 0,
  failures = {},
}

local function current_prefix()
  local parts = {}
  for _, s in ipairs(suite_stack) do
    table.insert(parts, s.name)
  end
  return table.concat(parts, " > ")
end

local function fmt(v)
  return vim.inspect(v)
end

function _G.assert_eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    local prefix = msg and (msg .. "\n") or ""
    error(
      string.format("%sassert_eq failed:\n  expected: %s\n  actual:   %s", prefix, fmt(expected), fmt(actual)),
      2
    )
  end
end

function _G.assert_neq(actual, unexpected, msg)
  if vim.deep_equal(actual, unexpected) then
    local prefix = msg and (msg .. "\n") or ""
    error(
      string.format("%sassert_neq failed:\n  did not expect: %s", prefix, fmt(unexpected)),
      2
    )
  end
end

function _G.assert_truthy(val, msg)
  if not val then
    local prefix = msg and (msg .. "\n") or ""
    error(string.format("%sassert_truthy failed: got %s", prefix, fmt(val)), 2)
  end
end

function _G.assert_falsy(val, msg)
  if val then
    local prefix = msg and (msg .. "\n") or ""
    error(string.format("%sassert_falsy failed: got %s", prefix, fmt(val)), 2)
  end
end

function _G.assert_nil(val, msg)
  if val ~= nil then
    local prefix = msg and (msg .. "\n") or ""
    error(string.format("%sassert_nil failed: got %s", prefix, fmt(val)), 2)
  end
end

function _G.assert_match(str, pattern, msg)
  if type(str) ~= "string" then
    local prefix = msg and (msg .. "\n") or ""
    error(string.format("%sassert_match failed: expected string, got %s (%s)", prefix, type(str), fmt(str)), 2)
  end
  if not str:find(pattern) then
    local prefix = msg and (msg .. "\n") or ""
    error(
      string.format("%sassert_match failed:\n  string:  %s\n  pattern: %s", prefix, fmt(str), fmt(pattern)),
      2
    )
  end
end

function _G.assert_error(fn, pattern, msg)
  local ok, err = pcall(fn)
  if ok then
    local prefix = msg and (msg .. "\n") or ""
    error(prefix .. "assert_error failed: expected function to throw an error, but it succeeded", 2)
  end
  if pattern and not tostring(err):find(pattern) then
    local prefix = msg and (msg .. "\n") or ""
    error(
      string.format(
        "%sassert_error failed: error %s did not match pattern %s",
        prefix,
        fmt(tostring(err)),
        fmt(pattern)
      ),
      2
    )
  end
end

--- Decode the curl config that loom.http feeds on stdin into `{ headers, body }`.
function _G.parse_curl_stdin(stdin)
  local unescape = { n = "\n", r = "\r", t = "\t", v = "\v" }
  local out = { headers = {}, body = nil }
  for line in (stdin or ""):gmatch("[^\n]+") do
    local option, raw = line:match('^([%w%-]+) = "(.*)"$')
    assert(option, "malformed curl config line: " .. line)
    local value = raw:gsub("\\(.)", function(c)
      return unescape[c] or c
    end)
    if option == "header" then
      table.insert(out.headers, value)
    elseif option == "data-raw" then
      out.body = value
    end
  end
  return out
end

function _G.flush_scheduled(timeout_ms)
  local done = false
  vim.schedule(function()
    done = true
  end)
  vim.wait(timeout_ms or 500, function()
    return done
  end, 5)
end

function _G.wait_until(predicate, timeout_ms, interval_ms)
  return vim.wait(timeout_ms or 1000, predicate, interval_ms or 5)
end

function _G.before_each(fn)
  local top = suite_stack[#suite_stack]
  if not top then
    error("before_each must be called inside describe()", 2)
  end
  table.insert(top.before_each, fn)
end

function _G.after_each(fn)
  local top = suite_stack[#suite_stack]
  if not top then
    error("after_each must be called inside describe()", 2)
  end
  table.insert(top.after_each, fn)
end

function _G.describe(name, fn)
  local suite = {
    name = name,
    before_each = {},
    after_each = {},
  }
  table.insert(suite_stack, suite)
  local ok, err = xpcall(fn, debug.traceback)
  table.remove(suite_stack)
  if not ok then
    stats.failed = stats.failed + 1
    local full_name = name .. " [suite setup error]"
    table.insert(stats.failures, { name = full_name, err = err })
    io.stdout:write(string.format("  FAIL  %s\n", full_name))
  end
end

function _G.it(name, fn)
  local prefix = current_prefix()
  local full_name = prefix ~= "" and (prefix .. " > " .. name) or name

  local function run_with_hooks()
    local ok, err = true, nil
    for _, s in ipairs(suite_stack) do
      for _, hook in ipairs(s.before_each) do
        ok, err = xpcall(hook, debug.traceback)
        if not ok then
          break
        end
      end
      if not ok then
        break
      end
    end
    if ok then
      ok, err = xpcall(fn, debug.traceback)
    end
    local after_err = nil
    for i = #suite_stack, 1, -1 do
      local s = suite_stack[i]
      for _, hook in ipairs(s.after_each) do
        local aok, aerr = xpcall(hook, debug.traceback)
        if not aok and not after_err then
          after_err = aerr
        end
      end
    end
    if not ok then
      return false, err
    end
    if after_err then
      return false, after_err
    end
    return true, nil
  end

  local ok, err = run_with_hooks()
  if ok then
    stats.passed = stats.passed + 1
    io.stdout:write(string.format("  PASS  %s\n", full_name))
  else
    stats.failed = stats.failed + 1
    table.insert(stats.failures, { name = full_name, err = err })
    io.stdout:write(string.format("  FAIL  %s\n", full_name))
  end
  io.stdout:flush()
end

-- Discover spec files
local function collect_files()
  local explicit = {}
  if _G.arg then
    for i = 1, #_G.arg do
      local f = _G.arg[i]
      if f and f ~= "" then
        if f:sub(1, 1) ~= "/" then
          local candidate = vim.fn.fnamemodify(f, ":p")
          if vim.fn.filereadable(candidate) == 1 then
            f = candidate
          else
            f = root_dir .. "/" .. f
          end
        end
        table.insert(explicit, f)
      end
    end
  end
  if #explicit > 0 then
    return explicit
  end
  local globbed = vim.fn.globpath(tests_dir, "**/*_spec.lua", false, true)
  table.sort(globbed)
  return globbed
end

local files = collect_files()
if #files == 0 then
  io.stderr:write("No spec files found under " .. tests_dir .. "\n")
  os.exit(1)
end

for _, file in ipairs(files) do
  local rel = file:gsub("^" .. vim.pesc(root_dir .. "/"), "")
  io.stdout:write(string.format("\n[%s]\n", rel))
  io.stdout:flush()
  local chunk, load_err = loadfile(file)
  if not chunk then
    stats.failed = stats.failed + 1
    table.insert(stats.failures, { name = rel .. " [load error]", err = load_err })
    io.stdout:write(string.format("  FAIL  %s [load error]\n", rel))
  else
    local ok, run_err = xpcall(chunk, debug.traceback)
    if not ok then
      stats.failed = stats.failed + 1
      table.insert(stats.failures, { name = rel .. " [runtime error]", err = run_err })
      io.stdout:write(string.format("  FAIL  %s [runtime error]\n", rel))
    end
  end
end

io.stdout:write(string.format("\nSummary: %d passed, %d failed\n", stats.passed, stats.failed))

if #stats.failures > 0 then
  io.stdout:write("\nFailures:\n")
  for idx, f in ipairs(stats.failures) do
    io.stdout:write(string.format("\n%d) %s\n%s\n", idx, f.name, tostring(f.err)))
  end
  io.stdout:flush()
  os.exit(1)
end

if stats.passed == 0 then
  io.stderr:write("No test cases were executed.\n")
  os.exit(1)
end

io.stdout:flush()
os.exit(0)
