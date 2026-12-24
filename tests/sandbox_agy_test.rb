#!/usr/bin/env ruby
# Run: ruby tests/sandbox_agy_test.rb

require "fileutils"
require "json"
require "minitest/autorun"
require "tmpdir"
require_relative "../sandbox-lib"

# The sandboxes' own agy sign-in: see sandbox-agy.rb.
class SandboxAgyTest < Minitest::Test
  SIGN_IN = JSON.generate("token" => { "access_token" => "a", "refresh_token" => "r" }, "auth_method" => "consumer")

  # A home whose agy is this shell script.
  def with_agy(script)
    Dir.mktmpdir("agy-home-") do |home|
      bin = File.join(home, ".local/bin/agy")
      FileUtils.mkdir_p(File.dirname(bin))
      File.write(bin, "#!/bin/sh\n#{script}\n")
      File.chmod(0o755, bin)
      yield home
    end
  end

  def signing_in(content) = "mkdir -p ~/#{SandboxAgy::DIR}; printf %s '#{content}' > ~/#{SandboxAgy::TOKEN}"

  def test_login_keeps_the_sign_in_agy_made_and_nothing_else
    with_agy(signing_in(SIGN_IN)) do |home|
      assert SandboxAgy.login!(home)
      assert_equal SIGN_IN, SandboxAgy.token(home)
      assert_equal 0o600, File.stat(SandboxAgy.token_file(home)).mode & 0o777
      assert_equal ["agy-oauth-token"], Dir.children(File.join(home, ".sandbox-agent"))
      refute File.exist?(File.join(home, ".gemini")), "the host's own agy home is untouched"
    end
  end

  # No session bus, so no keyring: the host's own sign-in cannot be replaced.
  # Nor can anything else of the host's.
  def test_login_reaches_neither_the_session_bus_nor_the_host_s_files
    script = <<~SH
      [ "$1 $2" = "login --no-browser" ] || exit 1
      [ -z "$DBUS_SESSION_BUS_ADDRESS$XDG_RUNTIME_DIR" ] || exit 1
      [ ! -e /run/user ] || exit 1
      ! touch "$(dirname "$0")/planted" 2>/dev/null || exit 1
      #{signing_in(SIGN_IN)}
    SH
    with_agy(script) do |home|
      old = ENV.to_h.slice("DBUS_SESSION_BUS_ADDRESS", "XDG_RUNTIME_DIR")
      ENV["DBUS_SESSION_BUS_ADDRESS"] = "unix:path=/run/user/1/bus"
      ENV["XDG_RUNTIME_DIR"] = "/run/user/1"
      assert SandboxAgy.login!(home)
    ensure
      %w[DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR].each { |name| ENV[name] = old[name] }
    end
  end

  # /etc/resolv.conf often leads into /run, which the login does not see.
  def test_login_resolves_names_as_the_host_does
    script = <<~SH
      [ "$(cat /etc/resolv.conf)" = "$(cat "$(dirname "$0")/resolv.conf")" ] || exit 1
      #{signing_in(SIGN_IN)}
    SH
    with_agy(script) do |home|
      File.write(File.join(home, ".local/bin/resolv.conf"), File.read("/etc/resolv.conf"))
      assert SandboxAgy.login!(home)
    end
  end

  # Cancelled, or no renewable sign-in made: the previous one stays.
  def test_a_failed_login_keeps_the_previous_sign_in
    no_refresh = JSON.generate("token" => { "access_token" => "a" })
    ["exit 1", "exit 0", signing_in(no_refresh), signing_in("not json")].each do |script|
      with_agy(script) do |home|
        FileUtils.mkdir_p(File.join(home, ".sandbox-agent"))
        File.write(SandboxAgy.token_file(home), SIGN_IN)
        refute SandboxAgy.login!(home), script
        assert_equal SIGN_IN, SandboxAgy.token(home), script
        assert_equal ["agy-oauth-token"], Dir.children(File.join(home, ".sandbox-agent")), script
      end
    end
  end

  def test_no_sign_in_no_token
    Dir.mktmpdir("agy-home-") { |home| assert_nil SandboxAgy.token(home) }
  end
end
