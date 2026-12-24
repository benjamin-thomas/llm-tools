#!/usr/bin/ruby
# Run: /usr/bin/ruby tests/agent_catalog_test.rb

require "minitest/autorun"
require "json"
require "tmpdir"
require_relative "../agent-lib"

# What a host answers: the commands installed, each listing's output, the files.
class FakeHost
  def initialize(installed: [], outputs: {}, files: {})
    @installed = installed
    @outputs = outputs
    @files = files
  end

  def installed?(command) = @installed.include?(command)
  def capture(*command, input: nil) = @outputs.fetch(command, "")
  def read(path) = @files[path]
end

CODEX_MODELS = <<~JSON
  {"models": [
    {"slug": "gpt-6-luna", "visibility": "list",
     "supported_reasoning_levels": [{"effort": "low"}, {"effort": "xhigh"}]},
    {"slug": "gpt-reserve", "visibility": "hide",
     "supported_reasoning_levels": [{"effort": "low"}]}
  ]}
JSON

GROK_MODELS = <<~TEXT
  You are logged in with grok.com.

  Default model: grok-4.7

  Available models:
    * grok-4.7 (default)
    - grok-4.5
TEXT

# What `pi --mode rpc` answers get_available_models with, past its first lines.
PI_MODELS = [
  { "type" => "extension_ui_request" },
  { "type" => "response", "command" => "get_available_models", "data" => { "models" => [
    { "provider" => "hyper", "id" => "glm-5.3", "reasoning" => true,
      "thinkingLevelMap" => { "off" => nil, "minimal" => nil, "low" => "low", "medium" => nil, "high" => "high",
                              "xhigh" => nil, "max" => "max" } },
    { "provider" => "hyper", "id" => "minimax-m2.7", "reasoning" => false },
    { "provider" => "mistral", "id" => "mistral-large-4", "reasoning" => true,
      "thinkingLevelMap" => { "off" => "none", "minimal" => nil, "low" => nil, "medium" => nil, "high" => "high",
                              "xhigh" => nil, "max" => nil } },
    { "provider" => "hyper", "id" => "plain", "reasoning" => true }
  ] } }
].map { |message| JSON.generate(message) }.join("\n")
PI_RPC = %w[pi --mode rpc --no-session].freeze

