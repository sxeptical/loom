local uv = vim.uv or vim.loop

local config = require("loom.config")
local state = require("loom.state")
local http = require("loom.http")
local loom = require("loom")
local picker = require("loom.ui.picker")

describe("loom.state", function()
  local tmp_root
  local state_file
  local orig_notify

  local function write_raw(path, content)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local fd = assert(uv.fs_open(path, "w", tonumber("644", 8)))
    if #content > 0 then
      assert(uv.fs_write(fd, content, 0))
    end
    assert(uv.fs_close(fd))
  end

  local function read_raw(path)
    local fd = uv.fs_open(path, "r", tonumber("666", 8))
    if not fd then
      return nil
    end
    local st = uv.fs_fstat(fd)
    local raw = (st and st.size > 0) and uv.fs_read(fd, st.size, 0) or ""
    uv.fs_close(fd)
    return raw
  end

  before_each(function()
    orig_notify = vim.notify
    http._transport = nil
    tmp_root = vim.fn.tempname() .. "_loom_state_test"
    vim.fn.mkdir(tmp_root, "p")
    state_file = vim.fs.joinpath(tmp_root, "loom_state", "state.json")
    config.setup({ state_file = state_file })
  end)

  after_each(function()
    local active = picker.get_active()
    if active then
      pcall(active.close)
    end
    http._transport = nil
    if orig_notify then
      vim.notify = orig_notify
    end
    config.setup({ state_file = false })
    if tmp_root and uv.fs_stat(tmp_root) then
      vim.fn.delete(tmp_root, "rf")
    end
  end)

  describe("defaults and path resolution", function()
    it("defaults OpenCode Go model to deepseek-v4.1-flash and completion_model to deepseek-v4.1-flash-fast", function()
      assert_eq(config.defaults.providers.opencode_go.model, "deepseek-v4.1-flash")
      assert_eq(config.defaults.providers.opencode_go.completion_model, "deepseek-v4.1-flash-fast")
      assert_nil(config.defaults.state_file)

      local p = config.get_provider("opencode_go")
      assert_eq(p.model, "deepseek-v4.1-flash")
      assert_eq(p.completion_model, "deepseek-v4.1-flash-fast")
    end)

    it("resolves state path via opts override, config override, and default stdpath('data')", function()
      local explicit = vim.fs.joinpath(tmp_root, "explicit", "state.json")
      assert_eq(state.path(), state_file)
      assert_eq(state.path({ path = explicit }), explicit)

      config.setup({ state_file = false })
      assert_eq(state.path(), vim.fs.joinpath(vim.fn.stdpath("data"), "loom", "state.json"))
    end)
  end)

  describe("persistence across config reloads", function()
    it("persists chat, completion, and all selections via config.set_model and restores on config.setup", function()
      -- 1. Chat selection persists while completion remains default
      assert_eq(config.set_model("saved-chat-model", "chat"), true)
      assert_truthy(uv.fs_stat(state_file), "expected state.json to be created")

      -- No leftover temp files in state directory
      local entries = vim.fn.readdir(vim.fs.dirname(state_file))
      assert_eq(entries, { "state.json" })

      -- Reload config from scratch with the same temp state_file
      config.setup({ state_file = state_file })
      local p1 = config.get_provider("opencode_go")
      assert_eq(p1.model, "saved-chat-model")
      assert_eq(p1.completion_model, "deepseek-v4.1-flash-fast")

      -- 2. Completion selection persists alongside previously saved chat model
      assert_eq(config.set_model("saved-comp-model", "completion"), true)
      config.setup({ state_file = state_file })
      local p2 = config.get_provider("opencode_go")
      assert_eq(p2.model, "saved-chat-model")
      assert_eq(p2.completion_model, "saved-comp-model")

      -- 3. Secondary provider selection persists independently
      assert_eq(config.set_model("gpt-4.1", "chat", "openai"), true)
      config.setup({ state_file = state_file })
      assert_eq(config.get_provider("openai").model, "gpt-4.1")
      assert_eq(config.get_provider("openai").completion_model, "gpt-4o-mini")
      assert_eq(config.get_provider("opencode_go").model, "saved-chat-model")

      -- 4. Role "all" updates and persists both model and completion_model
      assert_eq(config.set_model("saved-all-model", "all"), true)
      config.setup({ state_file = state_file })
      local p3 = config.get_provider("opencode_go")
      assert_eq(p3.model, "saved-all-model")
      assert_eq(p3.completion_model, "saved-all-model")
      assert_eq(state.get_provider_models("opencode_go"), {
        model = "saved-all-model",
        completion_model = "saved-all-model",
      })
    end)

    it("persists model chosen via :LoomModels / loom.select_model across reload", function()
      vim.notify = function() end
      http._transport = {
        request_json = function(opts)
          opts.on_done({ data = { { id = "deepseek-v4.1-flash" }, { id = "picked-model-v2" } } }, 200)
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      config.setup({
        state_file = state_file,
        providers = { opencode_go = { api_key = "test-key" } },
      })

      loom.select_model("chat")
      local h = picker.get_active()
      assert_truthy(h)
      vim.api.nvim_win_set_cursor(h.win, { 2, 0 })
      assert_eq(h.select(), true)

      -- Simulate fresh Neovim restart
      config.setup({ state_file = state_file })
      assert_eq(config.get_provider("opencode_go").model, "picked-model-v2")
      assert_eq(config.get_provider("opencode_go").completion_model, "deepseek-v4.1-flash-fast")
    end)

    it("lets explicit setup() provider overrides win over saved state while restoring non-overridden fields", function()
      assert_eq(config.set_model("saved-chat", "chat"), true)
      assert_eq(config.set_model("saved-comp", "completion"), true)

      -- Explicit model wins; completion_model still restored from state.json
      config.setup({
        state_file = state_file,
        providers = {
          opencode_go = { model = "custom-x" },
        },
      })
      local p = config.get_provider("opencode_go")
      assert_eq(p.model, "custom-x")
      assert_eq(p.completion_model, "saved-comp")

      -- Explicit completion_model wins; model still restored from state.json
      config.setup({
        state_file = state_file,
        providers = {
          opencode_go = { completion_model = "custom-comp" },
        },
      })
      local p2 = config.get_provider("opencode_go")
      assert_eq(p2.model, "saved-chat")
      assert_eq(p2.completion_model, "custom-comp")
    end)

    it("supports state.clear() to wipe persisted selections", function()
      assert_eq(config.set_model("saved-chat", "chat"), true)
      assert_truthy(state.get_provider_models("opencode_go"))

      local ok, err = state.clear()
      assert_eq(ok, true)
      assert_nil(err)
      assert_nil(state.get_provider_models("opencode_go"))

      config.setup({ state_file = state_file })
      assert_eq(config.get_provider("opencode_go").model, "deepseek-v4.1-flash")
      assert_eq(config.get_provider("opencode_go").completion_model, "deepseek-v4.1-flash-fast")
    end)
  end)

  describe("state_file = false", function()
    it("disables both loading and saving persisted state", function()
      -- Pre-seed state on disk
      assert_eq(state.set_provider_model("opencode_go", "persisted-on-disk", "all", { path = state_file }), true)
      local before_raw = read_raw(state_file)
      assert_truthy(before_raw and before_raw:find("persisted-on-disk", 1, true))

      -- Disable persistence in config.setup
      config.setup({ state_file = false })
      local p = config.get_provider("opencode_go")
      assert_eq(p.model, "deepseek-v4.1-flash")
      assert_eq(p.completion_model, "deepseek-v4.1-flash-fast")
      assert_eq(state.load(), {})
      assert_nil(state.get_provider_models("opencode_go"))

      -- set_model still updates in-memory state, but does not write to disk
      assert_eq(config.set_model("ephemeral-chat", "chat"), true)
      assert_eq(config.get_provider("opencode_go").model, "ephemeral-chat")
      assert_eq(read_raw(state_file), before_raw)

      -- Direct state write APIs also refuse when disabled
      local ok_save, err_save = state.save({ providers = {} })
      assert_eq(ok_save, false)
      assert_match(err_save, "disabled")

      local ok_set, err_set = state.set_provider_model("opencode_go", "x", "chat")
      assert_eq(ok_set, false)
      assert_match(err_set, "disabled")

      local ok_clear, err_clear = state.clear()
      assert_eq(ok_clear, false)
      assert_match(err_clear, "disabled")

      -- Opts-level path = false disables even when config has a real state_file
      config.setup({ state_file = state_file })
      assert_eq(state.load({ path = false }), {})
      local ok_opt, err_opt = state.save({ providers = {} }, { path = false })
      assert_eq(ok_opt, false)
      assert_match(err_opt, "disabled")
    end)
  end)

  describe("missing and corrupt state.json handling", function()
    it("degrades gracefully when state.json is missing, empty, corrupt, or wrong JSON type", function()
      -- Missing file
      local missing = vim.fs.joinpath(tmp_root, "does_not_exist", "state.json")
      assert_eq(state.load({ path = missing }), {})
      assert_nil(state.get_provider_models("opencode_go", { path = missing }))
      config.setup({ state_file = missing })
      assert_eq(config.get_provider("opencode_go").model, "deepseek-v4.1-flash")
      assert_eq(config.get_provider("opencode_go").completion_model, "deepseek-v4.1-flash-fast")

      -- Empty file
      write_raw(state_file, "")
      assert_eq(state.load(), {})
      config.setup({ state_file = state_file })
      assert_eq(config.get_provider("opencode_go").model, "deepseek-v4.1-flash")

      -- Corrupt JSON syntax
      write_raw(state_file, "{not valid json!!!")
      assert_eq(state.load(), {})
      assert_nil(state.get_provider_models("opencode_go"))
      config.setup({ state_file = state_file })
      assert_eq(config.get_provider("opencode_go").model, "deepseek-v4.1-flash")

      -- Non-object JSON (array)
      write_raw(state_file, '["unexpected", "array"]')
      assert_eq(state.load(), {})
      config.setup({ state_file = state_file })
      assert_eq(config.get_provider("opencode_go").model, "deepseek-v4.1-flash")

      -- Valid JSON object with malformed providers shape
      write_raw(state_file, '{"providers": "not-a-table"}')
      assert_nil(state.get_provider_models("opencode_go"))
      config.setup({ state_file = state_file })
      assert_eq(config.get_provider("opencode_go").model, "deepseek-v4.1-flash")

      -- Saving over a corrupt file recovers cleanly
      assert_eq(config.set_model("recovered-model", "chat"), true)
      config.setup({ state_file = state_file })
      assert_eq(config.get_provider("opencode_go").model, "recovered-model")
    end)
  end)
end)
