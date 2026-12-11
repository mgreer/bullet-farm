# Multi-project gate: registry and rollout

`scripts/factory-gate.sh` is the driver launchd runs. It runs `watcher-gate.sh` (the per-project worker) once per project listed in a registry, `projects.yaml`, in the factory dir (the directory the installers copy the gate to; `FACTORY_REGISTRY` overrides the path). Without a valid registry it starts nothing and logs why once. Design: "Multi-project model" in `config.schema.md`.

## Registry

```yaml
global:                                # optional
  log_dir: ~/Library/Logs/somewhere    # where the shared gate logs; default ~/Library/Logs/bullet-farm-watcher
projects:
  - slug: demo                         # [a-z0-9-]+, unique; its upper-cased form is the env prefix
    repo: ~/code/demo                   # the project's checkout (required)
    config: /path/to/factory.yaml      # optional; default: the worker reads factory.yaml from the repo
    state_dir: ~/path/to/state         # optional; default <factory dir>/projects/<slug>
```

- Each tick the driver visits every project, starting at the one named in `next-project`. A worker that starts a run leaves a `launched` marker; the cursor then moves to the project after it.
- The run lock, the usage-limit back-off, `watcher-status.json` and the cursor are shared, in the factory dir (`FACTORY_GLOBAL_DIR`). At most one run starts on the Mac. The lock's `meta` names the project that holds it.
- Everything else is per project, in its `state_dir`.
- **Where the shared gate logs.** `gate.log` and every run log go to `global.log_dir`, by default `~/Library/Logs/bullet-farm-watcher`: they belong to the Mac, not to the project the gate was first installed for. The environment's `FACTORY_LOG_DIR` (which the installer derives from one project's `paths.log_dir`) is not used; set `global.log_dir` to override. Each project's board sync keeps logging to that project's own `paths.log_dir`.
- Under the driver, projects share one `gate.log` and every line starts with `[<slug>]`. Run logs are named `run-<date>-<time>-<slug>.log`, so they still sort by time.
- A project that finds the lock held by another project queues its Ready issues with a comment that names the holder (`busy with <slug> <issues>`).
- A usage limit hit by any project's run starts one shared back-off: no project starts a run, and each project queues its own waiting issues. Two failed runs in a row (any project) start one shared pause of the same length; no project starts a run and the queue comments say that runs failed.
- The lock's `meta` records the state dir of the project that started the run, so a stuck run killed by another project's gate is still summarized in its own project's `runs.jsonl`.
- A broken registry (bad YAML, no projects, a bad or duplicate slug, no `yq`/`jq`) is logged once in `gate.log` as `registry: ...` and the gate starts nothing. A missing registry is logged the same way (`registry: no registry at ...`). Fix the file and the next tick logs `registry: ok again`.
- A project whose `repo` does not exist is skipped and logged.

## Migrating existing state

When a project has no `state_dir`, its state goes to `<factory dir>/projects/<slug>/`. The first tick moves the per-project files there, once: `last-launch`, `finish-state`, `finish-pending`, `upkeep-state`, `linear-changed`, `board-all.json`, `board-history.json`, `board-issues.json`, `config.json`, `config.lastgood.json`, `config-slug-logged`, `config-problems-seen`, `render/`, `render-error-seen`, `models-last-good.json`, `models-error-seen`, `models.local.yaml`, `runs.jsonl`, `out/`, `write-errors`, `park-stuck`, `park-failures`, `scripts-outdated-seen`. Rules:

- Only for the project whose repo the gate was installed for (the `factory-repo` file), and only when `state_dir` is not set.
- Never while a run holds the lock (a run writes into its state dir when it ends); the next tick tries again.
- Never over an existing file; skipped files are logged.
- Marked by `projects/<slug>/.migrated`, so it never runs twice.

The global files (lock, back-off, status, cursor, `factory-repo`, `factory-engine`, the installed scripts, `projects.yaml`) stay where they are. To adopt the registry without moving anything, set `state_dir` to the current state dir.

## The neutral factory dir

The one default factory dir is `~/Library/Application Support/bullet-farm`. It belongs to no project: it holds the installed scripts, `projects.yaml`, the run lock, the back-off, the status file and the cursor, and every project's state is in `projects/<slug>/` below it. The gate job is `com.bulletfarm.watcher-gate`, and its settings (`FACTORY_STATE_DIR` is the factory dir; there is no `FACTORY_REPO` and no `FACTORY_ENV_PREFIX`) do not depend on one project, so any project can be added or removed without touching it. `factory-repo` there names the engine clone.

