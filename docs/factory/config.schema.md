# Factory config schema (`factory.yaml`)

Reference for `factory.yaml`, read by `scripts/factory-config.sh`. A filled-in example is [`factory.example.yaml`](../../factory.example.yaml); copy it to `factory.yaml` (git-ignored) and edit it.

This page is the index of everything you can configure: `factory.yaml` (the sections below), the model files `factory-models.yaml` and `models.local.yaml` ([Model files](#model-files)), the registry `projects.yaml` ([Registry](#registry-projectsyaml)) and the environment variables ([Environment variables](#environment-variables)). Details that live in another page are linked, not copied. Write a key by its full dotted name in backticks: `scripts/test-config-docs.sh` fails, naming the key, when a key of the loader table (`scripts/factory-config.sh`) is missing from this page or from the example, or when a listed nested field is missing.

Related: [prompt templates](prompt-templates.md). The last three sections cover tracker access, the multi-project model, and the portability checklist with `factory doctor`.

## File, format, parser

- One file per project, `factory.yaml` at the repo root. Prompt templates live next to it in `factory/prompts/*.md`.
- YAML, read with `yq` (mikefarah/yq v4, `brew install yq`). The loader converts it to JSON once with `yq -o=json`, and everything after that is `jq`, which the gate already uses. No other parser.
- **Migrations:** a pull request that makes an existing `factory.yaml` (or the registry) invalid, or changes what a key means, includes a migration in `migrations/` (see `migrations/README.md`). `factory upgrade` runs it once for each project (or once for the Mac); `factory doctor` check 3 fails while one is pending. Adding an optional key with a default needs none.
- Unknown keys are ignored (and listed once by `factory doctor`). Required keys are marked **req**. Every other key has the default shown.
- Types: `str`, `int`, `bool`, `list<str>`, `map`. The unit of a duration is in the key name (`_seconds`, `_minutes`, `_days`). Paths may start with `~`; relative paths are relative to `project.repo_path` unless the table says otherwise.

## Where it is read from, and reload

- **Source:** `origin/main:factory.yaml` of the project's repo, as of the last fetch (engine inputs come from `origin/main`, never from a half-edited checkout). Fallback when that ref has no file yet (bootstrap, before the first merge): the working-tree file. `FACTORY_CONFIG=<file>` overrides both (tests, `factory doctor --config`).
- **Read at the start of every gate tick** (every `limits.tick_seconds`). The tick parses it once and passes the result to everything it starts (`config.json` in the run's state, so a run keeps one consistent config even if the file changes mid-run).
- **An invalid file keeps the last good config.** Invalid = not YAML, a required key missing, a value of the wrong type, an empty status or label name, or a template that references an unknown variable. The gate then uses `state_dir/config.lastgood.json` and logs one line (`config invalid: <first problem>; using last good config from <time>`). It logs again only when the problem text changes, and logs `config ok again` when the file is valid. With no last good config the gate starts no run and logs once. A bad reload never stops a run that is already going.
- Env overrides keep working and win over the file (some exist for the tests): see [Environment variables](#environment-variables).

## Keys

"Read by" names what reads the value. "Req" = required.

### `project`

| Key | Type | Default | Req | Read by |
|---|---|---|---|---|
| `project.name` | str | | req | gate (notification title, comment texts), prompts, agents |
| `project.slug` | str `[a-z0-9-]+` | | req | installers (launchd labels, Keychain item names, default state/log dirs), gate |
| `project.repo_path` | path | | req | gate (`REPO`), prompts, installers |
| `project.github` | str `owner/repo` | | req | prompts (`gh api repos/<owner/repo>/pulls/<n>`), gate (`gh -R`) |
| `project.default_branch` | str | `main` | | gate (fast-forward, `origin/<branch>`, `ls-remote`), `rescue-worktree.sh`, push guard, prompts |
| `project.branch_prefix` | str, lowercase | | req | gate (upkeep PR filter). The prefix of the branch name the tracker suggests (Linear: `<user>/<team>-`) |
| `project.rules_file` | path | `CLAUDE.md` | | prompts, agents |
| `project.context_docs` | list<str> | `[]` | | prompts, agents (read before work) |
| `project.pr_template` | path | `.github/pull_request_template.md` | | prompts, agents |
| `project.issue_template` | path | `docs/issue-template.md` | | planner |

### `tracker`

| Key | Type | Default | Req | Read by |
|---|---|---|---|---|
| `tracker.kind` | str | `linear` | | adapter loader (only `linear` exists) |
| `tracker.api_url` | str | `https://api.linear.app/graphql` | | gate, `linear-write.sh`, `sync-board.sh` |
| `tracker.workspace_name` | str | `project.name` | | prompts |
| `tracker.workspace_url` | str | | | prompts, PR template link |
| `tracker.team_key` | str | | req | gate and `sync-board.sh` (query filter), `linear-write.sh` (id check `^<KEY>-[0-9]+$`), prompts, commit-message prefix |
| `tracker.key_keychain_service` | str | `<slug>-linear` | | optional personal API key (older installs; reads when there is no `<app service>-client` item, and creates statuses and labels in `factory init`): gate, `sync-board.sh`, installer |
| `tracker.app_keychain_service` | str | `<slug>-linear-app` | | the app token item; `<value>-client` holds `<client id>:<client secret>` and is the one credential a new install stores (reads and writes): gate, `sync-board.sh`, `linear-write.sh`, `factory init`, `factory doctor` |
| `tracker.app_name` | str | `<project.name> Factory` | | prompts (who comments appear as) |
| `tracker.bot_prefix` | str | `🤖` | | gate (comment filters and bodies), `sync-board.sh`, prompts |
| `tracker.claim_text` | str | `Claimed` | | gate (orphan check looks for `<bot_prefix> <claim_text>`), prompts |
| `tracker.projects` | list<str> | `[]` | | planner (tracker projects to file issues in) |
| `tracker.statuses.spec` | str | `Spec` | | prompts, `linear-write.sh` callers |
| `tracker.statuses.ready_to_implement` | str | `Ready to implement` | | gate (work query, hygiene), `sync-board.sh`, `linear-write.sh` (refuses to set it, rule 11), prompts |
| `tracker.statuses.in_progress` | str | `In Progress` | | gate, `sync-board.sh`, prompts |
| `tracker.statuses.in_review` | str | `In Review` | | gate (including the `ready_red` target), `sync-board.sh`, prompts |
| `tracker.statuses.ready` | str | `Ready` | | gate, `sync-board.sh`, prompts |
| `tracker.statuses.needs_action` | str | `Needs action` | | gate (park), `sync-board.sh`, prompts |
| `tracker.statuses.done` | str | `Done` | | `sync-board.sh` |
| `tracker.labels.watcher` | str | `watcher` | | gate, `sync-board.sh`, prompts |
| `tracker.labels.queued` | str | `queued` | | gate, `sync-board.sh` |
| `tracker.labels.needs_human` | str | `needs-human` | | gate (work query), prompts |
| `tracker.labels.agent_question` | str | `agent-question` | | `sync-board.sh`, prompts |
| `tracker.labels.parallel_safe` | str | `parallel-safe` | | prompts (collision rule) |
| `tracker.labels.agent_prefix` | str | `agent:` | | gate (`startswith`), `sync-board.sh`, prompts |
| `tracker.labels.agent_roles` | list<str> | `[implementer, reviewer, verifier, upkeep]` | | prompts (label = `agent_prefix` + role); the labels must exist in the tracker |
| `tracker.labels.area_group` | str | `area` | | planner, prompts |
| `tracker.labels.size_group` | str | `size` | | gate (size from labels), planner |
| `tracker.labels.auto_pickup` | str | `auto-pickup` | | see `automation` below |
| `tracker.labels.no_auto_pickup` | str | `no-auto-pickup` | | see `automation` below |
| `tracker.labels.auto_merge` | str | `auto-merge` | | see `automation` below |
| `tracker.labels.no_auto_merge` | str | `no-auto-merge` | | see `automation` below |

Status and label names are matched case-insensitively.

### `people`

| Key | Type | Default | Req | Read by |
|---|---|---|---|---|
| `people.owner.name` | str | | req | `linear-write.sh assign` (name, display name or email); gate's Needs-action handoff |
| `people.owner.short_name` | str | first word of `name` | | prompts, agents, gate comment texts ("Pat") |

The owner is the one human who approves specs and merges. A second human role is not designed.

### `workspace`

| Key | Type | Default | Req | Read by |
|---|---|---|---|---|
| `workspace.root` | path | `.claude/worktrees` | | prompts (worktree location), rescue |
| `workspace.hooks.after_create` | `{cmd, timeout_seconds}` | none | | run setup, once per new worktree |
| `workspace.hooks.before_run` | same | none | | before each agent run in a worktree |
| `workspace.hooks.after_run` | same | none | | after each agent run (failure logged, ignored) |
| `workspace.hooks.before_remove` | same | none | | before `git worktree remove` (failure logged, ignored) |

Hook `timeout_seconds` defaults to 300. A failing `after_create` or `before_run` makes the run FAILED.

### `commands`

| Key | Type | Default | Read by |
|---|---|---|---|
| `commands.env` | str | `""` | prefix run before every command below (`source ~/.nvm/nvm.sh && nvm use 24`): hooks, prompts |
| `commands.install` | list<str> | `[]` | prompts, `workspace.hooks` |
| `commands.packages` | list of package maps | `[]` | stop hook, post-edit hook, prompts |
| `commands.dev.cmd` | str | none | verifier |
| `commands.dev.port` | int | none | verifier, `launch.json` equivalent |
| `commands.dev.parallel_ports` | list<int> | `[]` | sweep (one port per parallel implementer; when not empty, its length caps the sweep's issue limit; the prompt names these ports) |
| `commands.formatters` | list of `{match: regex, cmd: str}` | `[]` | post-edit hook (`cmd` gets the file path appended) |

The loader checks only the list or map itself; the scripts read these nested fields. The stop hook runs `test` for every package whose `match` hits the branch's changed files; prompts list `lint`, `typecheck` and `test` as the checks to run.

| Field | Type | Default | Read by |
|---|---|---|---|
| `commands.packages[].name` | str | | prompts; post-edit hook (a first folder of this name is the working folder of the formatters) |
| `commands.packages[].match` | regex | | stop hook (over the branch's changed file paths; decides when this package's checks run) |
| `commands.packages[].dir` | str | `.` | stop hook, prompts |
| `commands.packages[].test` | str | none | stop hook, prompts |
| `commands.packages[].lint` | str | none | prompts |
| `commands.packages[].typecheck` | str | none | prompts |
| `commands.packages[].build` | str | none | prompts |
| `commands.packages[].e2e` | str | none | prompts |
| `commands.formatters[].match` | regex | | post-edit hook (over the edited file's path) |
| `commands.formatters[].cmd` | str | | post-edit hook (the file path is appended) |
| `commands.formatters[].check` | str | none | post-edit hook: when set, `cmd` runs and its output is thrown away (it rewrites the file), then `check` runs with the file path appended; if `check` fails its output goes to the agent and the edit is blocked (exit 2). Without it, a failing `cmd` blocks the edit. Example: `cmd: uv run ruff format`, `check: uv run ruff check` |
| `workspace.hooks.after_create.cmd`, `workspace.hooks.before_run.cmd`, `workspace.hooks.after_run.cmd`, `workspace.hooks.before_remove.cmd` | str | none | run setup (see the `workspace.hooks.*` rows above) |
| `workspace.hooks.after_create.timeout_seconds`, `workspace.hooks.before_run.timeout_seconds`, `workspace.hooks.after_run.timeout_seconds`, `workspace.hooks.before_remove.timeout_seconds` | int | 300 | run setup |

`commands.dev.cmd`, `commands.dev.port` and `commands.dev.parallel_ports` are in the table above.

### `areas` and `sizes`

| Key | Type | Default | Read by |
|---|---|---|---|
| `areas` | list<str> | `[]` | planner, collision rule in prompts |
| `sizes.caps_minutes` | map label to int | `{S: 45, M: 90, L: 150}` | gate (run cap), prompts |
| `sizes.default_cap_minutes` | int | 150 | gate (issue without a size label) |
| `sizes.max_run_cap_minutes` | int | 240 | gate (ceiling of summed caps) |

### `limits`

| Key | Type | Default | Read by |
|---|---|---|---|
| `limits.tick_seconds` | int | 120 | launchd plist (`StartInterval`), `next_check_at` in the status file |
| `limits.max_issues_per_run` | int | 3 | sweep (`watcher.md`): the most issues one sweep picks; the smaller of this and the number of `commands.dev.parallel_ports` when that list is not empty (`derived.max_issues`) |
| `limits.stale_claim_seconds` | int | 10800 | gate (`STALE_CLAIM_SECONDS`) |
| `limits.relaunch_same_seconds` | int | 3600 | gate (same-work fingerprint) |
| `limits.idle_kill_seconds` | int | 1200 | gate (silent log and no CPU) |
| `limits.kill_grace_seconds` | int | 5 | gate (TERM then KILL) |
| `limits.upkeep_cap_minutes` | int | 150 | gate (cap of an upkeep run) |
| `limits.new_lock_grace_seconds` | int | 600 | gate (lock without info) |
| `limits.orphan_grace_seconds` | int | 600 | gate (claim age before parking; "run ended" comment: how long a claim from a run this gate did not start waits, counted from the claiming run's latest comment; a claim from a gate run that has ended does not wait) |
| `limits.backoff_default_seconds` | int | 1800 | gate (no usable `resetsAt` in the run log; also the pause after 2 failed runs in a row) |
| `limits.backoff_max_reset_seconds` | int | 21600 | gate (a `resetsAt` further away is not trusted) |
| `limits.usage_limit_pattern` | str (ERE) | `spend limit\|usage limit\|rate limit` | gate (`LIMIT_RE`); only a fallback: matched against the failed run's final result text when its fields show no limit |
| `limits.max_finish_attempts` | int | 2 | gate |
| `limits.max_upkeep_attempts` | int | 2 | gate |
| `limits.max_upkeep_prs` | int | 3 | gate |
| `limits.write_error_log_seconds` | int | 3600 | gate (`log_write_error` throttle) |
| `limits.park_max_attempts` | int | 3 | gate (failed park or release writes per issue before it stops retrying, notifies once and shows the issue under Needs action on the board) |
| `limits.park_pause_seconds` | int | 3600 | gate (how long it stops after `park_max_attempts` failures) |
| `limits.state_file_max_records` | int | 200 | gate (`finish-state`, `upkeep-state` trimming) |
| `limits.gate_log_max_lines` | int | 4000 | gate (trim trigger) |
| `limits.gate_log_keep_lines` | int | 2000 | gate (lines kept after a trim) |
| `limits.run_log_retention_days` | int | 14 | gate |
| `limits.run_log_keep_count` | int | 50 | gate |
| `limits.build_minutes` | int | 60 | prompts (implementer time limit) |
| `limits.review_fix_minutes` | int | 45 | prompts (review and fix budget) |
| `limits.review_rounds` | int | 2 | prompts |
| `limits.ci_wait_minutes` | int | 10 | prompts (bounded CI wait) |
| `limits.tracker_read_timeout_seconds` | int | 20 | adapter (curl `--max-time`, reads) |
| `limits.tracker_write_timeout_seconds` | int | 30 | adapter (curl `--max-time`, writes and board paging) |
| `limits.git_net_low_speed_seconds` | int | 30 | gate (`GIT_NET`: `http.lowSpeedTime`, with `http.lowSpeedLimit=1000` fixed; aborts a stalled `git fetch`). The fetch also has a hard limit of ten of these windows, at least 300 seconds (`GIT_FETCH_HARD_SECONDS` overrides it, for tests) |
| `limits.tracker_page_size` | int | 50 | adapter |
| `limits.net_call_timeout_seconds` | int | 30 | gate (hard limit on each `gh pr list` and `git ls-remote`; a call that hangs, for example across a sleep, fails and is retried on the next tick) |
| `limits.sleep_gap_seconds` | int | 600 | gate (a gap between ticks longer than this is logged as a sleep gap, given back to a live run's size cap, and restarts its idle clock) |
| `limits.keep_awake_during_run` | bool | true | gate (runs under `caffeinate -i` when it exists; stops idle sleep, not lid-close sleep) |

### `automation`

Off by default. With both switches off and no override labels the gate moves no issue and merges nothing. The **gate** does these steps itself (no Claude run); agents still never do (rules 10 and 11). Each project sets its own switches; a change applies from the next gate tick. An invalid `automation` block is reported like any other config error (`factory.yaml: automation.pickup.enabled: expected bool ...`) and is never loaded, so it cannot turn anything on.

| Key | Type | Default | Read by |
|---|---|---|---|
| `automation.pickup.enabled` | bool | `false` | gate: move eligible Spec issues to Ready to implement |
| `automation.pickup.sizes` | list of `S`, `M`, `L` | `[S, M]` | gate (limit: the issue's size label must be one of these) |
| `automation.pickup.require_sections` | list<str> | `[Spec, Acceptance criteria]` | gate (safety: each section must be present and not empty; a section with "acceptance" in its name needs at least one filled checkbox `- [ ] text`) |
| `automation.pickup.quiet_minutes` | int >= 0 | `30` | gate (safety: no change to the issue for this long) |
| `automation.pickup.max_per_day` | int >= 0 | `3` | gate (limit: picks in the last 24 hours, counted from `auto-picked` in the state dir) |
| `automation.merge.enabled` | bool | `false` | gate: merge eligible pull requests of Ready issues |
| `automation.merge.sizes` | list of `S`, `M`, `L` | `[S, M]` | gate (limit) |
| `automation.merge.wait_minutes` | int >= 0 | `30` | gate (safety: time the issue has been in Ready) |
| `automation.merge.max_changed_lines` | int >= 0 | `400` | gate (limit: additions plus deletions) |
| `automation.merge.protected_paths` | list<str> | `[]` | gate (safety: added to the fixed list `factory.yaml`, `factory-models.yaml`, `.github/`, `.claude/` and `prompts.dir`; a path matches itself or anything under it). Use it to keep database migration folders (for example `db/migrations`) for the owner: the gate has no built-in migration paths and does not detect migrations |
| `automation.merge.skip_patterns` | list<str> | `[]` | gate (safety: extended regular expressions added to the built-in list of patterns that disable or narrow tests; it cannot remove from it. A value that is not a list of strings, or an expression `grep -E` cannot compile (or an empty one), is a config error, so the condition is never turned off) |
| `automation.merge.method` | `squash`, `merge` or `rebase` | `squash` | gate (`gh pr merge --<method>`) |
| `tracker.labels.auto_pickup`, `tracker.labels.no_auto_pickup`, `tracker.labels.auto_merge`, `tracker.labels.no_auto_merge` | str | `auto-pickup`, `no-auto-pickup`, `auto-merge`, `no-auto-merge` | gate, `linear-write.sh` (refuses to add or remove them), `factory init` and `doctor` (create and check them), prompts |

**Override labels** (only the owner adds or removes them; agents never do, and never file an issue that carries one). A `no-` label always wins. An `auto-` label turns that step on for one issue even when its switch is off and lifts the **limits** (`sizes`, `max_per_day`, `max_changed_lines`). No label lifts a **safety condition**.

**Pickup** (Spec to Ready to implement). Safety conditions: neither `needs-human` nor `agent-question`; every blocker completed or canceled; each `require_sections` section present and not empty (Acceptance criteria with at least one filled checkbox); the quiet period has passed; the gate never picked the issue up before (an issue that returns to Spec waits for the owner; recorded in `auto-picked` and by its **Picked up automatically** comment); an agent did not file it (its description does not start with `tracker.bot_prefix`) unless it has `auto-pickup`. Limits: a size in `sizes`; `max_per_day` not reached. The gate comments **Picked up automatically**; the normal pipeline, including the clarity check, then runs.

**Merge** (Ready to merged). Safety conditions: the issue is in Ready with no `watcher`, `agent:*`, `needs-human` or `agent-question` label and no PR upkeep run is active; the pull request is open, not a draft, from this repository, on `project.branch_prefix`, and targets `project.default_branch`; `ci.required_check` succeeded on the head commit and no other check failed or is pending; the head contains the latest default branch and GitHub reports no conflicts; the run that finished the issue recorded **`Auto-merge: yes <commit>`** in its final comment (bot-prefixed) and the head is that commit or differs from it only by merge commits of the default branch that are conflict-free and carry nothing else (the gate compares each with `git merge-tree`); no review requests changes and the owner has not commented (a comment without the bot prefix) on the issue or the pull request since it became Ready; no changed file is protected (a PR with more files than GitHub lists is not merged); no added line in a test file disables or narrows tests (below); the wait period has passed. Limits: a size in `sizes`; at most `max_changed_lines` changed lines. The run records `Auto-merge: no — <reason>` when a real review finding is left, a user-visible change was not verified, or **After merging** is not "Nothing to do". At most one pull request is merged per project per tick, pinned with `gh pr merge --match-head-commit <checked head>`, so a head that moves during the merge makes it fail safely. The gate comments **Merged automatically** with the commit and sends a notification. If GitHub refuses, the issue stays in Ready, the gate records the reason as below and does not try that head again. Only one pull request is merged a tick, so another eligible one is noted as waiting for the next tick.

**Skipped tests.** The gate reads the added lines of the diff between the default branch and the checked head from the local clone (no Claude run) and looks only at test files: a path with a folder or file name that contains `test` or `spec` (any case). Built-in patterns: `.skip(`, `.only(`, `.todo(`, `xit(`, `xdescribe(`, `xtest(` (JS/TS); `@unittest.skip`, `skipTest(`, `pytest.skip(`, `pytest.mark.skip`, `pytest.mark.xfail` (Python); `t.Skip` (Go); `#[ignore` (Rust); `@Disabled`, `@Ignore` (Java, Kotlin). `xit(`, `xdescribe(`, `xtest(` and `t.Skip` match only at the start of a word, so `exit(` does not match. A pattern in `automation.merge.skip_patterns` adds to them. Removing a skip, or a matching line outside test files, does not stop a merge. No label lifts this condition, and a diff the gate cannot read stops the merge. The reason names the file and the pattern. Known gap: Rust tests inside source files are not checked; deleted tests, weakened assertions and skips by shell control flow are not detected.

**Visibility.** The gate log and `--dry-run` say what was (would be) picked up or merged, and the first condition that stops each other candidate; a reason is logged once until it changes. A Ready issue that will not merge automatically shows its reason in the gate's comment on the issue and in `auto-merge-reasons.json` in the state dir, and a Spec issue that will not be picked up does the same with `auto-pickup-reasons.json`.

**Notes on the issue.** When a step applies to an issue (its switch is on, or it has the `auto-` label) and the gate does not take it, the gate keeps one comment on the issue for that step: `🤖 **Not picked up automatically:** <reason>` or `🤖 **Not merged automatically:** <reason>` (with the project's bot prefix). It edits that comment when the reason changes and writes nothing when it has not. A reason that only counts down is written once with the time it ends: `the quiet period ends at <UTC time>`, `the wait of N min after Ready ends at <UTC time>`. When the gate takes the step, the same comment is edited into the **Picked up automatically** or **Merged automatically** comment, so it no longer says the step is blocked. Every candidate that is not acted on has a reason, including one skipped only because the gate merged another pull request in the same tick or reached `max_per_day`. The gate's own comment does not count as an owner comment, is not read as the finishing run's `Auto-merge:` line, and does not restart the quiet period: the gate keeps the time of the last real change in `auto-quiet-base` in the state dir and uses it while the issue's last update is no later than its own comment. A failed comment write is logged and tried again next tick, and never stops a pickup or merge. With both switches off and no `auto-` label, and in `--dry-run`, the gate writes nothing. Pull requests with no tracker issue get no note. `factory doctor` checks the four labels exist and, when `automation.merge.enabled` is true, that `gh` may merge in `project.github`.

### `ci`

| Key | Type | Default | Read by |
|---|---|---|---|
| `ci.required_check` | str | `CI OK` | gate (`ready_red`), prompts (the Ready gate) |
| `ci.ready_red_conclusions` | list<str> | `[FAILURE, TIMED_OUT, CANCELLED, STARTUP_FAILURE, ACTION_REQUIRED]` | gate (`ready_red`) |
| `ci.upkeep_failed_conclusions` | list<str> | `[FAILURE, TIMED_OUT, STARTUP_FAILURE]` (status states `FAILURE`, `ERROR` are always included) | gate (upkeep candidates) |

### `paths`

| Key | Type | Default | Read by |
|---|---|---|---|
| `paths.state_dir` | path | `~/Library/Application Support/<slug>` (the gate, doctor and sync jobs use the registry's state dir once the project is listed; the run prompt still reads this value for the path of `runs.jsonl`, so keep it in step) | `sync-board.sh`, doctor, installers |
| `paths.log_dir` | path | `~/Library/Logs/<slug>-watcher` | gate, installers, plists. Holds `gate.log`, `run-*.log`, `run-*.procedures/`, `launchd.log`. With a registry (`projects.yaml`) the shared gate logs to `global.log_dir` instead, default `~/Library/Logs/bullet-farm-watcher`. A project's `CLAUDE.md` should say "see `paths.log_dir` in `factory.yaml`" rather than name a directory |
| `paths.claude_bin` | path | `~/.local/bin/claude` | gate |
| `paths.launchd_prefix` | str | `com.<slug>` | installers (labels `<prefix>.watcher-gate`, `.board-sync`) |
| `paths.launchd_path` | str | `~/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin` | plists (`PATH`) |

Session notes are one **Session note** comment on the Linear issue; lasting project knowledge goes in the project's own `.md` files, listed in `project.context_docs`.

### `board`

| Key | Type | Default | Read by |
|---|---|---|---|
| `board.interval_seconds` | int | 60 | board-sync plist (the job caches the tracker's issues and state history for the dashboard: `board-all.json`, `board-history.json`) |
| `board.done_days` | int | 7 | nothing now (kept so an existing file stays valid) |
| `board.stale_gate_seconds` | int | 300 | doctor check 9 ("gate has not run since") |

### `notify`

| Key | Type | Default | Read by |
|---|---|---|---|
| `notify.enabled` | bool | `true` | gate (env `<SLUG>_NOTIFY=0` wins) |
| `notify.title` | str | `<project.name> watcher` | gate |
| `notify.command` | str | macOS `osascript` notification | gate; a command receiving title and message as `$1 $2` |

### `dashboard`

One dashboard per Mac (`scripts/install-dashboard.sh`, [dashboard.md](dashboard.md)). All keys are Mac-wide: with a registry they are read from its `global:` block (`global.dashboard.enabled`, `global.dashboard.port`, `global.dashboard.tailscale_host`, `global.dashboard.tailscale_login`) and a project's own file is ignored; without a registry they are read from `factory.yaml`.

| Key | Type | Default | Used by |
|---|---|---|---|
| `dashboard.enabled` | bool | `true` | `install-watcher-gate.sh` installs the dashboard job unless `false`; `factory doctor` check 12 |
| `dashboard.port` | int | `27272` | `install-dashboard.sh` (1025 to 49151), `factory doctor` check 12. Unassigned by IANA, not in `/etc/services`, outside the AirPlay (5000, 7000) and temporary (49152 and up) ranges |
| `dashboard.tailscale_host` | str | unset (off) | The one extra `Host` the dashboard accepts: the Mac's tailnet name, such as `my-mac.tailnet-name.ts.net`, which `tailscale serve` forwards to the dashboard. Needs `tailscale_login` too; with only one of them set the feature stays off and `factory doctor` check 12 fails. Not on the Config tab and not editable from the page. No migration: an absent key means off. See [From a phone](dashboard.md#from-a-phone-tailscale) |
| `dashboard.tailscale_login` | str | unset (off) | The one Tailscale login (the `Tailscale-User-Login` header `tailscale serve` sets, an email address, compared without regard to case) allowed to use `tailscale_host`. Any other or missing login is refused for pages, API calls and the WebSocket. `factory doctor` check 12 fails when either key is set and Tailscale is not serving the dashboard's port at `https://<tailscale_host>/`, or when Funnel exposes it |

### `ui_review`

Optional. A separate `ui-reviewer` agent judges **screenshots** of a user-visible change: look, states, clarity, accessibility you can see, consistency. It has no browser, no Bash and no diff, so it never runs the app; the verifier produces the screenshots. Off by default; a project opts in.

| Key | Type | Default | Read by |
|---|---|---|---|
| `ui_review.enabled` | bool | `false` | `implement-issue.md` §4 step 3a, `finish-issue.md` |
| `ui_review.max_screenshots` | int | `4` | prompts, `agents/ui-reviewer.md` (the main cost knob: each image is input tokens) |
| `ui_review.max_image_width` | int (px) | `1280` | prompts (screenshots are resized with `sips -Z` first) |
| `ui_review.max_findings` | int | `6` | `agents/ui-reviewer.md` |
| `ui_review.design_docs` | list<str> | `[]` | `agents/ui-reviewer.md` (repo paths with design rules) |
| `ui_review.blocking` | bool | `false` | prompts: `true` sends its *blocking* findings into the fix round; `false` makes every finding advisory (listed in the PR body, no fix round) |

It runs once per PR, only when the verifier saved screenshots. Its model is the `ui_reviewer` role in `factory-models.yaml` (see `models.md`), so it can use a different model, and `by_size` can change it for large issues only.

### `prompts`

| Key | Type | Default | Read by |
|---|---|---|---|
| `prompts.dir` | path (in repo) | `factory/prompts` | gate (reads from `origin/main`) |
| `prompts.sweep` | str | `sweep-task.md` | gate |
| `prompts.finish` | str | `finish-task.md` | gate |
| `prompts.upkeep` | str | `upkeep-task.md` | gate |

The procedure files (`implement-issue.md`, `watcher.md`, `finish-issue.md`, `pr-upkeep.md`) sit in the same directory and are referenced by the task prompts, not by keys.

## Model files

Which model each role uses is not in `factory.yaml`. It is two files, described in [models.md](models.md) (shape, precedence, `by_size`, `effort`, how a bad file is handled) and [models-and-cost.md](models-and-cost.md):

| File | In git | Read by |
|---|---|---|
| `factory-models.yaml` | yes, repo root, read from `origin/main` | gate, every tick: the reviewed default |
| `models.local.yaml` | no, in the project's state folder (`FACTORY_MODELS_OVERRIDE` or `<PREFIX>_MODELS_OVERRIDE` names another file) | gate, every tick: merged over the default key by key |

Keys of both: `profiles.<name>.base_url` (a name for an endpoint; only `direct` with `base_url: null` is used today, the others are accepted and stored for a later gateway), `roles.<role>.model`, `roles.<role>.profile`, `roles.<role>.effort` (`orchestrator` only takes effect), for the roles `orchestrator`, `implementer`, `reviewer`, `ui_reviewer`, `verifier`, `planner`, `upkeep` and `finish`, and `by_size.<S|M|L>.<role>` (a partial role entry applied to issues with that size label). An unknown key rejects the file.

## Registry (`projects.yaml`)

One file for the Mac, in the factory dir (default `~/Library/Application Support/bullet-farm/projects.yaml`; `FACTORY_REGISTRY` names another). `factory init` creates and edits it. Behaviour and rollout: [multi-project-rollout.md](multi-project-rollout.md#registry).

| Key | Type | Default | Read by |
|---|---|---|---|
| `global.log_dir` | path | `~/Library/Logs/bullet-farm-watcher` | gate driver, installers, doctor, dashboard: where the shared gate writes `gate.log` and the run logs |
| `global.dashboard.enabled` | bool | `true` | `install-watcher-gate.sh`, doctor check 12 (see [`dashboard`](#dashboard)) |
| `global.dashboard.port` | int | `27272` | `install-dashboard.sh`, `factory setup`, doctor check 12 |
| `global.dashboard.tailscale_host` | str | unset (off) | doctor check 12, dashboard (see [`dashboard`](#dashboard)) |
| `global.dashboard.tailscale_login` | str | unset (off) | doctor check 12, dashboard (see [`dashboard`](#dashboard)) |
| `projects` | list | none, at least one for a registry to apply | gate driver |
| `projects[].slug` | str `[a-z0-9-]+` | | required, unique; its upper-cased form is the project's variable prefix |
| `projects[].repo` | path | | required; the project's checkout (a missing one is skipped and logged) |
| `projects[].config` | path | `factory.yaml` read from the repo | the project's `factory.yaml` |
| `projects[].state_dir` | path | `<factory dir>/projects/<slug>` | the project's state folder; it wins over `paths.state_dir` |

A broken registry is logged once and the gate runs as without one.

## Environment variables

Variables win over the file. The three groups below are what a user may set; everything else is for tests or set by the scripts themselves.

**Per project.** `<PREFIX>_*` is the project's slug in upper case with `-` as `_` (`FACTORY_ENV_PREFIX` sets it); each has a `FACTORY_*` form that works for any project and wins over it.

| Variable (`FACTORY_` form) | Meaning |
|---|---|
| `<PREFIX>_REPO` (`FACTORY_REPO`) | the project's checkout (`project.repo_path`) |
| `<PREFIX>_STATE_DIR` (`FACTORY_STATE_DIR`) | the state folder (`paths.state_dir`) |
| `<PREFIX>_LOG_DIR` (`FACTORY_LOG_DIR`) | the log folder (`paths.log_dir`) |
| `<PREFIX>_API_URL` (`FACTORY_API_URL`) | `tracker.api_url` |
| `<PREFIX>_LINEAR_KEY` (`FACTORY_LINEAR_KEY`) | a Linear credential sent as is (a personal key), instead of the Keychain items |
| `<PREFIX>_NOTIFY` | `0` turns notifications off (wins over `notify.enabled`) |
| `<PREFIX>_ENGINE`, `FACTORY_ENGINE` | the engine clone the gate reads templates and `factory-models.yaml` from (see the end of this page) |
| `<PREFIX>_GLOBAL_DIR`, `FACTORY_GLOBAL_DIR` | the folder of the run lock, back-off and status file (the factory dir) |
| `<PREFIX>_MODELS_OVERRIDE`, `FACTORY_MODELS_OVERRIDE` | the file used as `models.local.yaml` |

**Machine and tools.**

| Variable | Meaning |
|---|---|
| `FACTORY_CONFIG` | read this `factory.yaml` instead of `origin/main:factory.yaml` |
| `FACTORY_REGISTRY` | the registry file, default `projects.yaml` next to the gate driver |
| `FACTORY_OWNER_FILE` | the file that records the folder that owns the gate, default `~/.factory/gate-owner` |
| `FACTORY_PROJECT` | the project's checkout for the installers, the same as `--project` |
| `FACTORY_INIT_ASK` | `1` makes `factory init` ask its questions when there is no terminal |
| `FACTORY_SETUP_PORT`, `FACTORY_SETUP_WAIT` | `factory setup`: the dashboard port when the default is taken, and the seconds to wait for the page (default 30) |
| `FACTORY_TEST_JOBS` | how many test files `scripts/run-shell-tests.sh` runs at once |
| `CLAUDE_BIN` | the `claude` command (default `paths.claude_bin`) |
| `GH_BIN` | the `gh` command (default `gh`) |
| `IDLE_KILL_SECONDS`, `KILL_GRACE_SECONDS`, `NET_CALL_TIMEOUT_SECONDS` | override `limits.idle_kill_seconds`, `limits.kill_grace_seconds` and `limits.net_call_timeout_seconds` |
| `LINEAR_API_URL`, `LINEAR_APP_KEYCHAIN_SERVICE` | `linear-write.sh`: the API URL and the Keychain item of the app token |

**Set by the scripts, or only for tests.** Do not set these in normal use: `FACTORY_CONFIG_JSON`, `FACTORY_CONFIG_JQ`, `FACTORY_ENV_PREFIX` (set by the installers), `FACTORY_LOG_TAG` and `FACTORY_NEUTRAL_GATE` (set by the gate driver), `FACTORY_DEFAULT_BRANCH` (passed to `rescue-worktree.sh`), `FACTORY_BIN`, `FACTORY_DIR`, `FACTORY_DETECT_API_URL`, `FACTORY_SKIP_DASHBOARD_INSTALL`, `FACTORY_TAILSCALE`, every `FACTORY_DASHBOARD_*` and `FACTORY_SETUP_OPEN`, and the test fakes `<PREFIX>_FAKE_RESPONSE`, `<PREFIX>_FAKE_PRS`, `<PREFIX>_FAKE_BASE_SHA`, `<PREFIX>_RESCUE_SCRIPT`, `GIT_FETCH_HARD_SECONDS` and `OSASCRIPT_BIN`. The rule: a variable the scripts read that is not in the first two tables is internal.

## Tracker access

The gate and the scripts talk to Linear through its GraphQL API with the app token (`tracker.app_keychain_service`), for reads and writes (BUL-74). A new install stores only the app's `<client id>:<client secret>` in the Keychain item `<tracker.app_keychain_service>-client`; `scripts/lib-linear-token.sh` fetches the token on first use. An older install that has a personal key (`tracker.key_keychain_service`) and no `-client` item keeps reading with the key and writing with a hand-fetched app token. The gate, `sync-board.sh`, `factory init`, `factory doctor` and repo detection read through `lt_read`, which picks the credential that way. With the app token Linear's `viewer` is the app, so the gate assigns an issue it hands back to `people.owner.name` (a user lookup), not to `viewer`, and repo detection does not guess the owner. The app token cannot create statuses or labels: `factory init` and `factory upgrade` create them only with a stored personal key, else they list them to create by hand. When the token cannot be renewed the gate starts no runs, notifies once (`linear-auth-notified` in the gate's state dir, cleared when Linear works again) and logs the command that stores the credentials. Every write goes through `scripts/linear-write.sh`, which posts as `tracker.app_name`, checks that a comment starts with `tracker.bot_prefix`, matches status and label names case-insensitively, needs exactly one match for a label or user, and refuses to move an issue into `statuses.ready_to_implement` or to add the owner-only `auto-` labels. An HTTP or GraphQL error is a failed read or write, never an empty result. An app token from client credentials expires after 30 days. When Linear rejects it and the Keychain item `<tracker.app_keychain_service>-client` exists, `scripts/lib-linear-token.sh` (used by every script above) asks Linear for a new token with the scopes `read,write,comments:create`, replaces the token item and retries the request once. Renewal is locked, so concurrent callers make one request; failures behave as without the item and print how to renew by hand. `LINEAR_TOKEN_URL` overrides the token endpoint (tests). Agents read the tracker through the Linear connector.

## Multi-project model

A Mac has one gate, which serves every registered project with one run lock, one back-off and a round-robin cursor, so two projects never run at once or fight over one usage limit.

The installer enforces one gate per Mac, found from the launchd plists. It records the owning folder in `~/.factory/gate-owner` (`FACTORY_OWNER_FILE` overrides the path, for tests); a gate run from another folder starts nothing and logs why once in the shared log folder (`global.log_dir`). A recorded folder that no longer exists owns nothing, so the gate runs. `--uninstall` is refused while the gate has a live run. `factory doctor` check 9 fails when more than one gate job exists.

Per-Mac lock, back-off, stuck-run kill and status logic are global; the gate loops over the projects.

What changes:

- **Registry:** `<factory dir>/projects.yaml` (the one default factory dir is `~/Library/Application Support/bullet-farm/`, owned by no project; the gate job is `com.bulletfarm.watcher-gate`; each project's state is in `<factory dir>/projects/<slug>/`, set up by `factory init` on a Mac with no gate), a list of projects, one entry for each `factory.yaml` ([Registry](#registry-projectsyaml)). Only `global.log_dir` and `global.dashboard.*` come from the registry's `global:` block; every other key, including `notify.*`, `limits.*` and `paths.claude_bin`, is read from each project's own `factory.yaml`.
- **Lock:** one `watcher.lock` in the factory dir; its `meta` gains `project`. A run belongs to exactly one project (its issues, its repo).
- **Fairness:** a `next-project` cursor file. Each tick, starting at the cursor, the first project with work is served (sweep, then finish, then upkeep within it) and the cursor moves past it. An idle project costs one tracker query.
- **`queued` labelling:** per project, on its own tracker. The `Queued` comment names the project and the issues of the run holding the lock ("busy with Demo DMO-145").
- **Usage limits and failed runs:** a failed run is a limit stop when its final result has `api_error_status` 429 or its last main-agent message with an error is `rate_limit` or `billing_error`; the back-off ends at `resetsAt` of the last `rejected` rate-limit event. A finish or upkeep run that stops on a limit does not count as an attempt. Two failed runs in a row (error exit, kill, or a run that died) pause every project for `backoff_default_seconds` (`fail-streak` and `fail-pause-until` in the factory dir); limit stops do not add to the streak and a clean exit ends it.
- **Back-off:** global (`backoff-until` in the factory dir). While it lasts no project starts a run; every project's waiting Ready issues get `queued`.
- **State:** global files (`watcher.lock`, `backoff-until`, `backoff-seen-log`, `watcher-status.json`, `next-project`) in the factory dir; per project (`last-launch`, `finish-state`, `finish-pending`, `upkeep-state`, `linear-changed`, `park-stuck`, `park-failures`, board cache, `config.lastgood.json`) in `<factory dir>/projects/<slug>/`.
- **Logs:** one `gate.log`, each line that concerns a project prefixed `[<slug>]`; run logs `run-<time>-<slug>.log`; retention counts apply per Mac. They live in `global.log_dir` of the registry (default `~/Library/Logs/bullet-farm-watcher`), not in any project's `paths.log_dir`.
- **The board cache:** one per project (`board-all.json`, `board-history.json` in its state dir), read by the dashboard; the gate's status comes from the shared status file, which gains the project of the current run.
- **launchd:** the gate is one job; the board sync takes the slug as an argument and are installed per project.

The registry, the driver (`factory-gate.sh`), the shared global dir, the cursor, the state migration, per-project log lines and run logs, and the board sync installer (`--factory-dir`). File format, behaviour and the rollout steps: [multi-project-rollout.md](multi-project-rollout.md).

A second project's `factory.yaml` needs at least: `project.name`, `slug`, `repo_path`, `github`, `branch_prefix`; `tracker.team_key` (its own Linear team, or another key in the same workspace) plus the statuses and labels it uses (created by `factory init`); `people.owner.name`; `commands.packages` and `commands.dev` with `parallel_ports` that do not overlap another project's; `paths.state_dir` only if the slug-derived default is wrong. Keychain items may be shared or separate. Nothing in the engine may assume it is the only project.

## Portability checklist and `factory doctor`

Run the two commands as `"$BF_HOME/factory/bin/factory" init` and `"$BF_HOME/factory/bin/factory" doctor` (`BF_HOME` is the folder where you cloned Bullet Farm: [setup guide](setup.md#where-bullet-farm-is-bf_home)); this page calls them `factory init` and `factory doctor` for short.

Prerequisites (checked by the installer and by `factory doctor`):

- macOS with launchd. The gate, board sync, notifications and Keychain access are Mac-only. Linux is not supported.
- `git` 2.40+, `jq`, `yq` (mikefarah v4), `gh` (authenticated), `curl`, `rsync`, `claude` (at `paths.claude_bin`), `uv` (runs all Python; check 1 also needs the Python in `.python-version`, installed with `uv python install`); Node 24 via nvm only when the project's `commands` use it.
- A tracker workspace and team that has the statuses and labels named in `tracker.statuses` and `tracker.labels`, including the `agent:` role labels.

Secrets (never in the repo or in `factory.yaml`):

- Linear personal key (optional): Keychain item `tracker.key_keychain_service`. Older installs read with it when there is no app client item; `factory init` uses it to create missing statuses and labels (the app token cannot).
- Linear app token: Keychain item `tracker.app_keychain_service`, made and renewed from the client item below, or fetched by hand (older installs).
- Linear app credentials: Keychain item `<tracker.app_keychain_service>-client`, holding `<client id>:<client secret>`. Not a config key. The one credential a new install stores: the factory fetches the app token from it on first use and renews a rejected one (see Tracker access).
- GitHub: `gh auth login` (token in `gh`'s own store).

What `factory init` creates:

1. The launchd plist for the gate; board sync always.
2. The state dir and log dir.
3. Missing Linear statuses and labels through the API (it lists what it would create and asks first).
4. The registry entry in `projects.yaml`.
5. Hooks: `.claude/hooks/*` and `settings.json` entries; `init` prints a diff and never overwrites an existing `settings.json`.
6. A starter `factory.yaml` with the required keys, if none exists.

Stays Mac-only: launchd, Keychain, `osascript` (replaceable through `notify.command`), BSD `date`/`stat` flags in the scripts.

`factory doctor` (read-only; exit 0 only when every check passes; one line per check; flags `--config <file>` and `--project <slug>`):

1. Tools present, with versions: `git jq yq gh curl rsync claude`, `uv` and the pinned Python, and `node` when used.
2. `gh auth status` succeeds and `project.github` is reachable.
3. The config loads and validates against this schema; unknown keys are listed. No config migration is pending for the project or the Mac (`<factory dir>/migrations-applied`; the failure prints the `factory upgrade` command).
4. Every template renders against the config and a dummy run (strict), and the gate that serves the project has no live template error (its `render-error-seen` file; the gate removes it when templates render again).
5. Linear credentials exist (the app client item, or a personal key with an app token); reading team `tracker.team_key` works with them; the app token can resolve `people.owner.name`. The message says which credentials are in use.
6. Every status and label named in the config exists in the tracker, including the `agent:` role labels.
7. `repo_path` is a git checkout with an `origin`; `default_branch` exists on it; `workspace.root` is git-ignored or outside the repo.
8. State and log dirs exist and are writable. On a shared gate it also warns (the check still passes) when `paths.state_dir` differs from the registry's state dir: the registry wins, so set `paths.state_dir` to match.
9. launchd jobs are loaded and ran recently; `watcher-status.json` is under 5 minutes old (`board.stale_gate_seconds`); no stale lock. "Ran recently" for the board sync means its last-run file (`<state_dir>/board-sync-last-run`, which `sync-board.sh` touches on every run, including a run with no change; the log gets a line only when something fails) was modified within 5 times the job's interval (`board.interval_seconds`), and at least 300 seconds; a missing file fails too. A registry entry matches the project when the two repo paths are the same folder: a trailing slash or a symlink makes no difference. On a shared gate the board sync job must also have the gate's state dir (`FACTORY_STATE_DIR`) and the factory dir (`FACTORY_GLOBAL_DIR`, where the gate writes its status); a job on another directory fails the check and the line gives the `install-board-sync.sh ... --factory-dir` command that fixes it.
10. `commands.dev.parallel_ports` are free, or held by a live verifier.
11. Every installed script of the gate and board sync is identical to the engine clone's `origin/main` (`FACTORY_ENGINE`, else `factory-engine`, else `factory-repo` in the factory dir). It compares with the last fetched ref and says so; it never fetches. A difference fails the check, names the files and gives the update command (`git -C <engine> pull --ff-only`, then the installer, with `--project <repo>` when the engine is another clone and `--factory-dir` for the sync scripts of a shared gate). Files installed with `--from-working-tree` are named as such (each installer records `installed-from` in the folder it installs to). The gate logs the same command once per distinct problem when templates fail to render while its scripts differ. Only copies that an installed job runs are compared: the gate's folder, and the folder of the script the board job runs (with the `factory-config.sh` beside it). Old copies in a project's state dir that no job runs do not fail the check; the line names them and says they can be removed (the doctor never deletes them). The installer commands it prints use `--factory-dir` on a shared gate. `install-board-sync.sh` runs without `--factory-dir` for a project the shared gate's registry lists uses the registry's directories anyway (it prints a line saying so).

**Where the gate finds the engine clone** (prompt templates, `factory-models.yaml`, the scripts runs fetch): `FACTORY_ENGINE`, else the project's `<SLUG>_ENGINE`, else the `factory-engine` file in the factory dir, else, in a neutral factory dir (the gate job records no project repo; `factory-gate.sh` passes this on as `FACTORY_NEUTRAL_GATE=1`), the `factory-repo` file, which there names the engine clone; else the project's own repo. Without a neutral dir nothing changes.
