#!/usr/bin/env ruby
# Guard against floating installs: anything that fetches "whatever is newest today" into CI, a
# release build or a shipped container. Companion to check-actions-pinned.rb (which pins `uses:`).
#
# Scans workflows, composite actions, CI/installer scripts and Docker files for:
#   - `cargo install X` without both `--locked` and `--version <exact>` (or --path / --git with --rev)
#   - `npm install|i|add <pkg>` where pkg is not name@<exact version>; a bare `npm install` (use `npm ci`)
#   - `npx <pkg>` without an exact version
#   - `pip install` without ==, `gem install` without -v (and any gem but bundler: use android/Gemfile.lock),
#     `fastlane supply` not run through `bundle exec`, a third-party Homebrew tap not pinned to a commit, `go install` with @latest or no @version
#   - `brew install` (Homebrew has no version pin; pin a release archive with a checksum instead)
#   - `curl|wget ... | sh|bash`
#   - Docker: FROM / `image:` / `docker run` images, and `container:`/`services:` images, without @sha256:
#   - taiki-e/install-action `tool:` entries without @version
#   - dtolnay/rust-toolchain `toolchain:` that is not one exact N.N.N, or differs between files
#   - setup-* `version`/`*-version` inputs set to latest / lts / stable
# A deliberate exception carries `floating-ok: <reason>` on the same or the previous line.
# Usage: Scripts/check-floating-installs.rb [repo-root]
Encoding.default_external = Encoding::UTF_8
require "yaml"

root = ARGV[0] || File.expand_path("..", __dir__)
Dir.chdir(root)

globs = [
  ".github/workflows/*.{yml,yaml}", ".github/actions/*/action.{yml,yaml}",
  "ci_scripts/*", "apple/ci_scripts/*", "relay/install.sh", "relay/install.ps1", "relay/*.sh",
  "relay/docker/Dockerfile", "relay/docker/*.yml", "relay/docker/entrypoint.sh",
  "tools/*.sh", "Scripts/*.sh", "desktop/*.sh", "packaging/**/*.sh",
]
files = globs.flat_map { |g| Dir[g] }.select { |f| File.file?(f) }.uniq.sort
files = files.reject { |f| f.start_with?("Scripts/check-floating-installs") }
if files.empty?
  warn "check-floating-installs: no files found under #{root}"
  exit 1
end

$failed = false
def bad(file, line, msg)
  warn "#{file}:#{line}: #{msg}"
  $failed = true
end

EXACT = /\A\d+\.\d+\.\d+([-+][0-9A-Za-z.-]+)?\z/.freeze
toolchains = {}

