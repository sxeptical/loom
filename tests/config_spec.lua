local config = require("loom.config")

describe("loom.config", function()
  local saved_env = {}
  local env_keys = {
    "OPENCODE_API_KEY",
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "GEMINI_API_KEY",
    "LOOM_TEST_CUSTOM_KEY",
  }

  before_each(function()
    saved_env = {}
    for _, k in ipairs(env_keys) do
      saved_env[k] = vim.env[k]
      vim.env[k] = nil
    end
    config.setup({ state_file = false })
  end)

  after_each(function()
    for _, k in ipairs(env_keys) do
      vim.env[k] = saved_env[k]
    end
    config.setup({ state_file = false })
  end)

  describe("defaults", function()
    it("uses opencode_go as the default provider with expected endpoints and models", function()
      local cfg = config.get()
      assert_eq(cfg.provider, "opencode_go")
      assert_eq(cfg.timeout_ms, 60000)
      assert_eq(cfg.debug, false)

      local og = cfg.providers.opencode_go
      assert_eq(og.adapter, "openai")
      assert_eq(og.base_url, "https://opencode.ai/inference/go/openai/v1")
      assert_eq(og.models_url, "https://opencode.ai/inference/go/v1/models")
      assert_eq(og.api_key_env, "OPENCODE_API_KEY")
      assert_eq(og.model, "deepseek-v4.1-flash")
      assert_eq(og.completion_model, "deepseek-v4.1-flash-fast")
    end)

    it("defines openai, anthropic, and gemini providers with expected defaults", function()
      local p = config.get().providers
      assert_eq(p.openai.adapter, "openai")
      assert_eq(p.openai.base_url, "https://api.openai.com/v1")
      assert_eq(p.openai.api_key_env, "OPENAI_API_KEY")
      assert_eq(p.openai.model, "gpt-4o")
      assert_eq(p.openai.completion_model, "gpt-4o-mini")

      assert_eq(p.anthropic.adapter, "anthropic")
      assert_eq(p.anthropic.base_url, "https://api.anthropic.com/v1")
      assert_eq(p.anthropic.api_key_env, "ANTHROPIC_API_KEY")
      assert_eq(p.anthropic.model, "claude-sonnet-4-20250514")
      assert_eq(p.anthropic.completion_model, "claude-haiku-4-5-20251001")

      assert_eq(p.gemini.adapter, "gemini")
      assert_eq(p.gemini.base_url, "https://generativelanguage.googleapis.com/v1beta")
      assert_eq(p.gemini.api_key_env, "GEMINI_API_KEY")
      assert_eq(p.gemini.model, "gemini-2.5-pro")
      assert_eq(p.gemini.completion_model, "gemini-2.5-flash")
    end)

    it("defines ghost, inline_edit, and agent defaults", function()
      local cfg = config.get()
      assert_eq(cfg.ghost.enabled, true)
      assert_eq(cfg.ghost.debounce_ms, 150)
      assert_eq(cfg.ghost.max_prefix_lines, 60)
      assert_eq(cfg.ghost.max_suffix_lines, 20)
      assert_eq(cfg.ghost.max_tokens, 128)
      assert_eq(cfg.ghost.keymaps.accept, "<Tab>")
      assert_eq(cfg.ghost.keymaps.accept_word, "<M-Right>")
      assert_eq(cfg.ghost.keymaps.accept_line, "<M-Down>")
      assert_eq(cfg.ghost.keymaps.dismiss, "<C-e>")
      assert_eq(cfg.ghost.keymaps.trigger, "<M-\\>")

      assert_eq(cfg.inline_edit.keymaps, {
        prompt = "<leader>ae",
        accept = "ga",
        reject = "gr",
        refine = "gf",
      })
      assert_eq(cfg.agent.width, 50)
      assert_eq(cfg.agent.auto_approve, true)
      assert_eq(config.is_auto_approve(), true)
      assert_eq(cfg.agent.keymaps.toggle, "<leader>ac")
    end)
  end)

  describe("setup", function()
    it("deep-merges user options without clobbering sibling fields or mutating defaults", function()
      local merged = config.setup({
        state_file = false,
        providers = {
          opencode_go = {
            model = "custom-kimi",
          },
          ollama = {
            adapter = "openai",
            base_url = "http://localhost:11434/v1/",
            model = "qwen2.5-coder",
          },
        },
        ghost = {
          debounce_ms = 150,
          keymaps = {
            accept = "<C-y>",
          },
        },
      })

      assert_eq(merged.providers.opencode_go.model, "custom-kimi")
      assert_eq(merged.providers.opencode_go.completion_model, "deepseek-v4.1-flash-fast")
      assert_eq(merged.providers.opencode_go.base_url, "https://opencode.ai/inference/go/openai/v1")
      assert_eq(merged.providers.openai.model, "gpt-4o")
      assert_eq(merged.providers.ollama.model, "qwen2.5-coder")

      assert_eq(merged.ghost.debounce_ms, 150)
      assert_eq(merged.ghost.enabled, true)
      assert_eq(merged.ghost.keymaps.accept, "<C-y>")
      assert_eq(merged.ghost.keymaps.dismiss, "<C-e>")

      -- Defaults must remain untouched
      assert_eq(config.defaults.providers.opencode_go.model, "deepseek-v4.1-flash")
      assert_eq(config.defaults.providers.opencode_go.completion_model, "deepseek-v4.1-flash-fast")
      assert_nil(config.defaults.providers.ollama)
      assert_eq(config.defaults.ghost.debounce_ms, 150)
    end)
  end)

  describe("get_provider", function()
    it("resolves active provider by default and strips trailing slashes", function()
      config.setup({
        state_file = false,
        providers = {
          opencode_go = {
            base_url = "https://opencode.ai/inference/go/openai/v1///",
            models_url = "https://opencode.ai/inference/go/v1/models/",
          },
        },
      })
      local p, err = config.get_provider()
      assert_nil(err)
      assert_eq(p.name, "opencode_go")
      assert_eq(p.base_url, "https://opencode.ai/inference/go/openai/v1")
      assert_eq(p.models_url, "https://opencode.ai/inference/go/v1/models")
      assert_eq(p.timeout_ms, 60000)
    end)

    it("resolves api_key from env var, explicit string, and function with proper precedence", function()
      local isolated_auth = vim.fn.tempname() .. "_config_spec_auth.json"
      local isolated_oc = vim.fn.tempname() .. "_config_spec_oc.json"
      config.setup({
        auth_file = isolated_auth,
        opencode_auth_file = isolated_oc,
        state_file = false,
      })

      vim.env.OPENCODE_API_KEY = "from-env"
      local p1 = config.get_provider("opencode_go")
      assert_eq(p1.api_key, "from-env")

      -- Empty env string should be treated as nil
      vim.env.OPENCODE_API_KEY = ""
      local p_empty = config.get_provider("opencode_go")
      assert_nil(p_empty.api_key)

      -- Explicit string overrides env var
      vim.env.OPENCODE_API_KEY = "from-env"
      config.setup({
        auth_file = isolated_auth,
        opencode_auth_file = isolated_oc,
        state_file = false,
        providers = {
          opencode_go = { api_key = "from-string" },
        },
      })
      local p2 = config.get_provider("opencode_go")
      assert_eq(p2.api_key, "from-string")

      -- Explicit function overrides env var
      config.setup({
        auth_file = isolated_auth,
        opencode_auth_file = isolated_oc,
        state_file = false,
        providers = {
          opencode_go = {
            api_key = function()
              return "from-fn"
            end,
          },
        },
      })
      local p3 = config.get_provider("opencode_go")
      assert_eq(p3.api_key, "from-fn")

      -- Failing or empty-returning function falls back to env var
      config.setup({
        auth_file = isolated_auth,
        opencode_auth_file = isolated_oc,
        state_file = false,
        providers = {
          opencode_go = {
            api_key = function()
              error("secret store unavailable")
            end,
          },
        },
      })
      local p4 = config.get_provider("opencode_go")
      assert_eq(p4.api_key, "from-env")
    end)

    it("returns nil and error message for unknown provider", function()
      local p, err = config.get_provider("does_not_exist")
      assert_nil(p)
      assert_match(err, "does_not_exist")
    end)

    it("returns a copy so mutating resolved provider does not mutate config state", function()
      local p = config.get_provider("openai")
      p.model = "mutated"
      assert_eq(config.get_provider("openai").model, "gpt-4o")
    end)
  end)

  describe("set_model", function()
    it("updates chat/default model, completion_model, or both depending on role", function()
      local ok, err = config.set_model("kimi-k4")
      assert_eq(ok, true)
      assert_nil(err)
      assert_eq(config.get_provider().model, "kimi-k4")
      assert_eq(config.get_provider().completion_model, "deepseek-v4.1-flash-fast")

      ok, err = config.set_model("glm-fast", "completion")
      assert_eq(ok, true)
      assert_nil(err)
      assert_eq(config.get_provider().model, "kimi-k4")
      assert_eq(config.get_provider().completion_model, "glm-fast")

      ok, err = config.set_model("unified-model", "all")
      assert_eq(ok, true)
      assert_nil(err)
      assert_eq(config.get_provider().model, "unified-model")
      assert_eq(config.get_provider().completion_model, "unified-model")

      -- Updating a specific non-active provider
      ok, err = config.set_model("gpt-4.1", "chat", "openai")
      assert_eq(ok, true)
      assert_nil(err)
      assert_eq(config.get_provider("openai").model, "gpt-4.1")
      assert_eq(config.get_provider("opencode_go").model, "unified-model")

      -- Does not mutate defaults
      assert_eq(config.defaults.providers.opencode_go.model, "deepseek-v4.1-flash")
    end)

    it("rejects invalid model names and unknown providers", function()
      local ok1, err1 = config.set_model("")
      assert_eq(ok1, false)
      assert_match(err1, "non%-empty")

      local ok2, err2 = config.set_model(nil)
      assert_eq(ok2, false)
      assert_match(err2, "non%-empty")

      local ok3, err3 = config.set_model("foo", "chat", "no_such_provider")
      assert_eq(ok3, false)
      assert_match(err3, "no_such_provider")
    end)
  end)

  describe("loom init & commands", function()
    it("sets up highlights and registers :LoomStatus and :LoomModels commands", function()
      local loom = require("loom")
      local http = require("loom.http")

      loom.setup({
        state_file = false,
        providers = {
          opencode_go = { api_key = "test-key" },
        },
      })

      assert_eq(loom._setup_done, true)
      assert_eq(vim.api.nvim_get_hl(0, { name = "LoomGhost" }).link, "Comment")
      assert_eq(vim.api.nvim_get_hl(0, { name = "LoomDiffAdd" }).link, "DiffAdd")
      assert_eq(vim.api.nvim_get_hl(0, { name = "LoomDiffDelete" }).link, "DiffDelete")
      assert_eq(vim.api.nvim_get_hl(0, { name = "LoomStatus" }).link, "StatusLine")
      assert_eq(vim.api.nvim_get_hl(0, { name = "LoomActiveModel" }).link, "DiagnosticOk")
      assert_eq(vim.api.nvim_get_hl(0, { name = "LoomActiveBadge" }).link, "DiagnosticOk")
      assert_eq(vim.api.nvim_get_hl(0, { name = "LoomPickerFilter" }).link, "Search")

      local cmds = vim.api.nvim_get_commands({})
      assert_truthy(cmds.LoomStatus)
      assert_truthy(cmds.LoomModels)

      -- Test status() output
      local orig_notify = vim.notify
      local notices = {}
      vim.notify = function(msg, level)
        table.insert(notices, { msg = msg, level = level })
      end

      local ok_status, status_str = pcall(loom.status)
      assert_truthy(ok_status)
      assert_match(status_str, "opencode_go")
      assert_match(status_str, "deepseek%-v4%.1%-flash")
      assert_match(status_str, "configured")

      -- Test select_model() end-to-end with mocked http._transport and floating picker
      local picker = require("loom.ui.picker")
      http._transport = {
        request_json = function(opts)
          opts.on_done({ data = { { id = "model-a" }, { id = "model-b" } } }, 200)
          return { cancel = function() end, is_cancelled = function() return false end }
        end,
      }

      local ok_sel, sel_err = pcall(function()
        loom.select_model("completion")
        local handle = picker.get_active()
        assert_truthy(handle, "expected floating model picker to open")
        local items = handle.get_items()
        assert_eq(#items, 2)
        assert_eq(items[1].id, "model-a")
        assert_eq(items[2].id, "model-b")
        vim.api.nvim_win_set_cursor(handle.win, { 2, 0 })
        assert_eq(handle.select(), true)
      end)

      local leftover = picker.get_active()
      if leftover then
        leftover.close()
      end
      vim.notify = orig_notify
      http._transport = nil

      assert_truthy(ok_sel, tostring(sel_err))
      assert_eq(config.get_provider().completion_model, "model-b")
    end)

    it("supports :LoomAuto [on|off|toggle|status] and reflects auto:on in loom.status()", function()
      local loom = require("loom")
      loom.setup({
        state_file = false,
        providers = {
          opencode_go = { api_key = "test-key" },
        },
      })

      local cmds = vim.api.nvim_get_commands({})
      assert_truthy(cmds.LoomAuto)

      local orig_notify = vim.notify
      local notices = {}
      vim.notify = function(msg, level)
        table.insert(notices, { msg = msg, level = level })
      end

      local ok, err = pcall(function()
        -- Default is true; status includes auto:on
        assert_eq(config.is_auto_approve(), true)
        assert_match(loom.status(), "auto:on")

        -- :LoomAuto (toggle) turns it off and omits auto:on
        vim.cmd("LoomAuto")
        assert_eq(config.is_auto_approve(), false)
        assert_eq(loom.status():find("auto:on", 1, true), nil)
        assert_match(notices[#notices].msg, "auto mode OFF")

        -- Defaults table must remain untouched
        assert_eq(config.defaults.agent.auto_approve, true)

        -- :LoomAuto status reports OFF without changing state
        vim.cmd("LoomAuto status")
        assert_eq(config.is_auto_approve(), false)
        assert_match(notices[#notices].msg, "auto mode is OFF")

        -- :LoomAuto on turns it on explicitly and includes auto:on in status
        vim.cmd("LoomAuto on")
        assert_eq(config.is_auto_approve(), true)
        assert_match(loom.status(), "auto:on")
        assert_match(notices[#notices].msg, "auto mode ON")

        -- :LoomAuto status reports ON
        vim.cmd("LoomAuto status")
        assert_eq(config.is_auto_approve(), true)
        assert_match(notices[#notices].msg, "auto mode is ON")

        -- :LoomAuto off turns it off explicitly
        vim.cmd("LoomAuto off")
        assert_eq(config.is_auto_approve(), false)
        assert_eq(loom.status():find("auto:on", 1, true), nil)

        -- show_status() includes auto_approve: off/on
        local summary_off = loom.show_status()
        assert_match(summary_off, "auto_approve:%s+off")

        -- :LoomAuto (toggle) turns it back on
        vim.cmd("LoomAuto")
        assert_eq(config.is_auto_approve(), true)
        local summary_on = loom.show_status()
        assert_match(summary_on, "auto_approve:%s+on")

        -- Invalid arg warns without crashing
        vim.cmd("LoomAuto bogus")
        assert_eq(notices[#notices].level, vim.log.levels.WARN)
      end)

      vim.notify = orig_notify
      assert_truthy(ok, tostring(err))
    end)
  end)
end)
