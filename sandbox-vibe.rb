# frozen_string_literal: true

require "json"
require "socket"
require "timeout"

# vibe in a sandbox, on the host's Mistral sign-in.
#
# The host's vibe signs in with a Mistral account: its tokens are in the OS
# keyring, which no sandbox reaches, and its refresh token rotates, so no copy
# of it may leave the host (a sandbox using one would sign the host out). A
# sandbox's vibe asks the host for an access token instead, through
# credential_command, Vibe's own option for credentials from elsewhere:
#
#   - sandbox-agent serves this socket in the launch's socket_dir, which only
#     this sandbox sees; each connection gets one access token, from
#     token_recap/vibe_credential.py run with Vibe's own Python, which
#     refreshes the sign-in with Vibe's code and locks;
#   - the sandbox's config.toml (its seed) has the mistral provider run a
#     one-line Ruby client of that socket, and carry the organization and
#     workspace headers the API wants with such a token.
#
# A token lasts 15 minutes; vibe asks again when the API refuses one. The
# service runs nothing the sandbox sends: it reads nothing from it at all.
module SandboxVibe
  module_function

  HELPER = File.join(__dir__, "token_recap", "vibe_credential.py")
  SOCKET = "vibe-credential.sock"
  # Everything the host may take to answer: a refresh is one HTTPS request.
  TIMEOUT = 30

  # The client vibe runs inside: prints the token, or fails with the host's
  # reason ("!..."), which vibe shows.
  CLIENT = <<~RUBY.tr("\n", ";")
    reply = UNIXSocket.new(ARGV[0]).read.to_s
    abort("host: " + (reply.delete_prefix("!").strip.then { |m| m.empty? ? "no answer" : m })) unless reply.match?(/\\A[^!\\s]\\S*\\n?\\z/)
    print reply
  RUBY

  def client_command(socket) = ["/usr/bin/ruby", "-rsocket", "-e", CLIENT, socket]

  # Vibe's Python, from the shebang of the `vibe` on PATH or in ~/.local/bin
  # (uv installs it as a tool, in its own environment), or nil.
  def python(path = "#{ENV.fetch('PATH', '')}:#{File.expand_path('~/.local/bin')}")
    vibe = path.split(":").reject(&:empty?).map { |dir| File.join(dir, "vibe") }.find { |f| File.file?(f) && File.executable?(f) }
    line = vibe && File.open(vibe, &:gets)
    interpreter = line&.match(/\A#!(\S+python\S*)\s*\z/)&.[](1)
    interpreter if interpreter && File.executable?(interpreter)
  rescue SystemCallError
    nil
  end

  # Runs the helper: [true, stdout] or [false, the reason].
  def helper(python, *argv, stdin: "")
    out_r, out_w = IO.pipe
    err_r, err_w = IO.pipe
    in_r, in_w = IO.pipe
    pid = Process.spawn(python, "-I", HELPER, *argv, in: in_r, out: out_w, err: err_w)
    [in_r, out_w, err_w].each(&:close)
    writer = Thread.new { in_w.write(stdin) rescue nil; in_w.close rescue nil }
    reader = Thread.new { [out_r.read, err_r.read] }
    status = Timeout.timeout(TIMEOUT) { Process.wait2(pid).last }
    out, err = reader.value
    writer.join
    status.success? ? [true, out] : [false, err.strip.lines.last&.strip || "vibe_credential failed"]
  rescue Timeout::Error
    Process.kill("KILL", pid) rescue nil
    Process.wait(pid) rescue nil
    [false, "the host's vibe took more than #{TIMEOUT}s to answer"]
  ensure
    [out_r, err_r].each { |io| io&.close rescue nil }
  end

  # The bearer token, or "!reason": what the socket answers.
  def reply(python)
    ok, out = helper(python, "headers")
    return "!#{out}\n" unless ok

    token = JSON.parse(out).fetch("Authorization", "").delete_prefix("Bearer ")
    token.match?(/\A[^!\s]\S*\z/) ? "#{token}\n" : "!no bearer token in the host's credential\n"
  rescue JSON::ParserError
    "!vibe_credential printed no JSON\n"
  end

  # The sandbox's config.toml, from the host's (text, "" if it has none), or
  # nil and the reason.
  def sandbox_config(python, host_config, socket)
    ok, out = helper(python, "config", JSON.generate(client_command(socket)), stdin: host_config)
    ok ? [out, nil] : [nil, out]
  end

  # Serves the socket at path until the returned server is closed. One helper
  # at a time: a sandbox asking in a loop gets answers no faster.
  def serve(path, python)
    server = UNIXServer.new(path)
    File.chmod(0o600, path)
    lock = Mutex.new
    Thread.new do
      loop do
        Thread.new(server.accept) do |client|
          client.write(lock.synchronize { reply(python) })
        rescue StandardError
          nil
        ensure
          client.close rescue nil
        end
      end
    rescue IOError
      nil # closed: the session is over
    end
    server
  end
end
