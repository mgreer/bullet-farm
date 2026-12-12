# Setting up Bullet Farm

Bullet Farm is a factory engine: a watcher that picks up issues from Linear, starts Claude agent runs to implement them in worktrees, and opens pull requests for you to review. It holds the watcher gate, the prompt templates, the hooks, and the board sync. It knows nothing about any one project; each project keeps its own `factory.yaml`.

The order is: prerequisites, the Linear setup and keys, `BF_HOME`, then the quick start (write the config, edit it, `factory init`, `factory doctor`), then your first issue.

Licensed under the MIT License (see `LICENSE`).

## Prerequisites

- macOS with launchd. The gate, the sync jobs, notifications and Keychain access are Mac-only (see "What is Mac-only").
- `git` 2.40 or newer, `jq`, `yq` (mikefarah, v4), `gh` (logged in: `gh auth login`), `curl`, `rsync`.
- `uv`, which runs all Python (the push-guard hook, the tests): `brew install uv` or `curl -LsSf https://astral.sh/uv/install.sh | sh`, then `uv python install` once (hooks run offline). `factory doctor` checks both.
- Node 24, only when you run from a git clone (not from a release, which carries the built page; see "Two ways to run Bullet Farm"), to build the dashboard page when you install the dashboard (`brew install node@24`, or `nvm install 24`; the repo pins it in `scripts/dashboard/web/.nvmrc`). The running dashboard does not need Node. A missing or older Node stops the dashboard install (not the gate install, which warns) and says what to do; an already installed dashboard keeps working. `factory doctor` check 12 fails when the installed page was built from older source than `origin/main`: after a merged dashboard change (including a Dependabot update), re-run `"$BF_HOME/scripts/install-dashboard.sh"`.
- `claude` (Claude Code), at `paths.claude_bin` (default `~/.local/bin/claude`), signed in (`claude auth login`). `factory doctor` check 1 fails with that command when `claude auth status` says it is not logged in. If your unattended jobs use `CLAUDE_CODE_OAUTH_TOKEN`, set it in the shell you run the doctor from: the login status is then not asked and cannot cause a false failure. When a run fails to sign in (an expired login), the gate logs the cause, notifies you once, starts no more runs and gives the failed run's attempt back. It resumes by itself once `claude auth status` reports logged in (with a token, where the status cannot be read, it tries again after `backoff_default_seconds`). Sign-in is never done for you.
- A Linear workspace and a team for the project, and a project repo with an `origin` remote on GitHub.
- The **Linear connector** in Claude Code, signed in to the same workspace. Agents read issues, comments and labels through it (writes go through the app token below). Add it with `claude mcp add --transport http linear https://mcp.linear.app/mcp`, then run `/mcp` in an interactive `claude` session once and sign in to Linear.
- **Linear's GitHub integration** for the same repo (Linear: Settings, Integrations, GitHub). The factory expects it: a pull request whose branch name is the one Linear suggests for the issue is linked to the issue, and Linear moves the issue when the PR opens and merges.
- Whatever the project's own commands need (for example `node`).

## Linear setup and keys

The factory needs **one** Linear credential: your own Linear app, stored as one item in the macOS Keychain (never in a file). The item name is the app token's name plus `-client`: `<slug>-linear-app-client` by default (`tracker.app_keychain_service` is `<slug>-linear-app`). The examples use `demo`.

| Item | What it is | Used for |
|---|---|---|
| `demo-linear-app-client` | `<client id>:<client secret>` of an OAuth app you create | **Everything**: the gate, the board sync, `factory init`, `factory doctor` and repo detection read with the app token, and every write by agents and the gate (comments, status, labels, assignee) is shown as the app. The factory fetches the token itself on first use and renews it (it expires after 30 days) |
| GitHub | `gh auth login` | Opening and updating pull requests, reading CI (a token with `repo` and `workflow` scopes; the `gh` default login has them) |

**The app.** In Linear: Settings, API, OAuth applications, New (workspace admin). Name it for the project (this is `tracker.app_name`, for example `Demo Factory`), and give it any icon. Linear shows a client ID and a client secret. Turn on **Client credentials tokens** for the app. Store both in one Keychain item. The prompt does not show what you paste and nothing goes into your shell history:

