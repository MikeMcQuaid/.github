# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "tmpdir"
require "yaml"

# Tests shared configuration synchronisation.
class SharedConfigTest < Minitest::Test
  def test_syncs_an_existing_ruby_version_without_adding_dependabot
    Dir.mktmpdir do |directory|
      target = Pathname(directory)
      (target/".ruby-version").write("3.1.2\n")

      run_sync(target)

      assert_equal "#{RUBY_VERSION}\n", (target/".ruby-version").read
      refute_path_exists target/".github/dependabot.yml"
    end
  end

  def test_does_not_downgrade_an_existing_ruby_version
    Dir.mktmpdir do |directory|
      target = Pathname(directory)
      (target/".ruby-version").write("99.0.0\n")
      (target/"Gemfile").write("source \"https://rubygems.org\"\n")
      (target/"Gemfile.lock").write("BUNDLED WITH\n   4.0.0\n")
      bundle_log, bundle_executable = fake_bundle(target)

      run_sync(target, bundle_executable)

      assert_equal "99.0.0\n", (target/".ruby-version").read
      refute_path_exists bundle_log
    end
  end

  def test_generates_dependabot_updates_for_existing_manifests
    Dir.mktmpdir do |directory|
      target = Pathname(directory)
      (target/".github/workflows").mkpath
      (target/".github/workflows/tests.yml").write("---\n")
      (target/".github/dependabot.yml").write("version: 2\nupdates: []\n")
      (target/"Gemfile").write("source \"https://rubygems.org\"\n")
      (target/"Gemfile.lock").write("BUNDLED WITH\n   4.0.0\n")
      (target/"Package.swift").write("// swift-tools-version: 6.4\n")

      run_sync(target)

      dependabot_path = target/".github/dependabot.yml"
      assert_match(%r{\A# This file is synced from `MikeMcQuaid/\.github`, do not modify it directly\.\n},
                   dependabot_path.read)
      config = YAML.safe_load_file(dependabot_path)
      assert_equal %w[bundler github-actions swift],
                   config.fetch("updates").map { |update| update.fetch("package-ecosystem") }.sort
      assert(config.fetch("updates").all? { |update| update.fetch("schedule").fetch("day") == "friday" })
      refute_path_exists target/".ruby-version"
    end
  end

  def test_updates_an_existing_lockfile_for_a_ruby_repository
    Dir.mktmpdir do |directory|
      target = Pathname(directory)
      (target/".ruby-version").write("3.1.2\n")
      (target/"Gemfile").write("source \"https://rubygems.org\"\n")
      (target/"Gemfile.lock").write("BUNDLED WITH\n   4.0.0\n")
      bundle_log, bundle_executable = fake_bundle(target)

      run_sync(target, bundle_executable)

      bundle_arguments = bundle_log.readlines(chomp: true)
      refute_empty bundle_arguments.shift
      bundler_version = Gem::Specification.find_by_name("bundler").version.to_s
      assert_equal ["update", "--ruby", "--bundler=#{bundler_version}", "--quiet"], bundle_arguments
    end
  end

  def test_fails_when_bundler_fails
    Dir.mktmpdir do |directory|
      target = Pathname(directory)
      (target/".ruby-version").write("3.1.2\n")
      (target/"Gemfile").write("source \"https://rubygems.org\"\n")
      (target/"Gemfile.lock").write("BUNDLED WITH\n   4.0.0\n")
      bundle_log, bundle_executable = fake_bundle(target)
      bundle_executable.open("a") { |file| file.puts "exit 1" }

      _, _, status = Open3.capture3(
        Gem.ruby, (Pathname(__dir__)/"shared-config.rb").to_s, target.to_s, bundle_executable.to_s
      )

      assert_path_exists bundle_log
      refute_predicate status, :success?
    end
  end

  def test_creates_and_updates_sync_branches_from_a_shallow_clone
    push_branch_script = YAML.safe_load_file(Pathname(__dir__)/"../../workflows/sync-shared-config.yml")
                             .fetch("jobs")
                             .fetch("sync")
                             .fetch("steps")
                             .find { |step| step.fetch("name") == "Push sync branch" }
                             .fetch("run")

    output, status = Open3.capture2e({ "GH_TOKEN" => "" }, "bash", "-euo", "pipefail", "-c", push_branch_script)
    refute_predicate status, :success?
    assert_includes output, "SYNC_TOKEN is not set"

    [false, true].each do |existing_branch|
      Dir.mktmpdir do |directory|
        output, error, status = Open3.capture3(
          {
            "GH_TOKEN"            => "test",
            "GIT_CONFIG_GLOBAL"   => File::NULL,
            "GIT_AUTHOR_NAME"     => "Test",
            "GIT_AUTHOR_EMAIL"    => "test@example.com",
            "GIT_COMMITTER_NAME"  => "Test",
            "GIT_COMMITTER_EMAIL" => "test@example.com",
          },
          "bash", "-euo", "pipefail", "-c", <<~SH, chdir: directory
            git init --bare --initial-branch=main remote.git
            git clone "file://${PWD}/remote.git" seed
            cd seed
            git -c commit.gpgsign=false commit --allow-empty --message base
            git push origin main
            if #{existing_branch}; then
              git switch --create sync-shared-config
              git -c commit.gpgsign=false commit --allow-empty --message old
              git push origin sync-shared-config
            fi
            cd ..
            git clone --depth=1 "file://${PWD}/remote.git" target
            cd target
            git switch --create sync-shared-config
            git -c commit.gpgsign=false commit --allow-empty --message updated

            export GITHUB_OUTPUT="$PWD/push-output"
            gh() { [[ "$*" == "auth setup-git" ]]; }
            #{push_branch_script}
            grep -qx pushed=true "$GITHUB_OUTPUT"
            test "$(git rev-parse HEAD)" = "$(git ls-remote origin refs/heads/sync-shared-config | cut -f1)"
          SH
        )
        assert status.success?, "#{output}#{error}"
      end
    end
  end

  def test_repository_matrix_retries_without_duplicating_partial_results
    Dir.mktmpdir do |directory|
      gh = Pathname(directory)/"gh"
      gh.write(<<~SH)
        #!/bin/bash
        [[ "$1 $2" == "api graphql" && "$*" == *--paginate* ]] || exit 1
        echo '{"data":{"repositoryOwner":{"repositories":{"nodes":[
          {"nameWithOwner":"owner/ruby","ruby":{"__typename":"Blob"}},
          {"nameWithOwner":"owner/other","ruby":null,"dependabot":null}
        ]}}}}'
        if [[ ! -f attempted ]]; then
          touch attempted
          exit 1
        fi
        echo '{"data":{"repositoryOwner":{"repositories":{"nodes":[
          {"nameWithOwner":"owner/dependabot","dependabot":{"__typename":"Blob"}}
        ]}}}}'
      SH
      gh.chmod(0755)

      output, status = Open3.capture2e(
        {
          "PATH"                    => "#{directory}:#{ENV.fetch("PATH")}",
          "GITHUB_REPOSITORY_OWNER" => "owner",
          "GITHUB_OUTPUT"           => "output",
        },
        "bash", (Pathname(__dir__)/"../../scripts/repository-matrix.sh").to_s, chdir: directory
      )
      assert_predicate status, :success?, output
      assert_equal 'matrix=["owner/ruby","owner/dependabot"]', (Pathname(directory)/"output").read.chomp
    end
  end

  def test_automerge_only_merges_ready_dependabot_pull_requests
    pull = {
      author:            { __typename: "Bot", login: "dependabot" },
      number:            1,
      headRefOid:        "abc",
      isCrossRepository: false,
      isDraft:           false,
      statusCheckRollup: { state: "SUCCESS" },
    }
    output, status = run_automerge(
      pull,
      pull.merge(number: 2, author: { __typename: "User", login: "dependabot" }),
      pull.merge(number: 3, author: { __typename: "Bot", login: "another-bot" }),
      pull.merge(number: 4, isCrossRepository: true),
      pull.merge(number: 5, isDraft: true),
      pull.merge(number: 6, statusCheckRollup: { state: "PENDING" }),
      pull.merge(number: 7, autoMergeRequest: { enabledAt: "today" }),
      pull.merge(number: 8, headRefOid: "def", statusCheckRollup: nil),
    )
    assert_predicate status, :success?, output
    assert_equal ["pr merge 1 --auto --merge --match-head-commit abc",
                  "pr merge 8 --auto --merge --match-head-commit def"], output.lines(chomp: true)

    output, status = run_automerge(pull.merge(statusCheckRollup: { state: "FAILURE" }))
    refute_predicate status, :success?
    refute_includes output, "pr merge"

    output, status = run_automerge(pull.merge(number: 9), pull, fail_on: 9)
    refute_predicate status, :success?
    assert_includes output, "pr merge 1 "
  end

  private

  def run_automerge(*pulls, fail_on: nil)
    script = YAML.safe_load_file(Pathname(__dir__)/"../../workflows/automerge-dependabot.yml")
                 .fetch("jobs").fetch("automerge").fetch("steps").first.fetch("run")
    Dir.mktmpdir do |directory|
      Open3.capture2e(
        { "GH_TOKEN" => "test", "GH_REPO" => "owner/repo", "RUNNER_TEMP" => directory },
        "bash", "-euo", "pipefail", "-c", <<~SH
          gh() {
            if [[ "$1" == api ]]; then
              echo '#{JSON.generate(data: { repository: { pullRequests: { nodes: pulls } } })}'
            else
              echo "$*"
              [[ "$3" != "#{fail_on}" ]]
            fi
          }
          #{script}
        SH
      )
    end
  end

  def fake_bundle(target)
    (target/"bin").mkpath
    bundle_log = target/"bundle.log"
    (target/"bin/bundle").write(<<~RUBY)
      File.write(#{bundle_log.to_s.dump}, ([ENV.fetch("BUNDLE_PATH")] + ARGV).join("\n"))
    RUBY
    [bundle_log, target/"bin/bundle"]
  end

  def run_sync(target, *arguments)
    output, error, status = Open3.capture3(
      Gem.ruby,
      (Pathname(__dir__)/"shared-config.rb").to_s,
      target.to_s,
      *arguments.map(&:to_s),
    )
    assert status.success?, "#{output}#{error}"
  end
end