class AgentCatalogTest < Minitest::Test
  def lines(host) = AgentCatalog.lines(host)

  def specs(host) = lines(host).map { |line| line.split("\t").first }

  def test_claude_offers_its_models_at_each_effort
    host = FakeHost.new(installed: %w[claude])
    assert_includes specs(host), "claude:opus:high"
    assert_includes specs(host), "claude:haiku:low"
    assert_includes lines(host),
                    "claude:fable:max\t/clear\tenv CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false " \
                    "claude --dangerously-skip-permissions --model fable --effort max"
  end

  def test_a_harness_not_installed_offers_nothing
    assert_empty lines(FakeHost.new)
  end

  def test_codex_offers_its_listed_models_at_their_own_efforts
    host = FakeHost.new(installed: %w[codex], outputs: { %w[codex debug models] => CODEX_MODELS })
    assert_equal ["codex:gpt-6-luna:low", "codex:gpt-6-luna:xhigh"], specs(host)
    assert_includes lines(host),
                    "codex:gpt-6-luna:xhigh\t/clear\tcodex --dangerously-bypass-approvals-and-sandbox " \
                    "-m gpt-6-luna -c model_reasoning_effort=xhigh -c check_for_update_on_startup=false"
  end

  def test_codex_offers_nothing_when_its_listing_fails
    host = FakeHost.new(installed: %w[codex], outputs: { %w[codex debug models] => "not json" })
    assert_empty lines(host)
  end

  def test_grok_offers_its_models_at_the_efforts_each_takes
    host = FakeHost.new(installed: %w[grok], outputs: { %w[grok models] => GROK_MODELS })
    assert_equal %w[grok:grok-4.7:low grok:grok-4.7:medium grok:grok-4.7:high grok:grok-4.7:xhigh
                    grok:grok-4.5:low grok:grok-4.5:medium grok:grok-4.5:high], specs(host)
    assert_includes lines(host), "grok:grok-4.5:high\t/clear\tgrok --yolo -m grok-4.5 --reasoning-effort high"
  end

  def vibe_host(cache, config: nil)
    files = { File.join(Dir.home, ".vibe", "model_catalog_cache.json") => cache && JSON.generate(cache) }
    files[File.join(Dir.home, ".vibe", "config.toml")] = config if config
    FakeHost.new(installed: %w[vibe], files: files)
  end

  def vibe_model(id, reasoning, aliases: [], tools: true)
    { "id" => id, "aliases" => aliases, "parameters" => { "reasoning" => reasoning },
      "capabilities" => { "completion_chat" => true, "function_calling" => tools } }
  end

  # The catalog vibe last fetched, at the levels each model lists; one that
  # calls no tool cannot run an agent.
  def test_vibe_offers_its_catalog_at_each_model_s_reasoning_levels
    host = vibe_host({
      "old-account" => { "stored_at_timestamp" => Time.now.to_i - 100, "payload" => { "models" => [vibe_model("gone", %w[high])] } },
      "account" => { "stored_at_timestamp" => Time.now.to_i - 10, "payload" => { "models" => [
        vibe_model("mistral-5-0-flash", %w[low high max]),
        vibe_model("plain", []),
        vibe_model("embed", %w[low], tools: false),
      ] } },
    })
    assert_equal %w[vibe:mistral-5-0-flash:low vibe:mistral-5-0-flash:high vibe:mistral-5-0-flash:max
                    vibe:plain:default], specs(host)
    assert_includes lines(host),
                    "vibe:mistral-5-0-flash:max\t/clear\tvibe --auto-approve --model mistral-5-0-flash --thinking max"
    assert_includes lines(host), "vibe:plain:default\t/clear\tvibe --auto-approve --model plain"
  end

  # Before its first start, vibe has fetched no catalog.
  def test_vibe_without_a_catalog_offers_nothing
    assert_empty lines(vibe_host(nil))
  end

  # Past a week the cached catalog may name models vibe no longer starts:
  # offer no vibe model rather than a dead spec.
  def test_vibe_with_a_week_old_catalog_offers_nothing
    host = vibe_host({
      "account" => { "stored_at_timestamp" => Time.now.to_i - (8 * 24 * 60 * 60),
                     "payload" => { "models" => [vibe_model("mistral-5-0-flash", %w[high])] } },
    })
    assert_empty lines(host)
  end

  # Vibe merges its config [[models]] over the catalog: an entry keyed by an
  # alias other than the catalog id makes vibe reject the id at session
  # start, so the config's alias is the name to offer — by the entry's name,
  # or by an alias the catalog itself lists.
  def test_vibe_offers_the_config_alias_the_user_models_are_keyed_by
    cache = { "account" => { "stored_at_timestamp" => Time.now.to_i, "payload" => { "models" => [
      vibe_model("zai-glm-5-3", %w[high], aliases: %w[glm-5-3 zai-glm-latest]),
    ] } } }
    by_name = <<~TOML
      [[models]]
      name = "zai-glm-5-3"
      alias = "glm-5-3"
      provider = "mistral"
    TOML
    assert_equal ["vibe:glm-5-3:high"], specs(vibe_host(cache, config: by_name))
    settings_only = <<~TOML
      [[models]]
      alias = "glm-5-3"
      thinking = "high"
    TOML
    assert_equal ["vibe:glm-5-3:high"], specs(vibe_host(cache, config: settings_only))
    single_quoted = <<~TOML
      [[models]]
      name = 'zai-glm-5-3'
      alias = 'glm-5-3'
    TOML
    assert_equal ["vibe:glm-5-3:high"], specs(vibe_host(cache, config: single_quoted))
    assert_includes lines(vibe_host(cache, config: by_name)),
                    "vibe:glm-5-3:high\t/clear\tvibe --auto-approve --model glm-5-3 --thinking high"
  end

  AGY_MODELS = "gemini-helium-high\tGemini Helium (High)\ngemini-helium-low\tGemini Helium (Low)\n" \
               "gemini-4-hydrogen-xhigh\tGemini Hydrogen (XHigh)\nplain\tPlain\n"

  def agy_host(listing = AGY_MODELS)
    FakeHost.new(installed: %w[agy], outputs: { %w[agy models] => listing })
  end

  # agy lists a slug per model and effort; its line starts the slug as listed.
  def test_agy_offers_its_models_at_the_efforts_listed_for_each
    assert_equal %w[agy:gemini-helium:high agy:gemini-helium:low agy:gemini-4-hydrogen:xhigh agy:plain:default],
                 specs(agy_host)
    assert_includes lines(agy_host),
                    "agy:gemini-4-hydrogen:xhigh\t/clear\tsh -c 'exec agy --dangerously-skip-permissions --no-server " \
                    "--model gemini-4-hydrogen-xhigh ${1:+-i \"$1\"}' agy"
  end

  # Signed out, it lists none.
  def test_agy_offers_nothing_when_its_listing_fails
    assert_empty lines(agy_host("Error: Please sign in to view available models.\n"))
  end

  # agy refuses a positional prompt: an appended one goes to -i.
  def test_agy_starts_with_or_without_a_first_prompt
    line = lines(agy_host).first
    args = %w[--dangerously-skip-permissions --no-server --model gemini-helium-high]
    assert_equal args, run_line("agy", line)
    assert_equal [*args, "-i", "it's \"the\" brief"], run_line("agy", line, %(it's "the" brief))
  end

  def opencode_host(listing)
    FakeHost.new(installed: %w[opencode], outputs: { %w[opencode api get /api/model] => listing })
  end

  # A model without variants has a single effort, so there is nothing to pin:
  # it is offered at "default" and started without a #variant.
  def test_opencode_offers_its_models_at_their_variants
    host = opencode_host(JSON.generate("data" => [
      { "id" => "zai-glm-5-3", "providerID" => "mistral", "variants" => [{ "id" => "low" }, { "id" => "high" }] },
      { "id" => "plain", "providerID" => "hyper", "variants" => [] }
    ]))
    assert_equal %w[opencode:mistral/zai-glm-5-3:low opencode:mistral/zai-glm-5-3:high opencode:hyper/plain:default],
                 specs(host)
    assert_includes lines(host),
                    "opencode:mistral/zai-glm-5-3:high\t/new\tenv " \
                    "'OPENCODE_CLI_CONFIG_CONTENT={\"session\":{\"permissions\":\"autoaccept\"}}' " \
                    "sh -c 'exec opencode mini --standalone --model mistral/zai-glm-5-3\\#high ${1:+--prompt \"$1\"}' opencode"
    assert_includes lines(host),
                    "opencode:hyper/plain:default\t/new\tenv " \
                    "'OPENCODE_CLI_CONFIG_CONTENT={\"session\":{\"permissions\":\"autoaccept\"}}' " \
                    "sh -c 'exec opencode mini --standalone --model hyper/plain ${1:+--prompt \"$1\"}' opencode"
  end

  # A provider lists models no coding agent can run: embeddings, which call no
  # tool, and speech models, whose context is too short for a session. An
  # omni-modal model that also takes audio is a coding model all the same.
  def test_opencode_leaves_out_models_that_cannot_be_coding_agents
    host = opencode_host(JSON.generate("data" => [
      { "id" => "mistral-embed", "providerID" => "mistral", "variants" => [],
        "capabilities" => { "tools" => false, "input" => %w[text] }, "limit" => { "context" => 8000 } },
      { "id" => "voxtral-small-latest", "providerID" => "mistral", "variants" => [],
        "capabilities" => { "tools" => true, "input" => %w[text audio pdf] }, "limit" => { "context" => 32_768 } },
      { "id" => "codestral-latest", "providerID" => "mistral", "variants" => [],
        "capabilities" => { "tools" => true, "input" => %w[text pdf] }, "limit" => { "context" => 256_000 } },
      { "id" => "mimo-v2.6-flash-free", "providerID" => "opencode", "variants" => [],
        "capabilities" => { "tools" => true, "input" => %w[text image audio video] },
        "limit" => { "context" => 200_000 } }
    ]))
    assert_equal %w[opencode:mistral/codestral-latest:default opencode:opencode/mimo-v2.6-flash-free:default],
                 specs(host)
  end

  # What a stub of the harness, its script given, prints for the line, run by a
  # shell with any words appended: by default, the arguments it got.
  def run_line(harness, line, *appended, script: %(printf '%s\\n' "$@"\n))
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, harness), "#!/bin/sh\n#{script}")
      File.chmod(0o755, File.join(dir, harness))
      command = [line.split("\t", 3).last, *appended.map { |word| Shellwords.escape(word) }].join(" ")
      out, status = Open3.capture2({ "PATH" => "#{dir}:#{ENV.fetch('PATH')}" }, "bash", "-c", command)
      assert status.success?
      out.lines(chomp: true)
    end
  end

  # The config and arguments a stub opencode gets.
  def run_opencode_line(line, *appended)
    run_line("opencode", line, *appended,
             script: %(echo "config=$OPENCODE_CLI_CONFIG_CONTENT"\nprintf '%s\\n' "$@"\n))
  end

  # A caller types the line as is, then prompts the agent (miriad), or appends
  # its first prompt as one more argument (erp-workspace): both start mini.
  # mini takes its prompt only as --prompt's value, and a --prompt left
  # without one makes it print its help and exit.
  def test_opencode_starts_with_or_without_a_first_prompt
    host = opencode_host(JSON.generate("data" => [
      { "id" => "zai-glm-5-3", "providerID" => "mistral", "variants" => [{ "id" => "high" }] }
    ]))
    line = lines(host).first
    config = 'config={"session":{"permissions":"autoaccept"}}'
    assert_equal [config, "mini", "--standalone", "--model", "mistral/zai-glm-5-3#high"], run_opencode_line(line)
    assert_equal [config, "mini", "--standalone", "--model", "mistral/zai-glm-5-3#high", "--prompt", "it's \"the\" brief"],
                 run_opencode_line(line, %(it's "the" brief))
  end

  def test_opencode_offers_nothing_when_its_listing_fails
    assert_empty lines(opencode_host("not json"))
  end

  # opencode-free lists through its own wrapper, but starts opencode itself with
  # the wrapper's config home and no OPENCODE_DB: the wrapper's DB path is
  # read-only in a sandbox, and the sandbox's own opencode data dir is the
  # writable one.
  def test_opencode_free_is_a_harness_of_its_own_on_the_free_config
    listing = JSON.generate("data" => [
      { "id" => "glm-5.3-flash-free", "providerID" => "opencode", "variants" => [{ "id" => "high" }] }
    ])
    host = FakeHost.new(installed: %w[opencode-free], outputs: { %w[opencode-free api get /api/model] => listing })
    assert_equal %w[opencode-free:opencode/glm-5.3-flash-free:high], specs(host)
    assert_includes lines(host),
                    "opencode-free:opencode/glm-5.3-flash-free:high\t/new\tenv " \
                    "XDG_CONFIG_HOME=#{Dir.home}/.config-free " \
                    "'OPENCODE_CLI_CONFIG_CONTENT={\"session\":{\"permissions\":\"autoaccept\"}}' " \
                    "sh -c 'exec opencode mini --standalone --model opencode/glm-5.3-flash-free\\#high ${1:+--prompt \"$1\"}' opencode"
  end

  def pi_host(settings = nil)
    files = settings ? { File.join(Dir.home, ".pi", "agent", "settings.json") => JSON.generate(settings) } : {}
    FakeHost.new(installed: %w[pi], outputs: { PI_RPC => PI_MODELS }, files: files)
  end

  def test_pi_without_scoped_models_offers_each_model_that_thinks
    assert_equal %w[hyper/glm-5.3 mistral/mistral-large-4 hyper/plain],
                 specs(pi_host).map { |spec| spec.split(":")[1] }.uniq
    assert_includes lines(pi_host), "pi:hyper/glm-5.3:high\t/new\tpi --model hyper/glm-5.3 --thinking high"
  end

  # As pi's own picker: a level its map sets to null is out, xhigh and max
  # only when it maps them.
  def test_pi_offers_each_model_the_thinking_levels_pi_lets_it_take
    efforts = lambda do |model|
      specs(pi_host).select { |spec| spec.start_with?("pi:#{model}:") }.map { |spec| spec.split(":").last }
    end
    assert_equal %w[low high max], efforts.call("hyper/glm-5.3")
    assert_equal %w[off high], efforts.call("mistral/mistral-large-4")
    assert_equal %w[off minimal low medium high], efforts.call("hyper/plain")
  end

  # Its scoped models, those its Ctrl+P cycles through, are the ones you chose.
  def test_pi_offers_its_scoped_models_in_their_order_thinking_or_not
    host = pi_host("enabledModels" => %w[hyper/minimax-m2.7 hyper/glm-5.3 hyper/gone])
    assert_equal %w[hyper/minimax-m2.7 hyper/glm-5.3], specs(host).map { |spec| spec.split(":")[1] }.uniq
    assert_includes specs(host), "pi:hyper/minimax-m2.7:off"
    refute_includes specs(host), "pi:hyper/minimax-m2.7:high"
  end

  def test_pi_scoped_models_may_be_globs
    host = pi_host("enabledModels" => %w[hyper/*-m2*])
    assert_equal %w[hyper/minimax-m2.7], specs(host).map { |spec| spec.split(":")[1] }.uniq
  end

  def test_pi_reads_its_settings_under_its_agent_dir
    ENV["PI_CODING_AGENT_DIR"] = "/elsewhere"
    host = FakeHost.new(installed: %w[pi], outputs: { PI_RPC => PI_MODELS },
                        files: { "/elsewhere/settings.json" => JSON.generate("enabledModels" => %w[hyper/minimax-m2.7]) })
    assert_equal %w[pi:hyper/minimax-m2.7:off], specs(host)
  ensure
    ENV.delete("PI_CODING_AGENT_DIR")
  end

  def test_a_model_a_spec_cannot_hold_is_skipped
    host = FakeHost.new(installed: %w[grok], outputs: { %w[grok models] => "  * odd:name\n  * fine\n" })
    assert_equal %w[fine], specs(host).map { |spec| spec.split(":")[1] }.uniq
  end

  def test_the_command_line_is_quoted_for_a_shell
    host = FakeHost.new(installed: %w[grok], outputs: { %w[grok models] => "  * grok-5[1m]\n" })
    assert_includes lines(host).first, "-m 'grok-5[1m]'"
  end

  def test_harnesses_come_in_a_fixed_order
    host = FakeHost.new(installed: %w[pi claude], outputs: { PI_RPC => PI_MODELS })
    assert_equal %w[claude pi], specs(host).map { |spec| spec.split(":").first }.uniq
  end
end
