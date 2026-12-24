# frozen_string_literal: true

require "json"
require "tmpdir"

# agy (Antigravity CLI) in a sandbox, on a sign-in of the sandboxes' own.
#
# The host's agy keeps its sign-in in the OS keyring, which no sandbox reaches.
# Without a session bus, agy keeps one in a file instead (TOKEN), and has no
# option to ask for a token from elsewhere, as vibe does (sandbox-vibe.rb). So
# the sandboxes share a second sign-in, made once on the host by
# `sandbox-agent agy-login` and kept in token_file, as Claude's long-lived
# token is: every launch that may start agy gets a copy (its seed).
#
# A copy is safe here: Google's refresh token does not rotate, so a sandbox
# using it signs no one out. agy saves the access token it refreshes by
# renaming a file over TOKEN, which a file bound on its own refuses: it logs a
# warning and goes on with the one in memory. An access token alone would not
# do: agy cannot renew it, and it lasts an hour.
module SandboxAgy
  module_function

  DIR = ".gemini/antigravity-cli"
  TOKEN = "#{DIR}/antigravity-oauth-token-unified"
  # Empty: without it beside TOKEN, agy says it is not signed in.
  SESSION = "#{TOKEN}-session"

  def token_file(home) = File.join(home, ".sandbox-agent", "agy-oauth-token")

  # The sandboxes' sign-in, as agy wrote it, or nil.
  def token(home) = checked(token_file(home))

  # The file's content when it holds a sign-in agy can renew, or nil.
  def checked(path)
    content = File.read(path)
    auth = JSON.parse(content)
    refresh = auth.is_a?(Hash) && auth["token"].is_a?(Hash) && auth["token"]["refresh_token"]
    content if refresh.is_a?(String) && !refresh.empty?
  rescue SystemCallError, JSON::ParserError
    nil
  end

  # agy's own login, on the host's network, in a home made for it: nothing of
  # the host's is writable, and /run is empty, so it finds no session bus and
  # leaves the keyring, the host's own sign-in, alone. Only the file
  # /etc/resolv.conf leads to is put back there: no name resolves without it.
  def login_command(home, own, resolv_conf: "/etc/resolv.conf")
    resolv = File.realpath(resolv_conf) if File.exist?(resolv_conf)
    ["bwrap", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/run",
     *(resolv&.start_with?("/run/") ? ["--ro-bind", resolv, resolv] : []),
     "--bind", own, own, "--chdir", own, "--unshare-pid", "--die-with-parent",
     "--unsetenv", "DBUS_SESSION_BUS_ADDRESS", "--unsetenv", "XDG_RUNTIME_DIR",
     "--setenv", "HOME", own, "--setenv", "AGY_CLI_DISABLE_AUTO_UPDATE", "true",
     "--", File.join(home, ".local/bin/agy"), "login", "--no-browser"]
  end

  # Signs the sandboxes in: true once token_file holds the new sign-in. The
  # previous one stays until then.
  def login!(home)
    state = File.dirname(token_file(home))
    Dir.mkdir(state, 0o700) unless File.directory?(state)
    Dir.mktmpdir("agy-login-", state) do |own|
      next false unless system(*login_command(home, own))

      made = File.join(own, TOKEN)
      next false unless checked(made)

      File.chmod(0o600, made)
      File.rename(made, token_file(home))
      true
    end
  end
end
