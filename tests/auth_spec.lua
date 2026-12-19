local uv = vim.uv or vim.loop
local auth = require("loom.auth")
local config = require("loom.config")
local loom = require("loom")

describe("loom.auth", function()
  local tmp_root
  local auth_file
  local opencode_auth_file
  local saved_env = {}
  local env_keys = {
    "OPENCODE_API_KEY",
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "GEMINI_API_KEY",
    "XDG_DATA_HOME",
  }

  local function write_raw(path, content)
    local dir = vim.fs.dirname(path)
    vim.fn.mkdir(dir, "p")
    local fd = assert(uv.fs_open(path, "w", tonumber("600", 8)))
    assert(uv.fs_write(fd, content, -1))
    assert(uv.fs_close(fd))
  end

  before_each(function()
    saved_env = {}
    for _, k in ipairs(env_keys) do
      saved_env[k] = vim.env[k]
      vim.env[k] = nil
    end

    tmp_root = vim.fn.tempname() .. "_loom_auth_test"
    vim.fn.mkdir(tmp_root, "p")
    auth_file = vim.fs.joinpath(tmp_root, "loom_store", "auth.json")
    opencode_auth_file = vim.fs.joinpath(tmp_root, "opencode_store", "auth.json")

    config.setup({
      auth_file = auth_file,
      opencode_auth_file = opencode_auth_file,
    })
  end)

  after_each(function()
    for _, k in ipairs(env_keys) do
      vim.env[k] = saved_env[k]
    end
    config.setup(nil)
    if tmp_root and uv.fs_stat(tmp_root) then
      vim.fn.delete(tmp_root, "rf")
    end
  end)

  describe("path resolution", function()
    it("respects opts override, config override, and default paths", function()
      local explicit_auth = vim.fs.joinpath(tmp_root, "explicit", "auth.json")
      local explicit_oc = vim.fs.joinpath(tmp_root, "explicit_oc", "auth.json")

      assert_eq(auth.path(), auth_file)
      assert_eq(auth.path({ path = explicit_auth }), explicit_auth)

      assert_eq(auth.opencode_path(), opencode_auth_file)
      assert_eq(auth.opencode_path({ opencode_auth_file = explicit_oc }), explicit_oc)

      -- Default opencode path honors XDG_DATA_HOME when config/opts are nil
      local fake_xdg = vim.fs.joinpath(tmp_root, "xdg_data")
      vim.env.XDG_DATA_HOME = fake_xdg
      config.setup(nil)
      assert_eq(auth.path(), vim.fs.joinpath(vim.fn.stdpath("data"), "loom", "auth.json"))
      assert_eq(auth.opencode_path(), vim.fs.joinpath(fake_xdg, "opencode", "auth.json"))
    end)
  end)

  describe("storage CRUD and permissions", function()
    it("supports set, get, delete, and clear using isolated temp auth_file", function()
      local ok, err = auth.set("openai", "  sk-openai-secret-123  ")
      assert_eq(ok, true)
      assert_nil(err)

      local key, src = auth.get("openai")
      assert_eq(key, "sk-openai-secret-123")
      assert_eq(src, "auth_file")

      -- Stored structure includes api_key and UTC updated_at timestamp
      local raw_data = auth.load()
      assert_eq(raw_data.openai.api_key, "sk-openai-secret-123")
      assert_match(raw_data.openai.updated_at, "^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$")

      -- Add a second provider and verify both coexist
      assert_eq(auth.set("anthropic", "sk-ant-secret-456"), true)
      local ant_key, ant_src = auth.get("anthropic")
      assert_eq(ant_key, "sk-ant-secret-456")
      assert_eq(ant_src, "auth_file")

      -- Delete removes only the specified provider
      local del_ok, del_err = auth.delete("openai")
      assert_eq(del_ok, true)
      assert_nil(del_err)
      local gone_key, gone_src = auth.get("openai")
      assert_nil(gone_key)
      assert_nil(gone_src)
      assert_eq(auth.get("anthropic"), "sk-ant-secret-456")

      -- Clear wipes all entries and writes valid empty JSON object
      local clr_ok, clr_err = auth.clear()
      assert_eq(clr_ok, true)
      assert_nil(clr_err)
      assert_nil(auth.get("anthropic"))
      assert_eq(auth.load(), {})
    end)

    it("rejects empty or whitespace-only provider names and API keys", function()
      local ok1, err1 = auth.set("", "sk-valid")
      assert_eq(ok1, false)
      assert_match(err1, "provider")

      local ok2, err2 = auth.set("openai", "   \n\t  ")
      assert_eq(ok2, false)
      assert_match(err2, "API key")

      local ok3, err3 = auth.delete("   ")
      assert_eq(ok3, false)
      assert_match(err3, "provider")
    end)

    it("enforces 0600 permissions on auth.json and 0700 on created parent dir", function()
      local ok, err = auth.set("opencode_go", "oc-secret-perm-check")
      assert_eq(ok, true)
      assert_nil(err)

      local file_stat = uv.fs_stat(auth_file)
      assert_truthy(file_stat, "auth.json should exist")
      assert_eq(file_stat.mode % 512, tonumber("600", 8))

      local dir_stat = uv.fs_stat(vim.fs.dirname(auth_file))
      assert_truthy(dir_stat, "parent dir should exist")
      assert_eq(dir_stat.mode % 512, tonumber("700", 8))

      -- Even if permissions were loosened externally, next save restores 0600
      assert_truthy(uv.fs_chmod(auth_file, tonumber("644", 8)))
      assert_eq(auth.set("openai", "sk-rechmod"), true)
      local restat = uv.fs_stat(auth_file)
      assert_eq(restat.mode % 512, tonumber("600", 8))
    end)

    it("supports legacy string-valued provider entries in auth.json", function()
      write_raw(auth_file, '{"gemini": "gem-plain-key"}\n')
      local key, src = auth.get("gemini")
      assert_eq(key, "gem-plain-key")
      assert_eq(src, "auth_file")
    end)
  end)

  describe("missing and malformed JSON handling", function()
    it("returns empty table and nil key when auth.json is missing", function()
      assert_nil(uv.fs_stat(auth_file))
      assert_eq(auth.load(), {})
      local key, src = auth.get("openai")
      assert_nil(key)
      assert_nil(src)
    end)

    it("handles corrupt, empty, and non-object JSON files gracefully without throwing", function()
      local bad_payloads = {
        "",
        "   \n  ",
        "{not valid json",
        "[1, 2, 3]",
        '"just a string"',
        "null",
      }

      for _, payload in ipairs(bad_payloads) do
        write_raw(auth_file, payload)
        assert_eq(auth.load(), {})
        local key, src = auth.get("openai")
        assert_nil(key)
        assert_nil(src)
      end

      -- Saving over a corrupt file still succeeds cleanly
      write_raw(auth_file, "{corrupt")
      assert_eq(auth.set("openai", "sk-recovered"), true)
      local key, src = auth.get("openai")
      assert_eq(key, "sk-recovered")
      assert_eq(src, "auth_file")
    end)
  end)

  describe("OpenCode CLI auth.json fallback", function()
    it("detects common OpenCode CLI auth shapes for opencode_go only", function()
      local shapes = {
        { json = '{"opencode": {"key": "oc-cli-key-1"}}', expected = "oc-cli-key-1" },
        { json = '{"opencode": {"api_key": "oc-cli-key-2"}}', expected = "oc-cli-key-2" },
        { json = '{"opencode-go": {"key": "oc-cli-key-3"}}', expected = "oc-cli-key-3" },
        { json = '{"opencode_go": {"key": "oc-cli-key-4"}}', expected = "oc-cli-key-4" },
      }

      for _, case in ipairs(shapes) do
        write_raw(opencode_auth_file, case.json)
        local key, src = auth.get("opencode_go")
        assert_eq(key, case.expected)
        assert_eq(src, "opencode_cli")

        -- Non-opencode_go providers must NOT inherit OpenCode CLI keys
        local other_key, other_src = auth.get("openai")
        assert_nil(other_key)
        assert_nil(other_src)
      end
    end)

    it("gives loom auth.json precedence over OpenCode CLI fallback", function()
      write_raw(opencode_auth_file, '{"opencode": {"key": "oc-cli-fallback"}}')

      local k1, s1 = auth.get("opencode_go")
      assert_eq(k1, "oc-cli-fallback")
      assert_eq(s1, "opencode_cli")

      assert_eq(auth.set("opencode_go", "oc-loom-stored"), true)
      local k2, s2 = auth.get("opencode_go")
      assert_eq(k2, "oc-loom-stored")
      assert_eq(s2, "auth_file")

      -- Deleting loom's stored key falls back to OpenCode CLI again
      assert_eq(auth.delete("opencode_go"), true)
      local k3, s3 = auth.get("opencode_go")
      assert_eq(k3, "oc-cli-fallback")
      assert_eq(s3, "opencode_cli")
    end)

    it("handles malformed OpenCode CLI auth.json gracefully", function()
      write_raw(opencode_auth_file, "{broken json")
      local key, src = auth.get("opencode_go")
      assert_nil(key)
      assert_nil(src)
    end)
  end)

  describe("config.get_provider resolution precedence", function()
    it("resolves config (fn/string) > env > auth_file > opencode_cli and sets api_key_source", function()
      -- Level 0: none set
      local p0 = config.get_provider("opencode_go")
      assert_nil(p0.api_key)
      assert_nil(p0.api_key_source)

      -- Level 4: opencode_cli fallback
      write_raw(opencode_auth_file, '{"opencode": {"key": "secret-from-oc-cli"}}')
      local p4 = config.get_provider("opencode_go")
      assert_eq(p4.api_key, "secret-from-oc-cli")
      assert_eq(p4.api_key_source, "opencode_cli")

      -- Level 3: loom auth_file overrides opencode_cli
      assert_eq(auth.set("opencode_go", "secret-from-auth-file"), true)
      local p3 = config.get_provider("opencode_go")
      assert_eq(p3.api_key, "secret-from-auth-file")
      assert_eq(p3.api_key_source, "auth_file")

      -- Level 2: env overrides auth_file and opencode_cli
      vim.env.OPENCODE_API_KEY = "secret-from-env"
      local p2 = config.get_provider("opencode_go")
      assert_eq(p2.api_key, "secret-from-env")
      assert_eq(p2.api_key_source, "env")

      -- Level 1a: explicit string config overrides env
      config.setup({
        auth_file = auth_file,
        opencode_auth_file = opencode_auth_file,
        providers = {
          opencode_go = { api_key = "secret-from-config-string" },
        },
      })
      local p1s = config.get_provider("opencode_go")
      assert_eq(p1s.api_key, "secret-from-config-string")
      assert_eq(p1s.api_key_source, "config")

      -- Level 1b: explicit function config overrides env
      config.setup({
        auth_file = auth_file,
        opencode_auth_file = opencode_auth_file,
        providers = {
          opencode_go = {
            api_key = function()
              return "secret-from-config-fn"
            end,
          },
        },
      })
      local p1f = config.get_provider("opencode_go")
      assert_eq(p1f.api_key, "secret-from-config-fn")
      assert_eq(p1f.api_key_source, "config")

      -- Failing config function falls back to env, then auth_file when env is unset
      config.setup({
        auth_file = auth_file,
        opencode_auth_file = opencode_auth_file,
        providers = {
          opencode_go = {
            api_key = function()
              error("keychain locked")
            end,
          },
        },
      })
      local p_fb_env = config.get_provider("opencode_go")
      assert_eq(p_fb_env.api_key, "secret-from-env")
      assert_eq(p_fb_env.api_key_source, "env")

      vim.env.OPENCODE_API_KEY = nil
      local p_fb_file = config.get_provider("opencode_go")
      assert_eq(p_fb_file.api_key, "secret-from-auth-file")
      assert_eq(p_fb_file.api_key_source, "auth_file")
    end)
  end)

  describe("prompt_set, :LoomAuth commands, and secret redaction", function()
    local orig_notify
    local orig_select
    local notices

    before_each(function()
      orig_notify = vim.notify
      orig_select = vim.ui.select
      notices = {}
      vim.notify = function(msg, level)
        notices[#notices + 1] = { msg = tostring(msg), level = level }
      end
      loom.setup({
        auth_file = auth_file,
        opencode_auth_file = opencode_auth_file,
      })
    end)

    after_each(function()
      vim.notify = orig_notify
      vim.ui.select = orig_select
    end)

    local function assert_no_secret_leaked(secret)
      for _, n in ipairs(notices) do
        assert_falsy(
          n.msg:find(secret, 1, true),
          "notification must never leak raw API key: " .. n.msg
        )
      end
    end

    it("prompt_set saves key with injected input_fn and never leaks secret in notices", function()
      local secret = "sk-super-secret-prompt-value-999"
      local seen_prompt = nil

      local ok, err = auth.prompt_set("openai", {
        input_fn = function(prompt)
          seen_prompt = prompt
          return "  " .. secret .. "  "
        end,
      })

      assert_eq(ok, true)
      assert_nil(err)
      assert_match(seen_prompt, "openai")

      local key, src = auth.get("openai")
      assert_eq(key, secret)
      assert_eq(src, "auth_file")

      assert_truthy(#notices >= 1)
      assert_match(notices[#notices].msg, "saved API key for openai")
      assert_no_secret_leaked(secret)
    end)

    it("prompt_set without provider uses vim.ui.select with active provider first", function()
      local secret = "oc-picker-secret-xyz"
      local captured_items = nil
      local captured_formatted = {}

      vim.ui.select = function(items, sel_opts, on_choice)
        captured_items = items
        for _, item in ipairs(items) do
          captured_formatted[#captured_formatted + 1] = sel_opts.format_item(item)
        end
        on_choice(items[1])
      end

      local ok, err = auth.prompt_set(nil, {
        input_fn = function()
          return secret
        end,
      })

      assert_eq(ok, true)
      assert_nil(err)
      assert_eq(captured_items[1], "opencode_go")
      assert_match(captured_formatted[1], "opencode_go %[active%]")
      assert_eq(auth.get("opencode_go"), secret)
      assert_no_secret_leaked(secret)
    end)

    it("prompt_set cancels cleanly on empty input without saving", function()
      local ok, err = auth.prompt_set("anthropic", {
        input_fn = function()
          return "   "
        end,
      })
      assert_eq(ok, false)
      assert_eq(err, "cancelled")
      assert_nil(auth.get("anthropic"))
      assert_match(notices[#notices].msg, "cancelled")
    end)

    it("supports :LoomAuth status, logout, and clear commands without exposing secrets", function()
      local oc_secret = "oc-topsecret-never-print-111"
      local oa_secret = "sk-topsecret-never-print-222"

      assert_eq(auth.set("opencode_go", oc_secret), true)
      assert_eq(auth.set("openai", oa_secret), true)

      local cmds = vim.api.nvim_get_commands({})
      assert_truthy(cmds.LoomAuth, ":LoomAuth command should be registered")

      -- :LoomAuth status
      notices = {}
      vim.cmd("LoomAuth status")
      assert_eq(#notices, 1)
      assert_match(notices[1].msg, "opencode_go")
      assert_match(notices[1].msg, "configured %(auth_file%)")
      assert_match(notices[1].msg, "openai")
      assert_match(notices[1].msg, "anthropic:%s+not set")
      assert_no_secret_leaked(oc_secret)
      assert_no_secret_leaked(oa_secret)

      -- loom.status() and loom.show_status() also show source without leaking secrets
      local statusline = loom.status()
      assert_match(statusline, "key:configured")
      assert_falsy(statusline:find(oc_secret, 1, true))

      notices = {}
      local detail = loom.show_status()
      assert_match(detail, "configured %(auth_file%)")
      assert_falsy(detail:find(oc_secret, 1, true))
      assert_no_secret_leaked(oc_secret)

      -- :LoomAuth logout openai removes only openai
      notices = {}
      vim.cmd("LoomAuth logout openai")
      assert_nil(auth.get("openai"))
      assert_eq(auth.get("opencode_go"), oc_secret)
      assert_match(notices[#notices].msg, "removed stored API key for openai")
      assert_no_secret_leaked(oa_secret)
      assert_no_secret_leaked(oc_secret)

      -- :LoomAuth logout (no arg) defaults to active provider (opencode_go)
      assert_eq(auth.set("openai", oa_secret), true)
      notices = {}
      vim.cmd("LoomAuth logout")
      assert_nil(auth.get("opencode_go"))
      assert_eq(auth.get("openai"), oa_secret)
      assert_match(notices[#notices].msg, "removed stored API key for opencode_go")

      -- :LoomAuth clear all wipes every stored key
      assert_eq(auth.set("opencode_go", oc_secret), true)
      notices = {}
      vim.cmd("LoomAuth clear all")
      assert_nil(auth.get("opencode_go"))
      assert_nil(auth.get("openai"))
      assert_match(notices[#notices].msg, "cleared all stored API keys")
      assert_no_secret_leaked(oc_secret)
      assert_no_secret_leaked(oa_secret)
    end)

    it("provides command completion for :LoomAuth subcommands and providers", function()
      local first_arg = vim.fn.getcompletion("LoomAuth ", "cmdline")
      assert_truthy(vim.tbl_contains(first_arg, "status"))
      assert_truthy(vim.tbl_contains(first_arg, "logout"))
      assert_truthy(vim.tbl_contains(first_arg, "clear"))
      assert_truthy(vim.tbl_contains(first_arg, "opencode_go"))
      assert_truthy(vim.tbl_contains(first_arg, "openai"))

      local clear_arg = vim.fn.getcompletion("LoomAuth clear ", "cmdline")
      assert_truthy(vim.tbl_contains(clear_arg, "all"))
      assert_truthy(vim.tbl_contains(clear_arg, "opencode_go"))

      local logout_arg = vim.fn.getcompletion("LoomAuth logout op", "cmdline")
      assert_truthy(vim.tbl_contains(logout_arg, "openai"))
      assert_truthy(vim.tbl_contains(logout_arg, "opencode_go"))
      assert_falsy(vim.tbl_contains(logout_arg, "anthropic"))
    end)
  end)
end)