A Mac with no gate gets this layout from `factory init` (or `scripts/install-watcher-gate.sh`).

## Rollout on a machine that already runs the gate

Do it in stages, and check each.

Once every project is registered, `"$BF_HOME/factory/bin/factory" upgrade` (after `git -C "$BF_HOME" pull --ff-only`) reinstalls the shared jobs once and the per-project jobs for each project, then runs the doctor for each; see [setup](setup.md#upgrading-after-a-pull).

**Stage B: add the registry with one project.** (The gate installer always writes one; this is for a registry you write by hand.)

1. Write `<factory dir>/projects.yaml` with one entry for the project, `state_dir` set to the current state dir (nothing moves).
2. Check: `factory-gate.sh --dry-run` prints `== <slug> ==` and then what it printed before; `gate.log` has no `registry:` lines; `watcher-status.json` stays fresh.
3. Roll back: delete `projects.yaml`. Nothing was moved, so nothing to undo.

## Stage C: add another project

Do this only after Stage B has been running cleanly for a while.

1. **The project's `factory.yaml`.** It needs its own `project.slug`, `tracker.team_key`, `project.branch_prefix` and, because launchd labels must differ between projects, its own `paths.launchd_prefix`. Give it its own `paths.log_dir` too. `paths.state_dir` is ignored once the project is in the registry (the registry decides). If the file is not on the repo's `origin/main` (for example it is git-ignored), the registry entry names it with `config:`.
2. **Add the project to `projects.yaml`** (see the format above). Leave `state_dir` out: its state goes to `<factory dir>/projects/<slug>/`. Check: `<factory dir>/factory-gate.sh --dry-run` prints `== <slug> ==` for each project. A project that is listed but whose repo path is wrong is skipped and logged as `registry: <slug>: repo ... not found; skipped`.
3. **Install its board sync**:

   ```bash
   "$BF_HOME/scripts/install-board-sync.sh" --project <project path> --factory-dir <factory dir>
   ```

   `--factory-dir` makes the installer read the project's entry in `projects.yaml`. The job runs the one shared `sync-board.sh` in the factory dir; its state dir is the registry's; it reads the gate's status from the factory dir. It refuses a project that is not in the registry, refuses to take over another project's launchd job (same label), and never touches the gate's `factory-repo` and `factory-engine` files. The job caches the project's issues in its state dir for the dashboard.
4. **Roll back one project:** remove its entry from `projects.yaml` (the gate stops visiting it) and run the same installer with `--uninstall --project <project path> --factory-dir <factory dir>`. The shared script stays; its other jobs need it.

**One gate per Mac.** `"$BF_HOME/scripts/install-watcher-gate.sh"` only ever installs the shared gate. It finds gate jobs from the launchd plists that run `factory-gate.sh` or `watcher-gate.sh`:

- No gate yet: it installs one in registry mode and creates `projects.yaml` with this project and its current state dir.
- A shared gate that lists this project: a plain run, or `--project`, updates that gate in place and says which one. The gate keeps its own label, folder, log folder, `factory-repo` and `factory-engine`, whichever project the installer ran from.
- A shared gate that does not list this project: nothing changes, and the error says how to add the project (`"$BF_HOME/factory/bin/factory" init --project <path> --factory-dir <factory dir>`; the message prints it with full paths).
- Any other gate job is removed with its installed scripts. State and logs stay. If it has a live run, nothing changes and the error names the run to wait for.

The installer records the owning factory folder in `~/.factory/gate-owner`. A gate that runs from any other folder starts no run, writes nothing to the tracker or project state, and logs why once (`--dry-run` still works). `factory init` for a new project joins the existing shared gate even without `--factory-dir`. `factory doctor` check 9 fails when more than one gate job exists and names them. Merging a change does not update the installed scripts: `factory doctor` check 11 fails when an installed gate or board sync script differs from the engine's last fetched `origin/main` and prints the installer command that updates it.

`install-watcher-gate.sh --uninstall` refuses while the gate serves other projects. To stop one project, delete its entry from `projects.yaml`; to remove the gate for every project add `--remove-shared-gate`.

What the second project shares with the first: one run lock, one usage-limit back-off, one `gate.log` (each line starts with `[<slug>]`), one log directory (run logs end in `-<slug>.log`). What it does not share: its state, its tracker queries, its repo and its board.
