# frozen_string_literal: true

require "minitest/autorun"
require_relative "../sandbox-lib"
require_relative "test_agent_homes_stub"

# gpu:/dev/dri/renderD* in .sandbox-mounts, see SandboxLib.bind_gpu!.
class SandboxGpuTest < Minitest::Test
  NODE = Dir.glob("/dev/dri/renderD*").min

  def gpu(path) = { mode: "gpu", path: path, line: "gpu:#{path}" }

  def test_only_a_render_node_is_mounted
    %w[/dev/null /dev/dri/card1 /dev/dri/renderD999 /tmp].each do |path|
      args = []
      _, err = capture_io { SandboxLib.bind_gpu!(args, gpu(path)) }
      assert_empty args, path
      assert_match(/not mounted/, err, path)
    end
  end

  def test_a_render_node_comes_with_its_sysfs_device_read_only
    skip "no GPU render node here" unless NODE

    args = []
    SandboxLib.bind_gpu!(args, gpu(NODE))
    assert_equal ["--dev-bind", NODE, NODE], args.first(3)
    assert_equal "--ro-bind", args[3]
    assert args[4].start_with?("/sys/devices/")
    assert_equal "--symlink", args[6]
    assert args.last.start_with?("/sys/dev/char/")
  end

  def test_no_launch_has_a_gpu_unless_asked
    Dir.mktmpdir("gpu-project-") do |project|
      args = SandboxLib.build_base_args(project, git_rw: false)
      refute(args.any? { |arg| arg.start_with?("/dev/dri") })
      refute(args.any? { |arg| arg.start_with?("/sys") })
    end
  end

  def test_a_project_asking_for_it_gets_it_and_passes_the_invariants
    skip "no GPU render node here" unless NODE

    Dir.mktmpdir("gpu-project-") do |project|
      File.write(File.join(project, ".sandbox-mounts"), "gpu:#{NODE}\n")
      args = SandboxLib.build_base_args(project, git_rw: false)
      assert_includes args, NODE
      assert_empty SandboxLib.invariant_violations(args, home: Dir.home, uid: Process.uid)
    end
  end
end
