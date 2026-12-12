# Bullet Farm

The factory engine: the watcher gate, the agent runs it starts, the prompt templates, the hooks, and the board sync. It is project-neutral. Each project that uses it keeps its own `factory.yaml` (and its own `CLAUDE.md`, notes and issues); nothing about a particular project belongs in this repo.

## Layout

- `scripts/`: the gate (`watcher-gate.sh`, the per-project worker) and its multi-project driver (`factory-gate.sh`, which launchd runs), the installers (`install-*.sh`), `sync-board.sh`, `linear-write.sh`, `rescue-worktree.sh`, `render-prompt.sh`, `run-summary.sh`, `check-hygiene.sh`, `build-public-snapshot.sh` (builds and checks a one-commit public snapshot in a local folder; it never pushes), and a `test-*.sh` for each. `scripts/fixtures/` holds the example projects the tests run against.
- `migrations/`: config migrations that `factory upgrade` runs (`migrations/README.md`).
- `factory/prompts/`: templates for runs, procedures and agents. They are rendered from a project's `factory.yaml` for each run. Edit the template, never a rendered copy.
- `docs/factory/`: the config schema (`config.schema.md`), prompt templates, models, CI, and the multi-project rollout. Session notes are a comment on each Linear issue, not files.
- `scripts/factory-dashboard.py` and `scripts/dashboard/`: a local read-only status page (`docs/factory/dashboard.md`).
- `.claude/`: agent stubs, hooks (`block-main-push.sh` and `.py`, `post-edit-format.sh`, `stop-run-tests.sh`) and `settings.json`.
- `factory.example.yaml`: the documented example config. A real `factory.yaml` is per machine and git-ignored. `factory-models.yaml`: which model each role uses.

## Commands

`scripts/check.sh` runs all of them and skips what the machine cannot run; `CONTRIBUTING.md` is the contributor guide. These are contributor commands: run them from the root of your clone of this repo (users running the factory use `"$BF_HOME/..."` paths, see `docs/factory/setup.md`). Run them from a clean environment: variables such as `FACTORY_STATE_DIR` or `FACTORY_REPO` left over from a running factory change what the scripts read.

```bash
scripts/check-hygiene.sh                        # no project-specific terms in tracked files
uv run python -m unittest discover -s .claude/hooks   # hook tests
bash scripts/test-sync-board.sh                 # one shell test (each file runs on its own)
scripts/run-shell-tests.sh                      # all shell tests in parallel, as CI runs them
```

`scripts/run-shell-tests.sh` runs the test files in parallel (`FACTORY_TEST_JOBS=n` caps how many at once), each with standard input closed and its output kept in its own group; it runs every file, names each failed file and its FAIL lines, and fails if any file failed, if anything reached `osascript` or if anything was written to `$HOME/.factory/logs`. It takes a few minutes locally; the watcher gate test is split into `test-watcher-gate-*.sh` files sharing `lib-watcher-gate-test.sh`. Tests must be hermetic: use throwaway directories and stub `curl`, `security` and `claude`; never touch the real checkout, Keychain, Linear or the live state directory. A test that starts the gate or a sync script must set every path itself and unset inherited `FACTORY_*` variables first.

`uv`, `yq` and `jq` are needed. All Python runs through `uv`, never bare `python3` or `pip`; the Python version is pinned in `.python-version`, and a standalone script declares its packages as inline metadata and runs with `uv run --script`. Hooks run with `--offline`, so run `uv python install` once. Several scripts use macOS tools (`security`, BSD `date` and `sed`), so the shell tests run on macOS. CI jobs run on the runner the repository variable `CI_RUNNER` names, else a hosted one; keep the hosted fallback of any Linux-capable job on `ubuntu-latest` (macOS minutes bill at 10x): see `docs/factory/ci.md`.

## Rules

