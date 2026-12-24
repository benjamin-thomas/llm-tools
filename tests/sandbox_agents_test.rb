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

  def launch(home, project)
    args = nil
    with_home(home) { capture_io { args = SandboxLib.build_base_args(project, git_rw: false) } }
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
        assert_equal File.join(home_of(home, project), ".claude"), bind_source(args, File.join(home, ".claude"))
        # (A fake home lacks what hides some daemons: only the agents' rules here.)
        refute_match(/the host runs the agent/, SandboxLib.invariant_violations(args, home: home, uid: Process.uid).join("\n"))
      end
    end
  end

  def store_of(home, project) = with_home(home) { SandboxLib.agent_store(home, project) }
  def home_of(home, project) = File.join(store_of(home, project), "home")
  def seed_of(home, project) = File.join(store_of(home, project), "seed")

  def bind_source(args, dest)
    args.each_cons(3).select { |flag, _, d| SandboxLib::BIND_FLAGS.include?(flag) && d == dest }.last&.[](1)
  end

  def vibe_home(args, home) = bind_source(args, File.join(home, ".vibe"))

  # Each repository gets its own agent homes: what other projects' sessions
  # wrote on the host (history, transcripts) is not there.
  def test_agent_homes_are_private_to_the_repository
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      File.write(File.join(home, ".claude/projects/other-project.jsonl"), "secret")
      File.write(File.join(home, ".claude/history.jsonl"), "secret")
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        %w[.claude .codex .pi .grok].each do |dir|
          assert_equal File.join(home_of(home, project), dir), bind_source(args, File.join(home, dir)), dir
        end
        refute File.exist?(File.join(home_of(home, project), ".claude/projects/other-project.jsonl"))
        refute File.exist?(File.join(home_of(home, project), ".claude/history.jsonl"))
      end
    end
  end

  def test_two_repositories_never_share_a_home
    Dir.mktmpdir("agents-home-") do |home|
      Dir.mktmpdir("agents-a-") do |a|
        Dir.mktmpdir("agents-b-") do |b|
          refute_equal store_of(home, a), store_of(home, b)
        end
      end
    end
  end

  # A .git file written inside cannot borrow another repository's homes: git
  # must confirm the worktree (its gitdir points back).
  def test_a_planted_git_file_keeps_the_project_s_own_key
    Dir.mktmpdir("agents-other-") do |other|
      system("git", "init", "-q", other, exception: true)
      Dir.mktmpdir("agents-project-") do |project|
        File.write(File.join(project, ".git"), "gitdir: #{other}/.git\n")
        assert_equal project, SandboxLib.agent_key(project)
      end
    end
  end

  def test_a_real_worktree_shares_its_main_checkout_s_key
    Dir.mktmpdir("agents-repo-") do |tmp|
      main = File.join(tmp, "main")
      system("git", "init", "-q", main, exception: true)
      system("git", "-C", main, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x", exception: true)
      tree = File.join(tmp, "tree")
      system("git", "-C", main, "worktree", "add", "-q", tree, exception: true)
      assert_equal File.realpath(main), File.realpath(SandboxLib.agent_key(tree))
    end
  end

  # No sandbox sees the homes of the others: an empty read-only tmpfs over them.
  def test_the_homes_store_is_hidden
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        assert_equal "--tmpfs", SandboxLib.effective_mount(args, SandboxLib.agent_homes_root(home))
        assert_empty SandboxLib.invariant_violations(args, home: home, uid: Process.uid).grep(/agent homes|every repository/)
      end
    end
  end

  def test_exposing_the_store_or_two_repositories_is_a_violation
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        found = SandboxLib.invariant_violations(args + SandboxLib.ro(File.join(home, ".local/share")), home: home, uid: Process.uid)
        assert(found.any? { |v| v.include?("every repository's sessions") })
        other = File.join(SandboxLib.agent_homes_root(home), "other-1234")
        FileUtils.mkdir_p(other)
        found = SandboxLib.invariant_violations(args + SandboxLib.ro(other, "/tmp/x"), home: home, uid: Process.uid)
        assert(found.any? { |v| v.include?("agent homes of 2 repositories") })
      end
    end
  end

  # Config comes from the host at every launch, each entry bound over the
  # home; a change made inside stays inside, and the next launch takes the
  # host's again.
  def test_config_is_seeded_from_the_host_and_never_read_back
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        seeded = bind_source(args, File.join(home, ".claude/settings.json"))
        assert seeded.start_with?(File.join(seed_of(home, project), ""))
        assert_equal %({"theme":"dark"}), File.read(seeded)
        assert_equal "model = \"x\"\n", File.read(bind_source(args, File.join(home, ".codex/config.toml")))
        File.write(seeded, "changed inside")
        assert_equal %({"theme":"dark"}), File.read(File.join(home, ".claude/settings.json"))
        again = launch(home, project)
        assert_equal %({"theme":"dark"}), File.read(bind_source(again, File.join(home, ".claude/settings.json")))
      end
    end
  end

  # pi's auth.json: its API keys, never an OAuth login, whose refresh token
  # the host would lose.
  def test_only_api_keys_are_copied
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      FileUtils.mkdir_p(File.join(home, ".pi/agent"))
      File.write(File.join(home, ".pi/agent/auth.json"),
                 JSON.generate("go" => { "type" => "api_key", "key" => "k" }, "x" => { "type" => "oauth", "refresh" => "r" }))
      FileUtils.mkdir_p(File.join(home, ".codex"))
      File.write(File.join(home, ".codex/auth.json"), %({"auth_mode":"chatgpt"}))
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        auth = JSON.parse(File.read(bind_source(args, File.join(home, ".pi/agent/auth.json"))))
        assert_equal ["go"], auth.keys
        assert_nil bind_source(args, File.join(home, ".codex/auth.json"))
        assert_empty Dir.glob(File.join(seed_of(home, project), "*/.codex/auth.json"))
      end
    end
  end

  # vibe's config.toml takes its Mistral tokens from the host's socket
  # (sandbox-vibe.rb): the helper writes it from the host's.
  def test_vibe_s_config_asks_the_host_for_its_tokens
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      FileUtils.mkdir_p(File.join(home, ".vibe"))
      File.write(File.join(home, ".vibe/config.toml"), "active_model = \"x\"\n")
      python = File.join(home, "python3")
      File.write(python, "#!/bin/sh\nshift 2\ncat; printf 'socket = %s\\n' \"$2\"\n")
      File.chmod(0o755, python)
      Dir.mktmpdir("agents-project-") do |project|
        args = nil
        with_home(home) do
          capture_io do
            args = SandboxLib.build_base_args(project, git_rw: false, vibe: { python: python, socket: "/run/v.sock" })
          end
        end
        config = File.read(File.join(vibe_home(args, home), "config.toml"))
        assert_match(/\Aactive_model = "x"\nsocket = .*v\.sock/, config)
        assert_equal 0, args.each_cons(3).count { |_, _, dest| dest == File.join(home, ".vibe/config.toml") }
        assert_equal "active_model = \"x\"\n", File.read(File.join(home, ".vibe/config.toml"))
      end
    end
  end

  # vibe trusts the project it opens, never asking (a worker's new worktree
  # included), and nothing else: not what the host trusts.
  def test_vibe_trusts_this_project_only
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      FileUtils.mkdir_p(File.join(home, ".vibe"))
      host = File.join(home, ".vibe/trusted_folders.toml")
      File.write(host, "trusted = [\"/secret\"]\nuntrusted = []\n")
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        copy = File.join(vibe_home(args, home), "trusted_folders.toml")
        assert copy.start_with?(File.join(seed_of(home, project), ""))
        assert_equal "trusted = [#{JSON.generate(File.realpath(project))}]\nuntrusted = []\n", File.read(copy)
        assert_equal "trusted = [\"/secret\"]\nuntrusted = []\n", File.read(host)
      end
    end
  end

  def agy_home(home)
    agent_home(home)
    %w[.gemini/antigravity-cli/conversations .gemini/config/plugins .config/antigravity].each do |dir|
      FileUtils.mkdir_p(File.join(home, dir))
    end
    File.write(File.join(home, ".gemini/antigravity-cli/conversations/other.db"), "secret")
    File.write(File.join(home, ".gemini/config/mcp_config.json"), "{}")
    File.write(File.join(home, ".gemini/antigravity-cli/settings.json"),
               JSON.generate("model" => "m", "trustedWorkspaces" => ["/secret"]))
  end

  # Its conversations are the repository's, never the host's.
  def test_agy_s_home_is_the_repository_s_and_its_host_code_read_only
    Dir.mktmpdir("agents-home-") do |home|
      agy_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        %w[.gemini .config/antigravity].each do |dir|
          assert_equal File.join(home_of(home, project), dir), bind_source(args, File.join(home, dir)), dir
        end
        refute File.exist?(File.join(home_of(home, project), ".gemini/antigravity-cli/conversations/other.db"))
        %w[.gemini/config/plugins .gemini/config/mcp_config.json].each do |path|
          assert_equal "--ro-bind", SandboxLib.effective_bind(args, File.join(home, path)), path
        end
        assert_empty SandboxLib.invariant_violations(args, home: home, uid: Process.uid).grep(/gemini|antigravity/)
      end
    end
  end

  # As vibe: this project trusted, the host's other folders not even named.
  def test_agy_trusts_this_project_only
    Dir.mktmpdir("agents-home-") do |home|
      agy_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        copy = bind_source(launch(home, project), File.join(home, ".gemini/antigravity-cli/settings.json"))
        assert copy.start_with?(File.join(seed_of(home, project), ""))
        assert_equal({ "model" => "m", "trustedWorkspaces" => [File.realpath(project)] }, JSON.parse(File.read(copy)))
        host = JSON.parse(File.read(File.join(home, ".gemini/antigravity-cli/settings.json")))
        assert_equal ["/secret"], host["trustedWorkspaces"]
      end
    end
  end

  # The first-run screens, passed on the host, are not shown again inside:
  # they end by saving settings.json, which a file bound alone refuses.
  def test_agy_does_not_ask_the_first_run_questions_again
    Dir.mktmpdir("agents-home-") do |home|
      agy_home(home)
      entry = ".gemini/antigravity-cli/cache/onboarding.json"
      FileUtils.mkdir_p(File.dirname(File.join(home, entry)))
      File.write(File.join(home, entry), %({"onboardingComplete":true}))
      Dir.mktmpdir("agents-project-") do |project|
        copy = bind_source(launch(home, project), File.join(home, entry))
        assert copy.start_with?(File.join(seed_of(home, project), ""))
        assert_equal %({"onboardingComplete":true}), File.read(copy)
      end
    end
  end

  # The sandboxes' own sign-in: a copy, for the launches that may start agy.
  def test_agy_signs_in_with_the_sandboxes_own_sign_in
    Dir.mktmpdir("agents-home-") do |home|
      agy_home(home)
      sign_in = JSON.generate("token" => { "refresh_token" => "r" })
      FileUtils.mkdir_p(File.join(home, ".sandbox-agent"))
      token, session = [SandboxAgy::TOKEN, SandboxAgy::SESSION].map { |entry| File.join(home, entry) }
      Dir.mktmpdir("agents-project-") do |project|
        assert_nil bind_source(launch(home, project), token), "no sign-in made yet"
        File.write(SandboxAgy.token_file(home), sign_in)
        args = launch(home, project)
        copy = bind_source(args, token)
        assert copy.start_with?(File.join(seed_of(home, project), ""))
        assert_equal sign_in, File.read(copy)
        assert_equal 0o600, File.stat(copy).mode & 0o777
        assert_equal "", File.read(bind_source(args, session))
        refute File.exist?(File.join(home_of(home, project), SandboxAgy::TOKEN))
        assert_empty SandboxLib.invariant_violations(args, home: home, uid: Process.uid).grep(/gemini|antigravity|agy/)
        other = nil
        with_home(home) { capture_io { other = SandboxLib.build_base_args(project, git_rw: false, agy_login: false) } }
        [token, session].each { |path| assert_nil bind_source(other, path) }
      end
    end
  end

  def test_no_agy_no_agy_home
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        assert_nil bind_source(args, File.join(home, ".gemini"))
        assert_nil bind_source(args, File.join(home, ".gemini/antigravity-cli/settings.json"))
      end
    end
  end

  # No ~/.vibe on the host: no vibe home either.
  def test_no_vibe_no_vibe_home
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        assert_nil vibe_home(args, home)
        assert_nil bind_source(args, File.join(home, ".vibe/logs/session"))
      end
    end
  end

  # vibe saves what it changes (a model picked inside) by renaming a new file
  # over its config, which a file bound on its own refuses: its home is the
  # launch's own folder, writable, that no other launch sees, the host never
  # reads, and that goes at the launch's end.
  def test_vibe_s_home_is_the_launch_s_own
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      FileUtils.mkdir_p(File.join(home, ".vibe"))
      File.write(File.join(home, ".vibe/config.toml"), "active_model = \"x\"\n")
      Dir.mktmpdir("agents-project-") do |project|
        first = launch(home, project)
        second = launch(home, project)
        a = vibe_home(first, home)
        b = vibe_home(second, home)
        refute_equal a, b
        [a, b].each { |own| assert own.start_with?(File.join(seed_of(home, project), "")), own }
        assert_equal "--bind", SandboxLib.effective_bind(first, File.join(home, ".vibe/config.toml"))
        assert_equal 0o700, File.stat(a).mode & 0o777

        File.write(File.join(a, "config.toml.new"), "active_model = \"y\"\n")
        File.rename(File.join(a, "config.toml.new"), File.join(a, "config.toml"))
        assert_equal "active_model = \"x\"\n", File.read(File.join(b, "config.toml"))
        assert_equal "active_model = \"x\"\n", File.read(File.join(home, ".vibe/config.toml"))
        assert_equal "active_model = \"x\"\n", File.read(File.join(vibe_home(launch(home, project), home), "config.toml"))
        refute File.exist?(File.join(home_of(home, project), ".vibe/config.toml"))

        SandboxLib.remove_seed!(File.dirname(a))
        refute File.exist?(a)
      end
    end
  end

  # Its sessions are the repository's: --resume works, and an orchestrator
  # reads its workers'. Nothing else of the repository's home comes in.
  def test_vibe_s_sessions_are_the_repository_s
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      FileUtils.mkdir_p(File.join(home, ".vibe/skills"))
      Dir.mktmpdir("agents-project-") do |project|
        first = launch(home, project)
        sessions = File.join(home_of(home, project), ".vibe/logs/session")
        assert_equal sessions, bind_source(first, File.join(home, ".vibe/logs/session"))
        File.write(File.join(sessions, "s.json"), "kept")
        second = launch(home, project)
        assert_equal sessions, bind_source(second, File.join(home, ".vibe/logs/session"))
        assert_equal "kept", File.read(File.join(sessions, "s.json"))
        assert_equal "--bind", SandboxLib.effective_bind(second, File.join(home, ".vibe/logs/session/s.json"))
        assert_equal "--ro-bind", SandboxLib.effective_bind(second, File.join(home, ".vibe/skills"))
        assert_empty(second.each_cons(2).select { |flag, src| SandboxLib::BIND_FLAGS.include?(flag) && src == File.join(home_of(home, project), ".vibe") })
        assert_empty SandboxLib.invariant_violations(second, home: home, uid: Process.uid).grep(/agent homes|every repository|\.vibe/)
      end
    end
  end

  # The sessions folder is bound from the repository's home, which a sandbox
  # wrote before: a link left on the way is removed, never followed.
  def test_a_link_planted_on_the_way_to_vibe_s_sessions_is_never_followed
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      FileUtils.mkdir_p(File.join(home, ".vibe"))
      Dir.mktmpdir("agents-victim-") do |victim|
        File.write(File.join(victim, "bashrc"), "mine")
        Dir.mktmpdir("agents-project-") do |project|
          logs = File.join(home_of(home, project), ".vibe/logs")
          FileUtils.mkdir_p(File.dirname(logs))
          File.symlink(victim, logs)
          args = launch(home, project)
          refute File.symlink?(logs)
          assert_equal File.join(logs, "session"), bind_source(args, File.join(home, ".vibe/logs/session"))
          refute(args.any? { |arg| arg.start_with?(victim) })
          assert_equal ["bashrc"], Dir.children(victim)
        end
      end
    end
  end

  # Without a sign-in on the host, the host's config as it is, and why.
  def test_vibe_without_a_sign_in_keeps_the_host_s_config
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      FileUtils.mkdir_p(File.join(home, ".vibe"))
      File.write(File.join(home, ".vibe/config.toml"), "active_model = \"x\"\n")
      python = File.join(home, "python3")
      File.write(python, "#!/bin/sh\necho 'no Vibe credential on the host (missing)' >&2; exit 1\n")
      File.chmod(0o755, python)
      Dir.mktmpdir("agents-project-") do |project|
        args = nil
        _, err = with_home(home) do
          capture_io do
            args = SandboxLib.build_base_args(project, git_rw: false, vibe: { python: python, socket: "/run/v.sock" })
          end
        end
        assert_match(/vibe has no Mistral credential in this sandbox: no Vibe credential on the host/, err)
        assert_equal "active_model = \"x\"\n", File.read(File.join(vibe_home(args, home), "config.toml"))
      end
    end
  end

  # Sessions written inside survive the next launch: --resume works.
  def test_state_written_inside_survives_a_relaunch
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        launch(home, project)
        transcript = File.join(home_of(home, project), ".claude/projects/x/session.jsonl")
        FileUtils.mkdir_p(File.dirname(transcript))
        File.write(transcript, "kept")
        launch(home, project)
        assert_equal "kept", File.read(transcript)
      end
    end
  end

  # ~/.claude.json lists every project the host's Claude opened: the copy
  # keeps its own list, with the project trusted, and the host's settings.
  def test_claude_json_keeps_its_own_projects_and_trusts_this_one
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      File.write(File.join(home, ".claude.json"),
                 %({"theme":"dark","projects":{"/secret":{}},"githubRepoPaths":{"x/y":["/secret"]}}))
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        copy = bind_source(args, File.join(home, ".claude.json"))
        assert copy.start_with?(File.join(seed_of(home, project), ""))
        config = JSON.parse(File.read(copy))
        assert_equal "dark", config["theme"]
        assert_equal [project], config["projects"].keys
        assert config.dig("projects", project, "hasTrustDialogAccepted")
        refute config.key?("githubRepoPaths")
      end
    end
  end

  # This repository's own entry comes along: its MCP servers, its allowed tools.
  def test_claude_json_keeps_this_repository_s_entry
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        File.write(File.join(home, ".claude.json"),
                   JSON.generate("projects" => { project => { "mcpServers" => { "playwright" => {} } },
                                                 "#{project}/sub" => { "allowedTools" => ["x"] },
                                                 "#{project}-other" => {} }))
        args = launch(home, project)
        config = JSON.parse(File.read(bind_source(args, File.join(home, ".claude.json"))))
        assert_equal [project, "#{project}/sub"].sort, config["projects"].keys.sort
        assert config.dig("projects", project, "mcpServers", "playwright")
      end
    end
  end

  # No credentials of the host's Claude come in (its refresh token rotates):
  # a long-lived token does, for every sandbox that does not start another
  # harness.
  def test_claude_logs_in_with_the_long_lived_token_only
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      File.write(File.join(home, ".claude/.credentials.json"), %({"claudeAiOauth":{"refreshToken":"r"}}))
      FileUtils.mkdir_p(File.join(home, ".sandbox-agent"))
      File.write(File.join(home, ".sandbox-agent/claude-oauth-token"), "tok\n")
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        refute File.exist?(File.join(home_of(home, project), ".claude/.credentials.json"))
        assert_includes args.each_cons(3).to_a, ["--setenv", "CLAUDE_CODE_OAUTH_TOKEN", "tok"]
        other = nil
        with_home(home) { capture_io { other = SandboxLib.build_base_args(project, git_rw: false, claude_login: false) } }
        refute(other.each_cons(2).any? { |flag, name| flag == "--setenv" && name == "CLAUDE_CODE_OAUTH_TOKEN" })
        refute SandboxLib.claude_login?("opencode")
        assert SandboxLib.claude_login?("claude")
      end
    end
  end

  # The host never writes into a home: a link planted there points nowhere
  # the host will follow.
  def test_links_planted_in_a_home_are_never_followed
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      FileUtils.mkdir_p(File.join(home, ".pi/agent"))
      File.write(File.join(home, ".pi/agent/settings.json"), "{}")
      File.write(File.join(home, ".claude/.credentials.json"), %({"mcpOAuth":{"x":{}}}))
      Dir.mktmpdir("agents-victim-") do |victim|
        File.write(File.join(victim, "bashrc"), "mine")
        File.write(File.join(victim, "settings.json"), "mine")
        Dir.mktmpdir("agents-project-") do |project|
          launch(home, project)
          own = home_of(home, project)
          File.symlink(File.join(victim, "bashrc"), File.join(own, ".claude/.credentials.json"))
          FileUtils.rm_rf(File.join(own, ".pi/agent"))
          File.symlink(victim, File.join(own, ".pi/agent"))
          launch(home, project)
          assert_equal "mine", File.read(File.join(victim, "bashrc"))
          assert_equal "mine", File.read(File.join(victim, "settings.json"))
        end
      end
    end
  end

  # The host's other agents' data under ~/.local, sessions included, is hidden.
  def test_other_agents_data_is_hidden
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      FileUtils.mkdir_p(File.join(home, ".local/share/opencode-free"))
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        assert_equal "--tmpfs", SandboxLib.effective_mount(args, File.join(home, ".local/share/opencode-free"))
      end
    end
  end

  # Claude's caches (every project's MCP logs) are the repository's own.
  def test_claude_caches_are_the_repository_s_own
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        args = launch(home, project)
        assert_equal File.join(store_of(home, project), "cache/claude-cli-nodejs"),
                     bind_source(args, File.join(home, ".cache/claude-cli-nodejs"))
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

  # A status line kept as a link: the same link in the home, made without
  # following whatever the sandbox left there. (Its target comes in read-only.)
  def test_a_symlinked_status_line_is_linked_again_never_followed
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      target = File.join(home, "statusline.rb")
      File.write(target, "")
      File.symlink(target, File.join(home, ".claude/statusline.rb"))
      Dir.mktmpdir("agents-victim-") do |victim|
        File.write(File.join(victim, "x"), "mine")
        Dir.mktmpdir("agents-project-") do |project|
          err = nil
          with_home(home) { _, err = capture_io { SandboxLib.build_base_args(project, git_rw: false) } }
          refute_match(/is a symlink/, err)
          link = File.join(home_of(home, project), ".claude/statusline.rb")
          assert_equal target, File.readlink(link)
          File.unlink(link)
          File.symlink(File.join(victim, "x"), link)
          launch(home, project)
          assert_equal target, File.readlink(link)
          assert_equal "mine", File.read(File.join(victim, "x"))
        end
      end
    end
  end

  # opencode's database lives in the launch's own folder, gone at its end: it
  # is kept in the repository's store, for the host's tools to read later.
  def test_opencode_data_is_kept_after_the_session
    Dir.mktmpdir("agents-session-") do |session|
      Dir.mktmpdir("agents-store-") do |store|
        FileUtils.mkdir_p(File.join(session, "opencode/data/opencode"))
        File.write(File.join(session, "opencode/data/opencode/opencode.db"), "db")
        kept = SandboxLib.keep_opencode_data!(session, store)
        assert_equal "db", File.read(File.join(kept, "data/opencode/opencode.db"))
        assert kept.start_with?(File.join(store, "opencode-sessions", ""))
      end
    end
  end

  def test_nothing_is_kept_without_opencode
    Dir.mktmpdir("agents-session-") do |session|
      Dir.mktmpdir("agents-store-") do |store|
        assert_nil SandboxLib.keep_opencode_data!(session, store)
      end
    end
  end

  # A link the sandbox left in its opencode folder is not followed.
  def test_a_linked_opencode_database_is_not_kept
    Dir.mktmpdir("agents-session-") do |session|
      Dir.mktmpdir("agents-store-") do |store|
        FileUtils.mkdir_p(File.join(session, "opencode/data/opencode"))
        File.write(File.join(session, "secret"), "host file")
        File.symlink(File.join(session, "secret"), File.join(session, "opencode/data/opencode/opencode.db"))
        assert_nil SandboxLib.keep_opencode_data!(session, store)
      end
    end
  end

  # Each launch builds its own seed: a second launch of the repository never
  # empties the first one's, and a launch's own goes at its end.
  def test_each_launch_has_its_own_seed
    Dir.mktmpdir("agents-home-") do |home|
      agent_home(home)
      Dir.mktmpdir("agents-project-") do |project|
        first = launch(home, project)
        second = launch(home, project)
        a = bind_source(first, File.join(home, ".claude/settings.json"))
        b = bind_source(second, File.join(home, ".claude/settings.json"))
        refute_equal a, b
        assert File.exist?(a), "the running launch's seed is kept"
        seed = File.dirname(File.dirname(b))
        SandboxLib.remove_seed!(seed)
        refute File.exist?(seed)
      end
    end
  end

  # The harness is the program the command starts, past env and its settings.
  def test_the_harness_is_found_past_env
    assert_equal "opencode", SandboxLib.harness_of(["env", "XDG_CONFIG_HOME=/x", "opencode", "--prompt", "go"])
    refute SandboxLib.claude_login?(["env", "A=1", "/usr/bin/opencode"])
    assert SandboxLib.claude_login?(["/repo/manage/agents", "_layout"])
    catalog = ["env", "OPENCODE_CLI_CONFIG_CONTENT={}", "sh", "-c", "exec opencode mini --model x ${1:+--prompt \"$1\"}", "opencode", "go"]
    refute SandboxLib.claude_login?(catalog)
    assert_includes SandboxLib.harnesses_in(catalog), "opencode"
    assert SandboxLib.claude_login?(["env", "A=1", "claude", "--model", "opus"])
    assert SandboxLib.claude_login?(["bash", ".sandbox-shares/host/layout"])
    agy = ["sh", "-c", "exec agy --no-server ${1:+-i \"$1\"}", "agy", "go"]
    assert SandboxLib.agy_login?(agy)
    refute SandboxLib.claude_login?(agy)
    refute SandboxLib.agy_login?(["claude", "--model", "opus"])
    assert SandboxLib.agy_login?(["bash", ".sandbox-shares/host/layout"])
  end

  # A worktree is believed only when its git dir sits in the main repository's
  # worktrees/, by real paths: a planted commondir through a link is not.
  def test_a_planted_worktree_through_a_link_keeps_the_project_s_key
    Dir.mktmpdir("agents-other-") do |other|
      system("git", "init", "-q", other, exception: true)
      Dir.mktmpdir("agents-project-") do |project|
        fake = File.join(project, "x/worktrees/fake")
        FileUtils.mkdir_p(fake)
        File.write(File.join(project, ".git"), "gitdir: #{fake}\n")
        File.write(File.join(fake, "HEAD"), "ref: refs/heads/master\n")
        File.write(File.join(fake, "gitdir"), "#{project}/.git\n")
        File.write(File.join(fake, "commondir"), "../../S2/..\n")
        File.symlink(File.join(other, ".git/objects"), File.join(project, "x/S2"))
        assert_equal project, SandboxLib.agent_key(project)
      end
    end
  end
end