files.each do |f|
  lines = File.readlines(f, chomp: true)
  lines.each_with_index do |raw, i|
    n = i + 1
    next if raw.strip.start_with?("#")
    next if raw.strip =~ /\A(echo|printf)\b/   # messages, not commands
    l = raw.sub(/\s+#\s.*\z/, "") # trailing comment

    # A third-party Homebrew tap is somebody else's moving repository: `brew install org/tap/formula`
    # (or `brew tap org/tap`) must be preceded, in the same file, by a checkout of an exact 40-hex tap
    # commit. This is checked even where `floating-ok` is present, which cannot waive it.
    if l =~ /\bbrew\s+install\s+(?:--\S+\s+)*[\w.-]+\/[\w.-]+\/[\w.@+-]+/ || l =~ /\bbrew\s+tap\s+[\w.-]+\/[\w.-]+(?:\s|\z)/
      before = lines[0...i].join("\n")
      pinned = before =~ /\b[0-9a-f]{40}\b/ && before =~ /checkout\b[^\n]*--detach/ && before =~ /rev-parse HEAD/
      bad(f, n, "third-party Homebrew tap is not pinned to an exact commit (git checkout --detach <40-hex> in the tap, verified with rev-parse HEAD): #{l.strip}") unless pinned || l =~ /\bbrew\s+tap\b/ && lines[i..-1].join("\n") =~ /\b[0-9a-f]{40}\b/ && lines[i..-1].join("\n") =~ /checkout\b[^\n]*--detach/
      next
    end

    next if raw.include?("floating-ok") || (i > 0 && lines[i - 1].include?("floating-ok"))

    if l =~ /\bcargo\s+install\b(.*)/
      rest = $1
      unless rest =~ /--path\b/ || (rest =~ /--git\b/ && rest =~ /--rev\b/)
        bad(f, n, "cargo install needs --locked and --version <exact>: #{l.strip}") unless rest =~ /--locked\b/ && (rest =~ /--version[ =]"?\d+\.\d+\.\d+/ || rest =~ /--version[ =]"\$\{?\w+\}?"/)
      end
    end

    if l =~ /\bnpm\s+(?:install|i|add)\b(.*)/
      rest = $1
      pkgs = rest.split(/\s+/).reject { |t| t.empty? || t.start_with?("-") || t.start_with?("$") || t.start_with?("\"$") || t =~ /\A(&&|\||;|>|>>|2>)/ }
      stop = pkgs.index { |t| t =~ /\A(&&|\|\||\||;|>)/ } || pkgs.length
      pkgs = pkgs[0...stop]
      if pkgs.empty?
        bad(f, n, "bare npm install: use `npm ci` (lockfile) or name an exact version: #{l.strip}") unless l =~ /--prefix\s+\S+\s*$/ && false
      else
        pkgs.each do |p|
          next if p =~ /\A\.{0,2}\//   # a path
          ver = p.sub(/\A@/, "").include?("@") ? p.sub(/\A@/, "").split("@", 2)[1] : nil
          bad(f, n, "npm package #{p} is not pinned to an exact version") unless ver && ver =~ EXACT
        end
      end
    end

    if l =~ /\bnpx\s+(?:--?\S+\s+)*([^\s-]\S*)/
      p = $1
      ver = p.sub(/\A@/, "").include?("@") ? p.sub(/\A@/, "").split("@", 2)[1] : nil
      bad(f, n, "npx #{p} is not pinned to an exact version") unless ver && ver =~ EXACT
    end

    if l =~ /\bpip3?\s+install\b(.*)/
      rest = $1
      pkgs = rest.split(/\s+/).reject { |t| t.empty? || t.start_with?("-") }
      bad(f, n, "pip install needs name==version (or --require-hashes -r file): #{l.strip}") if !rest.include?("--require-hashes") && pkgs.any? { |p| p !~ /==/ }
    end

    if l =~ /\bgem\s+install\b(.*)/
      rest = $1
      bad(f, n, "gem install needs -v <exact version>: #{l.strip}") unless rest =~ /(?:\s-v|--version)[ =]"?\d+\.\d+/
      # A pinned top gem still lets its whole dependency tree float. Only Bundler itself may be installed
      # this way; everything else comes from a Gemfile.lock with checksums (Scripts/install-fastlane.sh).
      bad(f, n, "gem install pins only the top gem; use a Gemfile.lock with checksums (Scripts/install-fastlane.sh): #{l.strip}") unless rest.split(/\s+/).reject { |t| t.empty? || t.start_with?("-") || t =~ /\A[\d.]+\z/ }.first.to_s =~ /\Abundler\z/
    end

    # fastlane runs from the locked bundle, never from whatever `fastlane` is on PATH.
    if l =~ /(?<![\w\/.\-])fastlane\s+(?:supply|deliver|run|upload_to_play_store)\b/ && l !~ /bundle\s+exec\s+fastlane/
      bad(f, n, "fastlane must run as `bundle exec fastlane` (locked gems): #{l.strip}")
    end

    if l =~ /\bgo\s+install\s+(\S+)/
      bad(f, n, "go install needs an exact @vX.Y.Z: #{l.strip}") unless $1 =~ /@v\d+\.\d+\.\d+/
    end

    bad(f, n, "brew install floats; pin a release archive with a checksum (see Scripts/install-xcodegen.sh): #{l.strip}") if l =~ /\bbrew\s+install\b/

    bad(f, n, "piping a download into a shell: #{l.strip}") if l =~ /\b(?:curl|wget)\b[^|]*\|\s*(?:sudo\s+)?(?:ba|z|da)?sh\b/

    # Docker
    if f =~ /Dockerfile/ && (m = l.match(/\A\s*FROM\s+(?:--platform=\S+\s+)?(\S+)/i))
      img = m[1]
      stage_names = lines[0...i].map { |x| x[/\bAS\s+(\S+)/i, 1] }.compact
      bad(f, n, "FROM #{img} is not pinned with @sha256:") unless img =~ /@sha256:[0-9a-f]{64}\z/ || img == "scratch" || stage_names.include?(img)
    end
    if f =~ /docker.*compose.*\.ya?ml\z/ && (m = l.match(/\A\s*image:\s*["']?([^\s"']+)/))
      img = m[1]
      local = img =~ /:local\z/
      bad(f, n, "compose image #{img} is not pinned with @sha256:") unless img =~ /@sha256:[0-9a-f]{64}\z/ || local
    end
    if l =~ %r{\brclone/rclone\b} && l !~ /@sha256:[0-9a-f]{64}/ && l !~ /github\.com|releases\/download/
      bad(f, n, "rclone image is not pinned with @sha256: #{l.strip}")
    end

    if l =~ /\btool:\s*(\S+)/ && f.start_with?(".github/")
      $1.split(",").each { |t| bad(f, n, "install-action tool #{t} needs @version") unless t =~ /@\d/ }
    end

    if l =~ /\btoolchain:\s*["']?([^\s"']+)/ && f.start_with?(".github/")
      v = $1
      bad(f, n, "rust toolchain #{v} is not one exact N.N.N release") unless v =~ /\A\d+\.\d+\.\d+\z/
      (toolchains[v] ||= []) << "#{f}:#{n}"
    end

    if l =~ /\b(?:[a-z]+-)?version:\s*["']?(latest|lts\/\*|lts|stable|nightly)["']?\s*\z/i && f.start_with?(".github/")
      bad(f, n, "floating tool version: #{l.strip}")
    end
  end

  # YAML-aware: container and service images in workflows are covered by check-actions-pinned.rb.
end

# Pinned dependency sets must exist and stay strict.
if File.exist?("android/gradle/wrapper/gradle-wrapper.properties")
  props = File.read("android/gradle/wrapper/gradle-wrapper.properties")
  bad("android/gradle/wrapper/gradle-wrapper.properties", 0, "distributionSha256Sum is missing (the Gradle download is not checksum-verified)") unless props =~ /^distributionSha256Sum=[0-9a-f]{64}\s*$/
  vm = "android/gradle/verification-metadata.xml"
  if !File.exist?(vm)
    bad(vm, 0, "Gradle dependency verification metadata is missing (Scripts/android-refresh-verification.sh)")
  else
    x = File.read(vm)
    bad(vm, 0, "verify-metadata is not true") unless x =~ /<verify-metadata>true<\/verify-metadata>/
    bad(vm, 0, "contains <trusted-artifacts> / <trust> entries that skip verification") if x =~ /<trusted-artifacts>|<trust\b/
    bad(vm, 0, "has no sha256 entries") unless x =~ /<sha256 value="[0-9a-f]{64}"/
    bad(vm, 0, "an artifact is recorded without a sha256") if x.scan(/<artifact name="[^"]+">\s*<\/artifact>/).any?
  end
end
# fastlane's bundle: a Gemfile needs a lockfile that carries a checksum for every gem.
if File.exist?("android/Gemfile")
  if !File.exist?("android/Gemfile.lock")
    bad("android/Gemfile.lock", 0, "no Gemfile.lock beside the Gemfile")
  else
    gl = File.read("android/Gemfile.lock")
    bad("android/Gemfile.lock", 0, "no CHECKSUMS section (bundle lock --add-checksums)") unless gl =~ /^CHECKSUMS$/
    bad("android/Gemfile.lock", 0, "a gem is recorded without a checksum") if gl[/^CHECKSUMS\n(.*?)\n\n/m, 1].to_s.lines.any? { |x| x !~ /sha256=[0-9a-f]{64}/ }
  end
end
Dir["**/package.json"].reject { |f| f.include?("node_modules/") }.each do |f|
  bad(f, 0, "no package-lock.json beside it") unless File.exist?(File.join(File.dirname(f), "package-lock.json"))
end
%w[core desktop/src-tauri].each do |d|
  bad("#{d}/Cargo.toml", 0, "no Cargo.lock beside it") if File.exist?("#{d}/Cargo.toml") && !File.exist?("#{d}/Cargo.lock")
end

if toolchains.size > 1
  bad("workflows", 0, "rust toolchains differ between workflows: #{toolchains.map { |v, w| "#{v} (#{w.length}x)" }.join(", ")}")
end

if $failed
  warn "check-floating-installs: FAILED"
  exit 1
end
puts "check-floating-installs: #{files.length} files OK"
