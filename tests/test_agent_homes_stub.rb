# Required by the tests that build a launch under the user's real HOME: the
# agent homes of their throwaway projects go to a temp folder, never into the
# user's store (they would hold copies of the user's agent config).
require "fileutils"
require "tmpdir"
require_relative "../sandbox-lib"

TEST_AGENT_HOMES = Dir.mktmpdir("test-agent-homes-")
Minitest.after_run { FileUtils.rm_rf(TEST_AGENT_HOMES) }

module SandboxLib
  def self.agent_homes_root(_home) = TEST_AGENT_HOMES
end
