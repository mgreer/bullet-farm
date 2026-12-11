# Config migrations

A pull request that makes an existing `factory.yaml` invalid, or changes what it means, includes a migration here.
`factory upgrade` (run after `git -C "$BF_HOME" pull --ff-only`) runs the pending ones.

## What a migration is

One script, named `NNNN-short-description.sh` (four digits, so the names sort in the order they run). It changes one
thing, and says which on a line near the top:

```bash
#!/bin/bash
# scope: project-config
```

| `scope`          | What it changes                                  | Runs                       | Files it may change                                   |
| ---------------- | ------------------------------------------------ | -------------------------- | ----------------------------------------------------- |
| `project-config` | a project's `factory.yaml` (the default)         | once for each project      | `$MIGRATE_CONFIG`                                     |
| `registry`       | the registry, `projects.yaml`                    | once for the Mac           | `$MIGRATE_REGISTRY`                                   |
| `factory-dir`    | files in the factory dir (not its sub-folders)   | once for the Mac           | files directly in `$MIGRATE_FACTORY_DIR`              |

The script gets these environment variables: `MIGRATE_ID`, `MIGRATE_SLUG` (the project, or `@mac`), `MIGRATE_CONFIG`,
`MIGRATE_REPO`, `MIGRATE_FACTORY_DIR` and `MIGRATE_REGISTRY`. It prints what it did and exits 0.

## Rules

* Safe to run twice: a second run changes nothing. Check before you change.
* Keep comments, blank lines and key order in YAML. `yq -i` can drop blank lines: check the diff, or edit with `sed`
  or by appending. The upgrade prints the diff of every file a migration changed, and notes comment lines that vanished.
* Change only the files of its scope. The runner backs those files up first and restores them if the script exits non-zero;
  the migration then stays pending and that project's later steps are skipped. Other projects continue.
* Never commit, push or touch the tracker. When `factory.yaml` is tracked in the project's repo, the migration changes the
  working tree only, and the upgrade says the change must be merged before the gate reads it.
* Never edit a migration after it has been merged: add a new one.

## What is recorded

`<factory dir>/migrations-applied`, one `<id> <project slug>` line (or `<id> @mac`) for each run. A project set up with
`factory init` has every existing migration recorded, so it has nothing pending. `factory doctor` check 3 fails while one
is pending and prints the upgrade command.
