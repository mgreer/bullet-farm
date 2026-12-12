<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="images/icon-dark.svg">
    <img src="images/icon.svg" alt="Bullet Farm: a silo beside three bullets" width="120" height="120">
  </picture>
</p>

# Bullet Farm

**Bullet Farm is a software factory on a Mac which uses Linear as the control plane.**

## What this is

Bullet Farm is a small factory that turns tracker issues into pull requests. It watches a Linear board, hands each issue that is ready to the Claude agents, and opens a PR for you to review. You write the issues and merge the PRs; the agents do the building in between.

It is the engine only. It holds the watcher, the agent prompts, the safety hooks and the board sync. It knows nothing about your project. Your project keeps its own `factory.yaml`, `CLAUDE.md` and issues.

## Who this is for

I built this for myself as a solo developer on a Mac. I found that just clawing an app together with Claude left it messy, with unintentional decisions and unreversable merges. So even though this is solo development, by adding rigor I can add control, and by using Linear I can build from my phone if I like.

Bullet Farm is simple and very opinionated: **Linear** for the work, **GitHub** for the code and **Claude Code** for the agents. It suits someone who wants routine, well-specified work done in the background. By default you stay in charge: you approve each spec and merge each PR. Agents never merge, never push to `main` and never force-push, whatever the settings.

You need macOS, a Linear workspace, a GitHub repo and Claude Code. Linux is not supported. The factory never talks to your host or deploy platform: it stops at a pull request, and deploying stays between your repo and wherever you host it.

