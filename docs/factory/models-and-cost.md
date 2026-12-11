# Models and cost

Which model does the work, what it costs, and where this is going. The exact settings and rules are in [`models.md`](models.md); this page is the overview.

## Choosing models

Each role in a run uses one model, set in `factory-models.yaml`:

| Role | What it does |
|---|---|
| `orchestrator` | The headless `claude -p` run itself: the sweep, finish and upkeep runs |
| `implementer` | Builds the issue |
| `reviewer` | Checks the work against the spec |
| `ui_reviewer` | Optional. Judges screenshots of a UI change (`ui_review.enabled`) |
| `verifier` | Checks anything users can see |
| `planner` | Breaks requests into small issues |

By default every role uses `claude-sonnet-5-5`. To change one, put a local override in `models.local.yaml` (not in git; the gate reads it on every check, so the next run picks it up):

```yaml
roles:
  implementer: { model: claude-opus-5-5 }
```

Three ways to tune:

- **Per role.** Use a stronger model where mistakes are costly (the reviewer), and a cheaper one where they are not.
- **Per size.** The `by_size` key swaps a role's model by the issue's size label (S, M or L). For example, S issues can go to a small model and L issues to the strongest one.
- **Effort.** `effort: low` to `max` on the orchestrator is passed to `claude --effort`.

Two limits to know about:

- A run's subagents can use one model per family (opus, sonnet, haiku). If two issues in one run need different models of the same family, the gate does not start the run and logs why; the next check tries again.
- A bad config never starts a half-configured run. The gate keeps the last good config and logs one line.

To try a change safely, put it in `models.local.yaml`, run `"$(cat ~/.factory/gate-owner)/factory-gate.sh" --dry-run` (`~/.factory/gate-owner` holds the factory dir) to see the `--model` it would use, watch the next run, and move the change into `factory-models.yaml` through a PR only if you keep it.

## How cost is tracked

Every finished run adds one line to `runs.jsonl` in the project's state directory. The gate does this by reading the run's final result event (`run-summary.sh`), so it needs no setup and costs nothing. The file stays on your Mac, nothing is sent anywhere, and it keeps the last 500 runs. A killed or truncated run still gets a line, with the missing fields set to `null`.

Each line records:

| Field | What it tells you |
|---|---|
| `run_id`, `kind` | Which run, and whether it was a sweep (builds issues), PR upkeep or finish |
| `issues` | The issues the run worked on |
| `models` | The model each role used, as the gate resolved it for that run |
| `started_at`, `ended_at`, `wall_seconds` | How long it took |
| `input_tokens`, `output_tokens` | Fresh tokens in and out |
| `cache_read_tokens`, `cache_creation_tokens` | How much of the prompt came from the cache, and how much was written to it |
| `cost_usd` | Claude Code's estimate of the run's cost |
| `by_model` | The same token counts and cost, split by model, so a run that used two models shows what each one cost |
| `exit` | How the run ended |

`runs.jsonl` holds every run, and each **Session note** comment on an issue carries a **Models and cost** line. Because the models used are stored with every run, you can change a model setting and compare runs before and after the change.

`cost_usd` is an estimate from token counts, not an invoice. On a subscription plan you may not be billed per run at all, so use it to compare runs with each other, not to predict a bill.

## Using it to tune models

1. **Find where the money goes.** Group by run kind, then by model. Sweeps build issues, so they are usually the bulk; `by_model` shows which model carries the cost.
   ```bash
   jq -s 'group_by(.kind) | map({kind: .[0].kind, runs: length, avg_cost: ((map(.cost_usd // 0) | add) / length), avg_seconds: ((map(.wall_seconds // 0) | add) / length)})' \
     "<state dir>/runs.jsonl"
   ```
2. **Look at cache use.** A healthy run reads most of its tokens from the cache. If `cache_read_tokens` is a small share of the total, something is changing the start of the prompt or breaking caching, and fixing that usually saves more than switching models.
   ```bash
   jq -s 'map(.cache_read_tokens // 0) | add' "<state dir>/runs.jsonl"
   ```
3. **Change one thing at a time.** Put one change in `models.local.yaml`, for example a cheaper model for the reviewer, or a stronger one for L issues through `by_size`. Let several runs finish, then compare average cost and time for runs whose `models` field shows the new setting against the earlier ones.
4. **Compare quality too.** Cost is only half of it. A cheaper model that needs another review round or a failed CI run can cost more overall. Look at the review findings and the CI result on the PRs from the same runs, not only the cost.
5. **Keep it or drop it.** If the change holds up, move it into `factory-models.yaml` through a PR and delete the override. Otherwise delete the override.

Runs are mixed, so compare like with like: the same run kind and similar issue sizes.

## Other models

Every role talks to Anthropic directly. The `profiles` key in `factory-models.yaml` is reserved so that a role can later point at another endpoint (for example a local gateway); nothing in the engine uses it yet. Anthropic does not support routing Claude Code to non-Claude models through a gateway, and a gateway must forward `cache_control` untouched or prompt caching stops and the bill rises.

## UI review cost

The optional UI reviewer is off unless a project sets `ui_review.enabled`. It reads screenshots only, so its cost is mostly image input. Tune it in `factory.yaml`:

| Knob | Effect |
|---|---|
| `ui_review.max_screenshots` | Fewer images, fewer input tokens. The main knob. |
| `ui_review.max_image_width` | Smaller images, fewer tokens per image. |
| `ui_review.max_findings` | Caps the output. |
| `ui_review.blocking: false` | Advisory only: no extra fix round, so no extra implementer run. |
| the `ui_reviewer` role | A cheaper or stronger model; `by_size` can reserve the stronger one for `L` issues. |

It runs once per PR and not on issues that have no screenshots.
