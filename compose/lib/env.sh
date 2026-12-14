#!/usr/bin/env bash
#
# Shared env loader: shipped defaults first, local overrides second.
#
# Source this file from any bin/* script, then name the env files you need
# without the .env suffix:
#
#   . "$(dirname "$0")/../lib/env.sh"
#   load_env db magento
#
# For each <name>, env/<name>.env is sourced and then env/local/<name>.env, so
# every key the local file sets wins. Missing files are skipped, which keeps
# env/local/ entirely optional.
#
# Variables already exported into the calling shell do not win — the files are
# the source of truth. bin/check-update is the one exception; it resolves its
# own DOCKER_MAGENTO_* config and documents that precedence itself.
#
# Exported helpers:
#   load_env <name>...           — source defaults + local overrides
#   load_env_exported <name>...  — same, but marks every key for export
#   env_local_path <name>        — print the local override path for <name>
#   env_default_path <name>      — print the shipped default path for <name>

ENV_LIB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

env_default_path() {
  printf '%s\n' "$ENV_LIB_ROOT/env/$1.env"
}

env_local_path() {
  printf '%s\n' "$ENV_LIB_ROOT/env/local/$1.env"
}

load_env() {
  local name file
  for name in "$@"; do
    for file in "$(env_default_path "$name")" "$(env_local_path "$name")"; do
      if [ -f "$file" ]; then
        # shellcheck disable=SC1090
        . "$file"
      fi
    done
  done
}

load_env_exported() {
  set -a
  load_env "$@"
  set +a
}
