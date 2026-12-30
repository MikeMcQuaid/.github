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
      (target/"Gemfile").write("ruby file: \".ruby-version\"\n\ngem \"jekyll\"\n")
      brewfile = "brew \"ruby\", version_file: \".ruby-version\"\n"
      (target/"Brewfile").write(brewfile)

      run_sync(target)

      assert_equal "#{RUBY_VERSION}\n", (target/".ruby-version").read
      assert_includes (target/"Gemfile").read, "ruby \"~> #{RUBY_VERSION}\""
      assert_includes (target/"Gemfile").read, "\n\ngem \"jekyll\"\n"
      assert_equal brewfile, (target/"Brewfile").read
      refute_path_exists target/".github/dependabot.yml"

      (target/"Gemfile").write("ruby \"~> 3.1.2\" # Synced from MikeMcQuaid/.github\n")
      run_sync(target)
      assert_includes (target/"Gemfile").read, "ruby \"~> #{RUBY_VERSION}\""

      (target/"Gemfile").write("ruby \">= 3.1\"\n")
      run_sync(target)
      assert_equal "ruby \">= 3.1\"\n", (target/"Gemfile").read
    end
  end

  def test_does_not_downgrade_an_existing_ruby_version
    Dir.mktmpdir do |directory|
      target = Pathname(directory)
      (target/".ruby-version").write("99.0.0\n")
      (target/"Gemfile").write("ruby file: \".ruby-version\"\n")
      (target/"Gemfile.lock").write("BUNDLED WITH\n   4.0.0\n")
      bundle_log, bundle_executable = fake_bundle(target)

      run_sync(target, bundle_executable)

      assert_equal "99.0.0\n", (target/".ruby-version").read
      assert_equal "ruby file: \".ruby-version\"\n", (target/"Gemfile").read
      refute_path_exists bundle_log
    end
  end

  def test_pins_eventmachine_for_jekyll_on_ruby_4_1
    Dir.mktmpdir do |directory|
      target = Pathname(directory)
      (target/".ruby-version").write("4.0.10\n")
      gemfile = target/"Gemfile"
      gemfile.write("gem 'jekyll'\n# gem 'eventmachine'\n")

      run_sync(target)

      synced = gemfile.read
      if Gem.ruby_version >= Gem::Version.new("4.1")
        assert_match(%r{^gem "eventmachine", github: "eventmachine/eventmachine", ref: "\h{40}"$}, synced)
      else
        refute_match(/^gem "eventmachine"/, synced)
      end

      run_sync(target)
      assert_equal synced, gemfile.read

      custom = "gem 'jekyll'\ngem('eventmachine', path: 'vendor/eventmachine')\n"
      gemfile.write(custom)
      run_sync(target)
      assert_equal custom, gemfile.read
    end
  end

  def test_seeds_dependabot_only_for_detected_ecosystems
    Dir.mktmpdir do |directory|
      target = Pathname(directory)
      config = target/".github/dependabot.yml"
      (target/".github/workflows").mkpath
      (target/".github/workflows/README.md").write("")
      run_sync(target)
      refute_path_exists config

      (target/".github/workflows/ci.yaml").write("---\n")
      run_sync(target)
      assert_equal ["github-actions"],
                   YAML.safe_load_file(config).fetch("updates").map { |update| update.fetch("package-ecosystem") }
      refute_path_exists target/"script/select-xcode"

      config.unlink
      (target/"Dockerfile").write("")
      (target/"Gemfile").write("")
      (target/"Gemfile.lock").write("")
      run_sync(target)
      assert_equal %w[bundler docker github-actions],
                   YAML.safe_load_file(config).fetch("updates").map { |update| update.fetch("package-ecosystem") }
    end
  end

  def test_detects_jekyll_and_preserves_a_launcher_that_checks_git_hooks
    Dir.mktmpdir do |directory|
      target = Pathname(directory)
      launcher = target/"bin/jekyll"
      bootstrap = target/"script/bootstrap"
      (target/"Gemfile").write("# gem 'jekyll'\ngem 'jekyll-seo-tag'\n")
      run_sync(target)
      refute_path_exists launcher
      refute_path_exists bootstrap

      ["gem 'jekyll', '~> 4.0'", 'gem "jekyll"'].each do |gem|
        (target/"Gemfile").write("#{gem}\n")
        run_sync(target)
        assert_equal "#{gem}\n", (target/"Gemfile").read
        assert_predicate launcher, :executable?
        assert_includes launcher.read, "bundle exec jekyll"
        assert_predicate bootstrap, :executable?
        assert_includes bootstrap.read, "brew bundle --check --install env"
        launcher.unlink
      end

      launcher.write("git config --get core.hooksPath\n")
      bootstrap.write("old bootstrap\n")
      run_sync(target)
      assert_equal "git config --get core.hooksPath\n", launcher.read
      assert_includes bootstrap.read, "brew bundle --check --install env"
    end
  end

  def test_jekyll_runs_from_the_checkout_when_invoked_elsewhere
    Dir.mktmpdir do |directory|
      target = Pathname(directory).realpath/"site"
      system("git", "init", "--quiet", target.to_s, exception: true)
      (target/"Gemfile").write("gem 'jekyll'\n")
      run_sync(target)
      bundle_log, bundle_executable = fake_bundle(target)
      bundle_executable.chmod(0755)

      output, status = Open3.capture2e(
        { "PATH" => "#{target}/bin:#{ENV.fetch("PATH")}" },
        (target/"bin/jekyll").to_s, "build", chdir: directory
      )
      assert_predicate status, :success?, output
      assert_path_exists bundle_log
      assert_equal ["#{target}/vendor/bundle", "exec", "jekyll", "build"], bundle_log.readlines(chomp: true)
    end
  end

  def test_excludes_the_jekyll_launcher_when_other_files_in_bin_are_published
    Dir.mktmpdir do |directory|
      target = Pathname(directory)
      (target/"Gemfile").write("gem 'jekyll'\n")
      config = target/"_config.yml"
      config.write("exclude:\n  - bin/dev\n  - bin/setup\ninclude:\n  - bin/download\n")

      2.times { run_sync(target) }

      assert_equal "exclude:\n  - bin/jekyll\n  - bin/dev\n  - bin/setup\ninclude:\n  - bin/download\n", config.read
    end
  end

  def test_syncs_the_xcode_script_without_editing_workflows
    ["script/select-xcode", "script/select-xcode 27.2"].each do |command|
      Dir.mktmpdir do |directory|
        target = Pathname(directory)
        workflow = target/".github/workflows/build.yaml"
        workflow.dirname.mkpath
        contents = "      - name: Select Xcode\n        run: #{command}\n"
        workflow.write(contents)
        script = target/"script/select-xcode"

        run_sync(target)
        assert_predicate script, :executable?
        script.write("outdated\n")
        run_sync(target)
        assert_equal (Pathname(__dir__)/"script/select-xcode").read, script.read
        assert_equal contents, workflow.read
      end
    end
  end

  def test_select_xcode_checks_the_installed_version
    [
      ["27.1", [], false],
      ["27.10", [], true],
      ["27.2", ["27.2"], true],
      ["27.10", ["27.2"], false],
    ].each do |version, arguments, expected|
      output, status = Open3.capture2e(
        "bash", "-c", <<~SH, "bash", *arguments
          find() { echo /Applications/Xcode_27.2.app; }
          sudo() { [[ "$*" == "xcode-select -s /Applications/Xcode_27.2.app/Contents/Developer" ]]; }
          xcodebuild() { echo "Xcode #{version}"; echo "Build version 18B"; }
          source "#{__dir__}/script/select-xcode"
        SH
      )
      assert_equal expected, status.success?, output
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
            "HAS_CHANGES"         => "true",
            "PR"                  => existing_branch ? "42" : "",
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
              echo old > config
              git add config
              git -c commit.gpgsign=false commit --message old
              git push origin sync-shared-config
            fi
            cd ..
            git clone --depth=1 "file://${PWD}/remote.git" target
            cd target
            git switch --create sync-shared-config
            echo updated > config
            git add config
            git -c commit.gpgsign=false commit --message updated

            export GITHUB_OUTPUT="$PWD/push-output"
            gh() {
              if [[ "$*" == "pr close 42 --delete-branch" ]]; then
                touch closed
              else
                [[ "$*" == "auth setup-git" ]]
              fi
            }
            reconcile() (
              #{push_branch_script}
            )
            reconcile
            grep -qx pushed=true "$GITHUB_OUTPUT"
            pushed=$(git rev-parse HEAD)
            test "$pushed" = "$(git ls-remote origin refs/heads/sync-shared-config | cut -f1)"

            # A different commit with the same tree should not restart CI.
            : > "$GITHUB_OUTPUT"
            git -c commit.gpgsign=false commit --allow-empty --message rerun
            PR=42 reconcile
            test ! -s "$GITHUB_OUTPUT"
            test "$pushed" = "$(git ls-remote origin refs/heads/sync-shared-config | cut -f1)"
            test ! -f closed

            HAS_CHANGES="" reconcile
            test ! -s "$GITHUB_OUTPUT"
            if #{existing_branch}; then test -f closed; else test ! -f closed; fi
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
          {"nameWithOwner":"owner/game","workflows":{"__typename":"Tree"}},
          {"nameWithOwner":"owner/site","gemfile":{"__typename":"Blob"},
           "rakefile":{"text":"# Site tests\\ntask test:  :jekyll do"}},
          {"nameWithOwner":"owner/container","docker":{"__typename":"Blob"},
           "rakefile":{"text":"# task test: :jekyll"}},
          {"nameWithOwner":"owner/app","swift":{"__typename":"Blob"}},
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
      matrix = JSON.parse((Pathname(directory)/"output").read.delete_prefix("matrix="))
      assert_equal %w[owner/ruby owner/game owner/site owner/container owner/app owner/dependabot],
                   matrix.map { |entry| entry.fetch("repository") }
      assert_equal [false, false, true, false, false, false], matrix.map { |entry| entry.fetch("jekyll_tests") }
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

    output, status = run_automerge(pull.merge(statusCheckRollup: nil), jekyll_tests: true)
    refute_includes output, "pr merge"
    assert_predicate status, :success?, output
  end

  def test_website_sync_waits_for_the_jekyll_job_on_the_pushed_commit
    script = YAML.safe_load_file(Pathname(__dir__)/"../../workflows/sync-shared-config.yml")
                 .fetch("jobs").fetch("sync").fetch("steps").last.fetch("run")
    %w[success failure skipped cancelled].each do |conclusion|
      jobs = [{ name: "other", conclusion: "success" }, { name: "tests", conclusion: }]
      Dir.mktmpdir do |directory|
        output, status = Open3.capture2e(
          { "GH_REPO" => "owner/site", "JEKYLL_TESTS" => "true", "PR" => "12", "RUNNER_TEMP" => directory },
          "bash", "-euo", "pipefail", "-c", <<~SH
            git() { echo abc; }
            sleep() { [[ ! -f "$RUNNER_TEMP/waited" ]] && touch "$RUNNER_TEMP/waited"; }
            gh() {
              case "$1 $2" in
                "api repos/$GH_REPO/actions/workflows/tests.yml/runs?event=pull_request&head_sha=abc&per_page=1")
                  if [[ -f "$RUNNER_TEMP/waited" ]]; then
                    jq -r "$4" <<< '{"workflow_runs":[{"id":77}]}'
                  else
                    jq -r "$4" <<< '{"workflow_runs":[]}'
                  fi ;;
                "api repos/$GH_REPO/actions/runs/77/jobs")
                  jq -r "$4" <<< '#{JSON.generate(jobs:)}' ;;
                "pr merge") echo "$*" ;;
                *) exit 1 ;;
              esac
            }
            export -f gh sleep
            #{script}
          SH
        )
        if conclusion == "success"
          assert_predicate status, :success?, output
          assert_includes output, "pr merge 12 --merge --match-head-commit abc"
        else
          refute_predicate status, :success?
          refute_includes output, "pr merge"
        end
      end
    end
  end

  private

  def run_automerge(*pulls, fail_on: nil, jekyll_tests: false)
    script = YAML.safe_load_file(Pathname(__dir__)/"../../workflows/automerge-dependabot.yml")
                 .fetch("jobs").fetch("automerge").fetch("steps").last.fetch("run")
    Dir.mktmpdir do |directory|
      Open3.capture2e(
        {
          "GH_TOKEN"     => "test",
          "GH_REPO"      => "owner/repo",
          "JEKYLL_TESTS" => jekyll_tests.to_s,
          "RUNNER_TEMP"  => directory,
        },
        "bash", "-euo", "pipefail", "-c", <<~SH
          gh() {
            if [[ "$1 $2" == "api graphql" ]]; then
              echo '#{JSON.generate(data: { repository: { pullRequests: { nodes: pulls } } })}'
            elif [[ "$1" == api ]]; then
              return 0
            else
              echo "$*"
              [[ "$3" != "#{fail_on}" ]]
            fi
          }
          export -f gh
          #{script}
        SH
      )
    end
  end

  def fake_bundle(target)
    (target/"bin").mkpath
    (target/"bin/bundle").write(<<~RUBY)
      #!#{Gem.ruby}
      File.write("bundle.log", ([ENV.fetch("BUNDLE_PATH")] + ARGV).join("\n"))
    RUBY
    [target/"bundle.log", target/"bin/bundle"]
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
