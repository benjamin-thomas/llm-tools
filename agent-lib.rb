# Coding agents, for `agent-catalog` and `agent-pick`.
#
# An agent is a spec, `harness:model:effort` (claude:opus:high,
# pi:hyper/glm-5.3:high), with the slash command that clears its context and
# the command line that starts it with no permission prompt: run it in a
# sandbox. This file is the only one that knows a harness's flags.

require "fileutils"
require "json"
require "open3"
require "shellwords"

module AgentCatalog
  module_function

  # vibe is offered again (Vibe CLI is the only harness Mistral's plan budget
  # pays for since 2026-12-01: pi and opencode draw on the small API budget).
  # herdr has no vibe kind (still none in 0.9.5): Vibe's own herdr plugin
  # (`enabled_plugins = ["herdr"]` in ~/.vibe/config.toml) reports its state,
  # so `herdr agent list`, `get`, `rename` and `wait` reach it, but `herdr
  # agent prompt` refuses it (herdrdev/herdr#4732): type into its pane with
  # `herdr pane run` instead.
  #
  # Not opencode's full TUI. The TUI is
  # fine interactively, and no less safe in a sandbox than mini — same binary,
  # same mounts — but it cannot be started at a pinned model and effort, which
  # is this catalog's contract:
  #   - it takes no --model or --variant flag (anomalyco/opencode#7354, closed
  #     unfixed, PR #7358 unmerged);
  #   - a variant configured for an agent does not reach it either
  #     (anomalyco/opencode#7138, then #22065, closed not planned; PR #7156);
  #   - it starts on the variant it remembers per model, in model.json — the
  #     host's copy shared by its own sessions, and a sandbox's copy empty, so
  #     a fresh sandbox session would run the model default, not the picked
  #     effort.
  # opencode therefore runs as `opencode mini`, whose --model takes
  # provider/model#variant (verified on v2.1.3, still so on v2.5.1): the flag
  # pins the effort. An unknown #variant falls back to the model default
  # silently, so the variant lists here come from the model catalog. Switch
  # this entry to the TUI when its root command grows a startup model/variant
  # flag — until then, mini only.
  HARNESSES = %w[claude codex grok opencode opencode-free pi vibe agy].freeze
  SPEC = %r{\A([a-z][a-z-]*):([A-Za-z0-9][A-Za-z0-9._/\[\]-]*):([a-z]+)\z}

  CLAUDE_MODELS = %w[opus fable sonnet haiku].freeze
  CLAUDE_EFFORTS = %w[low medium high xhigh max].freeze
  PI_THINKING = %w[off minimal low medium high xhigh max].freeze

  CLEAR = { "opencode" => "/new", "opencode-free" => "/new", "pi" => "/new" }.freeze

  # opencode on the config home of the user's `opencode-free` wrapper: the free
  # models, without the zero-data-retention policies of the default config.
  FREE_CONFIG_HOME = File.join(Dir.home, ".config-free")

  # The effort of an opencode model with no variant: it has a single one, so
  # there is nothing to pin, and it is started without a #variant.
  OPENCODE_ONLY_EFFORT = "default"

  # The effort of a vibe model that lists no reasoning level: it is started
  # without --thinking.
  VIBE_ONLY_EFFORT = "default"

  # How long this catalog may reuse vibe's cached model catalog. Vibe itself
  # allows 30 days, but a stale spec here fails a session at start, so a week:
  # any vibe start rewrites the cache, and past it no vibe model is offered
  # rather than a dead one.
  VIBE_CATALOG_MAX_AGE_SECONDS = 7 * 24 * 60 * 60

  # agy (Antigravity CLI) lists one slug per model and effort,
  # gemini-helium-high: the efforts its --effort knows. A slug ending in none
  # of them is a model with nothing to pin, started as listed.
  AGY_EFFORTS = %w[none low medium high xhigh max].freeze
  AGY_ONLY_EFFORT = "default"

  # Below this, no room for an agent's session: the speech models sit at 32k,
  # every coding model at 128k or more.
  OPENCODE_MIN_CONTEXT = 100_000

  # The real host: listings time out rather than hang a start.
  class Host
    def installed?(command)
      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, command)) }
    end

    def capture(*command, input: nil)
      out, = Open3.capture2("timeout", "20", *command, stdin_data: input.to_s, err: File::NULL)
      out
    rescue SystemCallError
      ""
    end

    def read(path) = File.file?(path) ? File.read(path) : nil
  end

  # One `<spec><TAB><clear><TAB><command line>` per agent, the harnesses
  # listed in parallel.
  def lines(host = Host.new)
    HARNESSES.select { |harness| host.installed?(harness) }
             .map { |harness| Thread.new { AgentCatalog.agents(harness, host) } }
             .flat_map(&:value)
  end

  def agents(harness, host)
    AgentCatalog.models(harness, host).flat_map do |model, efforts|
      efforts.filter_map do |effort|
        spec = "#{harness}:#{model}:#{effort}"
        next unless SPEC.match?(spec)

        [spec, CLEAR.fetch(harness, "/clear"), AgentCatalog.shell_line(AgentCatalog.command(harness, model, effort))]
          .join("\t")
      end
    end
  end

  # Quotes only the words a shell would change, in single quotes when it can,
  # so the line stays readable.
  def shell_line(words)
    words.map do |word|
      if word.match?(%r{\A[A-Za-z0-9_./=:@%+,-]+\z}) then word
      elsif !word.empty? && !word.include?("'") then "'#{word}'"
      else Shellwords.escape(word)
      end
    end.join(" ")
  end

  # [[model, efforts]] the harness offers now.
  def models(harness, host)
    case harness
    when "claude" then CLAUDE_MODELS.map { |model| [model, CLAUDE_EFFORTS] }
    when "opencode" then AgentCatalog.opencode_models(host.capture("opencode", "api", "get", "/api/model"))
    when "opencode-free" then AgentCatalog.opencode_models(host.capture("opencode-free", "api", "get", "/api/model"))
    when "codex" then AgentCatalog.codex_models(host.capture("codex", "debug", "models"))
    when "grok" then AgentCatalog.grok_models(host.capture("grok", "models"))
    when "vibe" then AgentCatalog.vibe_models(host.read(AgentCatalog.vibe_catalog_cache), host.read(AgentCatalog.vibe_config))
    when "agy" then AgentCatalog.agy_models(host.capture("agy", "models"))
    when "pi"
      # Its RPC mode, unlike --list-models, tells each model's thinking levels.
      rpc = host.capture("pi", "--mode", "rpc", "--no-session", input: %({"type":"get_available_models"}\n))
      AgentCatalog.pi_models(rpc, host.read(AgentCatalog.pi_settings))
    end
  end

  def command(harness, model, effort)
    case harness
    when "claude"
      # Prompt suggestions render where the agent's output would.
      %W[env CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --dangerously-skip-permissions
         --model #{model} --effort #{effort}]
    when "codex"
      # Its startup update check fails in a sandbox, whose npm prefix is
      # read-only, and takes the agent down with it.
      %W[codex --dangerously-bypass-approvals-and-sandbox -m #{model} -c model_reasoning_effort=#{effort}
         -c check_for_update_on_startup=false]
    when "grok" then %W[grok --yolo -m #{model} --reasoning-effort #{effort}]
    when "pi" then %W[pi --model #{model} --thinking #{effort}]
    when "vibe"
      # `model` is the name vibe_models settled on: the one --model accepts.
      %W[vibe --auto-approve --model #{model}] + (effort == VIBE_ONLY_EFFORT ? [] : %W[--thinking #{effort}])
    when "agy" then %W[sh -c #{AgentCatalog.agy_script(model, effort)} agy]
    when "opencode"
      # mini, not the TUI: only mini takes the #variant (see the header). The
      # inline CLI config auto-accepts permissions — the sandbox is the
      # boundary, as for the other harnesses.
      %W[env OPENCODE_CLI_CONFIG_CONTENT={"session":{"permissions":"autoaccept"}}
         sh -c #{AgentCatalog.opencode_mini(model, effort)} opencode]
    when "opencode-free"
      # The wrapper's config home, but not its OPENCODE_DB: that path is
      # read-only in a sandbox, whose own opencode data dir is the writable one.
      %W[env XDG_CONFIG_HOME=#{FREE_CONFIG_HOME}
         OPENCODE_CLI_CONFIG_CONTENT={"session":{"permissions":"autoaccept"}}
         sh -c #{AgentCatalog.opencode_mini(model, effort)} opencode]
    end
  end

  # The script that execs mini, its first prompt, if a caller appends one,
  # as --prompt's value: mini takes no positional prompt, and a --prompt left
  # without a value makes it print its help and exit. A caller may also type
  # the line as is, then prompt the running agent (miriad's start-agent).
  # --standalone: its private server runs in the sandbox, not on the host.
  def opencode_mini(model, effort)
    "exec opencode mini --standalone --model #{Shellwords.escape(AgentCatalog.opencode_model(model, effort))} " \
      '${1:+--prompt "$1"}'
  end

  # The script that execs agy, its first prompt, if a caller appends one, as
  # -i's value: agy refuses a positional prompt. --model takes the slug as
  # `agy models` lists it, effort included. --no-server: never the CLI server
  # agy can share between sessions, tracked by PID in its home, which the
  # sandboxes of one repository have in common.
  def agy_script(model, effort)
    slug = effort == AGY_ONLY_EFFORT ? model : "#{model}-#{effort}"
    "exec agy --dangerously-skip-permissions --no-server --model #{Shellwords.escape(slug)} " \
      '${1:+-i "$1"}'
  end

  # Whether a listed model can run a coding agent. Providers also list models
  # that cannot: Mistral lists mistral-embed (embeddings, `tools: false`) and
  # voxtral-small (speech, 32k context). Two obvious filters were tried and
  # are wrong — do not go back to them:
  #   - Offering only models with variants. It did hide Mistral's, which have
  #     none, but also every real model without one, such as opencode's free
  #     MiMo-V2.6-Flash and Big Pickle (those now come at OPENCODE_ONLY_EFFORT).
  #   - Leaving out models that take audio. It hid voxtral, but MiMo too: it
  #     is omni-modal (text, image, audio, video) and a fine coding model.
  # What tells them apart is calling tools and the context size: the speech
  # and embedding models sit at 32k or less, every coding model listed at
  # 128k or more. A field a row leaves out is not held against it.
  def opencode_coding_model?(row)
    capabilities = row["capabilities"].is_a?(Hash) ? row["capabilities"] : {}
    context = row["limit"].is_a?(Hash) ? row["limit"]["context"] : nil
    capabilities["tools"] != false && (!context.is_a?(Numeric) || context >= OPENCODE_MIN_CONTEXT)
  end

  # mini's --model: provider/model#variant, or bare for a model with no variant.
  def opencode_model(model, effort) = effort == OPENCODE_ONLY_EFFORT ? model : "#{model}##{effort}"

  # The models codex's own picker shows.
  def codex_models(json)
    rows = JSON.parse(json)
    rows = rows.is_a?(Hash) ? (rows["models"] || rows["data"] || []) : rows
    rows.reject { |row| row["visibility"] == "hide" }.map do |row|
      levels = row["supported_reasoning_levels"] || row["supported_reasoning_efforts"] || []
      [row["slug"] || row["id"], levels.map { |level| level.is_a?(Hash) ? level["effort"] : level }]
    end
  rescue JSON::ParserError
    []
  end

  # grok lists no efforts: these are the ones grok accepts for each model.
  def grok_models(text)
    text.scan(/^\s*[*-]\s+(\S+)/).flatten.map do |model|
      [model, model == "grok-4.5" ? %w[low medium high] : %w[low medium high xhigh]]
    end
  end

  # /api/model lists every model with its variant ids, which are the efforts.
  def opencode_models(json)
    rows = JSON.parse(json)
    rows = rows.is_a?(Hash) ? (rows["models"] || rows["data"] || []) : rows
    rows.filter_map do |row|
      next unless AgentCatalog.opencode_coding_model?(row)

      efforts = (row["variants"] || []).map { |v| v.is_a?(Hash) ? v["id"] : v }.compact.uniq
      ["#{row['providerID']}/#{row['id']}", efforts.empty? ? [OPENCODE_ONLY_EFFORT] : efforts]
    end
  rescue JSON::ParserError
    []
  end

  def vibe_home = ENV["VIBE_HOME"] || File.join(Dir.home, ".vibe")

  def vibe_catalog_cache = File.join(vibe_home, "model_catalog_cache.json")

  def vibe_config = File.join(vibe_home, "config.toml")

  # The models of the Mistral catalog vibe last fetched (it caches one per
  # account: the latest is taken), those that call tools, at the reasoning
  # levels each lists. vibe offers no listing command, and this cache is what
  # its own picker shows; it is written at its first start. A cache older
  # than VIBE_CATALOG_MAX_AGE_SECONDS offers nothing.
  #
  # The name offered is not always the catalog id: --model takes the key of
  # vibe's merged config, and a [[models]] entry whose alias differs from the
  # id (written by vibe itself when it persists a catalog model) makes vibe
  # reject the id at session start. The user's config alias for the model —
  # by the entry's name, or by an alias the catalog lists — wins over the id.
  def vibe_models(json, config_text = nil, now: Time.now.to_i)
    accounts = JSON.parse(json.to_s)
    latest = accounts.values.select { |entry| entry.is_a?(Hash) }.max_by { |entry| entry["stored_at_timestamp"].to_i }
    return [] if latest.nil? || now - latest["stored_at_timestamp"].to_i > VIBE_CATALOG_MAX_AGE_SECONDS

    by_name, config_aliases = vibe_config_models(config_text)
    (latest.dig("payload", "models") || []).filter_map do |row|
      next unless row["id"] && row.dig("capabilities", "function_calling")

      levels = row.dig("parameters", "reasoning") || []
      name = by_name[row["id"]] || (row["aliases"] || []).find { |alias_name| config_aliases.include?(alias_name) } || row["id"]
      [name, levels.empty? ? [VIBE_ONLY_EFFORT] : levels]
    end
  rescue JSON::ParserError
    []
  end

  # [[name, alias]] pairs of vibe's config [[models]] entries, as
  # [by_name, aliases]: only the two fields that decide the accepted name.
  def vibe_config_models(text)
    by_name = {}
    aliases = []
    entry = nil
    flush = lambda do
      if entry
        aliases << entry["alias"] if entry["alias"]
        by_name[entry["name"]] = entry["alias"] if entry["name"] && entry["alias"]
      end
      entry = nil
    end
    text.to_s.each_line do |line|
      if line.match?(/^\s*\[\[models\]\]/)
        flush.call
        entry = {}
      elsif entry && line.match?(/^\s*\[/)
        flush.call
      elsif entry && (match = line.match(/^\s*(name|alias)\s*=\s*(?:"([^"]+)"|'([^']+)')/))
        entry[match[1]] = match[2] || match[3]
      end
    end
    flush.call
    [by_name, aliases]
  end

  # `agy models` prints one `<slug><TAB><label>` per model and effort: the
  # slugs grouped by model, each at the efforts listed for it.
  def agy_models(text)
    slugs = text.scan(/^(\S+)\t/).flatten
    slugs.map { |slug| slug.match(/\A(.+)-(#{AGY_EFFORTS.join("|")})\z/)&.captures || [slug, AGY_ONLY_EFFORT] }
         .group_by(&:first).map { |model, pairs| [model, pairs.map(&:last)] }
  end

  def pi_settings = File.join(ENV["PI_CODING_AGENT_DIR"] || File.join(Dir.home, ".pi", "agent"), "settings.json")

  # Its scoped models (enabledModels, what its Ctrl+P cycles through), in their
  # order, names or globs; without any, the models that think.
  def pi_models(rpc, settings = nil)
    levels = AgentCatalog.pi_available_models(rpc).to_h do |row|
      ["#{row["provider"]}/#{row["id"]}", AgentCatalog.pi_thinking_levels(row)]
    end
    scoped = (JSON.parse(settings || "{}")["enabledModels"] rescue nil) || []
    models = if scoped.empty?
               levels.reject { |_model, model_levels| model_levels == %w[off] }.keys
             else
               scoped.flat_map { |pattern| levels.keys.select { |model| File.fnmatch(pattern, model) } }.uniq
             end
    models.map { |model| [model, levels[model]] }
  end

  # The models of its get_available_models answer, among the other messages
  # its RPC mode prints.
  def pi_available_models(rpc)
    rpc.lines.each do |line|
      message = JSON.parse(line) rescue next
      return message.dig("data", "models") || [] if message["command"] == "get_available_models"
    end
    []
  end

  # As pi's getSupportedThinkingLevels: a level its thinkingLevelMap sets to
  # null is out, xhigh and max only when the map names them.
  def pi_thinking_levels(row)
    return %w[off] unless row["reasoning"]

    map = row["thinkingLevelMap"] || {}
    PI_THINKING.select do |level|
      next false if map.key?(level) && map[level].nil?

      %w[xhigh max].include?(level) ? map.key?(level) : true
    end
  end
end

# The agent for each of a caller's roles (any names: tab1, reviewer...), picked
# with fzf among the catalog's, harness then model then effort. The picks are
# remembered as `role=spec` lines, kept with one Enter at the next start.
class AgentPick
  class Failed < StandardError; end

  ROLE = /\A[a-z0-9][a-z0-9_-]*\z/

  # fzf: ->(header, options) { the option chosen, or nil }
  def initialize(catalog:, choices:, fzf: AgentPick.method(:fzf), input: $stdin, err: $stderr, tty: $stdin.tty?)
    @catalog = catalog.to_h { |line| [line.split("\t", 2).first, line] }
    @choices = choices
    @fzf = fzf
    @input = input
    @err = err
    @tty = tty
  end

  # One `<role><TAB><catalog line>` per role.
  def lines(roles)
    raise Failed, "no role given" if roles.empty?

    roles.each { |role| raise Failed, "bad role (lowercase letters, digits, - and _): #{role.inspect}" unless ROLE.match?(role) }
    agents = roles.to_h { |role| [role, remembered(role)] }
    missing = agents.select { |_role, spec| !@catalog.key?(spec) }
    raise Failed, "no terminal to pick the #{missing.keys.first} agent" if missing.any? && !@tty

    # A role gone from the catalog (renamed, expired) is picked again alone:
    # one dead spec must not make every role be picked again.
    if missing.any?
      agents = pick_all(agents, missing.keys)
    elsif !keep?(agents)
      agents = pick_all(agents)
    end
    agents.map { |role, spec| "#{role}\t#{@catalog.fetch(spec)}" }
  end

  def self.fzf(header, options)
    out, status = Open3.capture2("fzf", "--height=40%", "--reverse", "--header=#{header}",
                                 stdin_data: options.join("\n"))
    status.success? ? out.strip : nil
  end

  private

  # A closed input keeps them: a start nobody answers must not block.
  def keep?(agents)
    return true unless @tty

    width = agents.keys.map(&:length).max
    @err.puts "Keep these agents?"
    agents.each { |role, spec| @err.puts "  #{role.ljust(width)}  #{spec}" }
    @err.print "[Y/n] "
    !%w[n no].include?(@input.gets.to_s.strip.downcase)
  end

  def pick_all(agents, roles_to_pick = agents.keys)
    agents.to_h do |role, spec|
      next [role, spec] unless roles_to_pick.include?(role)

      picked = pick(role, spec.to_s)
      remember(role, picked)
      [role, picked]
    end
  end

  def pick(role, current)
    current_harness, current_model, current_effort = current.split(":")
    specs = @catalog.keys.map { |spec| spec.split(":") }
    harness = choose("#{role}: harness", specs.map(&:first), current_harness)
    specs = specs.select { |spec| spec[0] == harness }
    model = choose("#{role}: #{harness} model", specs.map { |spec| spec[1] }, current_model)
    effort = choose("#{role}: effort", specs.select { |spec| spec[1] == model }.map(&:last), current_effort)
    [harness, model, effort].join(":")
  end

  def choose(header, options, default)
    options = options.uniq
    options = ([default] & options) + (options - [default])
    @fzf.call(header, options) || raise(Failed, "nothing picked")
  end

  def remembered(role)
    return nil unless File.file?(@choices)

    File.readlines(@choices, chomp: true).find { |line| line.start_with?("#{role}=") }&.split("=", 2)&.last
  end

  def remember(role, spec)
    kept = File.file?(@choices) ? File.readlines(@choices, chomp: true).reject { |line| line.start_with?("#{role}=") } : []
    FileUtils.mkdir_p(File.dirname(@choices))
    File.write("#{@choices}.new", (kept + ["#{role}=#{spec}"]).join("\n") + "\n")
    File.rename("#{@choices}.new", @choices)
  end
end
