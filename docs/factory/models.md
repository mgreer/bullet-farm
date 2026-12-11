# Models per role

Which model each factory role uses is one reviewed setting, with a local override. It works with Claude models only; the `profiles` key is reserved for pointing a role at another endpoint.

## Files and precedence

1. `factory-models.yaml` in the repo, read from `origin/main`. Reviewed in a PR.
2. Optional `models.local.yaml` in the project's state folder (`paths.state_dir`, or its registry `state_dir`; by default `~/Library/Application Support/bullet-farm/projects/<slug>/models.local.yaml`), not in git. `FACTORY_MODELS_OVERRIDE` (or `<PREFIX>_MODELS_OVERRIDE`) names another file. It is merged over the default **key by key** (a role in the override replaces only the keys it names), so it only needs the lines you want to change. The gate reads both on every tick, so a change applies to the next run without a PR.

Shape: `profiles` (name to `{ base_url }`), `roles` (`orchestrator`, `implementer`, `reviewer`, `ui_reviewer`, `verifier`, `planner`, `upkeep`, `finish`, each `{ model, profile, effort? }`) and optional `by_size`.

## Who uses what

* `orchestrator` is the model of the headless `claude -p` run itself (sweep, finish and upkeep runs): the gate adds `--model <model>`.
* The other roles are subagents. The gate writes `run-<id>.models.json` next to the run log, with the resolved roles for each issue in the run (after `by_size`) and a `default` set, and puts its path in the prompt. `.claude/watcher.md`, `implement-issue.md`, `finish-issue.md` and `pr-upkeep.md` tell the run to pass each role's `alias` on its Agent calls. The `model:` lines in `.claude/agents/*.md` and `.claude/settings.json` stay as fallbacks (hand-run sessions).
* `ui_reviewer` is used only where a project sets `ui_review.enabled` ([config.schema.md](config.schema.md#ui_review)). It judges screenshots, not code, so choose it for vision and taste rather than coding strength. It is a subagent, so like the others it must be an opus, sonnet or haiku model.
* `upkeep` and `finish` are resolved and written to the JSON file but are not separate Agent calls; the run itself uses `orchestrator`.

### Why aliases

The Agent tool's `model` parameter accepts only the aliases `opus`, `sonnet`, `haiku`. So the gate maps each alias to the exact model with the `ANTHROPIC_DEFAULT_{OPUS,SONNET,HAIKU}_MODEL` environment variables, set on the launch only (they do not change `--model`, which takes the full ID). Consequence: within one run, subagent roles can use **one model per family**. If two issues in the same run resolve to different `sonnet` models (for example `claude-sonnet-5-5` for M and `claude-sonnet-4-6` for S), the gate logs one line and does not start the run; the next tick tries again, so change the config or wait until the sizes no longer share a run. A subagent model that is not an opus, sonnet or haiku model is rejected too.

## Size overrides

`by_size` keys are `S`, `M`, `L` (the issue's size label); any other key is rejected. Under a size, name a role and the keys to change, for example `L: { implementer: { model: claude-opus-5-5 } }`. For an issue with that size label the role resolves to the default merged with that entry. Issues with no size label use the defaults.

## Effort

`claude --help` lists `--effort <level>` (`low`, `medium`, `high`, `xhigh`, `max`), so `effort` on the `orchestrator` role is passed as `--effort <level>` on the launch. Effort on other roles is parsed and recorded in the JSON file but ignored: the Agent tool has no effort parameter. The checked-in file sets no effort, which reproduces the behaviour before per-role models existed (no flag).

## Validation

An unknown role, a missing or empty `model`, an unknown `profile`, an unknown key, an effort that is not one of the levels, or a `by_size` key that is not S/M/L rejects the whole config. The gate then logs one line (`models: …`, once per distinct error) and keeps the **last good config** (`models-last-good.json` in the state dir; if there is none yet it uses `factory-models.yaml` alone). If `factory-models.yaml` itself is unreadable or invalid and there is no last good config, or a run cannot be fully resolved (the alias conflict above), no run starts. A run is never started with a half-resolved model.

## Changing a model safely

1. Put the change in `models.local.yaml` (for example `roles: { implementer: { model: claude-haiku-5-5 } }`).
2. Check with `"$(cat ~/.factory/gate-owner)/factory-gate.sh" --dry-run` (`~/.factory/gate-owner` holds the factory dir): it prints `(--model … )` for the run it would start, and `models:` lines if the file is rejected. Logs: `gate.log` in the folder set by `paths.log_dir` (for example `~/Library/Logs/demo-watcher/gate.log`).
3. Watch the next run: its `run-<id>.models.json` shows what each role got.
4. If it should stay, make the change in `factory-models.yaml` in a PR and delete the override.

## Where to see cost

When a run ends, the gate calls `run-summary.sh` (installed next to the gate), which reads the run log's final stream-json `result` event and appends one line to `runs.jsonl` in the state dir (`~/Library/Application Support/<slug>/`, next to `last-launch`; not in git, nothing is sent anywhere). Fields: `run_id`, `kind`, `issues`, `models` (role to model, from the run's models file; `null` if there is none), `started_at`, `ended_at`, `wall_seconds`, token counts, `cost_usd`, `exit` and `by_model`. Anything not in the log is `null`; a killed, truncated or empty log still gets a line. A run id is written once, and the file keeps the last 500 lines. Session notes (a Linear comment on each issue) carry a **Models and cost** line.
