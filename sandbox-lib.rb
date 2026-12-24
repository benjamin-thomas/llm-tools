#!/usr/bin/env ruby

# Sandbox construction for `sandbox-agent`: what gets mounted, and the
# .sandbox-mounts contract.
#
# What stays in sandbox-agent: the private screen, the clipboard bridge and the
# multiplexer. X11 itself lives in sandbox-x11.rb.

# =============================================================================
# PENDING — known holes, not fixed yet. Agents: when asked to change this file
# or sandbox-agent, remind the user of these before anything else.
#
# 1. Some host code is still writable. A sandboxed agent that writes where
#    the host runs code from plants code that runs outside the next time the
#    user invokes ruby, node, claude... on the host. The fix is copy: (see
#    "Copies"): the sandboxes get their own copy, writable, and the host never
#    reads it. Done: a launch mounting writable any of host_toolchain_paths
#    (ghcup, cabal, rbenv, bundler, nvm, GOPATH, asdf, moon, cargo, rustup,
#    gradle, hex, mix, elm, bun, burrito) is refused, as is any part of the
#    host's ~/.cache (see "~/.cache"). Left: what a .sandbox-mounts may still
#    grant rw that is not on that list, and the agents' own dirs (see
#    "Agents" in build_base_args).
#
# 2. Dev servers may run on the host. Some dev setups start their servers in a
#    host terminal, from source and node_modules the agent writes: the same
#    hole as 1, every day. Fix: run everything that executes project code
#    inside the sandbox, with only databases (docker) left on the host.
#
# 3. Host daemon sockets are hidden from a list (HOST_DAEMON_DIRS): a daemon
#    not on it, or one whose socket moves, is reachable from every sandbox.
#    Fix: find the sockets under each mounted dir at launch, hide them all.
#
# 1 closes one host_toolchain_paths entry at a time (2 lives in each project's
# setup). sandbox-agent prints a short yellow warning at every launch until
# both are done.
# =============================================================================

require "digest"
require "fileutils"
require "json"
require "open3"
require "shellwords"

require_relative "sandbox-agy"
require_relative "sandbox-vibe"
require_relative "sandbox-x11"

