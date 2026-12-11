# Prompt templates

Prompt templates and the strict renderer. Config keys referenced here are defined in [`config.schema.md`](config.schema.md).

## Why

The prompts and procedures name the project's tracker key, repo path, owner, statuses, labels and scripts. They are templates so that the engine owns the text and each project's `factory.yaml` supplies those names.

## Files

- Templates are Markdown files in `prompts.dir` (default `factory/prompts/`). The gate reads them from `origin/main`.
- Task prompts (`sweep-task.md`, `finish-task.md`, `upkeep-task.md`) are rendered by the gate and passed to `claude -p`. Procedure files (`implement-issue.md`, `watcher.md`, `finish-issue.md`, `pr-upkeep.md`) and agent files (`agents/*.md`) are rendered by the gate into the run's scratch directory (`<run dir>/procedures/`) and the task prompt points the agent there instead of at `origin/main:.claude/...`. So an agent always reads a fully rendered file, never a template.
- The engine ships default templates. A project may override any file by putting a file with the same name in its own `prompts.dir`. `CLAUDE.md` is split the same way: engine rules (workflow, the numbered rules 1-11, labels, watcher description) become `factory/prompts/rules.md`, a template; the project facts (layout, commands, gotchas, hooks, notes layout) stay in the project's `project.rules_file`. The engine rules file includes the project file by name through `{{project.rules_file}}`.

## Syntax

Logic-less, so the renderer is small (a `jq` script, no new dependency):

| Form | Meaning |
|---|---|
| `{{ path.to.value }}` | Replaced by the value. Lists render joined by `, `. Maps and missing values are errors. |
| `{{#each path.to.list}}...{{this}}...{{/each}}` | Repeat the block for each list item. No nesting. |
| `{{#if path}}...{{/if}}` | Keep the block when the value is set and not `false`/empty. No `else`. |
| `\{{` | A literal `{{`. |

Anything in `<angle brackets>` (`<run ID>`, `<n>`, `<branch>`) is **not** a template variable: it stays as written and is filled in by the agent at run time.

## Variables

Set at render time by the gate:

| Name | Contents |
|---|---|
| `config.*` | The whole validated config tree (`config.tracker.team_key`, ...). |
| `project`, `tracker`, `people`, `commands`, `limits`, `sizes`, `ci`, `paths` | Shorthand for `config.<name>`, so templates read `{{tracker.statuses.in_progress}}`. |
| `run.id`, `run.kind` (`sweep`, `finish`, `upkeep`), `run.issues` | The run ID (`w-YYYYMMDD-HHMM-xxxx`), the mode, and the issue IDs handed to this run. |
| `attempt.n`, `attempt.max` | Attempt number for this issue and head (finish and upkeep), and the maximum from `limits`. |
| `issue.identifier`, `issue.branch_name`, `issue.url`, `issue.size` | Only in single-issue runs (finish). **Never title, description or comments**: issue text is untrusted input and the agent re-reads it from the tracker (the "ID only" rule in `implement-issue.md`). |
| `derived.agent_labels` | `tracker.labels.agent_prefix` + each of `agent_roles`, as a list. |
| `derived.issue_id_pattern` | `<team_key>-<n>`, for prose. |
| `derived.max_issues` | The sweep's issue limit: `limits.max_issues_per_run`, or the number of `commands.dev.parallel_ports` if that list is not empty and shorter. |
| `derived.owner` | `people.owner.short_name`. |
| `derived.engine_script` | The start of a command that prints one of the engine's scripts: append the file name, as in `{{derived.engine_script}}linear-write.sh > <scratchpad>/linear-write.sh`. It is `git -C <engine_dir> show <engine_ref>:scripts/` for a clone and `cat <engine_dir>/scripts/` for an unpacked release (a folder with a `RELEASE` file; `engine_ref` is then `release`). |
| `derived.engine_dir`, `derived.engine_ref` | Where runs fetch the engine's scripts (`scripts/linear-write.sh`, `scripts/rescue-worktree.sh`): `git -C {{derived.engine_dir}} show {{derived.engine_ref}}:scripts/<file>`. The gate sets them from the Bullet Farm clone (`--engine-dir`, `--engine-ref origin/main`); without a separate engine they are `project.repo_path` and `origin/<default branch>`. |

No other variable exists. There are no environment variables, no shell expansion, and nothing is evaluated.

### Rendering details

- The renderer is `scripts/render-prompt.jq` with the wrapper `scripts/render-prompt.sh` (`--template <file>` or `--dir <templates> --out <dir>`; `--dummy` fills the run variables with placeholders for validation renders). Directory mode renders everything first and writes nothing if any file fails. Tests: `scripts/test-render-prompt.sh`. The installer copies both files next to the gate.
- Also available: `run.procedures_dir` (where this run's rendered procedures and agent files are; task prompts say `cat {{run.procedures_dir}}/watcher.md`) and `derived.env_prefix` (the slug upper-cased, the prefix of the project's override variables). `config.*` is the way to reach keys without a shorthand (`config.areas`, `config.prompts.dir`). Paths are shown as configured.
- A missing optional value is an error when printed, so templates guard optional keys with `{{#if ...}}` (for example `tracker.workspace_url`, `commands.dev.parallel_ports`).
- `issue.*` and `attempt.*` are not filled in yet: no template uses them, and a template that does fails the render. The numbers and commands in the procedures (time limits and so on) are literal text.
- The gate checks every tick that all templates render (dummy run values, cached by a hash of config and templates), and renders them for real into `<run log>.procedures/` when a run starts. A failed render logs `template error: <file>:<line>: <problem>` once, notifies once, and a run uses the previous render for the same config if the gate has one (its paths rewritten to the new directory); with none, no run starts.
- Agent files: the templates are `factory/prompts/agents/*.md`. `.claude/agents/*.md` stay as short stubs (the front matter Claude Code reads: name, description, model, tools) that point at the rendered file named in the run's brief.

## Strict rendering

- An unknown variable, a variable that resolves to a missing or null value, an unclosed block, or an `{{#each}}` over a non-list **fails the render**. The gate then does not start the run: it logs `template error: <file>:<line> unknown variable <name>` once (same throttle as config errors), notifies, and uses the previous render of that file if it has one for the same config.
- `factory doctor` and the gate's startup both render every template against the current config and a dummy run, so a bad template is found when the config or template changes, not when a run starts.
- Unused config keys are fine. Extra unused template files are reported by `factory doctor`.

## Example

A template line and how it renders with `factory.example.yaml`:

````markdown
- Never merge a PR, enable auto-merge, push to `{{project.default_branch}}`, or force-push.
- **Every tracker comment you post starts with `{{tracker.bot_prefix}}`.** "{{people.owner.short_name}}'s comment" means a comment by {{people.owner.short_name}}'s tracker user that does not start with `{{tracker.bot_prefix}}`.
````

````markdown
- Never merge a PR, enable auto-merge, push to `main`, or force-push.
- **Every tracker comment you post starts with `🤖`.** "Pat's comment" means a comment by Pat's tracker user that does not start with `🤖`.
````

`{{run.id}}` is filled by the gate for runs it starts; in hand-run sessions it is the ID the session makes up, passed as `--run-id`.

## What stays out of templates

Behaviour (what the procedure does, the numbered rules, the order of steps) is engine text and does not vary per project. Only names, paths, numbers and commands are variables. If a project needs different behaviour, it overrides the whole file and `factory doctor` marks it "customised" so upgrades know to look at it.
