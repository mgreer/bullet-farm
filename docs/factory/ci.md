# CI

GitHub Actions runs `.github/workflows/ci.yml` on every pull request and on every push to `main`. Jobs run on GitHub-hosted runners unless the repository variable `CI_RUNNER` names another one ([A self-hosted runner](#a-self-hosted-runner)).

The test and hygiene commands on this page are contributor commands: run them from the root of your clone of this repo.

| Job | Runs | Timeout |
|---|---|---|
| Changes | `git diff` of the pull request: which areas it touches, so the jobs below can be skipped ([Which jobs run](#which-jobs-run)) | 5 min |
| Shell tests | `scripts/run-shell-tests.sh`: every `scripts/test-*.sh`, in parallel, all of them even if one fails. Skipped when only docs changed | 20 min |
| Hook tests | `uv run python -m unittest discover -s .claude/hooks` | 10 min |
| Hygiene check | `scripts/check-hygiene.sh` (skipped if the file is absent) | 5 min |
| Dashboard page | in `scripts/dashboard/web` on Node 24: `npm ci --ignore-scripts`, `npm run typecheck`, `npm test` (component tests), `npm run build`. Runs only when the page or `ci.yml` changed | 10 min |
| **CI OK** | aggregate: succeeds only if every job above succeeded or was skipped; `failure` and `cancelled` fail it | 5 min |

### Which jobs run

The `Changes` job lists the files a pull request changes (`git diff HEAD^1 HEAD` of the merge commit the checkout holds) and sets two outputs. The jobs use a job-level `if`, never a top-level `on.paths`: a workflow skipped by `on.paths` never reports `CI OK`, and branch protection would wait on it forever. A skipped job reports `skipped`, which `CI OK` accepts.

- **Shell tests** run unless every changed file is a root-level `*.md`, under `docs/`, or under `.github/ISSUE_TEMPLATE/`. A `.md` file anywhere else (the prompt templates in `factory/`, the agent files in `.claude/`) counts as code, because the tests render and read them. So does anything under `scripts/`, `factory/`, `.claude/`, `migrations/`, the config files and `ci.yml`.
- **Dashboard page** runs only when something under `scripts/dashboard/web/` or `ci.yml` changed.
- **Hook tests** and **Hygiene check** always run: they take under a minute.
- A push to `main` runs every job.

### Pushes to `main`

Every pull request is tested again when it merges (a push to `main` runs the whole workflow), and that run is never cancelled: on `main` the concurrency group is the commit, so the next merge does not cancel the run before it and every merged commit gets a result. On a pull request a new push still cancels the run before it.

The **Dashboard page** job is the only place that downloads npm packages or builds the page: the shell tests put a stub `node` and `npm` first on PATH (`scripts/lib-test-safety.sh`) and never build it. `CI OK` fails when the type check, a component test or the build fails. `.github/dependabot.yml` opens a weekly pull request for npm (the `scripts/dashboard/web` lock file) and for GitHub Actions, with minor and patch updates grouped; a merged update reaches the running dashboard only after a reinstall (see [dashboard.md](dashboard.md#the-page-and-node)).

The shell job runs on a Mac (`macos-latest` when hosted) because the scripts use macOS tools (`security`, BSD `date` and `sed`); it installs `yq` and `jq` with Homebrew when they are missing, and `uv` with `astral-sh/setup-uv`, then `uv python install` (the version in `.python-version`). The hook tests run through `uv` too. Hosted macOS minutes bill at 10x on a private repo, so every other job falls back to `ubuntu-latest`, and any new job that can run on Linux should too, written as `runs-on: ${{ vars.CI_RUNNER || 'ubuntu-latest' }}`. The tests set `FACTORY_CONFIG` themselves (to a fixture), so no `factory.yaml` is needed in CI. Run them locally from a clean environment: variables such as `FACTORY_STATE_DIR` or `FACTORY_REPO` left over from a running factory change what the scripts read and make tests fail.

`scripts/run-shell-tests.sh` runs the test files in parallel inside the one job (no matrix), three per core by default (`FACTORY_TEST_JOBS=n` overrides), each with standard input closed and its output in its own log. When all have finished it prints the logs one file after another (a collapsible group per file on GitHub Actions), then a summary that names each failed file and its FAIL lines, and exits non-zero if any file failed. It also runs the tests on a pretend Mac that has a gate installed: HOME holds a gate-owner file for another folder and a recording `osascript` is first on PATH, and the run fails if a test calls it or writes to `$HOME/.factory/logs`. Use the same command locally. Each test file must run on its own: it makes its own temp directories and sets every path itself. Long tests are split so that no file sets the job's length (aim: about 100 seconds or less per file, 4 at a time on a self-hosted runner). The watcher gate test is split into `test-watcher-gate-{queue,runs,orphans,models}.sh`, with `test-watcher-gate-automation.sh` and `test-watcher-gate-automation-notes.sh` for the automation cases, and the shared setup in `lib-watcher-gate-test.sh`. The `factory init` and `factory doctor` tests are split into `test-factory-init.sh` (init and detect, settings merge), `test-factory-doctor-1-5.sh`, `test-factory-doctor-6-13.sh`, `test-factory-doctor-scripts.sh` (check 11, the state-dir checks, shared gates), `test-factory-doctor-dashboard.sh` (check 12, Tailscale) and `test-factory-paths.sh` (BUL-42), with the shared setup in `lib-factory-cli-test.sh`. `factory upgrade` has `test-factory-upgrade.sh` and `test-factory-upgrade-uncommitted.sh`. A case that varies one thing runs only the check under test with `factory doctor --check <n>`; each doctor file keeps one full run.

`scripts/check.sh` runs the same checks locally (hygiene, hook tests, shell tests, the dashboard page) and skips with a message what the machine cannot run; see [CONTRIBUTING.md](../../CONTRIBUTING.md).

## Releases

`.github/workflows/release.yml` is a separate workflow. It runs only when a version tag (`vX.Y.Z`) is pushed, never on pull requests or branches, and it is not part of `CI OK`. The `release` job runs on `ubuntu-latest` or the `CI_RUNNER` runner (the archive is files plus the built page): it sets up Node 24, runs `scripts/build-release.sh --tag <tag>`, and publishes `bullet-farm-<version>.tar.gz` and its `.sha256` as a GitHub release. It has `contents: write`, to create the release, and uses no secret beyond the job's own token; only the `tap-pr` job below uses a secret (`TAP_TOKEN`).

A second job, `tap-pr`, runs after the release is published. It reads the archive's sha256 from the published `.sha256` file, clones the Homebrew tap (`mgreer/homebrew-bullet-farm`), runs `scripts/update-formula.sh Formula/bullet-farm.rb <version> <sha256>` (it rewrites the formula's `url` and `sha256` and nothing else, and refuses a version that is not `X.Y.Z` or a sha256 that is not 64 hex characters), pushes a branch `bullet-farm-<version>` and opens a pull request titled `bullet-farm <version>`. Re-running the job after a partial failure is safe: it replaces only that branch (`--force-with-lease`) and does not open a second pull request if one is open. It never pushes to the tap's `main`; the owner merges that pull request, as for every change. The job has `contents: read` on this repository; the write access is the secret `TAP_TOKEN`. Without the secret (a fork, anyone else running the workflow) the job prints a notice and ends green, and the release is unaffected. The workflow has no pull request trigger, so only a tag-push run can read the secret.

The whole path: change `VERSION` and merge, push the tag, the `release` job publishes the archive, `tap-pr` opens the tap pull request, the owner merges it, and `brew upgrade` gives users the new version. The tap's own CI (brew audit, install and test on pull requests) and the protection of its `main` are set up in the tap repository.

**The secret.** `TAP_TOKEN` is a fine-grained personal access token whose only repository is the tap, with the permissions Contents (read and write) and Pull requests (read and write), stored as the repository secret `TAP_TOKEN` on this repository (**Settings**, **Secrets and variables**, **Actions**). To rotate it: create a new token with the same scope and a short expiry, replace the secret's value (`gh secret set TAP_TOKEN --repo mgreer/bullet-farm`), then revoke the old token. If a release finds the token expired, the `tap-pr` job fails (the release itself is already published): rotate the secret and re-run that job from the Actions page.

`scripts/build-release.sh` refuses a tag that is not `vX.Y.Z` or that differs from the `VERSION` file at that commit, so to release: change `VERSION` in a pull request, merge it, then tag the merge commit and push the tag (`git tag v1.2.3 && git push origin v1.2.3`). The archive holds the engine files, the built page (`scripts/dashboard/dist`), `VERSION` and a `RELEASE` file; it leaves out tests, `.github` and the page's source. `scripts/test-release-mode.sh` builds two releases and runs `factory init`, `doctor` and `upgrade` from the unpacked folders with no `.git` and no Node. See [setup.md](setup.md#two-ways-to-run-bullet-farm-a-release-or-a-clone).

## A self-hosted runner

A private repository can run every job on your own Mac, which uses no hosted minutes. Every job reads the repository variable `CI_RUNNER` and falls back to its hosted runner when the variable is unset, so switching either way needs no code change. The runner must be a Mac, because the shell tests need macOS.

**Only for a private repository.** A self-hosted runner executes the code of the pull request it is testing, as your user, with your files and Keychain within reach, and nothing is wiped between runs. On a public repository anyone could send such a pull request. Never register a runner for a public repository, and remove the runners before you make a repository public.

**Dependabot pull requests run on it too.** `npm test` and `npm run build` execute the updated packages on your Mac before anyone has read the change. If that is not acceptable, leave `CI_RUNNER` unset.

The workflows turn the `uv` and npm caches of GitHub Actions off on a self-hosted runner: they would upload, and in the case of `uv` prune, your own caches. The local caches persist between runs anyway.

### Set it up

The Mac needs Homebrew, `git`, `jq`, `yq` and `gh` (`uv` and Node are installed by the workflow). Use one folder per runner, outside any checkout and outside `~/.factory`. Two runners let the short jobs run while the shell tests run.

1. On GitHub: **Settings**, **Actions**, **Runners**, **New self-hosted runner**, **macOS**. In a new folder (say `~/actions-runner-1`), run the download commands the page shows.
2. In that folder, run the `./config.sh` command from the page, which holds a one-hour registration token. Run it from a terminal where `brew` and `gh` work: the runner records that shell's `PATH` (in `.path`) and jobs use it. Give each runner its own name; the default labels are enough.
3. Install it as a service, so it starts when you log in, and start it:

   ```bash
   ./svc.sh install
   ```

   ```bash
   ./svc.sh start
   ```

4. Repeat in a second folder with a second name.
5. Send the jobs to the runners: **Settings**, **Secrets and variables**, **Actions**, **Variables**, new repository variable `CI_RUNNER` with the value `self-hosted`. Or:

   ```bash
   gh variable set CI_RUNNER --body self-hosted
   ```

### Day to day

- **The Mac is asleep, off or logged out:** jobs wait in the queue and start when a runner is back. GitHub fails a job that has waited 24 hours.
- **Load:** the shell tests run 4 files at a time on a self-hosted runner (`FACTORY_TEST_JOBS` in `ci.yml`). Lower it if the Mac is busy and tests time out.
- **Is it up?** **Settings**, **Actions**, **Runners** shows each one as idle, active or offline. In a runner's folder, `./svc.sh status` does the same locally.

### Remove it

First send jobs back to the hosted runners:

```bash
gh variable delete CI_RUNNER
```

Then, in each runner's folder, stop and uninstall the service, and unregister the runner with the command GitHub shows under **Settings**, **Actions**, **Runners**, the runner, **Remove**:

```bash
./svc.sh stop
```

```bash
./svc.sh uninstall
```

## A public repository

- **Hosted runners only.** Leave `CI_RUNNER` unset and register no runner: see [A self-hosted runner](#a-self-hosted-runner).
- **Fork pull requests need no secrets.** The workflow uses none (`permissions: contents: read`, no `secrets.*`, no `pull_request_target`), and the tests stub `curl`, `security` and `claude`, so a fork's run passes with nothing configured. GitHub gives a fork's run a read-only token and no secrets.
- **Approval for first-time contributors.** Under **Settings**, **Actions**, **General**, **Fork pull request workflows from outside collaborators**, require approval for first-time contributors (or all outside collaborators), so a stranger's pull request cannot spend runner minutes or run a changed workflow until the owner has looked at it.
- **Minutes.** Public repositories get free standard-runner minutes, macOS included, so the 10x macOS billing above no longer applies; the shell job still stays on macOS because it needs the macOS tools. Keep `ubuntu-latest` as the fallback for the Linux-capable jobs anyway: they start sooner.
- **Never add a secret to this workflow, and never use `pull_request_target`** with a checkout of the pull request's code: that would hand a fork's code the repository's secrets.
- **Branch protection** is as below. The owner merges; `CI OK` stays the one required check.
- **Dependabot** opens its pull requests from branches in this repository and is not a fork.

## Making CI OK a required check (manual, once)

The workflow cannot set branch protection. A repository admin does this once, after the workflow has run at least once so that the check name exists:

1. GitHub repository, **Settings**, **Branches** (or **Rules**, **Rulesets**).
2. Add a rule for `main` (branch protection rule or ruleset).
3. Tick **Require status checks to pass before merging** and add **CI OK**. Do not add the individual jobs; CI OK covers them, so a job can be renamed without touching branch protection.
4. Optionally tick **Require branches to be up to date before merging**.
5. Save.

Check it with a PR that breaks a test: the merge button must stay blocked until CI OK is green.
