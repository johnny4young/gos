#!/usr/bin/env bash
# The agent skill must only name commands, flags and variables that gos has.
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

def manifest(*args)
  out, err, status = Open3.capture3("bash", "gos.sh", *args)
  assert(status.success?, "gos #{args.join(' ')} failed: #{err}")
  out.each_line.map { |line| line.chomp.split("|", 3) }
end

usage = manifest("__commands", "--details").to_h { |name, synopsis| [name, synopsis] }
variables = manifest("__env").map(&:first)

assert(File.file?(".claude-plugin/marketplace.json"), ".claude-plugin/marketplace.json must exist")
marketplace = JSON.parse(File.read(".claude-plugin/marketplace.json"))
# Without a version, commits on main are the versions and releases stamp nothing.
assert(!JSON.generate(marketplace).include?('"version":'), "marketplace.json must not declare a version")
plugin = marketplace.fetch("plugins").fetch(0)
# Any wider source would install more than the skill.
assert(plugin["source"] == "./skills/gos", "the plugin must ship only skills/gos")

skill = File.read("skills/gos/SKILL.md").gsub("\r\n", "\n")
front = YAML.safe_load(skill[/\A---\n(.*?)\n---\n/m, 1].to_s)
assert(front.is_a?(Hash) && front["name"] == plugin["name"], "skill name must match the plugin")
assert((1..1536).cover?(front["description"].to_s.length), "skill description must be 1..1536 characters")
assert(!front.key?("allowed-tools"), "the skill must not pre-approve tools")

fence = /^```\w*\n(.*?)^```/m
snippets = skill.scan(fence).flat_map { |block| block.first.lines }
snippets += skill.gsub(fence, "").scan(/`([^`]+)`/).flatten
commands = 0
snippets.each do |snippet|
  words = snippet.sub(/\s+#.*/, "").split
  start = words.index("gos")
  next unless start && words[start + 1]

  command, *rest = words.drop(start + 1)
  assert(usage.key?(command), "unknown gos command: #{snippet.strip}")
  commands += 1
  rest.take_while { |word| word != "--" }.grep(/\A--/).each do |flag|
    assert(usage[command].scan(/--[a-z0-9-]+/).include?(flag), "unknown flag for gos #{command}: #{flag}")
  end
end
assert(commands.positive?, "found no gos command to check in the skill")

skill.scan(/\bGOS_[A-Z0-9_]+/).uniq.each do |name|
  assert(variables.include?(name), "unknown variable: #{name}")
end
skill.scan(%r{github\.com/johnny4young/gos/blob/main/([^\s>#)]+)}).flatten.each do |path|
  assert(File.exist?(path), "skill links to a missing file: #{path}")
end
assert(File.read("README.md").include?("(skills/gos/SKILL.md)"), "README.md must link to the skill")

puts "ok - agent skill matches gos (#{commands} command mentions)"
RUBY
