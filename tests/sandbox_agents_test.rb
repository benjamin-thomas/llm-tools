#!/usr/bin/env ruby
# Run: ruby tests/sandbox_agents_test.rb

require "minitest/autorun"
require "json"
require "tmpdir"
require_relative "../sandbox-lib"

# build_base_args revokes the host's xhost rule first; a test has no business
# touching the host display.
def SandboxX11.close_host_display!; end

# Under a fake HOME, `go env` leaves a telemetry process writing to
# ~/.config/go after it exits, racing the cleanup of the temp home.
module SandboxLib
  def self.detect_go_paths = nil
end

# An agent's own state dir must come through rw, or it dies with EROFS.
class SandboxAgentsTest < Minitest::Test
  def with_home(home)
    old = ENV["HOME"]
    ENV["HOME"] = home
    yield
  ensure
    ENV["HOME"] = old
  end

  # The host compiles with this GHC, cabal config and store: a project asking
  # for them rw is refused, with what to declare instead.
  def test_haskell_toolchain_declared_rw_is_refused
    Dir.mktmpdir("agents-home-") do |home|
      FileUtils.touch(File.join(home, ".gitconfig")) # required by a launch
      %w[.ghcup .config/cabal .local/state/cabal].each { |dir| FileUtils.mkdir_p(File.join(home, dir)) }
      Dir.mktmpdir("agents-project-") do |project|
        File.write(File.join(project, ".sandbox-mounts"),
                   "rw:~/.ghcup\nrw:~/.config/cabal\nrw:~/.local/state/cabal\n")
        with_home(home) do
          args = SandboxLib.build_base_args(project, git_rw: false)
          violations = SandboxLib.invariant_violations(args, home: home, uid: Process.uid)
          assert(violations.any? { |v| v.include?("ro:~/.ghcup") })
          assert(violations.any? { |v| v.include?("ro:~/.config/cabal") })
          assert(violations.any? { |v| v.include?("copy:~/.local/state/cabal") })
        end
      end
    end
  end

  # The store writable is the sandboxes' own copy of it: see "Copies".
  def test_haskell_toolchain_declared_ro_passes_with_a_copied_store
    Dir.mktmpdir("agents-home-") do |home|
      FileUtils.touch(File.join(home, ".gitconfig")) # required by a launch
      %w[.ghcup .config/cabal .local/state/cabal].each { |dir| FileUtils.mkdir_p(File.join(home, dir)) }
      Dir.mktmpdir("agents-project-") do |project|
        File.write(File.join(project, ".sandbox-mounts"),
                   "ro:~/.ghcup\nro:~/.config/cabal\ncopy:~/.local/state/cabal\n")
        with_home(home) do
          args = nil
          capture_io { args = SandboxLib.build_base_args(project, git_rw: false) }
          SandboxLib::HELD_COPY_LOCKS.each(&:close).clear
          violations = SandboxLib.invariant_violations(args, home: home, uid: Process.uid)
          refute(violations.any? { |v| v.include?("ghcup") || v.include?("cabal") })
        end
      end
    end
  end

  def test_vibe_home_is_writable
    Dir.mktmpdir("agents-home-") do |home|
      FileUtils.touch(File.join(home, ".gitconfig")) # required by a launch
      vibe_dir = File.join(home, ".vibe")
      Dir.mkdir(vibe_dir)
      Dir.mktmpdir("agents-project-") do |project|
        with_home(home) do
          args = SandboxLib.build_base_args(project, git_rw: false)
          assert_equal "--bind", SandboxLib.effective_bind(args, vibe_dir)
        end
      end
    end
  end

  # agent-lib's opencode-free harness runs on this config home; like the
  # default one, it loads plugins, so it is never writable from inside.
  def test_opencode_free_config_home_is_read_only
    Dir.mktmpdir("agents-home-") do |home|
      FileUtils.touch(File.join(home, ".gitconfig")) # required by a launch
      free = File.join(home, ".config-free")
      FileUtils.mkdir_p(File.join(free, "opencode"))
      Dir.mktmpdir("agents-project-") do |project|
        with_home(home) do
          args = SandboxLib.build_base_args(project, git_rw: false)
          assert_equal "--ro-bind", SandboxLib.effective_bind(args, free)
        end
      end
    end
  end

  def test_opencode_cache_is_private_even_before_the_host_creates_it
    Dir.mktmpdir("agents-home-") do |home|
      FileUtils.touch(File.join(home, ".gitconfig")) # required by a launch
      Dir.mkdir(File.join(home, ".cache"))
      Dir.mktmpdir("agents-project-") do |project|
        with_home(home) do
          args = SandboxLib.build_base_args(project, git_rw: false)
          assert_equal "--tmpfs", SandboxLib.effective_mount(args, File.join(home, ".cache", "opencode"))
        end
      end
    end
  end

  # Stands in for the host's opencode: exports two credentials, imports into
  # its XDG data dir what it reads.
  FAKE_OPENCODE = <<~SH
    #!/bin/sh
    case "$1 $2" in
      "auth export") [ -n "$FAIL" ] && exit 1
                     echo '[{"integrationID":"mistral","value":{}},{"integrationID":"mcp_1","value":{}}]' ;;
      "auth import") mkdir -p "$XDG_DATA_HOME/opencode" && cat > "$XDG_DATA_HOME/opencode/imported" ;;
    esac
  SH

  def with_fake_opencode
    Dir.mktmpdir("agents-opencode-") do |dir|
      opencode = File.join(dir, "opencode")
      File.write(opencode, FAKE_OPENCODE)
      FileUtils.chmod(0o755, opencode)
      Dir.mktmpdir("agents-session-") { |session| yield opencode, session }
    end
  end

  # Its MCP logins stay on the host: none is reachable from a sandbox.
  def test_opencode_data_is_seeded_with_the_host_provider_credentials
    with_fake_opencode do |opencode, session|
      data = SandboxLib.seed_opencode_data(session, opencode: opencode)
      imported = JSON.parse(File.read(File.join(data, "imported")))
      assert_equal %w[mistral], imported.map { |credential| credential["integrationID"] }
      assert data.start_with?(File.join(session, ""))
    end
  end

  def test_opencode_data_is_not_seeded_when_the_export_fails
    with_fake_opencode do |opencode, session|
      ENV["FAIL"] = "1"
      assert_nil SandboxLib.seed_opencode_data(session, opencode: opencode)
    ensure
      ENV.delete("FAIL")
    end
  end

  def test_opencode_data_is_not_seeded_without_opencode
    Dir.mktmpdir("agents-session-") do |session|
      assert_nil SandboxLib.seed_opencode_data(session, opencode: File.join(session, "missing"))
    end
  end

  # --- what the host runs from the agents' dirs ---------------------------

  def agent_home(home)
    FileUtils.touch(File.join(home, ".gitconfig"))
    %w[.claude/hooks .claude/skills .claude/plugins/cache .claude/projects .codex/skills .codex/sessions
       .local/share/claude/versions .local/state/claude/locks .agents/skills .pi/agent/bin .pi/agent/extensions
       .pi/agent/sessions .grok/bin .grok/sessions].each { |dir| FileUtils.mkdir_p(File.join(home, dir)) }
    File.write(File.join(home, ".claude/settings.json"), %({"theme":"dark"}))
    File.write(File.join(home, ".claude.json"), %({"projects":{}}))
    File.write(File.join(home, ".codex/config.toml"), "model = \"x\"\n")
    File.write(File.join(home, ".codex/hooks.json"), "{}")
    File.write(File.join(home, ".local/share/claude/versions/1.0"), "binary")
  end

  def launch(home, project, private_dir: nil)
    args = nil
    with_home(home) { capture_io { args = SandboxLib.build_base_args(project, git_rw: false, private_dir: private_dir) } }
    args
  end

  # Binaries, hooks, skills, plugins: the host runs them the next time the
  # agent starts there. State (sessions, projects) stays writable.
  def test_agent_code_is_read_only_and_state_writable
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        %w[.claude/hooks .claude/skills .claude/plugins/cache .codex/skills .codex/hooks.json
           .local/share/claude/versions/1.0 .agents/skills .pi/agent/bin .pi/agent/extensions .grok/bin].each do |path|
          assert_equal "--ro-bind", SandboxLib.effective_bind(args, File.join(home, path)), path
        end
        %w[.claude/projects .codex/sessions .pi/agent/sessions .grok/sessions .local/state/claude/locks].each do |path|
          assert_equal "--bind", SandboxLib.effective_bind(args, File.join(home, path)), path
        end
        # (A fake home lacks what hides some daemons: only the agents' rules here.)
        refute_match(/the host runs the agent/, SandboxLib.invariant_violations(args, home: home, uid: Process.uid).join("\n"))
      end
    end
  end

  # Config the agent rewrites as it runs, but which names commands the host
  # runs (hooks, MCP servers, the status line): each sandbox gets its own copy,
  # taken at launch, never read back.
  def test_agent_config_is_a_private_copy
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        Dir.mktmpdir("agents-private-") do |private_dir|
          args = launch(home, project, private_dir: private_dir)
          %w[.claude/settings.json .claude.json .codex/config.toml].each do |path|
            dest = File.join(home, path)
            bind = args.each_cons(3).select { |flag, _, d| flag == "--bind" && d == dest }.last
            refute_nil bind, path
            assert bind[1].start_with?(File.join(private_dir, "")), path
            File.write(bind[1], "changed inside")
            refute_equal "changed inside", File.read(dest), path
          end
        end
      end
    end
  end

  # The project the user started the sandbox on is trusted in the copy: the
  # host never learns of a trust given inside, so it would be asked every time.
  def test_the_claude_copy_trusts_the_project
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        Dir.mktmpdir("agents-private-") do |private_dir|
          args = launch(home, project, private_dir: private_dir)
          src = args.each_cons(3).select { |flag, _, d| flag == "--bind" && d == File.join(home, ".claude.json") }.last[1]
          assert JSON.parse(File.read(src)).dig("projects", project, "hasTrustDialogAccepted")
        end
      end
    end
  end

  # Without a place for copies, the config is read-only rather than shared.
  def test_without_a_private_dir_agent_config_is_read_only
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        assert_equal "--ro-bind", SandboxLib.effective_bind(args, File.join(home, ".claude/settings.json"))
        assert_equal "--ro-bind", SandboxLib.effective_bind(args, File.join(home, ".codex/config.toml"))
      end
    end
  end

  def test_writable_agent_code_is_a_violation
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project) + SandboxLib.rw(File.join(home, ".claude/hooks"))
        assert_match(%r{\.claude/hooks is writable}, SandboxLib.invariant_violations(args, home: home, uid: Process.uid).join("\n"))
      end
    end
  end

  # bwrap cannot bind over a symlink, and a symlink in a writable dir can be
  # replaced: the launch says so instead of failing.
  def test_a_symlinked_agent_entry_is_reported
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      File.write(File.join(home, "statusline.rb"), "")
      File.symlink(File.join(home, "statusline.rb"), File.join(home, ".claude/statusline.rb"))
      Dir.mktmpdir("agents-project-") do |project|
        err = nil
        with_home(home) { _, err = capture_io { SandboxLib.build_base_args(project, git_rw: false) } }
        assert_match(%r{\.claude/statusline\.rb is a symlink}, err)
      end
    end
  end
end
