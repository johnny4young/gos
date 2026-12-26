#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

ruby -EUTF-8 <<'RUBY'
require "json"
require "open3"
require "yaml"

def assert(condition, message)
  abort "not ok - #{message}" unless condition
end

def run!(*args)
  out, err, status = Open3.capture3(*args)
  assert(status.success?, "#{args.inspect}: #{out}#{err}")
  out
end

def has_key_recursive?(obj, target)
  case obj
  when Hash
    return true if obj.key?(target)

    obj.values.any? { |value| has_key_recursive?(value, target) }
  when Array
    obj.any? { |item| has_key_recursive?(item, target) }
  else
    false
  end
end

def github_anchors(markdown)
  anchors = {}
  seen = Hash.new(0)
  in_fence = false
  fence_char = nil

  markdown.each_line do |raw|
    line = raw.chomp
    if !in_fence && line =~ /\A {0,3}(`{3,}|~{3,})/
      in_fence = true
      fence_char = Regexp.last_match(1)[0]
      next
    elsif in_fence && line =~ /\A {0,3}#{Regexp.escape(fence_char)}{3,}\s*\z/
      in_fence = false
      fence_char = nil
      next
    end
    next if in_fence

    next unless line =~ /\A\#{1,6}\s+(.+?)\s*\#*\z/

    heading = Regexp.last_match(1)
    slug = heading.downcase.gsub(/[^a-z0-9 _-]/, "").tr(" ", "-")
    count = seen[slug]
    seen[slug] += 1
    anchor = count.zero? ? slug : "#{slug}-#{count}"
    anchors[anchor] = true
  end

  anchors
end

# 1. Marketplace manifest and plugin layout
marketplace_path = ".claude-plugin/marketplace.json"
assert(File.file?(marketplace_path), "#{marketplace_path} must exist")
assert(!File.exist?(".claude-plugin/plugin.json"), "repo root must not ship .claude-plugin/plugin.json")

marketplace = JSON.parse(File.read(marketplace_path))
assert(marketplace.is_a?(Hash), "marketplace.json root must be an object")
assert(marketplace["name"].is_a?(String) && !marketplace["name"].strip.empty?, "marketplace name required")
assert(
  marketplace["owner"].is_a?(Hash) && marketplace["owner"]["name"].is_a?(String) && !marketplace["owner"]["name"].strip.empty?,
  "marketplace owner.name required"
)
assert(!has_key_recursive?(marketplace, "version"), "marketplace.json must not declare a version field")

plugins = marketplace["plugins"]
assert(plugins.is_a?(Array) && !plugins.empty?, "marketplace plugins array must be non-empty")

readme_text = File.read("README.md").gsub("\r\n", "\n")
readme_anchors = github_anchors(readme_text)

commands_usage = {}
run!("bash", "gos.sh", "__commands", "--details").each_line do |raw|
  name, usage, _desc = raw.chomp.split("|", 3)
  commands_usage[name] = usage if name && !name.empty?
end
assert(!commands_usage.empty?, "gos __commands --details must return commands")

env_vars = {}
run!("bash", "gos.sh", "__env").each_line do |raw|
  name = raw.chomp.split("|", 2).first
  env_vars[name] = true if name && !name.empty?
end
assert(!env_vars.empty?, "gos __env must return variables")

commands_checked = []
flags_checked = []
env_checked = []
links_checked = []

plugins.each do |plugin|
  assert(plugin.is_a?(Hash), "plugin entry must be an object")
  plugin_name = plugin["name"]
  source = plugin["source"]
  assert(plugin_name.is_a?(String) && !plugin_name.strip.empty?, "plugin name required")
  assert(source.is_a?(String) && source.start_with?("./"), "plugin source must start with ./: #{source.inspect}")
  assert(source.split("/").none? { |segment| segment == ".." }, "plugin source must not contain ..: #{source.inspect}")

  plugin_dir = source.sub(/\A\.\//, "")
  assert(File.directory?(plugin_dir), "plugin source directory must exist: #{plugin_dir}")
  assert(!File.exist?(File.join(plugin_dir, ".claude-plugin", "plugin.json")), "plugin dir must not ship .claude-plugin/plugin.json")

  if plugin["homepage"].is_a?(String) && plugin["homepage"] =~ %r{\Ahttps://github\.com/johnny4young/gos#(.+)\z}
    anchor = Regexp.last_match(1)
    assert(readme_anchors.key?(anchor), "marketplace homepage anchor ##{anchor} not found in README.md")
  end

  skill_path = File.join(plugin_dir, "SKILL.md")
  assert(File.file?(skill_path), "plugin skill file must exist: #{skill_path}")
  skill_raw = File.read(skill_path).gsub("\r\n", "\n")

  # 2. Frontmatter
  fm_match = skill_raw.match(/\A---\n(.*?)\n---\n(.*)\z/m)
  assert(!fm_match.nil?, "#{skill_path} must start with YAML frontmatter")
  frontmatter = YAML.safe_load(fm_match[1])
  body = fm_match[2]
  assert(frontmatter.is_a?(Hash), "#{skill_path} frontmatter must be a mapping")
  assert(frontmatter["name"] == File.basename(plugin_dir), "frontmatter name must match directory basename")
  assert(frontmatter["name"] == plugin_name, "frontmatter name must match marketplace plugin name")
  desc = frontmatter["description"]
  assert(desc.is_a?(String) && !desc.strip.empty? && desc.length <= 1536, "frontmatter description must be 1..1536 chars")
  assert(!frontmatter.key?("allowed-tools"), "#{skill_path} must not pre-approve allowed-tools")

  # 3. Extract code fences and inline code spans, verify CLI invocations
  code_snippets = []
  prose_parts = []
  in_fence = false
  fence_lines = []

  body.each_line do |raw|
    line = raw.chomp
    if !in_fence && line.start_with?("```")
      in_fence = true
      fence_lines = []
      next
    elsif in_fence && line.start_with?("```")
      in_fence = false
      fence_lines.each do |fl|
        cleaned = fl.sub(/\s+#.*\z/, "").strip
        code_snippets << cleaned unless cleaned.empty? || cleaned.start_with?("#")
      end
      next
    end

    if in_fence
      fence_lines << line
    else
      line.scan(/`([^`]+)`/) { |m| code_snippets << m[0].strip }
      prose_parts << line.gsub(/`[^`]+`/, "")
    end
  end
  assert(!in_fence, "#{skill_path} has an unclosed code fence")

  code_snippets.each do |snippet|
    snippet.split(/\s*(?:&&|\|\||;|\|)\s*/).each do |segment|
      tokens = segment.strip.split(/\s+/)
      tokens.shift while !tokens.empty? && tokens.first =~ /\A[A-Za-z_][A-Za-z0-9_]*=/
      next unless tokens.first == "gos" && tokens.length >= 2

      subcmd = tokens[1]
      next if subcmd.start_with?("<") && subcmd.end_with?(">")

      assert(commands_usage.key?(subcmd), "unknown gos command in #{skill_path}: #{subcmd.inspect} (from #{snippet.inspect})")
      commands_checked << subcmd
      usage = commands_usage.fetch(subcmd)

      tokens[2..-1].each do |tok|
        break if tok == "--"
        next if tok.start_with?("<") && tok.end_with?(">")
        next unless tok.start_with?("-")

        flag = tok.sub(/=.*\z/, "")
        pattern = /(?:^|[\s\[|])#{Regexp.escape(flag)}(?:$|[\s\]|=,])/
        assert(usage.match?(pattern), "unknown flag #{flag.inspect} for gos #{subcmd} (usage: #{usage.inspect})")
        flags_checked << "#{subcmd} #{flag}"
      end
    end
  end

  body.scan(/\bGOS_[A-Z0-9_]+\b/).uniq.each do |var|
    assert(env_vars.key?(var), "unknown GOS_* variable in #{skill_path}: #{var}")
    env_checked << var
  end

  # 4. Links in the skill (outside code blocks/spans)
  prose = prose_parts.join("\n")
  targets = []
  prose.scan(/\[[^\]]+\]\(([^)\s]+)\)/) { |m| targets << m[0] }
  prose.scan(%r{<((?:https?://|[a-zA-Z0-9._-]+/)[^>\s]+)>}) { |m| targets << m[0] }

  targets.each do |url|
    assert(url.start_with?("https://"), "skill link must be an absolute https:// URL: #{url.inspect}")
    if url =~ %r{\Ahttps://github\.com/johnny4young/gos/blob/main/([^#]+)(?:#.+)?\z}
      rel_path = Regexp.last_match(1)
      assert(File.exist?(rel_path), "skill link target missing in repo: #{rel_path}")
    elsif url =~ %r{\Ahttps://github\.com/johnny4young/gos#(.+)\z}
      anchor = Regexp.last_match(1)
      assert(readme_anchors.key?(anchor), "skill link anchor ##{anchor} not found in README.md")
    end
    links_checked << url
  end
end

assert(!commands_checked.empty?, "extractor must verify at least one gos command in SKILL.md")
assert(!flags_checked.empty?, "extractor must verify at least one CLI flag in SKILL.md")
assert(!env_checked.empty?, "extractor must verify at least one GOS_* variable in SKILL.md")
assert(!links_checked.empty?, "extractor must verify at least one link in SKILL.md")

# 5. One copy of agent steps: README links to SKILL.md and does not duplicate steps
agent_section = readme_text[/^### Agent-ready CLI\b.*?(?=^##+ |\n---\n|\z)/m]
assert(!agent_section.nil? && !agent_section.empty?, "README.md must have an Agent-ready CLI section")
assert(agent_section.include?("skills/gos/SKILL.md"), "README Agent-ready CLI must link to skills/gos/SKILL.md")
agent_section.each_line do |raw|
  line = raw.chomp
  assert(!line.lstrip.start_with?("gos "), "README Agent-ready CLI must not duplicate gos command steps: #{line.inspect}")
end

puts "ok - agent skill manifest, frontmatter, CLI parity (#{commands_checked.size} cmds, #{flags_checked.size} flags, #{env_checked.size} env), links (#{links_checked.size}), and single-copy README"
RUBY
