# frozen_string_literal: true

require "rubygems/version"
require "tmpdir"
require "yaml"

# Validate the invocation and resolve the shared files in the target repository.
abort "Usage: #{$PROGRAM_NAME} TARGET_DIRECTORY [BUNDLE_EXECUTABLE]" unless ARGV.length.between?(1, 2)

target = Pathname(ARGV.fetch(0)).expand_path
abort "#{target} is not a directory" unless target.directory?

ruby_version = target/".ruby-version"
gemfile = target/"Gemfile"
gemfile_lock = target/"Gemfile.lock"
workflows = target.glob(".github/workflows/*.{yml,yaml}")

# Match an existing Ruby version to the running Ruby without downgrading a newer target.
shared_ruby_version = "#{RUBY_VERSION}\n"
sync_ruby_version = ruby_version.file? &&
                    Gem::Version.new(shared_ruby_version.chomp) >= Gem::Version.new(ruby_version.read.chomp)
if sync_ruby_version
  ruby_version.write(shared_ruby_version)
  # Allow Homebrew to install newer patches between weekly syncs.
  if gemfile.file?
    contents = gemfile.read
    updated = contents.sub(%r{^ruby (?:file: "\.ruby-version"|"~> [\d.]+" # Synced from MikeMcQuaid/\.github)$},
                           "ruby \"~> #{RUBY_VERSION}\" # Synced from MikeMcQuaid/.github")
    gemfile.write(updated) if updated != contents
  end
end

scripts = []
if gemfile.file? && gemfile.read.match?(/^[ \t]*gem(?:\s+|\(\s*)["']jekyll["']/)
  scripts << "script/bootstrap"
  launcher = target/"bin/jekyll"
  # Keep launchers that also check the project's Git hooks.
  scripts << "bin/jekyll" if !launcher.file? || !launcher.read.match?(/core\.hooksPath/i)

  # Some sites publish downloads in bin/ and exclude build scripts individually.
  config = target/"_config.yml"
  if config.file?
    contents = config.read
    updated = contents.sub(/^exclude:\n(?:  - .+\n?)+/) do |list|
      next list if list.include?("bin/jekyll")

      list.sub(%r{^  - bin/\w}, "  - bin/jekyll\n\\0")
    end
    config.write(updated) if updated != contents
  end
end

# Replace only the known inline scripts, preserving workflow comments and action pins.
commands = YAML.safe_load_file(Pathname(__dir__)/"inline-xcode.yml").invert
workflows.each do |workflow|
  contents = workflow.read
  updated = contents.gsub(/^ {8}run: \|\n((?:\n* {10}.*\n?)+)/) do |step|
    command = commands[Regexp.last_match(1).gsub(/^ {10}/, "")]
    command ? "        run: #{command}\n" : step
  end
  workflow.write(updated) if updated != contents
  scripts << "script/select-xcode" if updated.match?(%r{^ +run: script/select-xcode(?: |$)})
end
scripts.uniq.each do |script|
  path = target/script
  path.dirname.mkpath
  path.write((Pathname(__dir__)/script).read)
  path.chmod(0755)
end

ecosystems = {
  "bundler"        => gemfile.file? && gemfile_lock.file?,
  "docker"         => (target/"Dockerfile").file?,
  "github-actions" => workflows.any?,
  "swift"          => (target/"Package.swift").file?,
}
if ecosystems.value?(true)
  config = YAML.safe_load_file(Pathname(__dir__)/"dependabot.template.yml")
  config.fetch("updates").select! { |update| ecosystems.fetch(update.fetch("package-ecosystem")) }
  dependabot = target/".github/dependabot.yml"
  dependabot.dirname.mkpath
  dependabot.write(
    "# This file is synced from `MikeMcQuaid/.github`, do not modify it directly.\n#{config.to_yaml}",
  )
end

# Refresh Ruby and Bundler metadata in an existing lockfile using an isolated bundle path.
if sync_ruby_version && ecosystems.fetch("bundler")
  bundler_version = Gem::Specification.find_by_name("bundler").version.to_s
  Dir.mktmpdir do |bundle_path|
    system(
      {
        "BUNDLE_PATH"     => bundle_path,
        # Stop Bundler switching to the lockfile's version at startup: it may
        # only resolve under an older system Ruby, which then rejects the
        # freshly synced `.ruby-version` in the Gemfile.
        "BUNDLER_VERSION" => bundler_version,
      },
      Gem.ruby,
      ARGV.fetch(1) { Gem.bin_path("bundler", "bundle") },
      # Pin --bundler to the running version: bare --bundler installs the
      # newest Bundler and re-execs it through the system Ruby.
      "update", "--ruby", "--bundler=#{bundler_version}", "--quiet",
      chdir:     target,
      out:       File::NULL,
      exception: true
    )
  end
end