**Working in a team?** Use [Machinist](https://github.com/owainlewis/machinist). It is built for shared work, with runners on several machines, a web app with team invites, and a choice of coding agents.

## How it compares

| Solution                                                          | What it is for                                                                                                                                                                                                                                                                                                                               | When to use it instead                                                                                                                                          |
| ----------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [Claude Ship](https://code.claude.com/docs/en/claude-ship.md)     | Takes a pull request that exists and reviews it, fixes review comments and failing checks, and applies an approval policy you write. Its three agents are for Team and Enterprise plans; [`/ship`](https://code.claude.com/docs/en/ship-command) does the review and fixes in your own Claude Code session. It does not start from an issue. | You already have the pull request and want it reviewed and made ready. It works alongside Bullet Farm: Bullet Farm opens the PR, and Claude Ship can review it. |
| [Linear coding sessions](https://linear.app/docs/coding-sessions) | You delegate an issue and an agent drafts a PR in a coding session that Linear runs. It needs a Business or Enterprise Linear plan and draws on your AI credits.                                                                                                                                                                             | You are on one of those plans and want nothing running on your own machine.                                                                                     |
| [Cyrus](https://github.com/cyrusagents/cyrus)                     | Open-source agent that picks up Linear issues assigned to it, works on each in its own git worktree and streams its progress back to Linear.                                                                                                                                                                                                 | You want the agent to act when an issue is assigned to it, or to use Codex, Cursor, Gemini or Opencode as well as Claude Code.                                  |
| [Machinist](https://github.com/owainlewis/machinist)              | For teams: shared runners on several machines, a web app, several coding agents.                                                                                                                                                                                                                                                             | You work in a team.                                                                                                                                             |
| [Gas Town](https://github.com/gastownhall/gastown)                | Many coordinated agents. The [inspiration](#inspiration-gas-town) for Bullet Farm.                                                                                                                                                                                                                                                           | You want a crowd of agents working together.                                                                                                                    |

What Bullet Farm does differently:

- **You approve specs, not sessions.** Moving an issue to **Ready to implement** is the approval. A planner agent helps you write the spec.
- **Code decides, not a model.** A shell script that uses no tokens decides what starts and, if you turn it on, what merges, by fixed rules.
- **Safe to leave running.** It backs off at usage limits, stops runs that have gone quiet or run too long, allows for the Mac sleeping, and parks problems in **Needs action** with a reason.
- **You see what each run cost.** Each run records its models, time, tokens and cost on your Mac, and the dashboard shows them.
- **Your Mac, your Claude plan, your rules.**

## How it works

1. **You write a spec** in Linear and move the issue to **Ready to implement**. By default nothing starts until you do (see [Optional automation](#optional-automation)).
2. **A watcher checks every 2 minutes.** It is a plain shell script that costs nothing to run. It starts Claude only when Linear shows work, and never runs two at once.
3. **An agent builds the issue** in its own git worktree, so your checkout is never touched. A reviewer agent checks the result against the spec, and a verifier checks anything users can see.
4. **A PR opens** and the issue moves to **In Review**. When CI is green it moves to **Ready**, which means it is waiting for you.
5. **You review and merge**, unless you turned on automatic merging for small changes. Anything stuck, killed or unclear is parked in **Needs action** with a comment saying what you need to do.

The watcher also keeps open PRs up to date with `main`, stops runs that have gone quiet or run too long, and backs off when Claude hits a usage limit. One gate can serve several projects.

## Quick start

> **Before you start:** unattended agents run on your Mac, as your user, and decide for themselves which commands to run. Read [what they may do](#what-it-costs-and-what-it-may-do) first.

You need `git`, `jq`, `yq` (mikefarah v4), `uv` (`brew install uv`), `gh` (logged in) and `claude` (signed in, with the Linear connector added). The Linear app and its one Keychain item are in the [setup guide](docs/factory/setup.md#linear-setup-and-keys); do that first. Then:

1. Install Bullet Farm with Homebrew. It installs a release, puts `factory` on your PATH, and installs `gh`, `git`, `jq`, `uv` and `yq` (not Claude Code):
   ```bash
   brew install mgreer/bullet-farm/bullet-farm
   ```
2. Run setup:
   ```bash
   factory setup
   ```
   It installs the dashboard and opens a setup page that checks the prerequisites, fills the config from your repo, runs `factory init` and then the doctor (details in the [setup guide](docs/factory/setup.md#quick-start-in-the-browser-factory-setup)).

**Working on Bullet Farm itself?** Clone the repo instead: see [CONTRIBUTING.md](CONTRIBUTING.md#set-up). The commands in these docs are written `"$BF_HOME/factory/bin/factory" ...`, which works for a clone and for Homebrew (where `BF_HOME` is `$(brew --prefix)/opt/bullet-farm/libexec`, see [the setup guide](docs/factory/setup.md#where-bullet-farm-is-bf_home)). With Homebrew you can type just `factory`.

**Prefer the terminal?** From your project's repo (it needs an `origin` on GitHub), run `factory init`: it asks for each value, writes the config and sets everything up. Then check it with `factory doctor`. The flags and the details are in the [setup guide](docs/factory/setup.md#quick-start).

## Your first issue

1. In Linear, create a small issue in your team with a **Spec**, **Acceptance criteria** and a `size` label (`S`). The template is [`docs/issue-template.md`](docs/issue-template.md).
2. Move it to **Ready to implement**. That is your approval (unless you turned on `automation.pickup`).
3. Within about 2 minutes the watcher claims it (a comment from the app, status **In Progress**). Watch it on the dashboard at `http://127.0.0.1:27272/`.
4. A pull request opens and the issue moves to **In Review**, then **Ready** when CI is green.
5. Review the PR on GitHub and merge it yourself (unless you turned on `automation.merge`). If the issue lands in **Needs action**, its comment says what you need to do.

## What it costs and what it may do

- **Cost.** The watcher is a shell script and costs nothing to run. Claude starts only when Linear shows work, and each run uses your Claude Code login, so you pay what your Claude plan charges for that usage. Each run records its models, time, tokens and cost on your Mac, and the dashboard shows them. When Claude reports a usage limit, the gate backs off until it resets.
- **What it may do.** Unattended runs use `claude --permission-mode auto` on your Mac, as your user, in a git worktree separate from your checkout. Claude decides which commands to allow without asking you. Hooks block pushes to `main`, force-pushes and merges, and agents never move an issue into Ready to implement, but the hooks are a guard, not a sandbox. Use it on a repo you are comfortable letting an agent change, and review every PR. Details: the [setup guide](docs/factory/setup.md#cost-and-what-the-agents-may-do).

## Optional automation

Two switches in `factory.yaml` let the **gate** (the watcher shell script, not an agent and not a Claude run) do the owner's two steps for small, well-specified work. Both are **off by default**, so out of the box you approve every spec and merge every PR.

- **`automation.pickup`** moves a Spec issue to **Ready to implement** for you, within limits you set (sizes, a quiet period, a daily maximum).
- **`automation.merge`** merges the pull request of a **Ready** issue, within limits you set (sizes, a wait in Ready, a maximum number of changed lines, protected paths, the merge method).

You can also decide one issue at a time with labels that only you add: `auto-pickup` and `auto-merge` turn a step on for that issue even when its switch is off, and `no-auto-pickup` and `no-auto-merge` turn it off even when the switch is on (a `no-` label always wins). An `auto-` label lifts the limits (size, daily maximum, changed lines) but never a safety condition: for example the spec sections must be filled in, CI must be green on the pull request's head commit, no `needs-human` label, changes to `factory.yaml`, `.github/` or `.claude/` are never merged by the gate, and a pull request that skips or weakens tests is left for you. Agents themselves still never merge or approve their own work. The gate says in its log, and in a comment on the issue, why it did not act. Every option and condition is in the [automation section of the config reference](docs/factory/config.schema.md#automation).

## Models and cost

Every role (implementer, reviewer, verifier and so on) can use a different model, set per role or per issue size. Each run records its models, time, tokens and cost on your Mac, so you can change the model settings and see what it did to cost. Next up: a gateway so a role can use a non-Claude model, and later your own router. See [models and cost](docs/factory/models-and-cost.md).

## Inspiration: Gas Town

Bullet Farm was inspired by [Gas Town](https://github.com/gastownhall/gastown), Steve Yegge's multi-agent workspace manager for Claude Code and other coding agents. Gas Town showed that the hard part of running agents is not starting them. It is keeping work from living in an agent's memory, so that a crash, a restart or a handoff loses nothing. Its answer: coordinate many agents around work that is stored outside them (git-backed hooks and a Beads ledger), with a coordinating agent (the Mayor) and workers with a lasting identity but short sessions (polecats).

Bullet Farm keeps that idea of storing work outside the agent, and makes its own choices about everything else: your Linear board holds the state, you start work by moving an issue to Ready to implement, and a plain shell script notices. Gas Town is its own project and is not affiliated with this one.

**More:** [setup guide](docs/factory/setup.md) · [config reference](docs/factory/config.schema.md) · [models and cost](docs/factory/models-and-cost.md) · [adding a second project](docs/factory/multi-project-rollout.md) · [CI](docs/factory/ci.md) · [CONTRIBUTING.md](CONTRIBUTING.md) to help out, [`CLAUDE.md`](CLAUDE.md) for the agents' rules.

Licensed under the MIT License (see `LICENSE`).
