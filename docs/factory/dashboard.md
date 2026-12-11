# Factory dashboard

A local web view of the whole factory: every project on this Mac in one page, a way to look at one project at a time, and a Config tab that shows how the factory is set up and changes a fixed list of its settings ([Editing the config](#editing-the-config)). It needs `uv` and `yq`. `uv` installs Python 3.12 or newer and the `websockets` library the first time the dashboard starts (the script declares them as inline metadata), so there is no `pip install` and the first start needs the network.

```bash
# BF_HOME is the folder where you cloned Bullet Farm (see docs/factory/setup.md)
brew install uv                                                  # once; other ways: https://docs.astral.sh/uv/getting-started/installation/
"$BF_HOME/scripts/factory-dashboard.sh" --factory-dir <factory dir>        # http://127.0.0.1:27272/  (every project in projects.yaml)
"$BF_HOME/scripts/factory-dashboard.sh" --config /path/to/factory.yaml     # no registry: the one project of that file
"$BF_HOME/scripts/factory-dashboard-stop.sh"                               # stops it
```

`factory-dashboard.sh` runs `uv run --script scripts/factory-dashboard.py` and, when `uv` is not installed, says so and how to install it (exit status 127). Starting the `.py` directly also needs `uv` (its first line is `#!/usr/bin/env -S uv run --script`); run with plain `python3` it stops and says to use `uv`. Unlike the hooks, which run `uv --offline`, the dashboard may download: `--offline` would fail on a Mac that has not yet fetched `websockets`.

Flags: `--port` (default 27272), `--factory-dir` (also spelled `--global-dir`: the folder with `projects.yaml`, the run lock and `watcher-status.json`), and, for the one-project mode, `--config`, `--state-dir` and `--log-dir`. Without `--config` it reads `$FACTORY_CONFIG`, then `./factory.yaml`.

It listens on `127.0.0.1` and `::1` only (never a network interface, so other machines cannot reach it and no firewall prompt is expected) and refuses any request whose `Host` header is not `127.0.0.1`, `localhost`, `::1` or `bulletfarm.localhost`. The one exception, off by default, is the Tailscale address described under [From a phone](#from-a-phone-tailscale). The dashboard never calls the tracker and never reads the Keychain, and only serves files inside the log directories of the projects it shows. It writes in one place only: the config edits described under [Editing the config](#editing-the-config) (a local `factory.yaml`, `models.local.yaml`, and a backup and a change log in the state folder). The setup page (the [Setup tab](#setup-tab), at the Mac only) also runs `factory init` for a project folder after a password prompt, and reads whether the two Linear Keychain items exist (never their values). The other exception is the **Run doctor** button, which starts `scripts/factory-doctor.sh` (see [Run doctor](#run-doctor)); that script reads the Keychain and calls Linear and GitHub.

## The page and Node

The page is a React app (TypeScript, Vite, Mantine and `@mantine/charts`) in `scripts/dashboard/web`, with its lock file. The built files are not in the repo: `scripts/install-dashboard.sh` builds them from `origin/main` (from the checkout with `--from-working-tree`) in a temporary folder with `npm ci --ignore-scripts`, then installs the result in `<factory dir>/dashboard/dist` and records the source it came from in `<factory dir>/dashboard/build-source`. The icons (tab icon, Apple touch icon, web manifest) come from `images/favicons`, the one source: the build copies them into `assets/` and adds their `<link>` tags, and the installer exports `images/` along with the page. The running dashboard is Python only and does not need Node. The page loads nothing from outside the dashboard's own server (no CDN, no web fonts), follows the system light or dark setting, and works at phone width: no tab scrolls the page sideways, controls are at least 44 px tall, a wide table scrolls inside its own card, long lists show a first page with a "Show more" button, and a chart value is read by tapping.

- **Node 24 is needed to install, not to run.** If Node is missing or is not 24, or the build fails, the installer says why and what to do, changes nothing and exits 3: the installed dashboard keeps working. The gate installer treats that exit as a warning and still succeeds.
- **Updates:** Dependabot (`.github/dependabot.yml`) proposes npm and GitHub Actions updates weekly, minor and patch grouped. A merged change to `scripts/dashboard/web` reaches the running dashboard only after a reinstall: `"$BF_HOME/scripts/install-dashboard.sh"`. `factory doctor` check 12 fails when the installed page was built from older source than `origin/main` and prints that command.
- **From a checkout:** `scripts/factory-dashboard.sh` serves `scripts/dashboard/dist`. With no build there, it says so at start-up and the page shows how to build: `cd scripts/dashboard/web && npm ci --ignore-scripts && npm run build`. While developing, `npm run dev` (port 5181 here by default) serves the page with live reload and proxies `/api` and `/ws` to a dashboard on port 27272.
- **What is served:** `/` (the built `index.html`, with the Run doctor token put in place of `__DOCTOR_TOKEN__`) and plain files directly inside the build's `assets` folder, by name and with a known type. Anything else, a path with `..`, a symlink that leaves the folder, a folder, is refused with 404.
- **Content security policy:** `script-src 'self'` (no inline script). Styles keep `'unsafe-inline'` because Mantine sets some styles on elements.
- **Tests:** `npm test` in `scripts/dashboard/web` (formatting, live updates, the project selector, log following, Run doctor). The Python server is tested by `scripts/test-factory-dashboard.sh` against a small fixture build (`scripts/fixtures/dashboard-dist`).

## Live updates

One server on one port serves the page, the HTTP API and a WebSocket at `/ws` (on `127.0.0.1` and `::1` alike). The page does not poll. It loads the full state over HTTP (`/api/status`) when it opens, when the project changes and after every (re)connect, and from then on the server pushes:

- The server looks at the files it already reads twice a second (their size, modification time and inode, and whether the live run's process is alive). It sends nothing while nothing changes, and at most one message of each kind per second while a run log streams.
- A change to the gate's status or tick file, the lock directory (`watcher.lock/`) or the live run's log sends `{"type":"live", ...}`: the live state and the plan usage. Anything else the status reads (the registry and configs, `runs.jsonl`, the board cache and its history, `park-stuck`, `next-project`, `gate.log`, the names of the files in the log dirs) sends `{"type":"status", "data": ...}`, the same document as `/api/status`. A change reaches the page within about a second.
- A page looks at one project (the address's `?project=`, or all). The server builds each message once per project that some open page looks at and tags it with `project`; the page sends `{"type":"select","project":...}` when the selector changes. A project that is no longer in the registry gets `{"type":"reload"}` and the page fetches again.
- Durations such as "running 12m" or "last output 3m ago" count in the page from the time the data arrived, so they need no messages.
- With "follow" on, the Logs tab sends `{"type":"follow","name":...,"tail":...,"grep":...,"pretty":...}` and gets the tail once (`{"type":"log","reset":true,...}`), then only the lines added (`"reset":false`). A line still being written waits for its newline. If the file is replaced, rotated or truncated, the tail is sent again with `reset: true`. Leaving the tab, or turning follow off, stops it. These are the only messages the page sends besides `doctor_run` and the config messages (`select`, `follow`, `unfollow`); none of those three changes anything.
- When the connection drops (the server stopped, say) the page shows "Disconnected" next to the gate state and reconnects by itself, waiting 0.5 s, 1 s, 2 s and so on up to 30 s between attempts. When it is back it fetches the full state again, so no reload is needed.
- Each tab is one connection and one writer thread on the server. Closing a tab ends both. A tab that stops reading is dropped after 5 seconds, and the others are not held up.

The WebSocket accepts an upgrade only when `Host` and `Origin` are both a loopback name (`127.0.0.1`, `localhost`, `[::1]`, `bulletfarm.localhost`) on the server's own port; browsers do not apply the same-origin rule to WebSockets, so a page on another site could otherwise read the factory's state. A missing or foreign `Origin`, or a foreign `Host`, gets `403`. The plain HTTP `Host` guard stays.

## Stopping it

`"$BF_HOME/scripts/factory-dashboard-stop.sh" [--port N]` stops the dashboard. When the launchd job `com.bulletfarm.dashboard` is loaded it unloads the job (killing the process would only make launchd start it again); the plist stays, so the dashboard comes back at the next login, or now with `"$BF_HOME/scripts/install-dashboard.sh"`. Otherwise it stops the process listening on the port (default 27272), and only when that process is the dashboard: another program on the port is named and left alone. With nothing running it says so and exits 0. `"$BF_HOME/scripts/install-dashboard.sh" --uninstall` removes the job for good.

## Starts automatically

`"$BF_HOME/scripts/install-dashboard.sh"` installs one launchd job per Mac, `com.bulletfarm.dashboard`, that starts the dashboard at login and restarts it if it stops. `"$BF_HOME/scripts/install-watcher-gate.sh"` (and so `factory init`) runs it too, unless `dashboard.enabled` is `false`. Installing again, from any project, updates that one job.

- **Address:** `http://bulletfarm.localhost:27272/`, and `http://127.0.0.1:27272/` always. `.localhost` names are reserved for the machine itself and resolve to `127.0.0.1` and `::1` on macOS with no `/etc/hosts` change. Older Safari versions may not resolve `.localhost` subdomains; use the `127.0.0.1` address there. `bulletfarm.local` is not used: `.local` belongs to Bonjour, lookups through `/etc/hosts` stall for about 5 seconds, and editing that file needs an admin password.
- **Port 27272:** above 1024 (no admin rights), below macOS's temporary range (49152 and up), not 5000 or 7000 (AirPlay Receiver), not a common development port, unassigned in the IANA registry and not in `/etc/services`. Change it with `dashboard.port`.
- **Settings are Mac-wide:** `dashboard.port` and `dashboard.enabled` come from the registry's `global:` block when there is a registry, else from `factory.yaml` (`docs/factory/config.schema.md`). Re-run the installer after changing the port.
- **A taken port:** with no job loaded, the installer refuses at once, says so and how to find the program holding it. When the job was loaded, it waits up to 10 seconds after unloading it for the old process to let go of the port, and refuses only if the port is still taken. It then loads the old job again, retrying like a normal install; if every retry fails, it says the dashboard is stopped and how to start it.
- **Bad or missing config:** the dashboard prints why and exits; launchd restarts it no more than once a minute (`ThrottleInterval`). The log is `dashboard.log` in the shared log folder (`global.log_dir`, else `paths.log_dir`).
- **Uninstall:** `"$BF_HOME/scripts/install-dashboard.sh" --uninstall` removes the job and its copies; logs and state stay. Removing the last gate (`"$BF_HOME/scripts/install-watcher-gate.sh" --uninstall`) removes it too.
- **Doctor:** `factory doctor` ([how to run it](setup.md#quick-start)) check 12 fails when the job is not loaded or the page does not answer.
- **Who can see it:** another user of the same Mac can reach a loopback port and read the logs the page serves. There is no token (accepted).
- The job shows in macOS's "Background items added" notice as `com.bulletfarm.dashboard`.

## Projects

- **With a registry** (`projects.yaml` in the factory dir) the page shows every project in it. Each has its own config (the entry's `config:`, else `factory.yaml` in its repository folder), state dir (the entry's `state_dir:`, else `<factory dir>/projects/<slug>`), log dir (`paths.log_dir`) and tracker. The shared gate's log dir (`global.log_dir`, default `~/Library/Logs/bullet-farm-watcher`) is read too.
- **Without a registry** it shows the one project of `factory.yaml`, as before.
- The registry and every config are read again on each request (a parsed file is cached until its modification time or size changes), so a change shows without restarting the server. A project whose config is missing or invalid is shown with its problem (in Now and in Config); the others still work. A broken registry is shown as a problem under every choice.

### Filtering by project

The selector in the header (shown when there is more than one project) is the only project selector on the page. It offers "All projects" (the default) or one project, and applies to Now (including the doctor's result: only the selected project's last run is shown), Errors, Graphs, Flow, Logs and Config. The header is fixed at the top while the page scrolls; on a phone it is two rows of about 44 px (logo, title, gate state and selector, then the tabs, which scroll sideways inside their row). The Linear board and GitHub links and the "updated" time are at the top of the page content and scroll away. Setup does not depend on the selector. The choice is in the address, `?project=<slug>`, so it can be bookmarked and survives a reload; the API takes the same `project` parameter (an unknown slug is a 404, and the page then goes back to All).

- **All projects:** rows name their project; graphs total across projects, and a selector above them splits cost, output tokens and done issues by project; the queue is in the order the gate visits the projects (from the cursor in `next-project`), and a line says which project runs next.
- **One project:** none of another project's issues, runs, events or run logs. The shared `gate.log` is shown cut to that project's lines and the Mac's.
- **Mac-wide, shown under every choice:** the run lock (another project's run is only mentioned, without its issues or log), usage-limit back-off, sleep gaps and lines of the gate itself such as registry errors.
- **Flow** covers one project's statuses and history; with "All projects" it asks you to choose one.
- Issue, PR and board links use each project's own tracker workspace, team and repository.
- Log names: the shared log dir is `shared/<file>`; a project's own log dir is `project/<slug>/<file>` (with no registry, plain names). The path guard (a name is matched against `[A-Za-z0-9._-]` segments, no dot segments, symlinks neither listed nor followed, the real path must stay inside the log dir) and the Host guard hold for every project's log dir. In the shared dir a run log or procedures folder is served only to the project whose slug ends its name.

## Latest activity of a live run

On the Now tab, a live run's **Latest activity** reads like a terminal transcript: oldest at the top, newest at the bottom, in a fixed-height box.

- **Groups.** An annotation (the run's own text) is the title of a group, shown bold and orange with a triangle. A subagent start opens a group too, titled with its type and description, and that subagent's calls go into that group (so parallel subagents do not mix). Calls made before the first title are in **Starting**. A subagent's own text is not a title.
- **Closed by default.** A closed title shows its call count. Opening it shows each call: the tool name and its full command, file path, pattern or URL, in monospace, wrapped. A group you opened stays open when new data arrives (a group's id is its place in the run, and stays the same).
- **Scrolling.** The box stays at the bottom while you are at the bottom, and stays where you put it once you scroll up, until you scroll back down.
- **Time spent.** Each title shows the time from its first event to the first event of the next group. The last group counts up every second while the run is alive. A group whose events carry no timestamp (older logs) shows no time. The Mac's sleep is known only as a total for the run (the "asleep, not counted" note above the box), not per group, so a group that was open while the Mac slept shows that time as spent.
- **Size.** The server keeps the last 30 groups and the last 50 calls of each, cuts each command or title at 2,000 characters, and the page says how many groups or calls were left out. Command output is not shown; the full run log link is under the box.

## Agents of a live run

The **Agents** table on the Now tab has one row per agent started, newest first, with its type, **Status**, **Time** and task. Two agents of one type are two rows (a review fix round starts a fresh implementer).

- **Status.** **Running** (bold, green), **Done** or **Stopped** (stopped or failed; quiet). A foreground agent ends when its `tool_result` arrives (an error result is Stopped). An agent started with `run_in_background` (or reported as backgrounded) is not ended by its launch result: it is Done or Stopped when the run log has a `task_notification` for its `tool_use_id` (`completed` is Done, any other status Stopped).
- **Time.** From the agent's start (the `timestamp` of the event holding the call) to its end. A background agent's notification has no timestamp, so its end is the next event that has one. A running agent counts up every second.
- **Dashes.** A log with no timestamps, or without the end of an agent (and a notification with no later timestamped event), shows a dash for the time, and nothing counts up. Once the run has ended (not alive, or its result is in the log), no row says Running and nothing counts up: an agent with no end information shows a dash for both.
- The table wraps the task text, so it fits at phone width.

## Setup tab

The **Setup** tab (BUL-75) takes a new user from nothing to a healthy project in the browser; `factory setup` installs the dashboard (`install-dashboard.sh --no-project`, which needs no `factory.yaml`) and opens it. With no project set up the page opens on it. It is the one place the dashboard runs an installer, and only for setup: the steps and what each shows are in [setup.md](setup.md#quick-start-in-the-browser-factory-setup).

- **Messages.** `setup_state` (prerequisites with fixes, the projects, the last run), `setup_browse` (folder names under the home folder, never file contents), `setup_detect` (`factory-detect.sh` for a folder, plus whether the two Linear Keychain items exist: `security find-generic-password` without `-w`, so a value is never read), `setup_preview` (`factory init --print-config`, which writes nothing, and the files init would add) and `setup_run`. Replies come as `config_result` with the message's id; a run streams `setup_run` (state) and `setup_line` messages to pages on this Mac only.
- **Security.** Every setup message needs the page token. A page that came in through Tailscale (or any proxy header) is refused before the token is looked at, a foreign `Origin` or `Host` cannot open the socket, and a phone is never sent a run's output. `setup_run` also needs the macOS password or Touch ID prompt, which names the project folder and the `commands` that will be saved; a cancelled, failed or timed out prompt writes nothing. Every value is checked against a fixed pattern (slug, GitHub name, team key, branch, one-line commands) and the command line is a list, never a shell string. Folders must be git repositories.
- **The run** is `scripts/factory-init.sh --project <folder> --yes` with the form's values as flags (`--name`, `--slug`, `--github`, `--team-key`, `--branch-prefix`, `--owner`, `--default-branch`, `--install-cmd`, `--test-cmd`, `--lint-cmd`), then the doctor. One run at a time, stopped after 15 minutes or when the server stops. It sets `FACTORY_SKIP_DASHBOARD_INSTALL=1` so the gate installer inside init does not restart the dashboard under the run. A project that already has a `factory.yaml` takes no form values: init uses it. The page never runs `git commit` or `git push`; it lists the files init left uncommitted.
- **For tests**: `FACTORY_DASHBOARD_SETUP_FROM_TREE=1` passes `--from-working-tree` to init, `FACTORY_DASHBOARD_SETUP_SECONDS` shortens the limit, `FACTORY_SETUP_PORT` (with `--no-project`) picks the port, `FACTORY_SETUP_OPEN` replaces `open`. `scripts/test-dashboard-setup.sh` (client `scripts/dashboard/setup-test.py`) takes a fixture repo on a throwaway home from nothing to a passing doctor through the API, and checks that no token, a foreign origin, Tailscale and a cancelled prompt write nothing.

## Run doctor

`factory doctor` runs read-only checks of a project's setup. The **Run doctor** button on the Now tab runs it from the page.

- The installed dashboard runs from copies in the factory dir, which holds no doctor, so the server finds the Bullet Farm clone the way the gate does: `FACTORY_ENGINE`, else the `factory-engine` file in the factory dir, else its `factory-repo` file, else the clone the dashboard script lives in (a dashboard started by hand from the clone). It runs `scripts/factory-doctor.sh` from that clone, in that folder, with the page's project's config and, when there is a registry, `--project <slug> --factory-dir <factory dir>`. The command is fixed by the server: the page sends only a token and a project name, and the name must be one the server already knows. With "All projects" chosen (and more than one project) the button is off and the page asks you to choose one.
- If that script does not exist, nothing starts. The page shows "Could not run the doctor" with the path it looked for and what to do (put the clone's folder in the factory dir's `factory-engine` file, one line). The last result then holds `error` and no exit status.
- Output appears line by line over the WebSocket as the script prints it. `ok` lines are green and `FAIL` lines are red and bold. When it ends the page shows the result (all passed, or how many failed), the exit status, the counts and how long it took.
- Above the raw output the page lists the checks, failures first, each with its message and its fix (a command to copy, or a short manual step and its docs link) and a **Copy** button. The list is built in the page from the doctor's text lines (`ok`/`FAIL` lines and the `fix (run|manual):` line after a failure); the page never runs a fix, and the copy button only puts the text on the clipboard. It wraps at phone width.
- One run at a time, for the whole server. A second request, from any tab, starts nothing and is told a run is in progress; every open tab shows the run and its lines. The last result and its lines stay (for a tab opened later too) until the server restarts.
- A run is stopped after 120 seconds, and when the server stops, together with the processes it started (it runs in its own process group: SIGTERM, then SIGKILL). The page says which.
- Safety: a `doctor_run` message is accepted only on a socket that passed the loopback `Host` and `Origin` check, and only with the token the server put in the page it served (it is made when the server starts). Another website can neither open the socket nor read the token. Output is cleaned before it is sent: colour codes removed, known token shapes (`lin_api_...`, `ghp_...`, `sk-...`), `name=value` pairs for token, secret, password, key and authorization, and long opaque strings are replaced with `[hidden]`, and each line is cut at 1000 characters.
- The doctor reads the Keychain and calls Linear and GitHub, so this is the one place the dashboard does that, and only when you press the button.

## Config tab

What the page shows comes from `/api/config`. A fixed list of settings can be changed from the page: see [Editing the config](#editing-the-config).

- **Factory:** the number of projects, the factory dir, the registry file, the shared log dir, the gate jobs installed in `~/Library/LaunchAgents` (a plist that runs `factory-gate.sh` or `watcher-gate.sh`) with whether `launchctl list <label>` finds each loaded and which projects each serves, the tick interval (the gate job's `StartInterval`, else `limits.tick_seconds`), the run lock, the usage-limit back-off, the next project in turn (`next-project`) and the dashboard's address.
- **Each project:** the options of the project chosen in the header, in tabs. With "All projects" and more than one project, the Warnings and Factory cards show and a line asks you to choose a project above; changing the project drops unsaved edits. Every option is on its own row: a plain name, the key (for example `limits.max_issues_per_run`), the value, and whether the file sets it (**set in the file**) or it is a **default**. The tabs are **Key settings** (first, in bold), **Models**, **Tracker**, **Work and limits**, **Automation**, **Commands and CI**, **Notes and review** and **Paths and jobs**. The chosen tab is in the address (`#config/models`), so a reload keeps it. A problem with the config shows above the tabs.
  - **Key settings:** `automation.merge.enabled` and `automation.pickup.enabled` in bold with their on or off state, their size limits (`automation.merge.max_changed_lines`, `automation.pickup.max_per_day`), `limits.max_issues_per_run`, the orchestrator and implementer models and `notify.enabled`. A key here also has its row on its own tab.
  - **Models:** one row per role with its model and effort, then the size overrides (`by_size`), from the gate's `models-last-good.json`.
  - **The other tabs** list every key in [`config.schema.md`](config.schema.md). **Paths and jobs** also has the repository, GitHub repository, config file and where it was read from, state, log and shared log folders, and the launchd jobs (`<launchd_prefix>.board-sync` and the gate jobs that serve it).
  - The list of keys is fixed in `CONFIG_KEYS` in `scripts/factory-dashboard.py`. When you add a key to the loader (`scripts/factory-config.sh`), add it there too: `scripts/test-factory-dashboard.sh` fails while a loader key has no row.
- **The config shown is what the gate last read** (`config.json` in the state dir, else `config.lastgood.json`), with when it was read. When the file on disk differs, the page says so and lists the keys. A key only the gate's copy has (a default it filled in) is not a difference. Without a gate copy the file on disk is shown.
- **Warnings:** a project served by more than one gate job (each job has its own run lock, so two runs can be live at once), a listed folder that does not exist, and two projects sharing a state dir.
- **A default row shows the value the loader would use** (the table in `scripts/factory-config.sh`, copied into `CONFIG_DEFAULTS`; `scripts/test-factory-dashboard.sh` fails when the two differ). A key with no default (optional, left unset) shows "not set".
- **Shell strings are shown as they are:** `commands.env`, `notify.command` and `workspace.hooks.*` hold shell text and the page shows it verbatim, so no secret belongs in them (keep secrets in the Keychain).
- **Secrets:** the page copies a fixed list of keys (`CONFIG_KEYS`, extended key by key), so a secret that got into a config cannot appear. Keychain items show by name only (`tracker.key_keychain_service`, `tracker.app_keychain_service`); the Keychain is never read.

Tests point `FACTORY_DASHBOARD_LAUNCH_AGENTS` at a folder of plists and `FACTORY_DASHBOARD_LAUNCHCTL` at a stand-in command, so they never read the real ones.

## Editing the config

The dashboard has no login: any process on this Mac, an agent included, can load the page and the token in it. So a write needs more than the page. Every config message (`config_preview`, `config_save`, `config_browse`) goes over the WebSocket, which already refuses a request whose `Host` or `Origin` is not the dashboard's own loopback address; it must carry the token; and a save is confirmed by a **macOS password or Touch ID prompt that the server raises itself** before anything is written. The page cannot answer that prompt for you.

**What is saved where**

- A project whose `factory.yaml` is a **local file** (not on `origin/<default branch>`, such as Bullet Farm itself): no branch, commit, push or pull request: the change goes into that file. `yq -i` edits a copy, so comments and key order stay. The gate reads the file on its next tick.
- A project whose `factory.yaml` is **on `origin/<default branch>`** (the gate reads that copy, so editing the file on disk would change nothing): the same form saves by **opening a pull request** that changes only `factory.yaml`. The page shows the changes first, then the pull request link, and says the change applies after you merge it. The server:
  - fetches `origin/<default branch>` and builds the commit in a **temporary worktree** of it, so the project's checkout (its files, branch, index and stash) is never touched; the worktree is removed afterwards, on success and on every failure;
  - pushes a **new branch** `factory-dashboard/config-<time>` (never the default branch, never a force-push) and runs `gh pr create` against the default branch. It never merges;
  - refuses to open another when a pull request from a `factory-dashboard/config-*` branch is already open: the page links to it instead. Merge or close it first;
  - shows the reason when the fetch, commit, push or `gh` call fails. A branch that was pushed when `gh` then failed is deleted again.

  This needs `git` access to `origin` and a signed-in `gh` on this Mac. The locked fields, the checks (the gate's loader), the stale-version check (against the file on `origin`) and the macOS prompt are the same as for a local file. A file that is tracked in git but not on `origin/<default branch>` stays read-only here.
- **Models and effort** go into `models.local.yaml` in the project's state folder, for every project (a tracked `factory.yaml` too), and only the keys that differ from the default (`factory-models.yaml`). Saving them runs no git write and no `gh` call. Each model row has **Reset to default**, which deletes the key; a file with nothing left in it is removed (the gate rejects an empty one). The model list is fixed (opus, sonnet and haiku models; subagent roles can use only those); **effort** is for the orchestrator only. The page refuses a set of models that would map two different models to one family in one run, because the gate would then start no run. Size overrides (`by_size`) are shown, not edited. The registry file (`projects.yaml`) is never edited, and neither is anything outside the files above.

**Fields.** A switch for on or off, a number input with its minimum, a dropdown for a fixed choice (model, effort, merge method), chips for a list (S, M and L for sizes), and a path field with a **Browse** button for files and folders. A browser cannot return a full local path, so the server lists the folders: `project.rules_file`, `project.context_docs`, `project.pr_template`, `project.issue_template`, `ui_review.design_docs` and `workspace.root` stay inside the repository. A link that leaves the allowed folder is not listed and not followed, and the server never returns file contents. The page checks each value as you type and marks a bad one; the server checks it again.

**Locked options** are shown with a short reason and can never be written; the server refuses them. They are: `project.slug`, `repo_path`, `github`, `default_branch`, `branch_prefix` (identity); `tracker.kind`, `api_url`, `team_key`, the Keychain item names, every status and label, `people.owner.name` (tracker wiring); `commands.*`, `workspace.hooks.*`, `notify.command`, `paths.claude_bin` (they run commands); `paths.state_dir`, `log_dir`, `launchd_prefix`, `launchd_path`, `prompts.*` (they move state or jobs); `ci.required_check` and `ci.*_conclusions` (they weaken merge safety); and the registry. Any other key the server does not know is refused too: the list of editable keys is `EDITABLE` in `scripts/dashboard/configedit.py`, and `scripts/dashboard/configedit-test.py` fails when a key the Config tab shows is neither editable nor locked.

**Saving.** Each tab has a **Save** button for its own options. It first asks the server to check the changes (nothing is written) and shows each old and new value; **Confirm and save** then writes. The server:

1. Refuses a key that is locked or unknown, and a value that does not fit its field.
2. Checks the whole new file with the gate's own loader (`_factory_config_check` in `scripts/factory-config.sh`; the dashboard looks for it next to itself, in the factory dir, then in the engine clone). If it fails, nothing is written and the problems are shown.
3. Refuses the save when the file changed since the page read it (the page sends the version it read). Reload and make the change again.
4. Raises the macOS prompt. **Every `automation.*` change needs its own confirmation**, one prompt per key, even when editing is unlocked. Any confirmed prompt **unlocks the other editable keys for 10 minutes**. A cancelled, failed or unavailable prompt writes nothing.
5. Writes atomically (a temp file in the same folder, then a rename), after copying the old file to `<state dir>/config-backups/<file>.<time>.bak` (the newest 20 are kept), and appends one JSON line per change to `<state dir>/config-changes.log` and one line to the dashboard's log.

A key that needs a reinstall to take effect (`limits.tick_seconds`, `board.interval_seconds`, `dashboard.port`) is saved, and the page says so and shows the command: `"$BF_HOME/factory/bin/factory" upgrade`. The Config tab never runs an installer, and never adds or removes projects (adding one is the [Setup tab](#setup-tab), at the Mac only).

**Tests.** The prompt is a stand-in: `FACTORY_DASHBOARD_AUTH` names a command that gets the reason as its argument and exits 0 to confirm. `scripts/dashboard/config-edit-test.py` (server: token, locked and unknown keys, invalid values, comments that survive, backup, log, unlock and per-key prompts, models, a tracked file saved by a pull request against a stubbed `gh` and a bare `origin`, failed pushes, the picker) and `scripts/dashboard/configedit-test.py` (the picker and path checks against symlinks, the key lists) run from `scripts/test-factory-dashboard.sh`; the field checks are in `scripts/dashboard/web/src/validate.test.ts` and `app.test.tsx`.

## From a phone (Tailscale)

The owner can look at the factory from a phone, at home or away, and run the doctor. The dashboard still listens on loopback only; [`tailscale serve`](https://tailscale.com/kb/1242/tailscale-serve) gives it an HTTPS address inside your tailnet. It is off by default. Tailscale Funnel (the public internet) is not supported, and `factory doctor` fails if Funnel exposes the dashboard.

**What works on the phone:** every page, with live updates, and **Run doctor**. **What does not:** changing config. The Config tab is read-only there and says so; the server refuses every `config_preview`, `config_save` and `config_browse` message from the phone before it checks a token, raises a macOS prompt or looks at the 10-minute unlock (a phone save never counts toward it, and never starts it). Merging pull requests and moving issues stay in the GitHub and Linear apps.

**Setup.**

1. Install Tailscale on the factory Mac and on the phone, sign both in to the same tailnet, and turn on HTTPS certificates for the tailnet (admin console, DNS page). Bullet Farm does not install Tailscale or sign in for you.
2. Set the two Mac-wide keys (the registry's `global.dashboard` block, or `dashboard` in `factory.yaml` when there is no registry; [config.schema.md](config.schema.md#dashboard)). Use the Mac's tailnet name (`tailscale status`, or the admin console) and your Tailscale login:

   ```yaml
   global:
     dashboard:
       tailscale_host: my-mac.tailnet-name.ts.net
       tailscale_login: you@example.com
   ```

3. Have Tailscale serve the dashboard (the port is `dashboard.port`, 27272 by default):

   ```bash
   tailscale serve --bg --https=443 http://127.0.0.1:27272
   ```

4. Run `"$BF_HOME/factory/bin/factory" doctor`. Check 12 passes only when Tailscale serves `https://<tailscale_host>/` to the dashboard's port and Funnel does not. Open that address on the phone.

The dashboard reads the two keys again every few seconds, so a change needs no restart. They are not on the Config tab and cannot be changed from the page, from any device.

**Security model.**

- A request is accepted on the tailnet name only when it carries the header `Tailscale-User-Login` with exactly the allowed login. `tailscale serve` adds that header (with `Tailscale-User-Name` and `Tailscale-Headers-Info`) to requests from user-owned devices and removes any such header the client sent. A tagged device has no user login, so it is always refused. Funnel requests carry no identity headers, so they would be refused as well.
- Pages, API calls and the WebSocket all get that check. A WebSocket also needs `Origin: https://<tailscale_host>`; any other `Host` or `Origin` is refused as before.
- A request that carries any proxy header (`Tailscale-User-*`, `X-Forwarded-*`, `Forwarded`, `X-Real-Ip`) is never treated as a local request, whatever its `Host` says: a tailnet peer can send `Host: localhost` through the proxy and must not get the local rights. With the setting off, the dashboard behaves exactly as before.
- A process on the Mac can connect over loopback and send the login header itself. That gets it no more than it already has: any local process can open the page, read the Run doctor token in it and start the doctor, and can claim a loopback `Host` and use the config editor (which still needs the macOS prompt). The remote path allows less than the local one: view and doctor only.
- `ALLOWED_HOSTS` and the loopback origins are unchanged. The page's content security policy names `wss://<tailscale_host>` only on pages served to that host.

**A lost or stolen phone.** Remove the device in the Tailscale admin console (Machines, then Remove), or sign it out, which ends its access to the tailnet at once. To also stop every device of that login, clear `tailscale_login` (or set another one); the next request is refused. To switch the whole feature off, delete both keys and run `tailscale serve --https=443 off`.

**Tests.** `scripts/test-dashboard-remote.sh` (client: `scripts/dashboard/remote-test.py`) sends requests the way `tailscale serve` forwards them to a throwaway dashboard, with the setting on and off. `scripts/test-factory-doctor-dashboard.sh` covers the doctor check with a stub `tailscale` (`FACTORY_TAILSCALE` names it).

## Where the data comes from

| Page | Source |
|---|---|
| Live run, agents, progress | `watcher.lock/` and `watcher-status.json` in the global dir and the state dir (a shared gate and a project's own gate use different ones); the run's stream-json log gives subagents started, tools used, input and cache tokens per model and recent activity. Output tokens and cost are known only when the run ends |
| Queue, in flight, needs you, Linear links | `board-all.json` and `park-stuck` in the state dir. The board is the cache `sync-board.sh` keeps, so it is only as fresh as the last tracker change the gate saw; the page shows its age. Issue links use each project's `tracker.workspace_url` |
| Errors | `gate.log`, classified by pattern (network, usage limit, run killed, orphan/park, config, tracker write), failed runs with their logs, and issues that need the owner |
| Graphs | `runs.jsonl` (cost, tokens, wall time and per-model usage per run), `gate.log` (sleep gaps, errors), the board cache (cycle time, throughput) |
| Flow tab | `board-history.json` (state changes per issue, cached by `sync-board.sh`), `board-all.json`, `runs.jsonl` |
| Logs | Every file under the log dirs: `gate.log`, `run-*.log` (shown readable by default, raw on request), `run-*.procedures/` |

## Graphs

Cost and output tokens per day by model; model mix; time per run; busy hours vs Mac-asleep hours per day; cost and time per issue; cycle time (first run or claim to Done); throughput per day; cache hit rate per run; cost against run time; issues by state.

These follow what agent-observability and flow-metrics practice treats as useful: cost and tokens per model and cache hit rate, cost per merged unit of work, cycle-time scatter and throughput, and failure rate. Cost per issue is not normalised for size, so read it next to the size label.

Not available yet: review rounds per PR (needs GitHub data), and plan usage between runs (the page shows the last value seen in a run log).

## Flow tab

The Flow tab shows how work moves over time. It reads the state history that `sync-board.sh` caches in `board-history.json` next to `board-all.json` (`/api/flow?from=YYYY-MM-DD&to=YYYY-MM-DD`). The Flow tab never calls the tracker. The range defaults to the last 30 days and can be changed on the page; it counts local days, both ends included. Every metric covers one project. Status names (Done, In Progress, ...) and the `agent-question` label come from the project's `factory.yaml`. Every issue, point and row links to the tracker issue.

### How the history is kept

For each issue the cache holds `created_at`, `updated_at` and its state changes (`from`, `to`, `at`), taken from the tracker's issue history. Changes to anything but the state are dropped. Past changes are included, so old work shows from the first sync.

`sync-board.sh` makes no network call unless the gate's change marker moved, as before. Then it fetches the board and the history only of issues whose `updatedAt` differs from the cached copy, 10 issues per query with 100 history entries each (about a tenth of Linear's query complexity limit), following extra pages for a long history. One sync makes at most 60 history queries; a bigger backfill carries on at the next sync (the marker is kept back until all history is in). A failed history query keeps the board and the history gathered so far and retries at the next sync. A board cached before this feature is fetched once more, so the history is back-filled.

An issue with no history entry yet is left out of every metric and counted ("N issues have no history yet"). An issue's first state is the state its first change came from; with no change it is its current state.

### Metrics

Times show in hours or days. A percentile needs at least 5 issues; with fewer the page says "too little data". Percentiles use linear interpolation. "Done in the range" means the issue's last move into Done fell inside the range.

| Metric | Start | End | Left out |
|---|---|---|---|
| Cumulative flow | Issue creation | Each day's end (now for today) | Issues without history. One band per state |
| Lead time | Created | Done | Issues not done in the range |
| Cycle time | First move into In Progress (In Review if In Progress was skipped; the first move out of the initial state if both were skipped) | Done | Issues not done in the range; Done issues with no state history at all (counted on the card) |
| Time in each state | Created | Done | Issues not done in the range; time in Done. Median and 85th percentile are over the issues that were in that state |
| Flow efficiency | Cycle time start | Done | Agent time is the issue's run time from `runs.jsonl` (`wall_seconds`; a run that did several issues splits evenly between them), capped at 100%. Issues with no run record are left out and counted |
| Work in progress | End of each day | | Counts issues in In Progress and In Review |
| Age of open issues | First move into In Progress | Now | Only issues now in In Progress or In Review; flagged when older than the 85th percentile cycle time of the range |
| Throughput | Done date | | Counted per week; a week starts on Monday (local time) |
| Waiting on you | Entering Needs action, Ready, or Spec | Leaving it (now if still there) | Visits are clipped to the range. Spec counts only for issues that now carry the `agent-question` label, because the history keeps no label changes. Median and 85th percentile are over visits |
| Rework | | | Moves in the range into Ready to implement from In Progress, In Review or Ready; moves into Needs action; issues with more than one run started in the range |
| Cost and run time per finished issue | | | Issues done in the range, grouped by size label (S, M, L, none). Cost and run time come from `runs.jsonl` and split evenly when a run did several issues; issues with no run are counted but not averaged |

Flow efficiency uses agent run time as "active time", not time in In Progress.

## Test

`bash scripts/test-factory-dashboard.sh` starts the server against throwaway directories and checks the API, the path guard and the Host guard, a four-project registry (the filter, each project's links, the Mac-wide lock, the Config tab with two gate jobs, a broken config, a changed registry, and that no secret appears in any response), the flow calculations on a fixed history (fixed clock and time zone), a missing `uv`, and the stop script. `scripts/dashboard/doctor-test.py` runs the doctor button against a stub script (streaming, the single run, the time limit and its child process, the token, `Origin` and `Host` refusals, redaction, and that stopping the server stops a run). `scripts/dashboard/config-edit-test.py` and `configedit-test.py` cover config editing (see above). `scripts/dashboard/feed-test.py` covers the activity feed (groups, subagent calls, ids, size limits, logs without timestamps). `scripts/dashboard/ws-test.py` (also run with `uv run --script`) is its WebSocket half: the Host and Origin refusals, that nothing is sent while nothing changes, a pushed change, a live run, a project that is gone, a followed log (append, half-written line, rotation, truncation), a tab that stops reading (it is dropped and the others are not held up), and that closed tabs leave no thread. CI installs `uv` and the `websockets` package once before the tests (`uv run --script scripts/factory-dashboard.py --help`) and caches it. `bash scripts/test-sync-board.sh` covers the history fetch against a stubbed tracker.
