- Do not edit `README.md` in this repository.

## Community templates

- Keep the PR template and General discussion form in `.github/`.
  GitHub supplies these defaults when the corresponding feature is in
  use. Leave local overrides alone and avoid copying templates in the sync.
- Use the General form for both bug reports and feature requests. Omit
  issue templates. Require AI disclosure in both the discussion form
  and the PR template without adding a CI check.

## Shared configuration

- Edit shared scripts and templates in `.github/actions/sync/`. Detect
  features from files and their contents. Avoid repository name lists.
  Keep `.github/scripts/repository-matrix.sh` and `shared-config.rb` in sync.
- Keep Ruby installation in each project's `Brewfile`. The weekly sync
  updates existing `.ruby-version` files without downgrading Ruby.
- PRs and pushes to `main` preview the sync. Scheduled and manual runs
  can push branches and merge pull requests across repositories.
- When the Rake test task builds Jekyll, both sync and Dependabot merges
  require the `tests` job in `tests.yml` to pass on the exact PR commit.
- `SYNC_TOKEN` needs permission to read the sites’ Actions runs. Keep
  workflow edits in the target repositories so the token does not need
  the `workflow` scope. Sync `script/select-xcode` where workflows use it.
- Run `ruby .github/actions/sync/shared_config_test.rb` for sync changes
  and `actionlint` for workflow changes.