```bash
security add-generic-password -U -s demo-linear-app-client -a "$USER" -w   # paste <client id>:<client secret>
```

That is all: no `curl` step and no token to copy. The first time the factory talks to Linear it asks for a token (scopes `read,write,comments:create`), stores it as `demo-linear-app`, and fetches a new one when Linear rejects it. Only one renewal runs at a time. The secret stays in the Keychain; it is passed to `curl` and `security` on standard input, never in process arguments or logs. If the token cannot be renewed (a wrong secret, client credentials turned off, no network), the gate starts no runs, notifies you once and logs the command above to run again; it resumes by itself once the credentials work. `factory doctor` check 5 says which credentials are in use and whether they work.

The app user must be able to see your owner user (`people.owner.name`), which `factory doctor` checks. With the app token Linear's `viewer` is the app, not you, so an issue the gate hands back to you is assigned to `people.owner.name`, and `factory init` asks for your name instead of guessing it.

**Statuses and labels.** The app token cannot create workflow statuses or labels. When `factory init` finds some missing it creates them only if a personal API key is also stored (see below); otherwise it lists them and you create them by hand in Linear (team settings), then run `factory doctor`.

**Existing installs keep working.** A personal API key in `demo-linear` (as in older setups) and a hand-fetched app token in `demo-linear-app` behave as before: with no `demo-linear-app-client` item the gate and the board sync read with the personal key, and an app token you fetched by hand is renewed by hand (`security add-generic-password -U -s demo-linear-app -a "$USER" -w`; Linear's "Authentication required, not authenticated" is the sign it expired). To move to one credential, store `demo-linear-app-client`; the personal key can then be deleted. Keep it only if you want `factory init` to create missing statuses and labels (it must belong to a workspace admin; create it in Linear: Settings, Account, Security & access, Personal API keys, then `security add-generic-password -s demo-linear -a "$USER" -w`).

`factory init` stops and prints the command if no Linear credentials are stored. `factory doctor` check 5 reads with them and says which ones it used.

## Cost and what the agents may do

- **Cost.** The watcher is a shell script run by launchd every 2 minutes; it costs nothing and starts Claude only when Linear shows work. Each run uses your Claude Code login (a subscription or an API key), so its cost is whatever your plan charges for that usage. Every run records its models, time, tokens and cost on your Mac (`runs.jsonl`), and the dashboard shows them; [models and cost](models-and-cost.md) says how to choose cheaper models per role or per issue size. When Claude reports a usage limit, the gate backs off and starts nothing until the limit resets.
- **Permissions.** Unattended runs start `claude -p ... --permission-mode auto` on your Mac, as your user. In that mode Claude Code decides for itself which commands to allow without asking you, so an agent can run shell commands, install packages and edit files without a prompt. It works in a git worktree under `workspace.root`, not in your checkout. Hooks block pushes to `main`, force-pushes and merges, and agents never move an issue into Ready to implement (`factory/prompts/rules.md`), but the hooks are a guard, not a sandbox. Only point the factory at a repo you are comfortable letting an agent change, keep the specs you approve free of instructions you would not run yourself, and review every PR before merging.

## Where Bullet Farm is (`BF_HOME`)

With Homebrew (`brew install mgreer/bullet-farm/bullet-farm`) you can type `factory` and need no `BF_HOME`. For the guides' `"$BF_HOME/..."` commands, use `export BF_HOME="$(brew --prefix)/opt/bullet-farm/libexec"`.

Otherwise `BF_HOME` is the folder where you cloned Bullet Farm (see [CONTRIBUTING.md](../../CONTRIBUTING.md#set-up)). Set it once in your shell profile (`~/.zprofile` for zsh), with your own folder, then open a new terminal:

```bash
export BF_HOME="<folder where you cloned Bullet Farm>"
```

Every command in these guides starts with `"$BF_HOME/..."`, quoted, so it works from any folder, whatever the clone's path (a space in it is fine) and without `factory` on your PATH. The scripts do not read `BF_HOME`: they find themselves, and launchd does not read your shell profile. It is only for typing commands. The `factory` command is the script `"$BF_HOME/factory/bin/factory"`; the prose below calls it `factory init` and `factory doctor` for short.

Optional: to type just `factory`, add its folder to your PATH in the same profile:

```bash
export PATH="$BF_HOME/factory/bin:$PATH"
```

## Two ways to run Bullet Farm: a release or a clone

Bullet Farm runs in one of two modes. Homebrew installs a release (see [Homebrew](#homebrew-install-upgrade-and-uninstall)). Both give the same commands; they differ in where the engine files come from.

| | Release (for users) | Clone (for contributors) |
|---|---|---|
| You have | An unpacked archive: `bullet-farm-<version>.tar.gz` from the GitHub Releases page. It has a `RELEASE` file and a `VERSION` file, no `.git`. | A `git clone` of this repo. |
| Needs Node | No. The built dashboard page is in the archive. | Yes, Node 24, to build the page when the dashboard is installed. |
| Installers, gate, `factory init`, `factory doctor` | Use the files in the folder. They run no `git fetch` on it. (The project's own repo is still a git checkout and is fetched as before.) | Use `origin/main` of the clone, fetched first. |
| Prompt templates | Read from the release folder; they change only when `factory upgrade` points the gate at a newer release. | Read from the clone's `origin/main` on every tick. |
| Upgrading | Download the new archive, unpack it, run `factory upgrade` from the new folder. | `git pull --ff-only`, then `factory upgrade`. |
| `factory doctor` checks 11 and 12 | Compare the installed scripts and page with the release folder. | Compare them with `origin/main` as last fetched. |

Release mode is chosen by the folder, not by a setting: a folder with a `RELEASE` file is a release; a git clone has none. A clone behaves exactly as described in the rest of this guide.

To use a release, unpack it where you want to keep it (the gate runs its templates from that folder, so do not delete it) and use that folder as `BF_HOME`:

```bash
mkdir -p "$HOME/bullet-farm" && tar -x -C "$HOME/bullet-farm" -f bullet-farm-<version>.tar.gz
export BF_HOME="$HOME/bullet-farm/bullet-farm-<version>"
"$BF_HOME/factory/bin/factory" init --project <path to your project's checkout>
```

In release mode `--project` is always needed for the installers (`install-watcher-gate.sh` and the others), because the release folder is not a project. `factory init` takes the project from the folder you run it in, as before; `factory upgrade` reads the projects from the registry.

To upgrade to the next release: unpack it beside the old one, then run its `factory upgrade`. It runs pending migrations, reinstalls the gate, dashboard and board sync from the new folder, points the gate at it, updates each project and runs the doctor. The old folder can be deleted once it has finished.

```bash
mkdir -p "$HOME/bullet-farm" && tar -x -C "$HOME/bullet-farm" -f bullet-farm-<new version>.tar.gz
"$HOME/bullet-farm/bullet-farm-<new version>/factory/bin/factory" upgrade
```

Two differences in release mode: `--pull` does nothing (there is no clone), and a project hook that differs from the engine's is always left alone and shown as a diff, because a release has no history to tell an older engine version from your own edit.

Switching an existing clone install to a release is a manual step: unpack a release, run its `factory upgrade`, and the installed jobs now run from the release. Switching back is the same with the clone's `factory upgrade`.

Releases are built by `scripts/build-release.sh` and published by `.github/workflows/release.yml` when a version tag (`vX.Y.Z`, equal to the `VERSION` file) is pushed (`docs/factory/ci.md`).

## Homebrew: install, upgrade and uninstall

Homebrew is the easiest way to get a release (release mode, above):

```bash
brew install mgreer/bullet-farm/bullet-farm
factory setup
```

It puts `factory` on your PATH and installs `gh`, `git`, `jq`, `uv` and `yq`; it does not install Claude Code. `BF_HOME` is `$(brew --prefix)/opt/bullet-farm/libexec`; typing `factory` needs no `BF_HOME`. In release mode the installers need `--project <path>`.

**Upgrade:** run both. The installed jobs keep running the old scripts until `factory upgrade`; `factory doctor` reports it.

```bash
brew upgrade bullet-farm
factory upgrade
```

**Uninstall:** remove the launchd jobs first, then the package. With `BF_HOME` set as above, run each installer with `--uninstall` and, in release mode, `--project`:

```bash
"$BF_HOME/scripts/install-watcher-gate.sh" --uninstall --project <path to your project's checkout>
"$BF_HOME/scripts/install-board-sync.sh" --uninstall --project <path to your project's checkout>
"$BF_HOME/scripts/install-dashboard.sh" --uninstall --project <path to your project's checkout>
brew uninstall bullet-farm
```

## Quick start in the browser: `factory setup`

If you would rather click than type, run one command (with Homebrew, `factory setup`; otherwise from the folder where you cloned or unpacked Bullet Farm):

```bash
"$BF_HOME/factory/bin/factory" setup
```

It needs no project and no gate on the Mac. It installs the dashboard when it is not there (in a clone this builds the page with Node 24; a release carries the built page) and opens the **Setup** tab at `http://bulletfarm.localhost:27272/#setup`. The page:

1. lists the prerequisites (`git`, `jq`, `yq`, `uv`, `gh` signed in, `claude`) with the command that fixes each missing one;
2. takes the project's folder (typed, or picked from the folders under your home) and fills a form from what it detects: name, slug, GitHub repo, default branch, the install, test and lint commands, and your Linear teams;
3. shows the Linear connection: whether the app credentials (`<slug>-linear-app-client`) are in the Keychain, and the `security add-generic-password` command to run **in a terminal** when they are not. Secrets are never typed into the page;
4. shows the `factory.yaml` it would write and the files `factory init` would add to the project (the hooks, `.claude/settings.json`), and what else changes on the Mac;
5. runs `factory init` for you, then the doctor, and shows the output and each check with its fix.

Starting the run asks for your Mac password or Touch ID. The prompt names the project folder and the install, test and lint commands that will be saved, because those commands run on this Mac later. **Setup never commits or pushes in your project**: when it is done the page lists the files to commit, and you commit them. Run it again on a project that is already set up and it changes nothing (init says what is already done). Setup only works at the Mac itself: through the Tailscale address the page is view-only. `factory init` in a terminal (below) still works as before; the page runs the same script.

## Quick start

```bash
# Clone this repo and set BF_HOME (see above), then:
cd /path/to/your/project        # a repo with an origin remote

# 1. Write the config. In a terminal, `factory init` asks for each value and offers a detected default (Enter accepts it),
#    shows the config and asks before writing it, then carries on with step 3. See "Guided questions" below.
#    Or give the values as flags: this run writes a starter factory.yaml with the required keys and changes nothing else.
"$BF_HOME/factory/bin/factory" init --name Demo --slug demo --github owner/demo --team-key DMO --owner "Pat Doe"

# 2. (Flags only) Edit factory.yaml: replace every CHANGE-ME value, and set commands.* to your project's own install, test and lint commands.

# 3. Init: create the state, install the hooks and the launchd jobs, create the missing Linear statuses and labels.
"$BF_HOME/factory/bin/factory" init

# 4. Doctor: one line per check; exits 0 when everything is healthy.
"$BF_HOME/factory/bin/factory" doctor
```

### Guided questions

When there is no `factory.yaml`, you give no value flag (`--name`, `--slug`, `--github`, `--team-key`, `--branch-prefix`, `--owner`) and there is a terminal, `factory init` asks, with a default in brackets that Enter accepts:

- project name and slug: from the folder name;
- GitHub repo and default branch: from `origin`;
- Linear team: a numbered list of your workspace's teams. This needs the app credentials (or an older personal key) in the Keychain; without them init asks for the team key as text and prints the command that stores the credentials. The owner is asked for, not guessed;
- owner name: from the Linear key;
- install, test and lint commands: guessed from `package.json` scripts and the lock file, `pyproject.toml` (uv, poetry or pip; pytest; ruff) and a `Makefile`. A command that cannot be guessed is asked for, and Enter leaves it out; init never invents one.

It then prints the config and asks `Write it? [Y/n]` before writing. With flags, or with no terminal, init behaves as before (no questions; `CHANGE-ME` for what you did not give).

The detection is one script that prints JSON, so other tools can use it: `"$BF_HOME/scripts/factory-detect.sh" --project <repo> [--slug <slug>] [--linear]`.

`factory.yaml` can be committed to your repo or kept out of version control: when it is not on `origin/main`, `factory init` records its path so the gate reads that file. The hook files and `.claude/settings.json` that init adds are ordinary files in your repo; commit them.

`factory init` does these things, says what it did, and is safe to run again (a second run changes nothing):

1. writes a starter `factory.yaml` with the required keys, when there is none;
2. creates the state and log dirs;
3. adds the project to the registry (`projects.yaml` in the factory dir);
4. copies the hook scripts into `.claude/hooks` and adds the entries to `.claude/settings.json`. An existing `settings.json` is never overwritten: init prints the diff;
5. lists missing tracker statuses and labels and asks before creating them (`--yes` answers for you; with no terminal and no `--yes` it only lists them);
6. installs the launchd jobs: the gate (first project only; on a Mac with no gate it creates the factory dir `~/Library/Application Support/bullet-farm`, names the job `com.bulletfarm.watcher-gate` and keeps this project's state in `<factory dir>/projects/<slug>`), the dashboard (one per Mac; see [dashboard.md](dashboard.md); skipped when `dashboard.enabled` is false) and the board sync.

Use `--from-working-tree` to install this checkout's files rather than `origin/main` (to try a change before it is merged).

`factory doctor` runs thirteen read-only checks (tools, GitHub, config, templates, secrets, tracker, repo, dirs, launchd, ports, installed scripts, dashboard, Linear connector), one line each. It exits 0 only when all pass. Each failed check is followed by a `fix` line: `fix (run):` is a command to copy, `fix (manual):` is a short step with a docs link. `--json` prints one array instead, with one object per check (passing and failing): `number`, `name`, `result` (`ok` or `fail`), `message` and `fix` (`null` when it passed, else `{"type": "command" or "manual", "text", "docs"}`). The exit status is the same. `--check <n>` (1 to 13, repeatable) runs only that check and prints only its line; it is meant for tests that vary one thing, and a normal run is the full one. The doctor only prints the fix; it never runs it, and no secret is printed.

Check 13 looks in `~/.claude.json` (or `$CLAUDE_CONFIG_DIR/.claude.json`) for a Linear server added with `claude mcp add` and for a Linear connector from claude.ai that this login has connected, and in the project's `.mcp.json`. It does not run `claude mcp list`, which starts every server, so it cannot say whether the connector is signed in. Run `/mcp` in Claude Code to check that.

### Fixing a failed check

The fix line of each check, and what to do when it names a step by hand:

| Check | Fix |
|---|---|
| 1 tools | `brew install <tool>` for a missing tool (`git`, `jq`, `yq`, `gh`, `uv`, `node@24`); `claude auth login` when signed out; `uv python install <version>` for the pinned Python. |
| 2 github | `brew install gh`, then `gh auth login`; `gh repo view <owner/repo>` shows why the repo cannot be reached. |
| 3 config | Edit `factory.yaml` as the message says ([config.schema.md](config.schema.md)); `factory upgrade` for a pending migration. |
| 4 templates | Fix the template named in the message. |
| 5 secrets | `security add-generic-password -U -s <service> -a "$USER" -w` (it asks for the value), or set `people.owner.name` to one Linear user. |
| 6 tracker | `factory init --project <repo> --config <factory.yaml>` creates the missing statuses and labels. |
| 7 repo | Point `project.repo_path` at your clone, add an `origin` remote, `git fetch origin`, or git-ignore `workspace.root`. |
| 8 dirs | `mkdir -p` the state and log folders. |
| 9 launchd | Re-run `install-watcher-gate.sh` and `install-board-sync.sh`; remove a stale `watcher.lock`. |
| 10 ports | `lsof -nP -iTCP:<port> -sTCP:LISTEN` shows the holder: stop it or change `commands.dev.parallel_ports`. |
| 11 scripts | `git pull --ff-only` in the engine clone, then the installer it names (or `factory upgrade`). |
| 12 dashboard | `install-dashboard.sh`, or `factory upgrade`; see [dashboard.md](dashboard.md). |
| 13 connector | `claude mcp add --transport http linear https://mcp.linear.app/mcp`, then `/mcp` in Claude Code to sign in. |

`--config <factory.yaml>` checks one config; `--project <slug>` takes the repo and config from the registry. The launchd check accepts a project served by another project's gate (its repo is in that gate's `projects.yaml`) and checks that gate's job and status file; it ignores the per-project `projects/<slug>/watcher-status.json`, which is not written by the gate.

## Your first issue

1. In Linear, create an issue in your team. Keep it small and precise: a title, a **Spec** section saying what to build, an **Acceptance criteria** checklist and the files likely touched (the template is `docs/issue-template.md`). Give it one `size` label (`S` is a good first choice) and, if your config lists `areas`, one `area` label. New issues start in **Spec**.
2. Read it once as if you were the agent, then move it to **Ready to implement**. That move is your approval; agents never do it.
3. Within about 2 minutes the watcher notices. The issue moves to **In Progress** with a comment starting with the bot prefix (`🤖 Claimed ...`). Watch it on the dashboard (`http://127.0.0.1:27272/`) or with `tail -f` on the newest `run-*.log` in `paths.log_dir`.
4. The agent builds the issue in a worktree, a reviewer agent checks it against the spec, and a pull request opens. The issue moves to **In Review**; when CI is green it moves to **Ready**.
5. Review the PR on GitHub and merge it yourself. If the issue lands in **Needs action**, read the comment: it says what the agent needs from you.

If nothing happens, run `factory doctor` and read `gate.log` in `paths.log_dir`.

## Upgrading after a pull

After `git -C "$BF_HOME" pull --ff-only`, one command brings the Mac and every registered project up to date:

```bash
"$BF_HOME/factory/bin/factory" upgrade
```

In this order it: checks the clone, the tools and the registry; runs pending config migrations (`migrations/README.md`); reinstalls the gate, the dashboard, the board sync, and removes an installed job and script of the old notes sync, which no longer exists; updates each project (hooks, `.claude/settings.json`, missing tracker statuses and labels); and runs the doctor for each project. It ends with one summary (changed, already current, skipped, failed, left to do by hand) and exits non-zero if any step or doctor check failed.

- It does not pull. When the clone is behind `origin/main`, or its installer code differs, it changes nothing and prints the pull command. `--pull` runs `git pull --ff-only` on the clone first, then continues.
- Safe to run again: a second run changes no config and reports everything as current.
- `--dry-run` lists the migrations, installs and project updates and changes nothing (it does not fetch either).
- `--from-working-tree` installs this checkout's files, as for the installers. `--yes` creates missing tracker statuses and labels without asking (without it, they are only listed). `--factory-dir <dir>` names the factory dir.
- A hook that still matches an earlier engine version is updated; one you have changed is left alone and its diff shown. `.claude/settings.json` is never overwritten: the diff is shown. Every engine hook file and `.claude/settings.json` that is untracked or differs from `HEAD` (and is not git-ignored) is listed under "Left to do by hand" so you can commit it, whether or not this run changed it; upgrade never commits or pushes. An old `block-main-push.py` push guard entry in `settings.json` is shown in the diff as replaced by `block-main-push.sh`, not added to.
- A migration of a `factory.yaml` that is tracked in the project's repo changes the working tree only: commit and merge it before the gate reads it.
- A live run is not interrupted: with one running, upgrade changes nothing and says to try again later. A dashboard page that cannot be built (Node 24 missing) leaves the installed dashboard working and is reported as failed.
- `factory doctor` check 3 fails while a migration is pending and prints this command.

## Configuration

Every key, its default and what reads it: `docs/factory/config.schema.md`. The documented example is `factory.example.yaml`. Prompt templates: `docs/factory/prompt-templates.md`. CI: `docs/factory/ci.md`.

## Adding a second project

A Mac has one gate, the shared gate, and `"$BF_HOME/scripts/install-watcher-gate.sh"` only ever installs or updates that one (details in `docs/factory/multi-project-rollout.md`). Run `factory init` from the second project's repo: it finds the installed gate and joins it (`--factory-dir <the gate's dir>` names it explicitly). The gate is installed once and serves every project; the new project gets its own registry entry, state and board sync. Its `factory.yaml` needs at least the project name, slug, repo path, GitHub name and branch prefix, its tracker team key, the owner's name, and `parallel_ports` that do not overlap another project's. See `docs/factory/multi-project-rollout.md`.

## What is Mac-only

launchd (the gate and sync jobs), the Keychain (`security`), notifications (`osascript`), and BSD `date` and `sed` in the scripts. The shell tests run on macOS. Linux is not supported.

## Rules for agents

Agents never push to `main`, force-push, or merge a PR. They push a feature branch and open a PR; the owner merges. See `CLAUDE.md` and `factory/prompts/rules.md`.