- No project names, tracker keys, home directories, handles or secrets in this repo. `scripts/check-hygiene.sh --list` prints the terms and the exempt files. Private terms (names that must never appear) are not in the repo: they are read from the untracked, git-ignored `.hygiene-private-terms` (or the file named by `HYGIENE_PRIVATE_TERMS_FILE`), one regular expression per line; without it only the neutral terms are checked. Project facts go in that project's `factory.yaml`; the example stays neutral. The one exception is this repo's own GitHub owner, which the docs may name where a working command or link needs it (the Homebrew install command, links to the repo and the tap).
- Agents never push to `main`, force-push, or merge a PR (rule 10 in `factory/prompts/rules.md`; the push guard in `.claude/hooks/block-main-push.sh` enforces it), and never move an issue into Ready to implement (rule 11). Push a feature branch and open a PR; the owner merges. A project may hand either step to the **gate** (not an agent, no Claude run) with `automation.pickup` and `automation.merge` in its `factory.yaml` and the `auto-pickup`/`auto-merge` labels; both are off by default (`docs/factory/config.schema.md`). Only the owner adds or removes those labels; `scripts/linear-write.sh` refuses them.
- A pull request that makes an existing `factory.yaml` (or the registry) invalid, or changes what it means, includes a migration in `migrations/` (`migrations/README.md`); `factory upgrade` runs it, and `factory doctor` fails while one is pending. See `docs/factory/config.schema.md`.
- **Config options are documented.** An issue in this repo that adds, renames, removes, or changes the meaning or default of one of Bullet Farm's own options (a `factory.yaml` key or nested field, a `factory-models.yaml` or registry key, or an environment variable a user may set) must include an acceptance criterion to document it in `docs/factory/config.schema.md` and, for a `factory.yaml` key, in `factory.example.yaml`. The planner writes that criterion; the reviewer treats missing docs as a real finding. `scripts/test-config-docs.sh` fails when a key of the loader table (`scripts/factory-config.sh`) is missing from either file; it cannot see nested fields, so list those in the test too.
- CI's aggregate check is `CI OK`; it passes only when every job passed (`docs/factory/ci.md`).
- Config keys and their defaults are documented in `docs/factory/config.schema.md`; keep it in step with the loader.

## How a change goes live

These commands are for the owner; they use `"$BF_HOME"`, the folder where you cloned this repo (`docs/factory/setup.md`), so they run from any folder.

After `git -C "$BF_HOME" pull --ff-only`, the usual way is one command: `"$BF_HOME/factory/bin/factory" upgrade` (migrates configs, reinstalls every job, updates each project, runs the doctor; `--dry-run` first if you like; `docs/factory/setup.md`). The rest of this section is what it does, and how to do one part by hand.

The installers copy files from this clone's `origin/main` into the project's state directory (`paths.state_dir` in its `factory.yaml`), and the launchd gate runs from that copy. Merging a change is not enough: re-run the installer for the job that changed (`"$BF_HOME/scripts/install-watcher-gate.sh"`, `install-board-sync.sh` in the same folder). `--project <path>` installs for another repo's `factory.yaml` with this clone as the engine; `--from-working-tree` installs the checkout's files to try a change before it is merged. The installers refuse to run when their own code (the script, `lib-install-source.sh`, `factory-config.sh`) differs from `origin/main`, because old installer logic would mis-fill newer templates: update the clone first (`git pull --ff-only`). They also render a launchd plist in memory and refuse to write one that still has an unfilled `__PLACEHOLDER__`. `factory doctor` (check 11) fails when an installed script differs from `origin/main` and prints the command to run; the gate logs it too when templates fail to render. When the project is a different repo from the engine (`--project`), the gate fetches this clone every tick and reads the prompt templates from its `origin/main`, so a merged template change applies without a reinstall.

A Mac has one gate, the shared gate. `install-watcher-gate.sh` finds gate jobs from the launchd plists: it installs one when there is none, updates the shared gate in place when it lists the project (whichever project you run it from), refuses when the shared gate does not list the project, and removes any extra gate job (refused while that gate has a live run). `~/.factory/gate-owner` records the owning folder; a gate run from another folder starts nothing. `--uninstall` keeps a gate that serves other projects unless `--remove-shared-gate` is given.

## Release mode

Besides a clone, the engine can run from an unpacked release archive (`scripts/build-release.sh`, `.github/workflows/release.yml`, `VERSION`): a folder with a `RELEASE` file and no `.git`. There the installers, the gate, prompt rendering, `factory init`, `factory upgrade` and `factory doctor` use the files in the folder and never fetch the engine; the dashboard page is in the archive, so no Node. Clone mode is unchanged. See `docs/factory/setup.md`. A change to how the engine is read from git needs the release branch too, and `scripts/test-release-mode.sh` covers it.

## Tracker

Work on this repo is tracked in Linear team `BUL`. Branch names follow the name Linear suggests for the issue, and a PR fills in `.github/pull_request_template.md`.
