# Contributing

Thanks for helping. Bullet Farm is small and opinionated (macOS, Linear, Claude Code, one owner), so a short conversation before a large change saves you time.

## Where work is tracked

- **You** file a [GitHub issue](../../issues/new/choose) (bug report or feature request) and open pull requests on GitHub.
- **The owner** copies accepted issues into the private tracker the factory itself works from, and replies on the GitHub issue. A GitHub issue is not a promise; a pull request for an issue the owner has not accepted may be declined.
- Report a security problem as a private advisory, not an issue: see [SECURITY.md](SECURITY.md).
- Everyone follows the [code of conduct](CODE_OF_CONDUCT.md).

## Set up

You need a clone of the repo. To run the `"$BF_HOME/..."` commands from the docs against your clone, set `BF_HOME` to the clone's folder (add it to `~/.zprofile`, with your own folder, and open a new terminal; the scripts do not read it):

```bash
export BF_HOME="<folder where you cloned Bullet Farm>"
```

Users who only run Bullet Farm install it with Homebrew instead (see the [README](README.md#quick-start)). No `factory.yaml` is needed: the tests and the checks build their own fixtures. (A real `factory.yaml` is per machine and git-ignored.)

| Step | Needs |
|---|---|
| Hygiene check, hook tests | `git`, `uv` (any OS with a POSIX shell) |
| Shell tests | macOS, with `uv`, `yq` and `jq` (the scripts use `security` and BSD `date` and `sed`) |
| Dashboard page checks | Node 24 and `npm` (any OS) |

On a Mac: `brew install yq jq uv`, then `uv python install` once (the Python version is pinned in `.python-version`; the hooks run offline). All Python runs through `uv`, never bare `python3` or `pip`.

## Run the checks

One command runs everything your machine can run and says what it skipped and why:

```bash
scripts/check.sh
```

On a Mac with the tools above it takes about 7 minutes (shell tests about 5, hook tests about 80 seconds). `scripts/check.sh --quick` runs only the hygiene check and the hook tests, about 90 seconds. Run it from a clean shell: variables such as `FACTORY_STATE_DIR` or `FACTORY_REPO` left over from a running factory change what the scripts read.

The parts, one by one:

```bash
scripts/check-hygiene.sh                              # no project-specific terms in tracked files (seconds)
uv run python -m unittest discover -s .claude/hooks   # hook tests (about 80 s)
scripts/run-shell-tests.sh                            # every shell test in parallel, as CI runs them (about 5 min)
( cd scripts/dashboard/web && npm ci --ignore-scripts && npm run typecheck && npm test && npm run build )   # dashboard page
```

Run one shell test file, or a few:

```bash
bash scripts/test-sync-board.sh
scripts/run-shell-tests.sh scripts/test-sync-board.sh scripts/test-linear-write.sh
```

Each shell test file runs on its own. The watcher gate test is split into `scripts/test-watcher-gate-*.sh` (the automation part into two files), which share `scripts/lib-watcher-gate-test.sh`; the `factory init` and `factory doctor` tests are split into `scripts/test-factory-{init,doctor-1-5,doctor-6-13,doctor-scripts,doctor-dashboard,paths}.sh`, which share `scripts/lib-factory-cli-test.sh`. `factory doctor --check <n>` runs one check, so a test that varies one thing does not run all thirteen.

## Rules

- **Hygiene.** No project names, tracker keys, home directories, personal handles or secrets in tracked files. `scripts/check-hygiene.sh --list` prints the terms and the exempt files. Private terms are read from an untracked `.hygiene-private-terms` file in the repo root (or the file named by `HYGIENE_PRIVATE_TERMS_FILE`), one regular expression per line; it is optional, and CI checks the neutral terms only. Project facts belong in a project's `factory.yaml`; `factory.example.yaml` stays neutral.
- **Tests are hermetic.** Use throwaway directories and stub `curl`, `security` and `claude`. Never touch your real checkout, Keychain, Linear or the live state directory. A test that starts the gate or a sync script sets every path itself and unsets inherited `FACTORY_*` variables first. Add a test for what you change.
- **Migrations.** A change that makes an existing `factory.yaml` (or the registry) invalid, or changes what it means, includes a migration in `migrations/` ([migrations/README.md](migrations/README.md)).
- **Config docs.** Config keys and their defaults are documented in [docs/factory/config.schema.md](docs/factory/config.schema.md); keep it in step with the loader.
- **Prompt templates** in `factory/prompts/` are edited as templates, never as a rendered copy.
- Keep a change to what the issue needs. Splitting large scripts or porting to Linux is not wanted right now.

[CLAUDE.md](CLAUDE.md) has the same rules in more detail, for the agents.

## Using Claude Code in your clone

The tracked `.claude/` settings work without a `factory.yaml`: the push guard blocks pushes to `main`, and when you finish a session in a clone with no `factory.yaml` the Stop hook runs `scripts/check.sh --quick` (about 90 seconds, once per state of the changed files; it blocks the stop once if a check fails). It does not run in a linked git worktree, where the factory's agent runs work. The format-on-edit hook (`post-edit-format.sh`) does nothing without a `factory.yaml`, so format your changes yourself. The checkout sets no model; use your own.

## Pull requests

1. Fork, branch from `main`, and push your branch to your fork.
2. Open a pull request and fill in the template: link your GitHub issue (`Fixes #123`), say what changed, and include an **After merging** section ("Nothing to do" if none).
3. CI runs on your pull request without any secrets. `CI OK` must be green: see [docs/factory/ci.md](docs/factory/ci.md).
4. **The owner reviews and merges.** Nobody else merges, and the factory's agents never merge or push to `main`. A pull request from a fork never starts an agent run; it is reviewed by a person.
