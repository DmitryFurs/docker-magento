# Local env overrides

`env/*.env` holds the **shipped defaults**. `bin/update` overwrites that whole
directory, so anything you edit there is lost on the next update.

`env/local/*.env` holds **your overrides**. Mirror the filename, set only the
keys you want to change, and leave the rest alone:

```
env/db.env              MYSQL_PASSWORD=magento      <- shipped default
env/local/db.env        MYSQL_PASSWORD=s3cret       <- yours, wins
```

Everything else in `env/db.env` still applies. These files are excluded from
`bin/update` and from git, so they survive updates and never reach the repo.

## Creating one

```bash
bin/env-local             # list every env file and its override status
bin/env-local db magento  # scaffold overrides, seeded with the defaults commented out
```

## Who reads them

* **Containers** — every `env_file:` in `compose.yaml` / `compose.dev.yaml`
  lists `env/<name>.env` followed by an optional `env/local/<name>.env`. Later
  files win. A missing override file is fine.
* **Host scripts** — `bin/mysql`, `bin/setup`, `bin/setup-install`, `bin/browse`
  and friends call `load_env <name>` from `lib/env.sh`, which sources the
  default and then the override.

## Precedence

```
env/<name>.env        shipped default
env/local/<name>.env  your override          <- wins
```

Variables already exported in your shell do **not** win — the files are the
source of truth, so a stray `MYSQL_PASSWORD` in your environment can never
silently change what `bin/mysql` connects with. The one exception is
`bin/check-update`, which documents its own `DOCKER_MAGENTO_*` precedence.

## Files with no shipped default

Some env files exist only locally — `hyva.env`, for example, holds a license
key and npm prefix that were never part of the repo. Put those straight into
`env/local/`. If `bin/update` finds one sitting in `env/`, it moves it to
`env/local/` for you rather than deleting it.
