#!/usr/bin/env ruby
# Run: ruby tests/sandbox_git_test.rb

require "minitest/autorun"
require "tmpdir"
require_relative "../sandbox-lib"
require_relative "test_agent_homes_stub"

class SandboxGitTest < Minitest::Test
  include SandboxLib

  def setup
    @root = Dir.mktmpdir("sandbox-git-")
    @main = File.join(@root, "repo")
    git("init", "-q", @main)
    git("-C", @main, "commit", "-q", "--allow-empty", "-m", "init")
    @common = File.join(@main, ".git")
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def git(*args)
    system("git", "-c", "user.name=t", "-c", "user.email=t@t", *args, exception: true)
  end

  def add_worktree(name)
    path = File.join(@root, name)
    git("-C", @main, "worktree", "add", "-q", "-b", name, path)
    path
  end

  def args_for(project, writable:)
    args = rw(project)
    SandboxLib.bind_git_metadata!(args, project, writable: writable)
    args
  end

  # The flag of the last bind covering `path`: bwrap's last mount wins.
  def mode(args, path) = SandboxLib.effective_bind(args, path)

  def test_read_only_git_stays_read_only
    args = args_for(@main, writable: false)
    assert_equal "--ro-bind", mode(args, File.join(@common, "objects"))
    assert_equal "--ro-bind", mode(args, File.join(@common, "refs"))
  end

  # A main checkout keeps HEAD and the index at the root of .git, beside the
  # commondir a sandbox must never create: its .git stays read-only, asked or not.
  def test_a_main_checkout_s_git_stays_read_only_even_when_writable_is_asked
    args = nil
    _, err = capture_io { args = args_for(@main, writable: true) }
    assert_equal "--ro-bind", mode(args, File.join(@common, "objects"))
    assert_equal "--ro-bind", mode(args, File.join(@common, "index"))
    assert_match(/read-only/, err)
  end

  def test_a_worktree_can_commit
    mine = add_worktree("mine")
    args = args_for(mine, writable: true)
    assert_equal "--bind", mode(args, File.join(@common, "objects", "ab"))
    assert_equal "--bind", mode(args, File.join(@common, "refs", "heads", "mine"))
    assert_equal "--bind", mode(args, File.join(@common, "logs", "HEAD"))
    assert_equal "--bind", mode(args, File.join(@common, "worktrees", "mine", "index"))
  end

  # Anything new at the root of the common dir is read by git on the host: a
  # commondir there points it at a config the agent wrote (core.fsmonitor runs
  # on the next `git status`). Only history is writable.
  def test_a_worktree_s_common_dir_root_is_read_only
    mine = add_worktree("mine")
    args = args_for(mine, writable: true)
    %w[commondir gitdir packed-refs config hooks info anything-new].each do |entry|
      assert_equal "--ro-bind", mode(args, File.join(@common, entry)), entry
    end
  end

  # refs/replace swaps what a reviewed SHA delivers (git archive, checkout);
  # objects/info/alternates adds objects from a directory the agent writes.
  def test_a_worktree_cannot_replace_objects
    mine = add_worktree("mine")
    args = args_for(mine, writable: true)
    assert_equal "--ro-bind", mode(args, File.join(@common, "refs", "replace"))
    assert_equal "--ro-bind", mode(args, File.join(@common, "objects", "info", "alternates"))
  end

  # The worktree's own commondir and gitdir say where git finds the common dir.
  def test_a_worktree_s_own_pointers_are_read_only
    mine = add_worktree("mine")
    args = args_for(mine, writable: true)
    own_dir = File.join(@common, "worktrees", "mine")
    %w[commondir gitdir config.worktree].each do |entry|
      assert_equal "--ro-bind", mode(args, File.join(own_dir, entry)), entry
    end
  end

  def test_a_worktree_writes_its_own_metadata_only
    mine = add_worktree("mine")
    other = add_worktree("other")
    args = args_for(mine, writable: true)
    own_dir = File.join(@common, "worktrees", "mine")
    assert_equal "--bind", mode(args, File.join(own_dir, "HEAD"))
    assert_equal "--bind", mode(args, File.join(own_dir, "index"))
    assert_equal "--ro-bind", mode(args, File.join(own_dir, "config.worktree"))
    assert_equal "--ro-bind", mode(args, File.join(@common, "worktrees", "other", "HEAD"))
    assert_equal "--ro-bind", mode(args, File.join(@common, "config"))
    refute_nil other
  end

  # The .git file of a worktree says where its metadata lives: pointed at a
  # directory the agent wrote, it brings that directory's config along.
  def test_a_worktree_git_file_is_read_only
    mine = add_worktree("mine")
    args = args_for(mine, writable: true)
    assert_equal "--ro-bind", mode(args, File.join(mine, ".git"))
  end

  # A linked worktree's own metadata dir holds no config, hooks or info of its
  # own: git reads only its config.worktree there.
  def test_a_protected_worktree_passes_with_both_of_its_git_dirs
    mine = add_worktree("mine")
    own_dir = File.join(@common, "worktrees", "mine")
    args = ["--clearenv", "--unshare-net", *args_for(mine, writable: true)]
    assert_empty SandboxLib.invariant_violations(args, home: @root, uid: 1000, git_dirs: [@common, own_dir])
  end

  def test_a_writable_worktree_config_is_a_violation
    mine = add_worktree("mine")
    own_dir = File.join(@common, "worktrees", "mine")
    args = ["--clearenv", "--unshare-net", *args_for(mine, writable: true), *rw(File.join(own_dir, "config.worktree"))]
    refute_empty SandboxLib.invariant_violations(args, home: @root, uid: 1000, git_dirs: [@common, own_dir])
  end

  def test_unprotected_writable_git_is_a_violation
    args = ["--clearenv", "--unshare-net", *rw(@main)]
    violations = SandboxLib.invariant_violations(args, home: @root, uid: 1000, git_dirs: [@common])
    assert_match(/config/, violations.join("\n"))
  end

  def test_protected_writable_git_passes
    args = ["--clearenv", "--unshare-net", *args_for(@main, writable: false)]
    assert_empty SandboxLib.invariant_violations(args, home: @root, uid: 1000, git_dirs: [@common])
  end

  # A later mount of a parent directory undoes the protection beneath it.
  def test_a_later_parent_mount_is_a_violation
    args = ["--clearenv", "--unshare-net", *args_for(@main, writable: false), *rw(@root)]
    refute_empty SandboxLib.invariant_violations(args, home: @root, uid: 1000, git_dirs: [@common])
  end

  # A repository found among the mounts is checked even when nobody named it.
  def test_a_mounted_repository_is_found
    args = ["--clearenv", "--unshare-net", *rw(@main)]
    refute_empty SandboxLib.invariant_violations(args, home: @root, uid: 1000)
  end

  # The invariants hold the same line as protect_git_dir!: a writable root of
  # the common dir is refused, whatever else is protected beneath it.
  def test_a_writable_common_dir_root_is_a_violation
    mine = add_worktree("mine")
    own_dir = File.join(@common, "worktrees", "mine")
    args = ["--clearenv", "--unshare-net", *args_for(mine, writable: true), *rw(@common),
            *SandboxLib::GIT_HOST_CODE.flat_map { |e| File.exist?(File.join(@common, e)) ? ro(File.join(@common, e)) : [] }]
    assert_match(/#{Regexp.escape(@common)} is writable/, SandboxLib.invariant_violations(args, home: @root, uid: 1000, git_dirs: [@common, own_dir]).join("\n"))
  end

  def test_a_writable_replace_ref_dir_is_a_violation
    mine = add_worktree("mine")
    own_dir = File.join(@common, "worktrees", "mine")
    args = ["--clearenv", "--unshare-net", *args_for(mine, writable: true), *rw(File.join(@common, "refs"))]
    assert_match(/refs\/replace is writable/, SandboxLib.invariant_violations(args, home: @root, uid: 1000, git_dirs: [@common, own_dir]).join("\n"))
  end

  # A commondir already planted (by a sandbox from before this fix) is found at
  # launch: the git_layout itself follows it, so it must be refused, not used.
  def test_a_planted_commondir_in_a_main_checkout_is_a_violation
    File.write(File.join(@common, "commondir"), "/tmp/elsewhere\n")
    violations = SandboxLib.invariant_violations(["--clearenv", "--unshare-net"], home: @root, uid: 1000, git_dirs: [@common])
    assert_match(/commondir/, violations.join("\n"))
  end

  def test_a_worktree_commondir_pointing_elsewhere_is_a_violation
    add_worktree("mine")
    add_worktree("other")
    File.write(File.join(@common, "worktrees", "other", "commondir"), "/tmp/elsewhere\n")
    violations = SandboxLib.invariant_violations(["--clearenv", "--unshare-net"], home: @root, uid: 1000, git_dirs: [@common])
    assert_match(%r{worktrees/other/commondir}, violations.join("\n"))
  end

  def test_genuine_worktree_commondirs_pass
    add_worktree("mine")
    own_dir = File.join(@common, "worktrees", "mine")
    assert_empty SandboxLib.invariant_violations(["--clearenv", "--unshare-net"], home: @root, uid: 1000, git_dirs: [@common, own_dir])
  end

  # The real thing: inside bwrap, with these mounts, a worktree commits, and
  # nothing new can appear at the root of the common dir.
  def test_inside_bwrap_a_worktree_commits_and_cannot_plant_a_commondir
    skip "bwrap not installed" unless system("which bwrap > /dev/null 2>&1")
    mine = add_worktree("mine")
    system_ro = %w[/usr /lib /lib64 /bin /sbin /etc].select { |d| File.exist?(d) }.flat_map { |d| ro(d) }
    args = [*system_ro, "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp", *args_for(mine, writable: true),
            "--setenv", "HOME", "/tmp", "--chdir", mine]
    script = <<~SH
      set -e
      g() { git -c user.name=t -c user.email=t@t -c gc.auto=0 "$@"; }
      echo hi > file && g add file && g commit -qm in-sandbox
      g checkout -q -b side && g checkout -q mine && g merge -q side
      echo more > file && g stash -q && g stash pop -q && g commit -qam more
      # Deleting a branch locks packed-refs, at the root: done on the host.
      if g branch -qD side 2>/dev/null; then echo DELETED; exit 1; fi
      if echo /tmp > "#{@common}/commondir" 2>/dev/null; then echo PLANTED; exit 1; fi
      if echo /tmp > "#{@common}/worktrees/mine/commondir" 2>/dev/null; then echo PLANTED; exit 1; fi
      if g replace HEAD HEAD~1 2>/dev/null; then echo REPLACED; exit 1; fi
    SH
    out, status = Open3.capture2e("bwrap", *args, "--", "sh", "-c", script)
    assert status.success?, out
    assert_equal "more", `git -C #{mine} log -1 --format=%s`.strip
    refute File.exist?(File.join(@common, "commondir"))
  end

  # gc and maintenance would write at the read-only root, and fail noisily.
  def test_a_launch_turns_auto_gc_off
    def SandboxX11.close_host_display!; end
    args = SandboxLib.build_base_args(@main, git_rw: false)
    env = args.each_cons(3).select { |flag, _, _| flag == "--setenv" }.to_h { |_, k, v| [k, v] }
    pairs = (0...env.fetch("GIT_CONFIG_COUNT").to_i).to_h { |i| [env["GIT_CONFIG_KEY_#{i}"], env["GIT_CONFIG_VALUE_#{i}"]] }
    assert_equal({ "gc.auto" => "0", "maintenance.auto" => "false" }, pairs)
  end
end
