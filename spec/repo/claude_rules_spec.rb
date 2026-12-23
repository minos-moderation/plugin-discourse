# frozen_string_literal: true

require "json"
require "open3"

# The rules for Claude Code sessions stay findable and cheap: the root `CLAUDE.md`, read by
# every session, keeps to a size budget and names every scoped file, and every project
# agent pins its model. A Sonnet agent that edits files works from a list of allowed paths,
# so its file must name the paths it may not touch. A registered hook refuses `git add -A`.
#
# A port of `tests/Repo/ClaudeRulesTest.php` in `minos-moderation/client-php`. Plain Ruby
# and RSpec: it runs in the standalone tier and inside Discourse's harness alike, so it
# defines no top-level constant.
RSpec.describe "The rules for Claude Code sessions" do
  # Bytes. Lowering is free; raising needs a sentence in the commit.
  let(:root_limit) { 3100 }

  # Bytes, for every `CLAUDE.md` below the root.
  let(:scoped_limit) { 1600 }

  # Agents allowed to edit files. Every other agent is read-only: it lists its tools, and
  # none of `writing_tools` among them. Bash can write too, so such an agent's file says
  # that it is read-only by instruction.
  let(:writers) { %w[programista programista-prosty] }
  let(:writing_tools) { %w[Edit Write MultiEdit NotebookEdit] }

  # What a Sonnet agent that edits files must name as off limits: the webhook controller,
  # the signature verifier and its vector, the submission job, the NewPostManager handler,
  # the settings that decide publish/hold, key and secret handling, CI and the rules.
  let(:sonnet_risk_markers) do
    %w[
      app/controllers/
      signature.rb
      spec/fixtures/signature.json
      app/jobs/
      submission.rb
      new_post_handler.rb
      config/settings.yml
      decision.rb
      settings.rb
      .github/
      .claude/
      CLAUDE.md
    ]
  end

  let(:models) { %w[opus sonnet haiku fable] }
  let(:efforts) { %w[low medium high xhigh max] }
  let(:root) { File.expand_path("../..", __dir__) }

  def read(path)
    File.binread(File.join(root, path))
  end

  # Every `CLAUDE.md` below the root, as paths relative to it.
  def scoped_files
    skip = %w[.git vendor node_modules tmp]
    found =
      Dir
        .glob("**/CLAUDE.md", base: root)
        .reject { |path| path == "CLAUDE.md" || skip.include?(path.split("/").first) }
        .sort
    expect(found).not_to be_empty, "no scoped CLAUDE.md found: the search is broken"
    found
  end

  # Every agent of a folder by file name: its front matter and its body.
  def agents(folder = ".claude/agents")
    files = Dir.glob(File.join(root, folder, "*.md")).sort
    expect(files).not_to be_empty, "no agents found in #{folder}/"
    files.to_h do |file|
      text = File.read(file, encoding: "UTF-8")
      fields = {}
      body = text
      if (match = text.match(/\A---\n(.*?)\n---\n(.*)\z/m))
        body = match[2]
        match[1].each_line do |line|
          key, value = line.split(":", 2)
          fields[key.strip] = value.strip if value
        end
      end
      [File.basename(file, ".md"), { fields: fields, body: body }]
    end
  end

  # An agent whose file has no `tools:` line inherits every tool, Edit and Write included;
  # a line this cannot read (a YAML list below it, a wildcard) counts as such.
  def writes?(fields)
    tools = fields["tools"].to_s.delete("[]\"'").split(",").map(&:strip)
    tools.empty? || tools.include?("*") || tools.any? { |tool| writing_tools.include?(tool) }
  end

  # The items of one list of a Sonnet writer's body: of the paragraph the opening line
  # begins (it may be wrapped), the lines from the first item to the last. Nil when the
  # body has no such list.
  def list_after(body, opening)
    lines = body.lines.drop_while { |line| !line.match?(opening) }.drop(1)
    paragraph = lines.take_while { |line| !line.strip.empty? }
    items = paragraph.drop_while { |line| !line.start_with?("- ") }.take_while { |line| line.match?(/\A(?:- |  )\S/) }
    items.empty? ? nil : items.join
  end

  # What is wrong with an agent's right to write: a reviewer that may, or a Sonnet writer
  # whose lists do not keep the risk paths out.
  def write_errors(name, agent)
    return [] unless writes?(agent[:fields])
    return ["#{name} is read-only: it must list its tools, without #{writing_tools.join(", ")}"] unless writers.include?(name)
    return [] unless agent[:fields]["model"] == "sonnet"

    allowed = list_after(agent[:body], /You may change:\s*\z/)
    risk = list_after(agent[:body], /\ARisk list\b/)
    return ["#{name} has no list \"You may change\""] unless allowed
    return ["#{name} has no \"Risk list\""] unless risk

    sonnet_risk_markers.flat_map do |marker|
      found = []
      found << "#{name} must name #{marker} in its risk list" unless risk.include?(marker)
      found << "#{name} names the risk path #{marker} under \"You may change\"" if allowed.include?(marker)
      found
    end
  end

  it "keeps the root file within its budget" do
    expect(read("CLAUDE.md").bytesize).to be <= root_limit,
    "move a rule that one directory needs into that directory's CLAUDE.md"
  end

  it "keeps every scoped file within its budget and names it in the root" do
    root_text = read("CLAUDE.md")
    scoped_files.each do |path|
      expect(read(path).bytesize).to be <= scoped_limit, path
      expect(root_text).to include("`#{path}`"), "the root CLAUDE.md must name #{path}"
    end
  end

  it "has every agent pin a model and an effort" do
    agents.each do |name, agent|
      fields = agent[:fields]
      expect(fields["name"]).to eq(name), "#{name}: the name must match the file"
      expect(models).to include(fields["model"]), "#{name}: no pinned model"
      expect(efforts).to include(fields["effort"]), "#{name}: no pinned effort"
      expect(fields["description"].to_s).not_to be_empty, "#{name}: no description"
    end
  end

  it "lets only an implementing agent write, never on Fable, and on Sonnet only off the risk list" do
    found = agents
    expect(found.keys).to include(*writers)
    expect(found.keys - writers).not_to be_empty, "no reviewer was found: the check checks nothing"
    sonnet = found.select { |name, agent| writers.include?(name) && agent[:fields]["model"] == "sonnet" }
    expect(sonnet).not_to be_empty, "no Sonnet agent that writes was found: the check checks nothing"
    found.each do |name, agent|
      expect(write_errors(name, agent)).to eq([])
      next unless writers.include?(name)
      expect(agent[:fields]["model"]).not_to eq("fable"), "#{name}: Fable does not implement"
    end
  end

  # The checker itself, on two agent files that are wrong on purpose (`spec/fixtures/agents/`).
  it "refuses a reviewer without a tools line, and a risk path under \"You may change\"" do
    wrong = agents("spec/fixtures/agents")
    expect(wrong.keys).to contain_exactly("reviewer-without-tools", "programista-prosty")
    expect(write_errors("reviewer-without-tools", wrong["reviewer-without-tools"])).to match([/must list its tools/])
    expect(write_errors("programista-prosty", wrong["programista-prosty"])).to eq(
      [
        "programista-prosty names the risk path spec/fixtures/signature.json under \"You may change\"",
        "programista-prosty must name .github/ in its risk list",
      ],
    )
  end

  it "takes every writing tool, and a line it cannot read, for the right to write" do
    ["Read, Edit", "Read, Write", "NotebookEdit", "[Read, MultiEdit]", "*", ""].each do |tools|
      expect(writes?({ "tools" => tools })).to be(true), tools
    end
    expect(writes?({ "tools" => "Read, Grep, Glob, Bash" })).to be(false)
  end

  # Runs a hook command as Claude Code does: through the shell, in the project, with the
  # Bash call's JSON on stdin. Returns the exit code.
  def run_hook(command, bash_command)
    input = JSON.generate("session_id" => "test", "hook_event_name" => "PreToolUse", "tool_name" => "Bash",
                          "tool_input" => { "command" => bash_command, "description" => "test" })
    _out, _err, status = Open3.capture3({ "CLAUDE_PROJECT_DIR" => root, "PATH" => ENV.fetch("PATH", "") },
                                        "bash", "-c", command, stdin_data: input, chdir: root, unsetenv_others: true)
    status.exitstatus
  end

  # `git add -A` is refused by a hook, not only by the rule's text: `.claude/settings.json`
  # registers a PreToolUse hook on Bash whose command, run as Claude Code runs it (the
  # call's JSON on stdin), refuses it with exit 2 and lets an explicit path through. The
  # hook parses with python3; without it this is skipped, and CI's standalone tier fails on
  # a skip.
  it "registers a hook that refuses git add -A" do
    skip "python3 is needed: the hook parses with it" unless system("command -v python3 > /dev/null 2>&1")
    settings = JSON.parse(read(".claude/settings.json"))
    commands =
      settings.dig("hooks", "PreToolUse").to_a
              .select { |entry| /\A(?:#{entry["matcher"]})\z/.match?("Bash") }
              .flat_map { |entry| entry["hooks"].to_a.select { |hook| hook["type"] == "command" } }
              .map { |hook| hook["command"].to_s }
    expect(commands).not_to be_empty, "no PreToolUse command hook on Bash is registered"
    refusing = commands.select { |command| run_hook(command, "git add -A") == 2 && run_hook(command, "git add README.md").zero? }
    expect(refusing.size).to eq(1), "no registered hook refuses `git add -A` and lets `git add README.md` run"
  end
end