module SandboxLib
  module_function

  def detect_opam_switch
    config = File.expand_path("~/.opam/config")
    return nil unless File.exist?(config)
    match = File.read(config).match(/^switch:\s*"([^"]+)"/)
    match && match[1]
  end

  # Locate a Chrome/Chromium install on the host so projects driving a browser
  # via CDP (e.g. puppeteer-core, playwright in connect mode) don't each need
  # to declare `ro:/opt/google/chrome` in `.sandbox-mounts`. Returns the install
  # dir to mount, or nil if no system Chrome/Chromium is found.
  def detect_chrome_install_dir
    candidates = [
      "/opt/google/chrome/google-chrome",
      "/opt/google/chrome-stable/google-chrome",
      "/usr/bin/google-chrome",
      "/usr/bin/google-chrome-stable",
      "/usr/bin/chromium",
      "/usr/bin/chromium-browser",
      "/snap/bin/chromium",
    ]
    candidates.each do |bin|
      next unless File.exist?(bin) || File.symlink?(bin)
      target = File.realpath(bin) rescue bin
      dir = File.dirname(target)
      return dir if File.directory?(dir)
    end
    nil
  end

  # Resolve the Go toolchain the caller's shell actually uses. Rather than hardcode
  # a GOROOT location (it varies a lot: /usr/local/go, distro /usr/bin, asdf, or a
  # JetBrains/golang.org-dl dir like ~/sdk/<version>), find the first `go` on PATH
  # and ask it for GOROOT/GOPATH, so the sandbox tracks the same version as the
  # shell launching it. Returns {root:, path:} or nil. (GOPATH may be a list — we
  # take the first entry, the one `go install` writes to.)
  def detect_go_paths
    go = ENV["PATH"].to_s.split(File::PATH_SEPARATOR)
                   .map { |dir| File.join(dir, "go") }
                   .find { |p| File.file?(p) && File.executable?(p) }
    return nil unless go

    out, _err, status = Open3.capture3(go, "env", "GOROOT", "GOPATH", "GOPROXY")
    return nil unless status.success?

    root, path, proxy = out.lines(chomp: true)
    { root: root, path: path.to_s.split(File::PATH_SEPARATOR).first, proxy: proxy.to_s.empty? || proxy == "off" ? nil : proxy }
  end

  # The sandboxes' own GOPATH (module cache, `go install`), in their ~/.cache.
  def sandbox_gopath(home) = "#{home}/.cache/go-path"


  def ro(src, dest = src) = ["--ro-bind", src, dest]
  def rw(src, dest = src) = ["--bind",    src, dest]

  # Shadow a path that an earlier mount dragged in: bind /dev/null over it, so it
  # is still there but useless — exec fails, connect() fails (it is no longer a
  # socket). Later mounts win in bwrap, so masks must come after their mount.
  def mask(path) = ["--ro-bind", "/dev/null", path]

  def require_dir!(path, label)
    abort "#{label} not found: #{path}" unless File.directory?(path)
  end

  def require_file!(path, label)
    abort "#{label} not found: #{path}" unless File.exist?(path)
  end

  def find_command_path(command, path_dirs)
    return nil if command.nil? || command.empty?

    if command.include?("/")
      expanded = File.expand_path(command)
      return expanded if File.exist?(expanded) || File.symlink?(expanded)
      return nil
    end

    path_dirs.each do |dir|
      candidate = File.join(dir, command)
      return candidate if File.exist?(candidate) || File.symlink?(candidate)
    end

    nil
  end

  # Later mounts win in bwrap, so a ro bind added for a command's symlink target
  # would shadow a rw mount made earlier — e.g. ~/.grok holds both the `grok`
  # binary and the state it writes, likewise ~/.local/share/claude. Detect that.
  def bound_rw?(args, path)
    args.each_index.any? do |i|
      next false unless args[i] == "--bind"
      src = args[i + 1]
      path == src || path.start_with?("#{src}/")
    end
  end

  def bind_command_symlink_target!(args, command, path_dirs)
    command_path = find_command_path(command, path_dirs)
    return unless command_path && File.symlink?(command_path)

    target = File.realpath(command_path)
    mount_path = File.directory?(target) ? target : File.dirname(target)
    return unless File.directory?(mount_path)
    return if bound_rw?(args, mount_path)

    warn "Binding command symlink target: #{mount_path}"
    args.push(*ro(mount_path))
  end

  # { git_dir:, common_dir:, git_file: } — git_dir is the worktree's own metadata
  # (common_dir itself for a main checkout), git_file the `.git` file a linked
  # worktree points through. nil outside a repository.
  def git_layout(repo_dir)
    out, _err, status = Open3.capture3(
      "git",
      "-C",
      repo_dir,
      "rev-parse",
      "--path-format=absolute",
      "--git-dir",
      "--git-common-dir"
    )
    return nil unless status.success?

    git_dir, common_dir = out.lines(chomp: true)
    return nil unless git_dir && common_dir && File.directory?(git_dir) && File.directory?(common_dir)

    git_file = File.join(repo_dir, ".git")
    { git_dir: git_dir, common_dir: common_dir, git_file: File.file?(git_file) ? git_file : nil }
  end

  # --- Git write access ------------------------------------------------------
  #
  # Writing to .git is what lets an agent commit, and nearly all of .git is
  # history: objects, refs, logs. Nearly everything else is read by the HOST,
  # the next time it runs git on that repository (you, your IDE, a prompt, a
  # broker running `git status` on its own):
  #
  #   config, config.worktree  core.fsmonitor, core.hooksPath, aliases, filter
  #                            and diff drivers all name commands git executes
  #   hooks/                   executed on commit, checkout, merge, push…
  #   info/                    attributes that route files through those drivers
  #   modules/                 every submodule's own config and hooks
  #   worktrees/               the other worktrees' metadata, config.worktree
  #                            included: what runs when you work in them
  #   commondir, gitdir        where git looks for the common dir: a commondir
  #                            created at the root, or rewritten in a worktree's
  #                            metadata, points git at a config the agent wrote
  #   the `.git` file          of a linked worktree, likewise
  #
  # A file that does not exist yet cannot be bound read-only, and git dies on
  # an empty commondir, so it cannot be created in advance either: the root of
  # the common dir is read-only as a whole, and only history is given back
  # (GIT_HISTORY), minus what swaps the content of a reviewed SHA: refs/replace
  # and objects/info (alternates). A linked worktree gets its own metadata dir
  # (HEAD, index, rebase state) back too, minus its pointers and config.
  #
  # A main checkout keeps HEAD and the index at that very root, so its .git is
  # never writable from a sandbox: commit from a linked worktree, or on the host.
  # Do not widen this to fix a git command that fails here (git config, git
  # worktree add, deleting a packed branch, gc): run that one on the host.
  #
  # What remains writable can still damage the repository — move or delete a
  # branch, rewrite history, swap a loose object for another (only `git fsck
  # --full` sees it) — but no longer runs code on the host. Code that the host
  # builds or installs from such a repository must come from a verified clone.
  GIT_HOST_CODE = %w[config config.worktree hooks info modules worktrees commondir gitdir].freeze
  GIT_HISTORY = %w[objects refs logs lfs].freeze
  GIT_SWAPS = %w[refs/replace objects/info].freeze
  WORKTREE_POINTERS = %w[commondir gitdir config.worktree].freeze

  # Is this a linked worktree (own metadata under <common>/worktrees/)? Only
  # those may get a writable .git.
  def linked_worktree?(layout) = layout && layout[:git_dir] != layout[:common_dir]

  def protect_git_dir!(args, common_dir, own_dir)
    args.push(*ro(common_dir))
    %w[objects refs logs].each { |entry| FileUtils.mkdir_p(File.join(common_dir, entry)) }
    GIT_HISTORY.each do |entry|
      path = File.join(common_dir, entry)
      args.push(*rw(path)) if File.directory?(path)
    end
    GIT_SWAPS.each do |entry|
      FileUtils.mkdir_p(File.join(common_dir, entry))
      args.push(*ro(File.join(common_dir, entry)))
    end

    args.push(*rw(own_dir))
    FileUtils.touch(File.join(own_dir, "config.worktree"))
    WORKTREE_POINTERS.each do |entry|
      path = File.join(own_dir, entry)
      args.push(*ro(path)) if File.exist?(path)
    end
  end

  def bind_git_metadata!(args, repo_dir, writable:)
    layout = git_layout(repo_dir)
    return unless layout

    if writable && !linked_worktree?(layout)
      warn "#{repo_dir}: .git stays read-only, a main checkout's cannot be written safely " \
           "(commit from a linked worktree, or on the host)."
      writable = false
    end
    if writable
      protect_git_dir!(args, layout[:common_dir], layout[:git_dir])
    else
      [layout[:common_dir], layout[:git_dir]].uniq.each { |dir| args.push(*ro(dir)) }
    end
    args.push(*ro(layout[:git_file])) if layout[:git_file]
  end

  # Signs that git on the host may already be pointed elsewhere: a commondir at
  # the root of a common dir, or a worktree's not naming its own common dir.
  # Left by a sandbox from before the root was read-only, or by any other
  # writer: refused until a human has looked. (git_layout follows a planted
  # commondir, so `git_dir` is checked, not just what it resolved to.)
  def git_redirections(git_dir)
    problems = []
    common =
      if File.basename(File.dirname(git_dir)) == "worktrees" && File.file?(File.join(git_dir, "commondir"))
        File.dirname(File.dirname(git_dir))
      else
        git_dir
      end
    planted = File.join(common, "commondir")
    problems << "#{planted} exists: git on the host reads another directory's config" if File.exist?(planted)
    real_common = begin File.realpath(common) rescue common end
    Dir.glob(File.join(common, "worktrees", "*", "commondir")).each do |file|
      target = File.expand_path(File.read(file).strip, File.dirname(file))
      real = begin File.realpath(target) rescue target end
      problems << "#{file} points at #{target}, not #{common}" unless target == common && real == real_common
    rescue SystemCallError => e
      problems << "#{file} unreadable: #{e.message}"
    end
    problems
  end

  # The one way to grant write access to a directory: code writable, git history
  # read-only unless the user allowed it at launch. Guarded on the mount root
  # being a repo root, so a repo nested inside a mount (ruby-advisory-db under
  # ~/.local/share, which bundle-audit updates via git fetch) keeps the writable
  # .git its tooling needs.
  def bind_rw_mount!(args, path, git_writable:)
    args.push(*rw(path))
    return unless File.exist?(File.join(path, ".git"))

    bind_git_metadata!(args, path, writable: git_writable)
  end

  # --- Shares ----------------------------------------------------------------
  #
  # A folder the host and the sandbox both see, for a script driving agents:
  # logs it writes for the agent to read (ro), requests the agent leaves for it
  # (rw). This is the one kind of mount a caller may pass on the command line,
  # because the caller picks only a name, never a path: the host side is always
  # under SHARE_DIR, one folder per project, which holds nothing else, and the
  # sandbox side always under <project>/.sandbox-shares/. An arbitrary --mount
  # would be a grant any script, or an agent writing one, could slip in.
  #
  # The host side outlives the sandbox and is agent-writable when rw: a script
  # reading it must not follow a symlink found there.
  SHARE_DIR = File.expand_path("~/.sandbox-shares")
  SHARE_NAME = /\A[a-z][a-z0-9-]{0,39}\z/

  def share_source(project_dir, name, store: SHARE_DIR)
    raise ArgumentError, "bad share name (lowercase words joined by dashes): #{name}" unless name.match?(SHARE_NAME)

    File.join(store, project_dir.delete_prefix("/").tr("/", "-"), name)
  end

  # specs: ["NAME:ro", "NAME:rw"…] — returns the bwrap args, both sides created.
  def share_args(project_dir, specs, store: SHARE_DIR)
    specs.flat_map do |spec|
      name, mode = spec.split(":", 2)
      raise ArgumentError, "bad --share (want NAME:ro or NAME:rw): #{spec}" unless %w[ro rw].include?(mode)

      source = share_source(project_dir, name, store: store)
      parent = File.join(project_dir, ".sandbox-shares")
      dest = File.join(parent, name)
      [parent, dest].each do |path|
        raise ArgumentError, "#{path} is a symlink: remove it, then start again" if File.symlink?(path)
      end
      FileUtils.mkdir_p([source, dest], mode: 0o700)
      mode == "rw" ? rw(source, dest) : ro(source, dest)
    end
  end

  NETWORK_MODES = %w[internet host expose].freeze

  # A GPU for the sandbox, opt-in per project: `gpu:/dev/dri/renderD128` in
  # .sandbox-mounts. Only a render node: it draws and computes, it cannot read
  # the screen nor drive a display (those are the card* nodes). The price: the
  # GPU's kernel driver, a large one with a history of holes, is open to the
  # sandbox, and GPUs have leaked one process's leftover memory to another. So
  # never by default. Mesa finds the driver through sysfs: the device's own dir
  # comes read-only, behind the /sys/dev/char link it is found by.
  def bind_gpu!(args, mount)
    node = mount[:path]
    unless node.match?(%r{\A/dev/dri/renderD\d+\z}) && File.chardev?(node)
      warn "Not a GPU render node, not mounted: #{mount[:line]}"
      return
    end
    stat = File.stat(node)
    link = "/sys/dev/char/#{stat.rdev_major}:#{stat.rdev_minor}"
    device = File.realpath(File.join(link, "device"))
    args.push("--dev-bind", node, node, "--ro-bind", device, device, "--symlink", File.readlink(link), link)
  rescue SystemCallError => e
    warn "GPU not mounted (#{e.message}): #{mount[:line]}"
  end

  # Parse .sandbox-mounts into [{mode:, path:, target:, line:}].
  #
  # `path` is where we mount (as written, ~ expanded) and `target` is that with
  # symlinks resolved. The floor is checked against `target`, never `path`:
  # File.expand_path does not resolve symlinks, so a project-local symlink would
  # otherwise resolve to something other than what you read. We still mount at
  # `path` so a declared dir that happens to be a symlink keeps its expected
  # location inside the sandbox.
  def parse_sandbox_mounts(project_dir, home)
    file = File.join(project_dir, ".sandbox-mounts")
    return [] unless File.exist?(file)

    File.readlines(file).filter_map do |raw|
      line = raw.strip
      next if line.empty? || line.start_with?("#")

      line = line.sub(/\s+#.*\z/, "") # strip inline comments (recipes are copy-paste ready)
      mode, path = line.split(":", 2)
      if path.nil? || path.strip.empty?
        warn "Malformed line in .sandbox-mounts: #{line}"
        next
      end

      # internet:/host:/expose: name network endpoints, not paths (sandbox-network.rb).
      if NETWORK_MODES.include?(mode)
        next({ mode: mode, path: path.strip, target: path.strip, line: line })
      end

      expanded = File.expand_path(path.strip)
      target   = begin File.realpath(expanded) rescue expanded end
      { mode: mode, path: expanded, target: target, line: line }
    end
  end

  # Top-level symlinks that leave the project, and whether .sandbox-mounts already
  # declares each one. Returns [{name:, target:, declared:}].
  def project_escaping_symlinks(project_dir, declared_mounts)
    declared = declared_mounts.flat_map { |m| [m[:path], m[:target]] }.uniq

    Dir.children(project_dir).sort.filter_map do |name|
      full = File.join(project_dir, name)
      next unless File.symlink?(full) && File.exist?(full)

      target = begin File.realpath(full) rescue next end
      next if target.start_with?("#{project_dir}/") # resolves inside the project
      next unless File.directory?(target)

      covered = declared.any? { |d| target == d || target.start_with?("#{d}/") }
      { name: name, target: target, declared: covered }
    end
  end


  TOOLCHAIN_HINTS = [
    { glob: "*.cabal",          name: "Haskell (ghcup + cabal)",
      lines: ["ro:~/.ghcup", "path:~/.ghcup/bin", "ro:~/.config/cabal", "copy:~/.local/state/cabal"] },
    { glob: "cabal.project",    name: "Haskell (ghcup + cabal)",
      lines: ["ro:~/.ghcup", "path:~/.ghcup/bin", "ro:~/.config/cabal", "copy:~/.local/state/cabal"] },
    { glob: "package.json",     name: "Node — pick your version manager",
      lines: ["copy:~/.nvm", "path:~/.nvm/versions/node/<version>/bin", "# or volta / fnm — see --help"] },
    { glob: "Gemfile",          name: "Ruby (rbenv)",
      lines: ["copy:~/.rbenv", "copy:~/.bundle", "path:~/.rbenv/shims", "path:~/.rbenv/bin"] },
    { glob: "Cargo.toml",       name: "Rust (rustup + cargo)",
      lines: ["ro:~/.rustup", "copy:~/.cargo", "path:~/.cargo/bin"] },
    { glob: "dune-project",     name: "OCaml (opam)",
      lines: ["ro:~/.opam", "path:~/.opam/<switch>/bin"] },
    { glob: "pyproject.toml",   name: "Python — pick your tool",
      lines: ["ro:~/.local/share/uv", "path:~/.local/bin", "# uv's cache is the sandboxes' own ~/.cache; or pyenv / pipx — see --help"] },
    { glob: "go.mod",           name: "Go",
      lines: ["# nothing needed — the toolchain on your PATH is auto-detected"] },
  ].freeze

  # `sandbox-agent doctor <project>` — report what this project must declare before
  # it will run under the allowlist, and optionally write the unambiguous part.
  def run_doctor(project_dir, home, write:)
    mounts_file = File.join(project_dir, ".sandbox-mounts")
    declared = parse_sandbox_mounts(project_dir, home)
    puts "Project:        #{project_dir}"
    puts ".sandbox-mounts: #{File.exist?(mounts_file) ? "#{declared.size} declaration(s)" : "absent"}"
    puts

    escaping = project_escaping_symlinks(project_dir, declared)
    missing  = escaping.reject { |s| s[:declared] }

    unless escaping.empty?
      puts "Symlinks leaving the project:"
      escaping.each do |s|
        puts "  #{s[:declared] ? "ok      " : "MISSING "} #{s[:name]} -> #{s[:target]}"
      end
      puts
    end

    if missing.empty?
      puts "No undeclared symlink targets." if escaping.empty?
    else
      puts "The symlink grants nothing by itself. Each target resolves only if some"
      puts "other mount already covers it, and then only at that mount's access level"
      puts "— e.g. anything under ~/.local is readable but not writable. Declare it to"
      puts "get a specific, reviewable grant:"
      puts
      missing.each { |s| puts "  rw:#{s[:target]}" }
      puts
      puts "(rw: assumed above; use ro: where the project only reads through the link)"
      puts
    end

    # One level down too: these repos keep backend/ and frontend/ side by side, so
    # a root-only glob would miss every toolchain they actually use.
    hints = TOOLCHAIN_HINTS.select do |h|
      !Dir.glob(File.join(project_dir, h[:glob])).empty? ||
        !Dir.glob(File.join(project_dir, "*", h[:glob])).empty?
    end.uniq { |h| h[:name] }
    unless hints.empty?
      puts "Toolchains detected (advisory — check against what you actually use):"
      hints.each do |hint|
        puts "  # #{hint[:name]}"
        hint[:lines].each { |line| puts "  #{line}" }
      end
      puts
    end

    if write && !missing.empty?
      header = File.exist?(mounts_file) ? "" : <<~HEAD
        # Extra mounts for sandbox-agent (one per line)
        # Formats: ro:/path, rw:/path, copy:/path, path:/path/bin
      HEAD
      File.open(mounts_file, "a") do |io|
        io.puts(header) unless header.empty?
        io.puts
        io.puts "# Added by `sandbox-agent doctor --write`: symlink targets that leave the"
        io.puts "# project. Review each one — rw: was assumed; ro: is the safer default."
        missing.each { |s| io.puts "rw:#{s[:target]}" }
      end
      puts "Wrote #{missing.size} declaration(s) to #{mounts_file}."
    elsif !missing.empty?
      puts "Re-run with --write to append them."
    end

    missing.empty? ? 0 : 1
  end


  # --- Mount approval ------------------------------------------------------
  #
  # WHY THERE IS NO DENYLIST HERE, AND WHY YOU SHOULD NOT ADD ONE BACK.
  #
  # This file used to carry a "floor": a list of paths .sandbox-mounts could
  # never grant (~/.ssh, the keyring, D-Bus, docker.sock). That
  # was a patch over a deeper flaw.
  #
  # .sandbox-mounts lives INSIDE the project, which the agent can write. An
  # allowlist is only a security control when the trusted party writes it —
  # otherwise it is self-service, and the agent grants itself whatever it likes
  # on the next launch. A denylist does not fix that; it only moves the question
  # to "did I remember to forbid everything?", which is endless and which you
  # always eventually lose. That is exactly how the auto-mounted-symlink hole got
  # in: one rule enforced in one code path and bypassed in another.
  #
  # So: .sandbox-mounts is a REQUEST, not an authorization. Approval is recorded
  # outside the project, out of the agent's reach. Any edit to the file
  # invalidates it and forces a human to read it again. This is the `direnv
  # allow` model.
  #
  # The digest covers the CONTENT, not the path: a new worktree with the same
  # .sandbox-mounts is already approved — no friction in a worktree-heavy flow —
  # while an edit, in any worktree, asks for a fresh read.
  #
  # If you find yourself wanting to add "just a small denylist to be safe": it
  # would be redundant. A dangerous line is visible at approval time, which is
  # the one place a human actually looks.
  #
  # The store, outside every sandbox's reach (see Invariants): one folder per
  # project, named after its path like ~/.claude/projects (a linked worktree's
  # is its main checkout's), holding every version of its .sandbox-mounts you
  # approved, each under its sha256.
  #
  #   ~/.sandbox-agent/approvals/
  #     home-me-code-github.com-org-app/
  #       3f2a…   (an approved version; the last APPROVALS_KEPT are kept)
  #       9c1d…   (the latest is the newest file)
  APPROVAL_DIR = File.expand_path("~/.sandbox-agent/approvals")

  # Versions kept per project: room to switch back and forth between recent
  # files without asking again; older ones are deleted at the next approval.
  APPROVALS_KEPT = 10

  # A linked worktree files under its main checkout: every worktree of a
  # repository then diffs against the last version approved in any of them.
  def project_approvals(project_dir, store: APPROVAL_DIR)
    File.join(store, approval_key_dir(project_dir).delete_prefix("/").tr("/", "-"))
  end

  def approval_key_dir(project_dir)
    return project_dir unless File.exist?(File.join(project_dir, ".git"))

    layout = git_layout(project_dir)
    return project_dir unless layout

    common = layout[:common_dir]
    File.basename(common) == ".git" ? File.dirname(common) : common
  end

  # The main checkout a linked worktree belongs to; nil for anything else (the
  # main checkout itself, a bare repository's worktree, a plain directory).
  def main_checkout(project_dir)
    main = approval_key_dir(project_dir)
    return nil if main == project_dir || !File.directory?(File.join(main, ".git"))
    return nil if File.realpath(main) == File.realpath(project_dir)

    main
  end

  def mounts_file(project_dir) = File.join(project_dir, ".sandbox-mounts")

  # nil when the project declares nothing: there is then nothing to approve.
  def mounts_digest(project_dir)
    file = mounts_file(project_dir)
    File.exist?(file) ? Digest::SHA256.hexdigest(File.read(file)) : nil
  end

  # Approved if this exact text was approved for any project: a new worktree
  # with the same file needs no second look.
  def mounts_approved?(project_dir, store: APPROVAL_DIR)
    digest = mounts_digest(project_dir)
    digest.nil? || !Dir.glob(File.join(store, "*", digest)).empty?
  end

  # The newest version approved for THIS project: what the diff compares with.
  def approved_content(project_dir, store: APPROVAL_DIR)
    latest = Dir.glob(File.join(project_approvals(project_dir, store: store), "*")).max_by { |f| File.mtime(f) }
    latest && File.read(latest)
  end

  # Shows what changed since this project's last approval, in color, and
  # approves only on an explicit yes: the diff is the one place a human reads
  # what an agent may have slipped into the file.
  def approve_mounts!(project_dir, input: $stdin, store: APPROVAL_DIR)
    digest = mounts_digest(project_dir)
    if digest.nil?
      warn "#{project_dir} declares no mounts — nothing to approve."
      return 0
    end
    current = File.read(mounts_file(project_dir))
    previous = approved_content(project_dir, store: store)
    if previous == current
      puts "#{mounts_file(project_dir)} is already approved, unchanged."
      return 0
    end

    puts(previous ? "#{mounts_file(project_dir)} changed since you approved it (- removed, + added):"
                  : "#{mounts_file(project_dir)} has never been approved. It requests:")
    puts
    approval_diff(previous, current, color: $stdout.tty?).each { |l| puts "  #{l}" }
    puts
    print "Approve? [y/N] "
    unless %w[y yes].include?(input.gets.to_s.strip.downcase)
      puts "Not approved."
      return 1
    end

    folder = project_approvals(project_dir, store: store)
    FileUtils.mkdir_p(folder)
    FileUtils.chmod(0o700, store) rescue nil
    # The content, not an empty marker: it is what a later diff compares against.
    # Written even when an older approval holds the same text, so it becomes
    # the newest file again.
    File.write(File.join(folder, digest), current)
    Dir.glob(File.join(folder, "*")).sort_by { |f| File.mtime(f) }.reverse.drop(APPROVALS_KEPT).each { |f| File.delete(f) }
    puts "Approved. Any edit to the file will ask again."
    puts "internet: lines apply now, running sessions included; everything else at the next launch."
    0
  end

  # Copies a worktree's .sandbox-mounts over its main checkout's, for a change
  # worth keeping that is not committed (or the file is not tracked). Only an
  # approved file: promoting is no way around reading it. Since approval follows
  # the content, the main checkout is approved as soon as the copy lands.
  def promote_mounts!(worktree_dir, input: $stdin, store: APPROVAL_DIR)
    main = main_checkout(worktree_dir)
    unless main
      warn "#{worktree_dir} is not a linked worktree — nothing to promote to."
      return 1
    end
    unless File.exist?(mounts_file(worktree_dir))
      warn "#{worktree_dir} declares no mounts — nothing to promote."
      return 1
    end
    unless mounts_approved?(worktree_dir, store: store)
      warn "#{mounts_file(worktree_dir)} is not approved: run `sandbox-agent allow` first."
      return 1
    end
    current = File.read(mounts_file(worktree_dir))
    previous = File.exist?(mounts_file(main)) ? File.read(mounts_file(main)) : nil
    if previous == current
      puts "#{mounts_file(main)} already has this content."
      return 0
    end

    puts "#{mounts_file(main)} would become (- removed, + added):"
    puts
    approval_diff(previous, current, color: $stdout.tty?).each { |l| puts "  #{l}" }
    puts
    print "Promote? [y/N] "
    unless %w[y yes].include?(input.gets.to_s.strip.downcase)
      puts "Not promoted."
      return 1
    end

    File.write(mounts_file(main), current)
    puts "Promoted to #{main}."
    0
  end

  # A plain line diff: what the approved version had and the current one does not,
  # then the reverse. Not a real LCS diff — for a short declaration file, "gone"
  # and "added" is what you need to judge, and it needs no external tool.
  def diff_mount_lines(previous, current)
    old_lines = previous.lines.map(&:chomp)
    new_lines = current.lines.map(&:chomp)
    removed = old_lines - new_lines
    added = new_lines - old_lines
    lines = removed.reject(&:empty?).map { |l| "- #{l}" }
    lines += added.reject(&:empty?).map { |l| "+ #{l}" }
    lines.empty? ? ["(only blank lines or reordering changed)"] : lines
  end

  # diff_mount_lines against the last approval, or every line on a first one;
  # removals red and additions green when a terminal is watching.
  def approval_diff(previous, current, color:)
    lines =
      if previous
        diff_mount_lines(previous, current)
      else
        current.lines.map(&:chomp).reject { |l| l.strip.empty? }.map { |l| "+ #{l}" }
      end
    return lines unless color

    lines.map do |l|
      if l.start_with?("- ") then "\e[31m#{l}\e[0m"
      elsif l.start_with?("+ ") then "\e[32m#{l}\e[0m"
      else l
      end
    end
  end

  def require_mounts_approval!(project_dir, tool)
    return if mounts_approved?(project_dir)

    previous = approved_content(project_dir)
    current = File.read(mounts_file(project_dir))

    if previous
      warn "#{mounts_file(project_dir)} changed since you approved it."
      warn ""
      warn "What changed (- was approved, + is new):"
      warn ""
      approval_diff(previous, current, color: $stderr.tty?).each { |line| warn "  #{line}" }
    else
      warn "#{mounts_file(project_dir)} has never been approved."
      warn ""
      warn "It requests:"
      warn ""
      parse_sandbox_mounts(project_dir, ENV.fetch("HOME")).each { |m| warn "  #{m[:mode]}:#{m[:path]}" }
    end
    warn ""
    warn "This file lives in the project, so an agent may have edited it to grant"
    warn "itself new access. Read the above, then run:"
    warn ""
    warn "  sandbox-agent allow #{project_dir}"
    warn ""
    warn "(#{tool} refuses to start until you do.)"
    exit 1
  end

  # --- Invariants ----------------------------------------------------------
  #
  # What no launch may grant, whoever asks: this code, a .sandbox-mounts you
  # approved, or a later edit that "just re-adds one mount" to fix a tool.
  # Checked on the final bwrap arguments right before every launch, so a
  # regression stops the sandbox instead of quietly widening it, and tested in
  # tests/sandbox_invariants_test.rb.
  #
  # This is not the denylist the "Mount approval" comment above warns against.
  # Approval stays the control for what a project may request; this is a short
  # list of things that are never right, held against the code drifting. Add a
  # rule only once the lockdown behind it has landed and daily work still runs —
  # see PENDING at the top of this file for the ones waiting.

  # Granting any of these, or a directory holding one, hands over the host.
  def forbidden_paths(home, uid)
    [
      "#{home}/.ssh",            # keys
      "#{home}/.gnupg",          # private keys
      "#{home}/.password-store", # every secret, once the key is unlocked
      "/run/user/#{uid}/gnupg",  # the host gpg-agent: decrypts with no key file
      "/run/user/#{uid}/bus",    # session D-Bus: the Secret Service API
      "/run/user/#{uid}/keyring",
      "/run/docker.sock",        # root on the host
      "/var/run/docker.sock",
    ]
  end

  # Host daemons that act for any client that connects. A read-only mount does
  # not stop a connect(), so their socket dirs must be hidden, not just
  # read-only: a watchman trigger, a bloop run, a JetBrains or Zed IPC call, the
  # keyring's control socket would each act on the host for the agent. Found by
  # listing the sockets under the mounted dirs; a glob for names that vary.
  HOST_DAEMON_DIRS = %w[
    .local/state/watchman
    .local/share/scalacli/bloop
    .local/share/zed
    .cache/scalacli/bsp-sockets
    .cache/JetBrains
    .cache/keyring-*
    .cache/biome
    .cache/pgls
    .codex/ipc
    .codex/app-server-daemon
    .omp/run
  ].freeze

  def host_daemon_dirs(home)
    HOST_DAEMON_DIRS.flat_map do |dir|
      dir.include?("*") ? Dir.glob(File.join(home, dir)) : [File.join(home, dir)]
    end
  end

  # sandbox-agent's own state, all of it in one directory that no sandbox
  # mounts (bar its own network log, read-only): approvals, the internet
  # allowlist, network logs, the herdr-hub registry. Whoever writes there
  # approves their own mounts and hosts, so it is never writable from inside.
  def own_state_paths(home) = ["#{home}/.sandbox-agent"]

  # What the desktop runs on the host, outside any sandbox: the native
  # messaging hosts Chrome starts for an extension and the manifests that name
  # them, the extensions GNOME Shell runs inside itself, the IDEs' extensions. Writing any of
  # them is running code on the host, so none is ever writable from inside.
  # quota-gauges installs into each (quota_gauges/install.py).
  def host_run_paths(home) = [
    "#{home}/.local/lib/quota-gauges",
    "#{home}/.config/google-chrome/NativeMessagingHosts",
    "#{home}/.local/share/gnome-shell/extensions",
    # Electron IDEs: extensions, tasks, settings naming commands.
    "#{home}/.vscode",
    "#{home}/.config/Code",
    "#{home}/.devin",
    "#{home}/.config/Devin",
    "#{home}/.codeium",
  ]

  # Toolchains the host builds and runs with: compilers, interpreters and the
  # libraries they load (the cabal store, gems, global npm packages). A sandbox
  # that wrote one would plant code in whatever the host runs next. A launch
  # mounting one writable is refused: copy: gives a sandbox its own instead.
  def host_toolchain_paths(home) = [
    "#{home}/.ghcup",
    "#{home}/.config/cabal",
    "#{home}/.local/state/cabal",
    "#{home}/.rbenv",
    "#{home}/.bundle",
    "#{home}/.nvm",
    "#{home}/go",                 # GOPATH: gopls and `go install`ed tools, the module cache
    "#{home}/.asdf",
    "#{home}/.moon",
    "#{home}/.cargo",             # build.rs runs from registry/src, unverified
    "#{home}/.rustup",
    "#{home}/.gradle",            # its distributions, plugin jars
    "#{home}/.hex",
    "#{home}/.mix",
    "#{home}/.elm",
    "#{home}/.bun",
    "#{home}/.local/share/.burrito",
  ]

  # Caches the host runs code from, hidden behind a private tmpfs even inside
  # the sandboxes' own ~/.cache: opencode reuses the npm packages it installed
  # there (formatters, plugins) with no integrity check, so one sandbox must
  # not leave them for the next either.
  def host_code_caches(home) = ["#{home}/.cache/opencode"]

  # --- Agents ----------------------------------------------------------------
  #
  # The agents' own dirs come through writable: they write sessions, history,
  # tokens as they run. But the host runs the same agents from the same dirs,
  # so a few entries in them are code the host runs: the binaries, hooks,
  # skills, plugins, extensions, and the config that names commands (hooks,
  # MCP servers, a status line). Writable, any of them runs a sandbox's code
  # on the host the next time that agent starts there.
  #
  # AGENT_CODE is bound read-only over the writable dirs, last, so nothing
  # undoes it (and the invariants refuse a launch that would). The dirs
  # themselves are the repository's own homes, never the host's: see "Agent
  # homes" below.
  #
  # Self-update cannot work inside (the binaries are read-only): update on the
  # host. A missing entry is skipped, not created; a symlink cannot be bound
  # over, and a writable dir lets it be replaced: the launch warns, see
  # agent_symlinks.
  AGENT_CODE = %w[
    .local/share/claude
    .claude/hooks .claude/skills .claude/commands .claude/agents .claude/output-styles
    .claude/plugins .claude/CLAUDE.md .claude/statusline.rb
    .codex/AGENTS.md .codex/hooks.json .codex/herdr-agent-state.sh .codex/rules .codex/skills
    .codex/plugins .codex/packages .codex/prompts
    .agents
    .grok/bin .grok/downloads .grok/vendor .grok/bundled .grok/hooks .grok/disabled-hooks
    .grok/installed-plugins .grok/statusline.rb
    .pi/agent/bin .pi/agent/extensions .pi/agent/npm .pi/agent/scripts .pi/agent/skills
    .pi/agent/prompts .pi/agent/install .pi/agent/AGENTS.md
    .omp/natives .omp/plugins .omp/agent/extensions .omp/agent/mcp.json
    .kimi-code/bin
    .vibe/agents .vibe/skills .vibe/prompts
    .prime/agent/extensions .prime/agent/kernel-venv
    .gemini/config/plugins .gemini/config/skills .gemini/config/rules .gemini/config/hooks.json
    .gemini/config/mcp_config.json .gemini/antigravity-cli/skills
    .wakatime
  ].freeze

  # What wakatime-cli writes beside itself: its offline queue (the host sends
  # it later), its own state. Logs go to the sandbox's /tmp.
  WAKATIME_STATE = %w[offline_heartbeats.bdb ai-timestamps wakatime-internal.cfg wakatime-internal-ai-parsing.json].freeze

  def agent_code_paths(home) = AGENT_CODE.map { |entry| File.join(home, entry) }

  # Entries a sandbox could replace, the host then running the replacement.
  # Inside an agent home, a link is the home's own copy (see "Agent homes").
  def agent_symlinks(home)
    homes = AGENT_HOMES.map { |dir| File.join(home, dir, "") }
    agent_code_paths(home).select { |path| File.symlink?(path) && homes.none? { |h| path.start_with?(h) } }
  end

  # Binds each existing AGENT_CODE entry read-only, and its writable state
  # back where one lives inside it.
  def protect_agent_code!(args, home)
    agent_code_paths(home).each do |path|
      next if File.symlink?(path) || !File.exist?(path)

      args.push(*ro(path))
    end
    WAKATIME_STATE.each do |entry|
      path = File.join(home, ".wakatime", entry)
      args.push(*rw(path)) if File.exist?(path) && !File.symlink?(path)
    end
    agent_symlinks(home).each do |path|
      warn "#{path.sub(home, "~")} is a symlink: a sandbox can replace it, and the host would run " \
           "the replacement. Point its users at #{File.realpath(path).sub(home, "~") rescue "its target"} instead, then remove it."
    end
  end

  # --- Agent homes ------------------------------------------------------------
  #
  # The agents' dirs hold every session they ever ran: transcripts, prompts,
  # history, of every project. Shared, any sandbox reads what the others did
  # (a benchmark run reads the review of its rivals, a worker reads another
  # client's code). So no sandbox ever sees the host's: each repository gets
  # its own home for each agent, persistent (--resume works), out of every
  # other sandbox's sight, bound at the agent's usual path.
  #
  # The key is the repository (agent_key): a worktree git confirms belongs to
  # a main checkout shares its homes, so an orchestrator and its workers see
  # each other's sessions, as they did; two repositories never do.
  #
  # A repository's store holds two trees. home/ is the sandbox's: it writes
  # there as it likes, and the host never writes into it (a link planted
  # there would send the host's write anywhere). seed/ is the host's: at
  # every launch it takes the host's config (AGENT_SEED) and a few generated
  # files, and each entry is bound over home/ on its own, so a sandbox can
  # change what one holds, never what it is. A copy, never read back: a change
  # made inside is lost at the next launch. The host's agent code (AGENT_CODE)
  # comes in read-only on top.
  #
  # vibe is the exception: its home is the launch's own (bind_vibe_home!), the
  # seed's .vibe bound whole and writable, so that no sandbox changes what
  # another's vibe runs on (the model picked inside, its trust, its caches):
  # vibe saves its config by renaming a new file over it, which a file bound
  # on its own refuses (EBUSY), and a config in home/ would be every
  # worktree's. Only its sessions are the repository's (VIBE_SHARED).
  #
  # Credentials: only those that never rotate are copied (API keys). A refresh
  # token is single use: a copy refreshing it logs the host out. Claude logs
  # in with a long-lived token (`claude setup-token`) kept in
  # CLAUDE_OAUTH_TOKEN_FILE, given to every sandbox that does not start another
  # harness. vibe asks the host's sign-in for a 15-minute access token each
  # time it needs one (sandbox-vibe.rb). agy has a sign-in of the sandboxes'
  # own, made once by `sandbox-agent agy-login` and given like Claude's
  # (sandbox-agy.rb). Every other login (MCP servers, Codex by ChatGPT, grok,
  # kimi) is done once inside, per repository, and stays in its home.
  AGENT_HOMES = %w[
    .claude .codex .pi .grok .omp .prime .vibe .kimi .kimi-code .config/kimi .gemini .config/antigravity
  ].freeze

  AGENT_SEED = %w[
    .claude/settings.json .claude/keybindings.json .claude/memory .claude/rm-guard .claude/cc-plugin-buddy
    .codex/config.toml .codex/installation_id .codex/version.json
    .pi/agent/models.json .pi/agent/models-store.json .pi/agent/settings.json .pi/agent/keybindings.json
    .grok/config.toml .grok/agent_id
    .omp/agent/config.yml .omp/agent/models.yml .omp/install-id
    .prime/agent/models.json .prime/agent/settings.json .prime/agent/keybindings.json
    .vibe/config.toml .vibe/.env
    .kimi/config.toml .kimi/device_id
    .config/kimi/agents
    .gemini/antigravity-cli/keybindings.json
    .gemini/antigravity-cli/cache/onboarding.json
  ].freeze

  # vibe's home, the launch's own (bind_vibe_home!), and what it takes from
  # the repository's: its sessions, for --resume and for an orchestrator
  # reading its workers'.
  VIBE_HOME = ".vibe"
  VIBE_SHARED = %w[logs/session].freeze
  # vibe's trust file, written for the launch: see vibe_trust_for.
  VIBE_TRUST = ".vibe/trusted_folders.toml"

  # agy's settings, written for the launch: see agy_settings_for. Its first-run
  # screens cannot be passed inside, as they end by saving them: the host's
  # onboarding.json (AGENT_SEED), which says they were, skips them.
  AGY_SETTINGS = "#{SandboxAgy::DIR}/settings.json"

  # pi's and prime's auth.json: their API keys, never an OAuth login.
  API_KEY_AUTH = %w[.pi/agent/auth.json .prime/agent/auth.json].freeze

  # The harnesses that are not Claude: a sandbox starting one of them gets no
  # Claude login (a benchmark of another model has no use for it).
  OTHER_HARNESSES = %w[opencode opencode-free pi codex grok kimi vibe agy omp prime-agent].freeze

  # Other agents' data under the read-only ~/.local, hidden: sessions too.
  AGENT_DATA = %w[
    .local/share/opencode-free .local/share/crush .local/share/junie .local/share/devin .local/state/codex
  ].freeze

  # What Claude Code keeps in ~/.cache, every project's MCP logs among it: the
  # repository's own, like its homes.
  AGENT_CACHES = %w[.cache/claude .cache/claude-cli-nodejs].freeze

  def agent_homes_root(home) = File.join(sandbox_data_dir(home), "agents")

  # The repository a project belongs to: its main checkout for a worktree git
  # confirms (the worktree's gitdir points back at it), else the project
  # itself. A .git file a sandbox wrote cannot borrow another repository.
  #
  # The checks hold against a sandbox that wrote the project's .git and
  # anything else inside the project: the worktree's own git dir must be in
  # the main repository's worktrees/, by real paths, outside the project, and
  # name the project back.
  def agent_key(project_dir)
    git = File.join(project_dir, ".git")
    return project_dir unless File.file?(git)

    layout = git_layout(project_dir) or return project_dir
    git_dir, common = File.realpath(layout[:git_dir]), File.realpath(layout[:common_dir])
    return project_dir unless File.dirname(git_dir) == File.join(common, "worktrees")
    return project_dir if common.start_with?(File.join(File.realpath(project_dir), ""))
    return project_dir unless File.realpath(File.read(File.join(git_dir, "gitdir")).strip) == File.realpath(git)

    File.basename(common) == ".git" ? File.dirname(common) : common
  rescue SystemCallError
    project_dir
  end

  # One folder per repository: its path, readable, and a digest that keeps two
  # paths flattening alike apart.
  def agent_store(home, project_dir)
    key = agent_key(project_dir)
    name = "#{key.delete_prefix("/").tr("/", "-")}-#{Digest::SHA256.hexdigest(key)[0, 8]}"
    File.join(agent_homes_root(home), name)
  end

  def claude_oauth_token_file(home) = File.join(own_state_paths(home).first, "claude-oauth-token")

  # The long-lived token the sandboxes' Claude logs in with, or nil.
  def claude_oauth_token(home)
    token = File.read(claude_oauth_token_file(home)).strip
    token.empty? ? nil : token
  rescue SystemCallError
    nil
  end

  # The program a command line starts, past `env` and its VAR=value words.
  def harness_of(command)
    words = Array(command).drop_while { |word| File.basename(word) == "env" || word.match?(/\A\w+=/) }
    File.basename(words.first.to_s)
  end

  # The agents a command line names, shell strings included (agent-catalog
  # starts opencode as `sh -c 'exec opencode …'`).
  def harnesses_in(command)
    names = Array(command).flat_map { |word| word.split(/[\s;&|'"()]+/) }.map { |word| File.basename(word) }
    names & (OTHER_HARNESSES + ["claude"])
  end

  # An agent's login, unless the command runs other agents and not this one.
  # A command naming none (a layout script, an orchestrator) gets it.
  def login?(command, agent)
    named = harnesses_in(command)
    named.empty? || named.include?(agent)
  end

  def claude_login?(command) = login?(command, "claude")
  def agy_login?(command) = login?(command, "agy")

  # This launch's seed folder: its own, so two launches of one repository
  # never rebuild the other's (removed when the launch ends, see
  # remove_seed!; a crashed launch's, at a later one).
  def launch_seed(store) = File.join(store, "seed", "#{Process.pid}-#{Time.now.strftime("%Y%m%dT%H%M%S%N")}")

  def remove_seed!(seed)
    FileUtils.rm_rf(seed) if seed.include?("/seed/")
  end

  # Seeds of launches whose sandbox-agent is gone.
  def remove_stale_seeds!(store)
    Dir.glob(File.join(store, "seed", "*")).each do |dir|
      pid = File.basename(dir).to_i
      alive = pid.positive? && begin
        Process.kill(0, pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end
      FileUtils.rm_rf(dir) unless alive
    end
  end

  # The repository's home of each agent the host has, bound at the agent's
  # path, then each seed entry over it, from this launch's seed folder; vibe's
  # home, the launch's own (bind_vibe_home!).
  def bind_agent_homes!(args, home, project_dir, store, seed, vibe: nil, agy_login: true)
    homes = File.join(store, "home")
    remove_stale_seeds!(store)
    AGENT_HOMES.each do |dir|
      next unless File.directory?(File.join(home, dir))
      next if dir == VIBE_HOME

      FileUtils.mkdir_p(File.join(homes, dir), mode: 0o700)
      args.push(*rw(File.join(homes, dir), File.join(home, dir)))
    end
    unplant_links!(homes)
    write_seed!(home, seed, project_dir, vibe: vibe, agy_login: agy_login).each do |entry|
      next if vibe_entry?(entry) # in vibe's home, bound whole

      args.push(*rw(File.join(seed, entry), File.join(home, entry)))
    end
    bind_vibe_home!(args, home, store, seed) if File.directory?(File.join(home, VIBE_HOME))
    link_seeds!(home, store)
  end

  def vibe_entry?(entry) = entry.start_with?("#{VIBE_HOME}/")

  # vibe's home: this launch's own, the seed's .vibe (its config, trust file
  # and .env, written there by write_seed!) bound whole and writable. vibe
  # saves there what it changes inside (a model picked, a folder trusted),
  # which no other sandbox sees, and the host never reads: it goes with the
  # seed at the launch's end (remove_seed!). Over it, from the repository's
  # home, its sessions (VIBE_SHARED); the host's agent code, read-only, comes
  # later (protect_agent_code!).
  def bind_vibe_home!(args, home, store, seed)
    own = File.join(seed, VIBE_HOME)
    FileUtils.mkdir_p(own)
    File.chmod(0o700, own)
    args.push(*rw(own, File.join(home, VIBE_HOME)))
    VIBE_SHARED.each do |entry|
      shared = own_dir!(File.join(store, "home"), File.join(VIBE_HOME, entry))
      next warn("~/#{VIBE_HOME}/#{entry}: not kept in this sandbox (not a folder in its home)") unless shared

      args.push(*rw(shared, File.join(home, VIBE_HOME, entry)))
    end
  end

  # A folder of a repository's home, made where it is missing, never through
  # a link: one a sandbox left on the way is removed (bwrap would follow it
  # anywhere). nil when something else stands there.
  def own_dir!(root, entry)
    FileUtils.mkdir_p(root, mode: 0o700) # the host's: a store's home/, never bound
    entry.split("/").reduce(root) do |path, part|
      path = File.join(path, part)
      File.unlink(path) if File.symlink?(path)
      Dir.mkdir(path, 0o700) unless File.exist?(path)
      return nil unless File.directory?(path) && !File.symlink?(path)

      path
    end
  rescue SystemCallError
    nil
  end

  # A link the sandbox left where a seed entry is bound (bwrap would fail on
  # it): removed, never followed. Only straight under an agent's dir, which
  # the sandbox cannot move: deeper, a parent could be a link itself. Not in
  # vibe's: nothing is bound over the repository's.
  def unplant_links!(homes)
    AGENT_SEED.reject { |entry| vibe_entry?(entry) }.each do |entry|
      top = AGENT_HOMES.find { |dir| entry.start_with?("#{dir}/") } or next
      first = File.join(homes, top, entry.delete_prefix("#{top}/").split("/").first)
      File.unlink(first) if File.symlink?(first)
    rescue SystemCallError => e
      warn "#{first}: #{e.message}"
    end
  end

  # The repository's own Claude caches, over the sandboxes' shared ~/.cache:
  # after it, or it would win.
  def bind_agent_caches!(args, home, store)
    AGENT_CACHES.each do |dir|
      own = File.join(store, "cache", File.basename(dir))
      FileUtils.mkdir_p(own, mode: 0o700)
      args.push(*rw(own, File.join(home, dir)))
    end
  end

  # Builds a seed folder from the host. Returns the entries it holds, for
  # binding. A seed folder is never bound whole, so its tree is the host's
  # alone, bar its .vibe: vibe's home for the launch (bind_vibe_home!), which
  # the host only removes.
  def write_seed!(home, seed, project_dir, vibe: nil, agy_login: true)
    entries = []
    AGENT_SEED.each do |entry|
      source = File.join(home, entry)
      next unless File.exist?(source) && !File.symlink?(source)
      next unless File.directory?(File.join(home, entry.split("/").first))

      dest = File.join(seed, entry)
      FileUtils.mkdir_p(File.dirname(dest))
      FileUtils.copy_entry(source, dest, true)
      entries << entry
    end
    API_KEY_AUTH.each do |entry|
      keys = api_keys(File.join(home, entry)) or next
      replace_file(File.join(seed, entry), JSON.generate(keys))
      entries << entry
    end
    entries |= seed_vibe_config!(home, seed, vibe) if vibe && File.directory?(File.join(home, ".vibe"))
    if File.directory?(File.join(home, ".vibe"))
      replace_file(File.join(seed, VIBE_TRUST), vibe_trust_for(project_dir))
      entries << VIBE_TRUST
    end
    if File.directory?(File.join(home, File.dirname(AGY_SETTINGS)))
      replace_file(File.join(seed, AGY_SETTINGS), agy_settings_for(home, project_dir))
      entries << AGY_SETTINGS
      if agy_login && (token = SandboxAgy.token(home))
        replace_file(File.join(seed, SandboxAgy::TOKEN), token)
        replace_file(File.join(seed, SandboxAgy::SESSION), "")
        entries.push(SandboxAgy::TOKEN, SandboxAgy::SESSION)
      end
    end
    if File.directory?(File.join(home, ".claude"))
      claude_json = File.join(seed, ".claude.json")
      replace_file(claude_json, claude_json_for(home, project_dir))
      entries << ".claude.json"
    end
    entries
  end

  # vibe's config.toml, taking its Mistral tokens from the host (see
  # sandbox-vibe.rb). vibe: {python:, socket:}, the socket as the sandbox
  # sees it. Without a sign-in on the host, the host's config as it is.
  def seed_vibe_config!(home, seed, vibe)
    source = File.join(home, ".vibe/config.toml")
    host = File.file?(source) && !File.symlink?(source) ? File.read(source) : ""
    config, reason = SandboxVibe.sandbox_config(vibe.fetch(:python), host, vibe.fetch(:socket))
    return (warn("vibe has no Mistral credential in this sandbox: #{reason}") || []) unless config

    replace_file(File.join(seed, ".vibe/config.toml"), config)
    [".vibe/config.toml"]
  end

  # The API keys of a pi-style auth.json (provider => {type, key}), or nil.
  def api_keys(path)
    return nil if File.symlink?(path) || !File.file?(path)

    JSON.parse(File.read(path)).select { |_, auth| auth.is_a?(Hash) && auth["type"] == "api_key" }
  rescue JSON::ParserError, SystemCallError
    nil
  end

  # The host's ~/.claude.json without the projects it lists (every one the host
  # opened), bar this repository's own (their MCP servers, allowed tools),
  # with this project trusted: a trust given inside never reaches the host, so
  # it would be asked at every launch. What Claude writes there inside lasts
  # for the launch: set it on the host to keep it.
  def claude_json_for(home, project_dir)
    host = begin
      JSON.parse(File.read(File.join(home, ".claude.json")))
    rescue SystemCallError, JSON::ParserError
      {}
    end
    host = {} unless host.is_a?(Hash)
    roots = [project_dir, agent_key(project_dir)].uniq
    projects = (host["projects"].is_a?(Hash) ? host["projects"] : {})
               .select { |dir, entry| entry.is_a?(Hash) && roots.any? { |r| dir == r || dir.start_with?(File.join(r, "")) } }
    projects[project_dir] = (projects[project_dir] || {}).merge("hasTrustDialogAccepted" => true)
    config = host.reject { |key, _| %w[projects githubRepoPaths].include?(key) }
    JSON.generate(config.merge("projects" => projects))
  end

  # vibe's trusted_folders.toml with this project trusted, and nothing else:
  # a sandbox's ~/.vibe is the launch's own, so the host's decisions never
  # reach it, and a trust given inside a worktree would be asked again in the
  # next one (vibe offers no "trust the repository" there: a worktree's .git
  # is a file). Like Claude's (claude_json_for). vibe compares resolved paths.
  # What vibe decides inside lasts for the launch, in its home.
  def vibe_trust_for(project_dir)
    dir = begin
      File.realpath(project_dir)
    rescue SystemCallError
      project_dir
    end
    "trusted = [#{JSON.generate(dir)}]\nuntrusted = []\n"
  end

  # agy's settings.json from the host's, trusting this project and nothing
  # else: not the folders the host trusts, whose names are other projects'.
  # Like Claude's (claude_json_for). agy saves its settings by renaming a new
  # file over this one, which a file bound on its own refuses: a setting
  # changed inside lasts for the session, and agy says it could not save it.
  def agy_settings_for(home, project_dir)
    host = begin
      JSON.parse(File.read(File.join(home, AGY_SETTINGS)))
    rescue SystemCallError, JSON::ParserError
      {}
    end
    host = {} unless host.is_a?(Hash)
    dir = begin
      File.realpath(project_dir)
    rescue SystemCallError
      project_dir
    end
    JSON.generate(host.merge("trustedWorkspaces" => [dir]))
  end

  # A new file put in place at once: a sandbox still running keeps the one it
  # has bound, and none ever reads a half-written one.
  def replace_file(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    tmp = "#{path}.#{Process.pid}.tmp"
    File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |f| f.write(content) }
    File.rename(tmp, path)
  end

  # Links the host has among the seed entries (a status line kept in a repo):
  # the same link, made in the home, where the sandbox may replace it. Made
  # only straight under an agent's dir, which the sandbox cannot move, and
  # never following what is there.
  def link_seeds!(home, store)
    (AGENT_SEED + [".claude/statusline.rb"]).uniq.reject { |entry| vibe_entry?(entry) }.each do |entry|
      source = File.join(home, entry)
      next unless File.symlink?(source) && entry.count("/") == 1

      link = File.join(store, "home", entry)
      next unless File.directory?(File.dirname(link)) && !File.symlink?(File.dirname(link))

      begin
        File.unlink(link)
      rescue Errno::ENOENT
        nil
      end
      File.symlink(File.readlink(source), link)
    rescue SystemCallError => e
      warn "#{entry}: not linked in this sandbox (#{e.message})"
    end
  end

  # --- ~/.cache ----------------------------------------------------------------
  #
  # NEVER mount the host's ~/.cache, or any part of it, writable. The host runs
  # code from all over it: codex's runtimes (node, python, git), the browsers
  # test tools download (puppeteer, playwright, selenium), build caches it
  # trusts (go-build, dune), package caches (uv, pip, yarn). A sandbox that
  # wrote there would run code on the host the next time any of them starts.
  #
  # Every sandbox gets this directory at ~/.cache instead: persistent, shared by
  # the sandboxes, never read by the host. A project that wants a part of the
  # host's warm declares copy:~/.cache/<it> (see "Copies"): host to sandbox
  # only, never the other way round.
  def sandbox_data_dir(home) = "#{home}/.local/share/sandbox-agent"
  def sandbox_cache_dir(home) = "#{sandbox_data_dir(home)}/cache"

  # The one part of the host's ~/.cache a sandbox may write: data the host only
  # parses, never runs. Claude Code's status line leaves the rate limits it saw
  # there, and token-recap reads them on the host.
  def shared_cache_data(home) = ["#{home}/.cache/claude-statusline"]

  # A .sandbox-mounts ro:/rw: line naming the host's ~/.cache or a part of it,
  # bar the shared data. (A parent of it mounted writable is the invariants' to
  # refuse.) copy: is the way to such a cache: see "Copies".
  def host_cache_line?(home, mount)
    host_cache = "#{home}/.cache"
    within = ->(path, dir) { path == dir || path.start_with?(File.join(dir, "")) }
    [mount[:path], mount[:target]].any? { |path| within.(path, host_cache) } &&
      shared_cache_data(home).none? { |data| within.(mount[:target], data) }
  end

  # --- Copies (copy:) ----------------------------------------------------------
  #
  # `copy:<host dir>` in .sandbox-mounts gives the sandboxes their own copy of a
  # host directory, mounted writable at the same path: a toolchain or a cache is
  # where its tools look for it, warm, and whatever a sandbox installs there
  # stays in the copy. The host never reads a copy, so nothing flows back: what
  # a sandbox installed reaches the host only when the user installs it there.
  # This is the one way a host toolchain may be writable (see Invariants).
  #
  # A copy follows the host. At every launch the host tree's manifest (names,
  # types, sizes, mtimes, modes, link targets; about a second for 300k files)
  # is digested, and each copy is a generation named after the digest it was
  # taken at:
  #
  #   ~/.local/share/sandbox-agent/copies/
  #     home-me-.tool/      one folder per host path, dashed like the approvals
  #       build.lock        held by the launch picking, building or deleting
  #       current           -> 3f2a…, the newest generation
  #       3f2a…/            a generation: the copy, bound at ~/.tool
  #       3f2a….lock        shared-locked by every sandbox running on it
  #
  # Host unchanged: the current generation is bound, with what sandboxes left
  # in it. Host changed: a new generation is copied beside it, then renamed
  # into place. A generation is never rewritten: a running sandbox keeps the
  # one it was launched with, untouched, and a generation no sandbox holds any
  # more is deleted by the next launch of that copy.
  #
  # Plain copies (cp -a, reflinked where the filesystem can), never hard links:
  # a sandbox writing a hard-linked file would write the host's.
  def copy_store(home) = "#{sandbox_data_dir(home)}/copies"

  # Copies every launch gets when the host has them: codex's runtime, which it
  # needs at start and does not download from inside.
  def default_copies(home) = ["#{home}/.cache/codex-runtimes/codex-primary-runtime"]

  CopyError = Class.new(StandardError)

  # The generation locks of this process's sandbox: open as long as it runs.
  HELD_COPY_LOCKS = []

  # Why `path` may not be copied, or nil. The copies sit on disk beside every
  # sandbox's data, so never what forbidden_paths guards, sandbox-agent's
  # state, nor its own data (a copy of the copies).
  def copy_refusal(home, uid, path)
    blocked = forbidden_paths(home, uid) + own_state_paths(home) + [sandbox_data_dir(home)]
    hit = blocked.find { |dir| exposes?(path, dir) }
    hit && "copy:#{path} would copy #{hit}"
  end

  # What changes when anything under `root` is added, removed or rewritten.
  def tree_digest(root)
    out, err, status = Open3.capture3("find", root, "-printf", "%P\\t%y\\t%s\\t%T@\\t%m\\t%l\\0")
    raise CopyError, "cannot read #{root}: #{err.strip}" unless status.success?

    Digest::SHA256.hexdigest(out.b.split("\0".b).sort.join("\0"))[0, 16]
  end

  # The generation of `host_path`'s copy matching the host as it is now, built
  # if missing. Returns {dir:, lock:, built:}: bind `dir`, and keep `lock` open
  # for as long as the sandbox runs — closing it lets a later launch delete
  # the generation.
  def prepare_copy!(host_path, store:)
    source = File.realpath(host_path)
    raise CopyError, "copy: wants a directory: #{host_path}" unless File.directory?(source)

    digest = tree_digest(source)
    root = File.join(store, host_path.delete_prefix("/").tr("/", "-"))
    FileUtils.mkdir_p(root)
    File.open(File.join(root, "build.lock"), File::RDWR | File::CREAT) do |build|
      build.flock(File::LOCK_EX)
      gen = File.join(root, digest)
      built = !File.directory?(gen)
      build_generation!(source, gen) if built
      swap_current!(root, digest)
      lock = File.open("#{gen}.lock", File::RDWR | File::CREAT)
      lock.flock(File::LOCK_SH)
      remove_unused_generations!(root)
      { dir: gen, lock: lock, built: built }
    end
  rescue SystemCallError => e
    raise CopyError, "cannot copy #{host_path}: #{e.message}"
  end

  # Built aside, then renamed into place: never seen half done.
  def build_generation!(source, gen)
    tmp = "#{gen}.tmp-#{Process.pid}"
    warn "Copying #{source} for the sandboxes (new, or changed on the host)…"
    _, err, status = Open3.capture3("cp", "-a", "--reflink=auto", "--", source, tmp)
    unless status.success?
      remove_tree(tmp)
      raise CopyError, "cannot copy #{source}: #{err.strip}"
    end
    File.rename(tmp, gen)
  end

  def swap_current!(root, name)
    current = File.join(root, "current")
    return if File.symlink?(current) && File.readlink(current) == name

    tmp = "#{current}.tmp-#{Process.pid}"
    remove_tree(tmp)
    File.symlink(name, tmp)
    File.rename(tmp, current)
  end

  # Under build.lock, so no launch is picking a generation meanwhile: what is
  # not current and not shared-locked by a running sandbox goes, and so does
  # what a launch that died left half built.
  def remove_unused_generations!(root)
    current = File.readlink(File.join(root, "current"))
    Dir.children(root).each do |name|
      path = File.join(root, name)
      next unless File.exist?(path) || File.symlink?(path) # went with its generation

      if name.include?(".tmp-")
        remove_tree(path)
      elsif name.end_with?(".lock") && name != "build.lock" && !File.exist?(path.delete_suffix(".lock"))
        File.unlink(path)
      elsif File.directory?(path) && !File.symlink?(path) && name != current
        File.open("#{path}.lock", File::RDWR | File::CREAT) do |lock|
          next unless lock.flock(File::LOCK_EX | File::LOCK_NB)

          remove_tree(path)
          File.unlink(lock.path)
        end
      end
    rescue SystemCallError => e
      warn "Could not delete an old copy, kept: #{path} (#{e.message})"
    end
  end

  # A copy may hold read-only directories (module caches do): writable first.
  def remove_tree(path)
    return File.unlink(path) if File.symlink?(path)
    return unless File.exist?(path)

    system("chmod", "-R", "u+w", "--", path)
    FileUtils.rm_r(path)
  end

  # Binds the copy of `path` at `path`, its generation locked for as long as
  # this process lives. Raises CopyError.
  def bind_copy!(args, path, home)
    real = begin File.realpath(path) rescue path end
    refusal = copy_refusal(home, Process.uid, path) || copy_refusal(home, Process.uid, real)
    raise CopyError, refusal if refusal

    copy = prepare_copy!(path, store: copy_store(home))
    HELD_COPY_LOCKS << copy[:lock]
    # Under ~/.cache, its mount point goes in the sandboxes' own, where bwrap
    # looks for it.
    cache = File.join(home, ".cache", "")
    FileUtils.mkdir_p(File.join(sandbox_cache_dir(home), path.delete_prefix(cache))) if path.start_with?(cache)
    args.push(*rw(copy[:dir], path))
  end

  # The login keyring, under the read-only ~/.local. Encrypted, but a
  # gnome-keyring started inside (see KEYRING_SERVICES) would ask for the login
  # password on the sandbox's screen — and once given, serve every secret in it
  # to the agent.
  def keyring_files(home) = "#{home}/.local/share/keyrings"

  # With no session bus, a client wanting the Secret Service autolaunches a
  # private one inside (DISPLAY is set), which starts gnome-keyring from these
  # activation files. Masked, the bus answers "no such service" and the client
  # does without a keyring (Chrome falls back to its basic store).
  KEYRING_SERVICES = %w[
    org.freedesktop.secrets
    org.freedesktop.impl.portal.Secret
    org.gnome.keyring
    org.gnome.keyring.PrivatePrompter
    org.gnome.keyring.SystemPrompter
  ].map { |name| "/usr/share/dbus-1/services/#{name}.service" }.freeze

  FORBIDDEN_ENV = %w[SSH_AUTH_SOCK DBUS_SESSION_BUS_ADDRESS GPG_AGENT_INFO].freeze

  BIND_FLAGS = %w[--bind --ro-bind --dev-bind --bind-try --ro-bind-try --dev-bind-try].freeze

  # Is `path` the forbidden path itself, inside it, or a parent that contains it?
  def exposes?(path, forbidden)
    path == forbidden ||
      path.start_with?(File.join(forbidden, "")) ||
      forbidden.start_with?(File.join(path, ""))
  end

  # The flag of the last bind whose destination covers `path`, or nil: in bwrap
  # the last mount wins, a parent mounted later included.
  def effective_bind(args, path) = effective_mount(args, path, BIND_FLAGS)

  # The same, tmpfs included: what `path` really is inside.
  def effective_mount(args, path, flags = BIND_FLAGS + ["--tmpfs"])
    flag = nil
    args.each_with_index do |arg, i|
      next unless flags.include?(arg)

      dest = arg == "--tmpfs" ? args[i + 1] : args[i + 2]
      flag = arg if path == dest || path.start_with?(File.join(dest, ""))
    end
    flag
  end

  # Is `path` visible inside: last covered by a bind that is not a mask?
  def reachable?(args, path)
    source = nil
    args.each_with_index do |arg, i|
      next unless BIND_FLAGS.include?(arg) || arg == "--tmpfs"

      dest = arg == "--tmpfs" ? args[i + 1] : args[i + 2]
      next unless path == dest || path.start_with?(File.join(dest, ""))

      source = arg == "--tmpfs" ? nil : args[i + 1]
    end
    !source.nil? && source != "/dev/null"
  end

  # Git directories among the mounts: a mounted .git, or a mounted repository's.
  # Not a copy's: its .git is not one the host runs git in.
  def mounted_git_dirs(args, copies)
    args.each_with_index.filter_map do |arg, i|
      next unless BIND_FLAGS.include?(arg)
      next if args[i + 1].start_with?(File.join(copies, ""))

      dest = args[i + 2]
      if File.file?(File.join(dest, "HEAD")) && File.directory?(File.join(dest, "objects"))
        dest
      elsif File.directory?(File.join(dest, ".git"))
        File.join(dest, ".git")
      end
    end
  end

  def invariant_violations(args, home:, uid:, git_dirs: [], share_store: SHARE_DIR, copies: copy_store(home))
    violations = []
    writable_flags = %w[--bind --dev-bind --bind-try --dev-bind-try]

    # See "Shares": one share per mount, never a folder holding several.
    args.each_with_index do |arg, i|
      next unless BIND_FLAGS.include?(arg)

      src = args[i + 1]
      next unless exposes?(src, share_store)

      depth = src.delete_prefix(File.join(share_store, "")).split("/").size
      violations << "#{arg} #{src} exposes more than one share" unless src.start_with?(File.join(share_store, "")) && depth == 2
    end

    # See "Copies": writable, a generation and nothing else, never the store or
    # a copy's own folder (its locks, `current`).
    args.each_with_index do |arg, i|
      next unless writable_flags.include?(arg)

      src = args[i + 1]
      next unless exposes?(src, copies)

      depth = src.delete_prefix(File.join(copies, "")).split("/").size
      violations << "#{arg} #{src} is not one generation of a copy" unless src.start_with?(File.join(copies, "")) && depth == 2
    end
    forbidden = forbidden_paths(home, uid)

    args.each_with_index do |arg, i|
      next unless BIND_FLAGS.include?(arg)

      src = args[i + 1]
      next if src == "/dev/null" # a mask hides a path, it does not grant it

      # bwrap follows symlinks, so check where the source really lands too; a
      # copy holds what its host path did, and is bound at that path.
      real = begin File.realpath(src) rescue src end
      seen = [src, real]
      seen << args[i + 2] if src.start_with?(File.join(copies, ""))
      forbidden.each do |f|
        violations << "#{arg} #{src} exposes #{f}" if seen.any? { |path| exposes?(path, f) }
      end
    end

    args.each_with_index do |arg, i|
      next unless writable_flags.include?(arg)

      src = args[i + 1]
      own_state_paths(home).each do |own|
        violations << "#{arg} #{src} makes #{own} writable" if exposes?(src, own)
      end
      host_run_paths(home).each do |run|
        violations << "#{arg} #{src} makes #{run} writable: the desktop runs what it holds" if exposes?(src, run)
      end
    end

    # On the bind sources, symlinks resolved: a copy's generation never lands
    # on the host's toolchain, whatever path it is bound at.
    host_toolchain_paths(home).each do |tool|
      real_tool = begin File.realpath(tool) rescue tool end
      # A writable bind of the tool, of a parent or of a part of it, unless a later
      # read-only bind covers that very spot.
      writable = args.each_with_index.any? do |arg, i|
        next false unless writable_flags.include?(arg)

        src = args[i + 1]
        real = begin File.realpath(src) rescue src end
        next false unless [src, real].product([tool, real_tool]).any? { |path, t| exposes?(path, t) }

        # Where it shows inside: the tool itself when a parent of it is bound,
        # else the destination (a part of it, or a symlink to it bound elsewhere).
        dest = args[i + 2]
        spot = tool.start_with?(File.join(dest, "")) ? tool : dest
        writable_flags.include?(effective_bind(args, spot))
      end
      next unless writable

      short = tool.sub(home, "~")
      violations << "#{tool} is writable: the host runs what it holds. Declare copy:#{short} (or ro:#{short}) in .sandbox-mounts"
    end

    args.each_cons(2) do |flag, name|
      violations << "--setenv #{name} hands over a host agent" if flag == "--setenv" && FORBIDDEN_ENV.include?(name)
    end
    host_daemon_dirs(home).each do |dir|
      flag = effective_mount(args, dir)
      violations << "#{dir} is reachable (#{flag}): its daemon runs commands on the host" if BIND_FLAGS.include?(flag)
    end
    host_code_caches(home).each do |dir|
      flag = effective_mount(args, dir)
      violations << "#{dir} is writable: the host runs code from it" if writable_flags.include?(flag)
    end
    # See "Agent homes": no sandbox sees the store of every repository, nor
    # more than one repository's.
    root = agent_homes_root(home)
    flag = effective_mount(args, root)
    violations << "#{root} is reachable (#{flag}): every repository's sessions" if flag && flag != "--tmpfs"
    stores = args.each_cons(2).filter_map do |arg, src|
      src.delete_prefix(File.join(root, "")).split("/").first if BIND_FLAGS.include?(arg) && src.start_with?(File.join(root, ""))
    end.uniq
    violations << "binds the agent homes of #{stores.size} repositories: #{stores.join(", ")}" if stores.size > 1
    # By where it lands, whatever its source (a copy: line, a .sandbox-mounts
    # line): an agent's dir is a home from the store, its data under ~/.local
    # hidden, Claude's caches the store's.
    last_mount = lambda do |path|
      found = nil
      args.each_with_index do |arg, i|
        next unless BIND_FLAGS.include?(arg) || arg == "--tmpfs"

        dest = arg == "--tmpfs" ? args[i + 1] : args[i + 2]
        found = [arg, arg == "--tmpfs" ? nil : args[i + 1]] if path == dest || path.start_with?(File.join(dest, ""))
      end
      found
    end
    from_store = ->(mount) { mount && mount[1].to_s.start_with?(File.join(root, "")) }
    (AGENT_HOMES.map { |dir| File.join(home, dir) }.select { |dir| File.directory?(dir) } +
     [File.join(home, ".claude.json")].select { |file| File.exist?(file) } +
     AGENT_CACHES.map { |dir| File.join(home, dir) }).each do |path|
      mount = last_mount.(path)
      next if mount.nil? || mount[0] == "--tmpfs" || from_store.(mount)

      violations << "#{path} is not this repository's own (#{mount.join(" ")}): see \"Agent homes\""
    end
    AGENT_DATA.map { |entry| File.join(home, entry) }.select { |dir| File.directory?(dir) }.each do |dir|
      mount = last_mount.(dir)
      next if mount.nil? || mount[0] == "--tmpfs"

      violations << "#{dir} is reachable (#{mount.join(" ")}): other agents' sessions"
    end
    # See "Agent homes": the host's never come through, bar their code
    # read-only (AGENT_CODE).
    host_homes = AGENT_HOMES.map { |dir| File.join(home, dir) } + [File.join(home, ".claude.json")]
    code = agent_code_paths(home)
    args.each_with_index do |arg, i|
      next unless BIND_FLAGS.include?(arg)

      src = args[i + 1]
      next if arg == "--ro-bind" && code.any? { |c| src == c || src.start_with?(File.join(c, "")) }

      real = begin File.realpath(src) rescue src end
      host_homes.each do |h|
        next unless [src, real].any? { |path| exposes?(path, h) }

        violations << "#{arg} #{src}: #{h} is the host's: its sessions are every project's"
      end
    end
    # See "Agents" (the state wakatime-cli writes beside itself apart).
    agent_code_paths(home).each do |path|
      next unless File.exist?(path) && !File.symlink?(path)
      next unless writable_flags.include?(effective_mount(args, path))

      violations << "#{path} is writable: the host runs the agent from it"
    end
    # See "~/.cache": by its source, wherever it is mounted inside.
    host_cache = "#{home}/.cache"
    args.each_with_index do |arg, i|
      next unless writable_flags.include?(arg)

      src = args[i + 1]
      next unless exposes?(src, host_cache)
      next if shared_cache_data(home).any? { |data| src == data || src.start_with?(File.join(data, "")) }

      violations << "#{arg} #{src} makes the host's ~/.cache writable: the host runs code from it"
    end
    violations << "#{keyring_files(home)} is reachable: the login keyring" if reachable?(args, keyring_files(home))
    KEYRING_SERVICES.each do |service|
      violations << "#{service} is not masked: a bus inside would start gnome-keyring" if reachable?(args, service)
    end

    # See "Git write access" above.
    (git_dirs + mounted_git_dirs(args, copies)).uniq.each do |git_dir|
      git_redirections(git_dir).each { |problem| violations << "#{problem} (check it, then remove it on the host)" }

      # A linked worktree's own metadata dir (it names its common dir): its
      # pointers and config.worktree. Elsewhere, the root itself: whatever is
      # created there, git on the host reads.
      linked = File.file?(File.join(git_dir, "commondir")) && File.basename(File.dirname(git_dir)) == "worktrees"
      entries = linked ? WORKTREE_POINTERS : ["", *GIT_HOST_CODE, *GIT_SWAPS]
      entries.each do |entry|
        path = entry.empty? ? git_dir : File.join(git_dir, entry)
        flag = effective_bind(args, path)
        violations << "#{path} is writable: the host runs what it names" if writable_flags.include?(flag)
      end
    end

    violations << "no --clearenv: the host environment would leak in" unless args.include?("--clearenv")
    violations << "no --unshare-net: the sandbox would share the host network" unless args.include?("--unshare-net")

    # PENDING 1: the toolchains not yet in host_toolchain_paths (~/.npm,
    # ~/.yarn, ~/.cargo, ~/.local/share...) join it once nothing needs them rw.

    violations.uniq
  end

  def check_invariants!(args, home: ENV.fetch("HOME"), uid: Process.uid, git_dirs: [])
    violations = invariant_violations(args, home: home, uid: uid, git_dirs: git_dirs)
    return if violations.empty?

    warn "sandbox-agent refuses to start: this launch would break a sandbox invariant."
    warn ""
    violations.each { |v| warn "  #{v}" }
    warn ""
    warn "See \"Invariants\" in sandbox-lib.rb and the \"Deliberately NOT granted\""
    warn "header in sandbox-agent before changing anything."
    exit 1
  end

  # Every bwrap argument, in the order bwrap needs — last mount wins, so the
  # ordering here is load-bearing, not stylistic.
  #
  # command  the executable that will run inside, when the caller knows it. Only
  #          used to resolve a symlinked launcher's target (a CLI whose binary
  #          lives beside the state it writes), so nil is fine.
  #
  # claude_login  give the sandbox Claude's long-lived token (see "Agent homes").
  # agy_login     give it the sandboxes' agy sign-in (sandbox-agy.rb).
  #
  # store  the repository's agent store (agent_store), computed once by the
  #        caller so the launch and its end agree; computed here when nil.
  # seed   this launch's seed folder (launch_seed), for the caller to remove
  #        at its end (remove_seed!); a new one when nil.
  # vibe   {python:, socket:}: vibe's Python on the host and the socket that
  #        serves the host's tokens (SandboxVibe), for the seeded config.toml;
  #        nil leaves vibe's config as the host has it.
  def build_base_args(project_dir, git_rw:, command: nil, extra_env: [], claude_login: true, agy_login: true,
                      store: nil, seed: nil, vibe: nil)
    # Before anything else: no sandbox may start while the host X server would
    # admit it.
    SandboxX11.close_host_display!

    # --- detect paths ---

    home = ENV.fetch("HOME")
    term = ENV.fetch("TERM", "xterm-256color")

    nvm_bin        = ENV["NVM_BIN"] || `bash -c 'source #{home}/.nvm/nvm.sh 2>/dev/null && echo -n "$NVM_BIN"'`
    nvm_bin        = nil if nvm_bin.empty?
    gitconfig      = "#{home}/.gitconfig"
    gitignore      = "#{home}/.gitignore"
    resolvconf_dir =
      if    Dir.exist?("/run/resolvconf")       then "/run/resolvconf"
      elsif Dir.exist?("/run/systemd/resolve")  then "/run/systemd/resolve"
      else  abort "Cannot find DNS resolver directory (/run/resolvconf or /run/systemd/resolve)"
      end

    # --- validate required paths ---

    require_dir!  project_dir,    "Project directory"
    require_file! gitconfig,      "Git config"
    require_dir!  resolvconf_dir, "DNS resolver"

    # --- build bwrap args ---

    args = []

    # System directories (read-only)
    args.push(*ro("/usr"), *ro("/lib"), *ro("/lib64"),
              *ro("/bin"), *ro("/sbin"), *ro("/etc"))
    args.push("--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp")

    # Chrome (and a lot of other tooling) wants /dev/shm. bwrap's --dev mounts a
    # minimal devtmpfs without it, so add an explicit tmpfs.
    args.push("--tmpfs", "/dev/shm")

    # Auto-mount Chrome/Chromium install dir so projects can drive a CDP browser
    # without per-project .sandbox-mounts entries.
    chrome_dir = detect_chrome_install_dir
    args.push(*ro(chrome_dir)) if chrome_dir

    # No host X11: neither /tmp/.X11-unix nor the cookie comes through, in any
    # mode. An X client can read keystrokes and type into host terminals; see
    # sandbox-x11.rb, and the private screen sandbox-agent provides instead. The
    # tmpfs /tmp leaves a sandbox-local Xvfb free to create its own socket.

    # IDE integration (an agent inside talking to an IDE on the host: diffs,
    # selection sharing) is deliberately unsupported. It runs over localhost
    # websockets on a port that changes at every IDE start, which a private
    # network would have to bridge, and the link is unsafe by nature anyway: the
    # IDE end can start an agent outside any sandbox. Not worth the plumbing.
    #
    # Hence no /tmp/claude-<uid> either. It was mounted for that, rw, which made
    # it one directory shared by every sandbox and the host's own Claude Code
    # (extracted skills, scripts). Each sandbox now gets its own, in its /tmp.

    # DNS
    args.push(*ro(resolvconf_dir))

    # Audio devices for OMP live/STT and direct-ALSA speech/dictation.
    # Must be --dev-bind: a plain --bind/--ro-bind mounts the nodes nodev, so every
    # open() of /dev/snd/control* fails and ALSA reports "no soundcards found"
    # (`arecord -l` empty, hw:/plughw: devices unusable). Only matters for the
    # direct-ALSA path — capture through the sound server below needs no device.
    snd_dir = "/dev/snd"
    args.push("--dev-bind", snd_dir, snd_dir) if File.directory?(snd_dir)

    # PulseAudio / PipeWire sockets. OMP's native Linux voice backend prefers
    # PulseAudio and falls back to ALSA; recorder CLIs use these sockets too.
    pulse_dir       = "/run/user/#{Process.uid}/pulse"
    pipewire_socket = "/run/user/#{Process.uid}/pipewire-0"
    args.push(*ro(pulse_dir))       if File.directory?(pulse_dir)
    args.push(*ro(pipewire_socket)) if File.exist?(pipewire_socket)

    # No D-Bus session socket and no keyring dir: both are the Secret Service (and
    # the keyring dir also holds an ssh agent). See the header — do not re-add.

    # Home: tmpfs overlay, then selective mounts
    args.push("--tmpfs", home)
    args.push(*ro(gitconfig))
    args.push(*ro(gitignore)) if File.exist?(gitignore)

    # Agent config/data directories
    local_dir = "#{home}/.local"
    claude_dir = "#{home}/.claude"
    args.push(*ro(local_dir))    if File.directory?(local_dir)
    # Every agent's home, ~/.claude.json too: the repository's own, never the
    # host's. See "Agent homes".
    store ||= agent_store(home, project_dir)
    bind_agent_homes!(args, home, project_dir, store, seed || launch_seed(store), vibe: vibe, agy_login: agy_login)
    # ~/.claude comes through rw, symlinks and all, so a statusline.rb linked out
    # to a repo dangles in every other project's sandbox. Mount the target ro --
    # the host runs this file on a timer, outside the sandbox. Skipped when it is
    # inside the project, already covered rw.
    statusline = "#{claude_dir}/statusline.rb"
    if File.symlink?(statusline)
      target = begin
        File.realpath(statusline)
      rescue SystemCallError
        nil
      end
      if target && !target.start_with?("#{project_dir}/")
        args.push(*ro(target))
      end
    end
    # Native Claude Code install: its launch lock lives under ~/.local, mounted
    # read-only above, so that one subtree is writable. Its versioned binaries
    # (~/.local/share/claude) stay read-only, the host runs them: no
    # self-update inside (DISABLE_AUTOUPDATER below), update on the host.
    claude_state_dir = "#{home}/.local/state/claude"
    args.push(*rw(claude_state_dir)) if File.directory?(claude_state_dir)
    # Kimi Code: ~/.kimi-code holds the binary plus OAuth locks, sessions and
    # logs, ~/.kimi config/credentials, ~/.config/kimi user agents: all homes.
    kimi_code_dir   = "#{home}/.kimi-code"
    # ~/.agents/skills holds the user-level skills that Kimi, Codex and the other
    # non-Claude CLIs read (herdr installs its own there): read-only, the host's
    # agents run their scripts (see "Agents"). Install skills on the host.
    opencode_cfg = "#{home}/.config/opencode"
    opencode_data = "#{home}/.local/share/opencode"
    opencode_state = "#{home}/.local/state/opencode"
    # The binary (V2 installs to ~/.opencode/bin). Read-only, always: the host
    # runs this very binary, so an agent that could write it would run code
    # outside the sandbox the next time opencode starts on the host. Its bin/
    # goes on PATH below so `opencode` resolves, like grok's.
    opencode_dir = "#{home}/.opencode"
    args.push(*ro(opencode_dir)) if File.directory?(opencode_dir)
    # OpenCode V2's host background service and TUI auto-load plugins from its
    # config dir: writable from a sandbox, a plugin is code execution outside
    # it, the same escape the mux sockets guard against. Config, agents and
    # herdr's integration files all load fine read-only.
    args.push(*ro(opencode_cfg)) if File.directory?(opencode_cfg)
    # The config home of the user's opencode-free wrapper (agent-lib's
    # opencode-free harness): the same plugins, so read-only for the same reason.
    opencode_free_cfg = "#{home}/.config-free"
    args.push(*ro(opencode_free_cfg)) if File.directory?(opencode_free_cfg)
    # The service registration, the session DB and the remembered-model state
    # (model.json) never cross a sandbox boundary: a sandbox session that saw
    # them would overwrite the host's registration and contend for its DB.
    # tmpfs keeps both writable — opencode crashes with EROFS creating its
    # lock files otherwise (mkdir .../locks/<hash>.lock) — while the session's
    # data stays ephemeral. sandbox-agent mounts a data dir seeded with the
    # credentials over this one: see seed_opencode_data.
    args.push("--tmpfs", opencode_data) if File.directory?(opencode_data)
    args.push("--tmpfs", opencode_state) if File.directory?(opencode_state)
    # pi: ~/.pi holds config/auth plus runtime state (sessions, logs), all written
    # at runtime — mount rw. pi is yolo by default.
    # (A home, see "Agent homes".)
    # Oh My Pi: ~/.omp holds config/auth plus runtime-written sessions, logs,
    # caches, extracted native addons, and daemon/browser state.
    # (A home, see "Agent homes".)

    # Prime Agent — a pi fork, so the same shape one directory over. ~/.prime/agent
    # is the config dir (auth.json, models.json, settings.json, keybindings.json)
    # and also holds everything written at runtime: sessions, session-leases,
    # session-artifacts, daemon-workers, logs, plus kernel-venv, the Python venv it
    # bootstraps for its IPython tool. ~/.prime/supervisor-owners sits one level up
    # (the daemon ownership registry), so bind the whole tree rw rather than just
    # the agent dir. PRIME_AGENT_CODING_AGENT_DIR relocates the agent dir; honour it
    # like ASDF_DATA_DIR is honoured, and pass it through below.
    prime_dir = "#{home}/.prime" # a home, see "Agent homes"
    prime_agent_dir = ENV["PRIME_AGENT_CODING_AGENT_DIR"]&.then { |d| File.expand_path(d) }
    args.push(*rw(prime_agent_dir)) if prime_agent_dir && File.directory?(prime_agent_dir)
    # Note what is deliberately NOT reachable here: prime-agent's daemon socket is
    # $TMPDIR/prime-agent-<uid>/daemon.sock, and that socket starts agent processes
    # for whoever holds it — the same escape the mux sockets below guard against.
    # The sandbox gets its own because /tmp is a tmpfs and TMPDIR is not passed
    # through, so the host daemon is simply not there. Mounting /tmp (or exporting
    # TMPDIR) would hand a sandboxed agent the host's daemon; don't.
    #
    # A private socket is only half of it. prime-agent runs its agents in a daemon
    # and tracks that daemon in three directories under ~/.prime, by raw PID and by
    # socket path — both of which are namespace-local here, since the sandbox has
    # its own PID namespace (--unshare-pid, below) and its own /tmp. Leave them
    # shared and a sandboxed daemon overwrites the *host's* bookkeeping with numbers
    # that mean nothing outside the sandbox:
    #
    #   supervisor-owners/    the daemon ownership registry. A sandbox claiming it
    #                         orphans the host's live supervisor, which then fails
    #                         every launch with "no longer owns its registry entry".
    #   agent/daemon-workers/ per-worker descriptors, likewise pid-keyed.
    #   agent/session-leases/ who currently holds a session. Worst of the three: a
    #                         namespaced pid can *alias a live host process* (a
    #                         leftover lease for "pid 124" matched a kernel thread),
    #                         so the staleness check never fires and the session
    #                         stays locked forever.
    #
    # One private tmpfs each fixes both directions at once — the host is protected,
    # and any number of sandboxes get fully independent daemons. Everything worth
    # sharing still is: auth.json, models.json, settings.json, keybindings.json,
    # sessions/, session-artifacts/ and the (expensive) kernel venv.
    %w[supervisor-owners agent/daemon-workers agent/session-leases].each do |sub|
      args.push("--tmpfs", "#{prime_dir}/#{sub}")
    end

    # grok (xAI): everything lives under one dir, ~/.grok — the binary itself
    # (~/.local/bin/grok symlinks into downloads/), config.toml, auth.json,
    # plus lock files, sessions, logs and worktrees.db written at runtime.
    # Mount rw. Its bin/ goes on PATH below so `grok` resolves even when the
    # ~/.local/bin symlink is absent.
    grok_dir = "#{home}/.grok" # a home, see "Agent homes"

    # vibe (Mistral): config.toml, history, logs, sessions and caches all live
    # under ~/.vibe, written at runtime — rw. The binary is a uv tool under
    # ~/.local, already ro. The OS keyring, where the host's sign-in lives, is
    # out of reach here by design: the seeded config.toml has vibe ask the
    # host for access tokens instead (sandbox-vibe.rb), so a vibe opened later
    # in another pane has them too.
    # (A home, see "Agent homes": the launch's own, bar its sessions.)

    # No Electron IDE (VS Code, Devin, Windsurf/codeium): their dirs hold the
    # extensions, tasks and settings the host's IDE runs, so they are never
    # mounted (see host_run_paths). An IDE started inside starts blank.

    # MoonBit toolchain (~/.moon): read-only, the host's IDE spawns
    # ~/.moon/bin/moon-lsp. A project whose builds write its registry declares
    # copy:~/.moon. Its bin/ is added to PATH below so the moon CLI and the
    # tools it shells out to (moonc, moonfmt, ...) resolve.
    moon_dir = "#{home}/.moon"
    args.push(*ro(moon_dir)) if File.directory?(moon_dir)

    # asdf version manager. The `asdf` binary lives in ~/.local/bin (already on
    # PATH), but its data dir (ASDF_DATA_DIR, default ~/.asdf) holds the plugins,
    # installs and shims the host runs: read-only, its shims/ on PATH below, and
    # ASDF_DATA_DIR passed through so a non-default location is honoured. A
    # project that installs versions from inside declares copy:~/.asdf.
    asdf_dir = ENV["ASDF_DATA_DIR"]&.then { |d| File.expand_path(d) } || "#{home}/.asdf"
    if File.directory?(asdf_dir)
      args.push(*ro(asdf_dir))
      # Older installs are a git clone, and so is every plugin: `asdf update` and
      # `asdf plugin update` run git there, on the host. See "Git write access".
      [asdf_dir, *Dir.glob(File.join(asdf_dir, "plugins", "*"))].each do |repo|
        bind_git_metadata!(args, repo, writable: false) if File.exist?(File.join(repo, ".git"))
      end
    end

    # Go toolchain + GOPATH, tracking whatever `go` is on the caller's PATH (see
    # detect_go_paths). Both read-only: the host runs the tools `go install` put
    # in GOPATH/bin (gopls, from the editor) and builds from its module cache
    # without verifying it again. The sandboxes build and install into a GOPATH
    # of their own under ~/.cache, warm from the host's module cache, read as a
    # file:// proxy: what comes through is checked against go.sum like a
    # download. GOCACHE (~/.cache/go-build) is the sandboxes' own too.
    go_paths = detect_go_paths
    go_env = {}
    if go_paths
      args.push(*ro(go_paths[:root])) if go_paths[:root] && File.directory?(go_paths[:root])
      if go_paths[:path] && File.directory?(go_paths[:path])
        args.push(*ro(go_paths[:path]))
        host_downloads = File.join(go_paths[:path], "pkg", "mod", "cache", "download")
        go_env["GOPROXY"] = ["file://#{host_downloads}", go_paths[:proxy] || "https://proxy.golang.org,direct"].join(",")
      end
      go_env["GOPATH"] = sandbox_gopath(home)
    end

    # bun: globally-installed CLIs (opencode, etc.) live under ~/.bun as standalone
    # binaries symlinked from ~/.bun/bin. Mount ro and add ~/.bun/bin to PATH below
    # so `bun`/`bunx` and bun-installed tools resolve (mirrors the nvm handling).
    bun_dir = "#{home}/.bun"
    args.push(*ro(bun_dir)) if File.directory?(bun_dir)

    # WakaTime: ~/.wakatime.cfg holds the api key (ro), ~/.wakatime the cli the
    # host's editors run: read-only, its offline queue and state writable (see
    # WAKATIME_STATE).
    wakatime_cfg = "#{home}/.wakatime.cfg"
    args.push(*ro(wakatime_cfg)) if File.exist?(wakatime_cfg)

    # Some host tools are symlinks back into the llm-tools repo, and they must still
    # resolve inside the sandbox: ~/.claude/statusline.rb, which Claude Code runs
    # there, the herdr-hub / herdr-tray / sandbox-agent entries in ~/.local/bin.
    # Mount the repo root ro for them.
    # Skipped when the project already covers the repo (it is the repo, or a
    # parent of it): the ro bind would land after the project's rw one and win.
    # A project inside the repo is fine — its rw bind comes later and wins.
    llm_tools_root = __dir__
    llm_tools_covered =
      project_dir == llm_tools_root ||
      llm_tools_root.start_with?("#{project_dir}/")
    args.push(*ro(llm_tools_root)) if File.directory?(llm_tools_root) && !llm_tools_covered

    # The sandboxes' own ~/.cache, never the host's: see "~/.cache".
    cache_dir = "#{home}/.cache"
    own_cache = sandbox_cache_dir(home)
    FileUtils.mkdir_p(own_cache)
    args.push(*rw(own_cache, cache_dir))
    shared_cache_data(home).each do |data|
      FileUtils.mkdir_p(data)
      args.push(*rw(data))
    end
    bind_agent_caches!(args, home, store)
    # Their mount points, made in the sandboxes' cache where bwrap finds them.
    host_code_caches(home).each do |dir|
      FileUtils.mkdir_p(File.join(own_cache, dir.delete_prefix(File.join(cache_dir, ""))))
      args.push("--tmpfs", dir)
    end
    # The copies, all projects' together, stay out of sight (a sandbox gets its
    # own at their host paths): an empty read-only tmpfs over the store.
    FileUtils.mkdir_p(copy_store(home))
    args.push("--tmpfs", copy_store(home), "--remount-ro", copy_store(home))
    # Every repository's agent homes, likewise: a sandbox gets its own at the
    # agents' paths (see "Agent homes").
    FileUtils.mkdir_p(agent_homes_root(home))
    args.push("--tmpfs", agent_homes_root(home), "--remount-ro", agent_homes_root(home))
    # Other agents' data under ~/.local, their sessions among it: see AGENT_DATA.
    AGENT_DATA.each do |entry|
      path = File.join(home, entry)
      args.push("--tmpfs", path) if File.directory?(path)
    end
    default_copies(home).each do |path|
      next unless File.directory?(path)

      begin
        bind_copy!(args, path, home)
      rescue CopyError => e
        warn "#{e.message}\n  (#{path} not copied: a tool needing it may offer to download it)"
      end
    end
    pictures_dir = "#{home}/Pictures"
    args.push(*ro(pictures_dir)) if File.directory?(pictures_dir)
    args.push(*rw(project_dir))
    bind_git_metadata!(args, project_dir, writable: git_rw)

    # Read .sandbox-mounts here rather than where it is applied further down: the
    # symlink check immediately below has to know what the project declared. The
    # mounts themselves are still pushed at the original point, so bwrap's
    # last-mount-wins ordering is untouched.
    declared_mounts = parse_sandbox_mounts(project_dir, home)

    # Symlinks leaving the project are reported, never mounted.
    #
    # They used to be bind-mounted rw automatically. That left .sandbox-mounts as
    # the only project-controlled input we validated, while a symlink — which an
    # agent can create just as easily, which needs no read access to its target, and
    # which git hides behind any ignore pattern lacking a trailing slash — granted
    # the same access with no check at all. Declaring them is the point: a grant you
    # can see in a diff. `sandbox-agent doctor` prints the lines to add.
    #
    # Note what this does and does not do: it withholds the mount the symlink used
    # to earn, it does not hide the target. Somewhere like ~/.local/share/... stays
    # readable through the blanket ro ~/.local mount — the link just stops silently
    # upgrading it to rw. Targets with no other mount covering them (~/.ssh and the
    # rest of the floor, under the tmpfs home) are simply not there.
    project_escaping_symlinks(project_dir, declared_mounts).reject { |s| s[:declared] }.each do |s|
      warn "Undeclared symlink target, not mounted: #{s[:name]} -> #{s[:target]}"
      warn "  declare it in .sandbox-mounts (rw: or ro:), or run: sandbox-agent doctor #{project_dir}"
    end

    # nvm (current Node version)
    if nvm_bin
      nvm_node_dir = File.dirname(nvm_bin) # e.g. .nvm/versions/node/v22.19.0
      args.push(*ro(nvm_node_dir)) if File.directory?(nvm_node_dir)
    end

    # --- Project-specific extra mounts (.sandbox-mounts) ---
    #
    # Parsed further up (the symlink check needs the declarations); applied here so
    # these land after the auto-mounts they are meant to override — a project's
    # `rw:~/.local/state/cabal` has to win over the blanket ro ~/.local above.
    #
    # The file lives in the project dir, which the agent can write to, so a
    # declaration is a request, not a grant: parse_sandbox_mounts drops anything the
    # floor forbids before we get here.
    extra_path_dirs = []
    declared_mounts.each do |mount|
      path = mount[:path]
      # ~/.cache is the sandboxes' own (see "~/.cache"): a line for the host's,
      # read or write, from before that, is dropped rather than refused.
      if %w[ro rw].include?(mount[:mode]) && host_cache_line?(home, mount)
        warn "~/.cache is this sandbox's own, never the host's; ignored: #{mount[:line]}"
        warn "  for a copy of it, writable and following the host: copy:#{mount[:line].split(':', 2).last.strip}"
        next
      end
      case mount[:mode]
      when "ro"   then args.push(*ro(path)) if File.exist?(path)
      when "rw"   then bind_rw_mount!(args, path, git_writable: git_rw) if File.exist?(path)
      when "copy"
        unless File.directory?(path)
          warn "Not a directory on the host, not copied: #{mount[:line]}"
          next
        end
        begin
          bind_copy!(args, path, home)
        rescue CopyError => e
          abort "#{e.message}\n  (from .sandbox-mounts: #{mount[:line]})"
        end
      when "path" then extra_path_dirs << path
      when "gpu"  then bind_gpu!(args, mount)
      when *NETWORK_MODES then nil # opened by sandbox-agent, see sandbox-network.rb
      else warn "Unknown mount mode '#{mount[:mode]}' in .sandbox-mounts: #{mount[:line]}"
      end
    end

    # --- no SSH, last word ---
    #
    # No keys and no agent reach the sandbox, so the client binaries are already
    # toothless; masking them anyway keeps the rule simple (there is no ssh in
    # here). /bin and /usr/bin are bound separately above, hence both paths.
    # Placed after .sandbox-mounts on purpose: in bwrap the last mount wins, so
    # nothing above can undo this.
    ssh_masks = %w[ssh scp sftp ssh-add ssh-agent ssh-keygen ssh-keyscan].flat_map do |name|
      %w[/usr/bin /bin /usr/local/bin].map { |dir| File.join(dir, name) }
    end
    ssh_masks.each { |path| args.push(*mask(path)) if File.exist?(path) }

    # Hidden behind a private tmpfs, which the same tool in the sandbox then
    # uses for its own daemon. Created first when its parent is mounted: a host
    # daemon started later would otherwise appear through that mount. See
    # HOST_DAEMON_DIRS.
    host_daemon_dirs(home).each do |dir|
      next unless File.directory?(File.dirname(dir))

      FileUtils.mkdir_p(dir)
      args.push("--tmpfs", dir)
    end

    # No keyring, last word too: see KEYRING_SERVICES.
    KEYRING_SERVICES.each { |service| args.push(*mask(service)) if File.exist?(service) }
    if File.directory?(File.dirname(keyring_files(home)))
      FileUtils.mkdir_p(keyring_files(home))
      args.push("--tmpfs", keyring_files(home))
    end

    # The agents' code read-only and their config private, last word too: see
    # "Agents".
    protect_agent_code!(args, home)

    # A private network: loopback only. The way out is the proxy sandbox-agent
    # runs on the host — see sandbox-network.rb.
    args.push("--unshare-net", "--unshare-pid", "--die-with-parent", "--chdir", project_dir)

    colorterm = ENV.fetch("COLORTERM", "truecolor")
    lang      = ENV.fetch("LANG", "en_US.UTF-8")

    path_dirs = [
      "#{home}/.local/bin",
      *extra_path_dirs,
      *(nvm_bin ? [nvm_bin] : []),
      *(File.directory?(moon_dir) ? ["#{moon_dir}/bin"] : []),
      *(File.directory?("#{kimi_code_dir}/bin") ? ["#{kimi_code_dir}/bin"] : []),
      *(File.directory?("#{grok_dir}/bin") ? ["#{grok_dir}/bin"] : []),
      *(File.directory?("#{opencode_dir}/bin") ? ["#{opencode_dir}/bin"] : []),
      *(File.directory?("#{asdf_dir}/shims") ? ["#{asdf_dir}/shims"] : []),
      *(go_paths ? [go_paths[:root], sandbox_gopath(home), go_paths[:path]].compact.map { |d| "#{d}/bin" } : []),
      *(File.directory?("#{bun_dir}/bin") ? ["#{bun_dir}/bin"] : []),
      "/usr/local/bin", "/usr/bin", "/bin",
    ].compact

    bind_command_symlink_target!(args, command, path_dirs) if command

    args.push("--clearenv",
              "--setenv", "HOME", home,
              "--setenv", "PATH", path_dirs.join(":"),
              "--setenv", "TERM", term,
              "--setenv", "COLORTERM", colorterm,
              "--setenv", "LANG", lang,
              *(ENV["EDITOR"] ? ["--setenv", "EDITOR", ENV["EDITOR"]] : []),
              *(!git_rw ? ["--setenv", "GIT_OPTIONAL_LOCKS", "0"] : []),
              # Claude's binaries are read-only here: see "Agents".
              "--setenv", "DISABLE_AUTOUPDATER", "1",
              # agy's too, under ~/.local: it would download an update it cannot install.
              "--setenv", "AGY_CLI_DISABLE_AUTO_UPDATE", "true",
              # Claude's login, never the host's refresh token: see "Agent homes".
              *(claude_login && claude_oauth_token(home)&.then { |token| ["--setenv", "CLAUDE_CODE_OAUTH_TOKEN", token] } || []),
              # gc and maintenance write at the root of .git, read-only here.
              "--setenv", "GIT_CONFIG_COUNT", "2",
              "--setenv", "GIT_CONFIG_KEY_0", "gc.auto", "--setenv", "GIT_CONFIG_VALUE_0", "0",
              "--setenv", "GIT_CONFIG_KEY_1", "maintenance.auto", "--setenv", "GIT_CONFIG_VALUE_1", "false",
              *(ENV["DISABLE_AUTO_COMPACT"] ? ["--setenv", "DISABLE_AUTO_COMPACT", "1"] : []),
              *(ENV["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] ? ["--setenv", "CLAUDE_CODE_DISABLE_AUTO_MEMORY", ENV["CLAUDE_CODE_DISABLE_AUTO_MEMORY"]] : []),
              *(ENV["XDG_RUNTIME_DIR"] ? ["--setenv", "XDG_RUNTIME_DIR", ENV["XDG_RUNTIME_DIR"]] : []),
              *(ENV["ASDF_DATA_DIR"] ? ["--setenv", "ASDF_DATA_DIR", ENV["ASDF_DATA_DIR"]] : []),
              *go_env.flat_map { |key, value| ["--setenv", key, value] },
              *(ENV["PRIME_AGENT_CODING_AGENT_DIR"] ? ["--setenv", "PRIME_AGENT_CODING_AGENT_DIR", ENV["PRIME_AGENT_CODING_AGENT_DIR"]] : []),
              *extra_env.flat_map do |pair|
                key, value = pair.split("=", 2)
                abort "Bad --setenv (want KEY=VALUE): #{pair}" if value.nil? || key.empty?
                ["--setenv", key, value]
              end)


    args
  end


  # opencode keeps its credentials in its database, and imports auth.json only
  # into a database it migrates, never into one it creates — so a sandbox's
  # fresh one would hold none, and offer no model. The host's opencode copies
  # its provider credentials into a data dir under `dir` instead, through a
  # pipe, never argv; its MCP logins stay behind, no MCP server being reachable
  # from a sandbox. Returns that data dir, or nil.
  def seed_opencode_data(dir, opencode: File.join(Dir.home, ".opencode", "bin", "opencode"))
    return unless File.executable?(opencode)

    exported, err, status = Open3.capture3("timeout", "20", opencode, "auth", "export", "--standalone")
    return warn("opencode credentials not seeded: #{err.strip}") unless status.success?

    credentials = JSON.parse(exported).reject { |credential| credential["integrationID"].to_s.start_with?("mcp_") }
    xdg = File.join(dir, "opencode")
    env = { "XDG_DATA_HOME" => File.join(xdg, "data"), "XDG_STATE_HOME" => File.join(xdg, "state") }
    _, err, status = Open3.capture3(env, "timeout", "20", opencode, "auth", "import", "--standalone",
                                    stdin_data: JSON.generate(credentials))
    return warn("opencode credentials not seeded: #{err.strip}") unless status.success?

    File.join(xdg, "data", "opencode")
  rescue JSON::ParserError => e
    warn("opencode credentials not seeded: #{e.message}")
  end

  # Moves a session's opencode data (seed_opencode_data) into the repository's
  # store before its folder goes: the host's tools read its sessions later
  # (pfm-bakeoff's collect). Returns where it went, or nil.
  #
  # Only the database's own files, and only regular ones: the folder was the
  # sandbox's to write, a link there is not followed.
  def keep_opencode_data!(dir, store)
    source = File.join(dir, "opencode", "data", "opencode")
    files = %w[opencode.db opencode.db-wal opencode.db-shm].map { |name| File.join(source, name) }
                                                         .select { |path| File.file?(path) && !File.symlink?(path) }
    return if files.empty?

    dest = File.join(store, "opencode-sessions", "#{Time.now.strftime("%Y%m%dT%H%M%S")}-#{File.basename(dir)}")
    target = File.join(dest, "data", "opencode")
    FileUtils.mkdir_p(target, mode: 0o700)
    files.each { |path| FileUtils.cp(path, target) }
    dest
  end

  # Run bwrap as a child instead of exec()ing it. exec() replaces this process
  # image, so no ensure hook fires and a caller's temp dir — with a live
  # multiplexer socket in it — is left behind on every launch.
  #
  # INT is ignored here: the multiplexer inside handles its own keys.
  def spawn_sandbox(args, cleanup_dir: nil, before_cleanup: nil)
    status = nil
    begin
      pid = spawn("bwrap", *args)
      trap("INT", "IGNORE")
      trap("TERM") { Process.kill("TERM", pid) rescue nil }
      _, status = Process.waitpid2(pid)
    ensure
      begin
        before_cleanup&.call
      rescue StandardError => e
        warn "Before removing #{cleanup_dir}: #{e.message}"
      end
      # Only ever a directory the caller created, never a glob.
      FileUtils.remove_entry(cleanup_dir) if cleanup_dir && File.directory?(cleanup_dir)
    end

    status.exitstatus || (status.termsig ? 128 + status.termsig : 1)
  end

end
