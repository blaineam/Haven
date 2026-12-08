#!/usr/bin/env ruby
# Guard for the GitHub Actions supply chain, on the PARSED workflow (not on its text, so a
# flow-style step or an odd layout cannot hide a violation). Fails when:
#   - a `uses:` (step, composite-action step or reusable-workflow job) is not a full 40-hex commit
#     SHA (local ./ paths and docker://...@sha256 are exempt);
#   - a container or service image is not pinned with @sha256:;
#   - a workflow has no top-level `permissions:` block, or any `permissions` (top level or job) is
#     write-all, or the top level grants a write scope (write scopes belong on the job that needs them);
#   - a workflow is triggered by pull_request_target, workflow_run, issue_comment or
#     pull_request_review(_comment) (they run with secrets on text an outsider controls);
#   - a `run:` script (or an actions/github-script `script:`) interpolates text somebody else can
#     choose: github.event.*, inputs.*, github.head_ref, github.ref_name. Pass them through `env:`.
# Usage: Scripts/check-actions-pinned.rb [repo-root]
require "yaml"

root = ARGV[0] || File.expand_path("..", __dir__)
Dir.chdir(root)
files = Dir[".github/workflows/*.{yml,yaml}", ".github/actions/*/action.{yml,yaml}"].sort
if files.empty?
  warn "check-actions-pinned: no workflow files found under #{root}/.github"
  exit 1
end

BAD_TRIGGERS = %w[pull_request_target workflow_run issue_comment pull_request_review pull_request_review_comment].freeze
UNTRUSTED = /\$\{\{\s*(github\.event[.\[]|inputs[.\[]|github\.head_ref|github\.ref_name)/.freeze
SHA_USES = %r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40}\z}.freeze

$failed = false
def bad(file, where, msg)
  warn "#{file}: #{where}: #{msg}"
  $failed = true
end

def check_uses(file, where, ref)
  return if ref.nil?
  ref = ref.to_s.strip
  return if ref.start_with?("./")
  return if ref =~ %r{\Adocker://\S+@sha256:[0-9a-f]{64}\z}
  bad(file, where, "not pinned to a full commit SHA: #{ref}") unless ref =~ SHA_USES
end

def check_image(file, where, spec)
  image = spec.is_a?(Hash) ? spec["image"] : spec
  return if image.nil?
  bad(file, where, "container image is not pinned with @sha256: #{image}") unless image.to_s =~ /@sha256:[0-9a-f]{64}\z/
end

def check_perms(file, where, perms, top)
  return if perms.nil?
  if perms.is_a?(String)
    bad(file, where, "permissions: #{perms}") if perms == "write-all"
  elsif perms.is_a?(Hash)
    perms.each do |scope, level|
      next unless level.to_s == "write"
      bad(file, where, "permissions: #{scope}: write at the top level (grant it on the job that needs it)") if top
    end
  else
    bad(file, where, "unreadable permissions block")
  end
end

def check_steps(file, where, steps)
  Array(steps).each_with_index do |step, i|
    next unless step.is_a?(Hash)
    name = "#{where} step #{i + 1}#{step["name"] ? " (#{step["name"]})" : ""}"
    check_uses(file, name, step["uses"]) if step.key?("uses")
    if step["run"].is_a?(String) && step["run"] =~ UNTRUSTED
      bad(file, name, "run: interpolates text others can choose (#{$1}); pass it through env:")
    end
    if step["uses"].to_s.start_with?("actions/github-script") && step.dig("with", "script").to_s =~ UNTRUSTED
      bad(file, name, "github-script interpolates text others can choose (#{$1})")
    end
  end
end

files.each do |f|
  doc = begin
    YAML.load(File.read(f))
  rescue StandardError => e
    bad(f, "-", "cannot parse: #{e.message}")
    next
  end
  unless doc.is_a?(Hash)
    bad(f, "-", "not a mapping")
    next
  end

  if f.start_with?(".github/actions/")
    check_steps(f, "action", doc.dig("runs", "steps"))
    next
  end

  # `on` parses as the boolean true in YAML 1.1.
  trig = doc.key?("on") ? doc["on"] : doc[true]
  names = case trig
          when Hash then trig.keys.map(&:to_s)
          when Array then trig.map(&:to_s)
          when nil then []
          else [trig.to_s]
          end
  (names & BAD_TRIGGERS).each { |t| bad(f, "on", "uses the #{t} trigger") }

  if doc.key?("permissions")
    check_perms(f, "permissions", doc["permissions"], true)
  else
    bad(f, "-", "no top-level permissions: block")
  end

  (doc["jobs"] || {}).each do |id, job|
    next unless job.is_a?(Hash)
    where = "job #{id}"
    check_uses(f, where, job["uses"]) if job.key?("uses")
    check_perms(f, "#{where} permissions", job["permissions"], false)
    check_image(f, "#{where} container", job["container"]) if job.key?("container")
    (job["services"] || {}).each { |n, s| check_image(f, "#{where} service #{n}", s) }
    check_steps(f, where, job["steps"])
  end
end

if $failed
  warn "check-actions-pinned: FAILED"
  exit 1
end
puts "check-actions-pinned: #{files.size} files OK"
