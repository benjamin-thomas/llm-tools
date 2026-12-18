#!/usr/bin/env ruby
# Run: ruby tests/sandbox_vibe_test.rb

require "minitest/autorun"
require "open3"
require "tmpdir"
require_relative "../sandbox-vibe"

# vibe in a sandbox asks the host for its Mistral tokens (sandbox-vibe.rb).
# A fake Vibe Python stands for the helper: it is handed "-I HELPER <mode>".
class SandboxVibeTest < Minitest::Test
  def fake_python(dir, body)
    path = File.join(dir, "python3")
    File.write(path, "#!/bin/sh\nshift 2\n#{body}\n")
    File.chmod(0o755, path)
    path
  end

  SIGNED_IN = <<~SH
    case "$1" in
      headers) echo '{"Authorization":"Bearer tok-1","x-external-workspace-id":"w"}' ;;
      config) cat; printf 'command = %s\n' "$2" ;;
    esac
  SH

  # What the client inside prints (vibe's credential), and its status.
  def ask(socket)
    out, err, status = Open3.capture3(*SandboxVibe.client_command(socket))
    [out, err, status.success?]
  end

  def answering(dir, reply)
    path = File.join(dir, "s.sock")
    server = UNIXServer.new(path)
    thread = Thread.new { c = server.accept; c.write(reply); c.close }
    yield path
  ensure
    thread&.join(5)
    server&.close
  end

  def test_the_client_prints_the_token
    Dir.mktmpdir do |dir|
      answering(dir, "tok-1\n") { |s| assert_equal ["tok-1\n", "", true], ask(s) }
    end
  end

  def test_the_client_fails_with_the_host_s_reason
    Dir.mktmpdir do |dir|
      answering(dir, "!no Vibe credential on the host (missing)\n") do |s|
        out, err, ok = ask(s)
        refute ok
        assert_empty out
        assert_match(/host: no Vibe credential on the host \(missing\)/, err)
      end
    end
  end

  # vibe takes one line: anything else is no token.
  def test_the_client_prints_no_second_line
    Dir.mktmpdir do |dir|
      answering(dir, "tok\nOTHER=1\n") { |s| refute ask(s)[2] }
    end
  end

  def test_the_service_answers_the_host_s_token
    Dir.mktmpdir do |dir|
      python = fake_python(dir, SIGNED_IN)
      socket = File.join(dir, SandboxVibe::SOCKET)
      server = SandboxVibe.serve(socket, python)
      assert_equal 0o600, File.stat(socket).mode & 0o777
      assert_equal ["tok-1\n", "", true], ask(socket)
      assert_equal ["tok-1\n", "", true], ask(socket)
    ensure
      server&.close
    end
  end

  def test_without_a_sign_in_the_service_says_why
    Dir.mktmpdir do |dir|
      python = fake_python(dir, "echo 'Traceback...' >&2; echo 'no Vibe credential on the host (missing)' >&2; exit 1")
      assert_equal "!no Vibe credential on the host (missing)\n", SandboxVibe.reply(python)
    end
  end

  def test_a_credential_without_a_bearer_token_is_refused
    Dir.mktmpdir do |dir|
      python = fake_python(dir, %(echo '{"Authorization":"Basic x"}'))
      assert_match(/\A!no bearer token/, SandboxVibe.reply(python))
    end
  end

  def test_the_config_is_the_helper_s_from_the_host_s
    Dir.mktmpdir do |dir|
      python = fake_python(dir, SIGNED_IN)
      config, reason = SandboxVibe.sandbox_config(python, "active_model = \"x\"\n", "/run/s.sock")
      assert_nil reason
      assert_match(/\Aactive_model = "x"\n/, config)
      assert_includes config, JSON.generate(SandboxVibe.client_command("/run/s.sock"))
    end
  end

  def test_vibe_s_python_is_the_one_its_script_names
    Dir.mktmpdir do |dir|
      python = fake_python(dir, "")
      File.write(File.join(dir, "vibe"), "#!#{python}\nimport vibe\n")
      File.chmod(0o755, File.join(dir, "vibe"))
      assert_equal python, SandboxVibe.python("/nonexistent:#{dir}")
      File.write(File.join(dir, "vibe"), "#!/bin/sh\n")
      assert_nil SandboxVibe.python(dir)
    end
  end
end
