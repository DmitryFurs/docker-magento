#!/usr/bin/env bash

composer_version() {
  bin/clinotty composer --version --no-ansi </dev/null 2>/dev/null \
    | tr -d '\r' \
    | sed -n 's/^Composer version \([0-9][0-9.]*\).*/\1/p' \
    | head -n 1
}

composer_supports_no_blocking() {
  local version="${1:-$(composer_version)}"
  [ -n "$version" ] || return 1
  [ "$(printf '2.11.0\n%s\n' "$version" | LC_ALL=C sort -V | head -n 1)" = 2.11.0 ]
}

composer_no_blocking() {
  if composer_supports_no_blocking; then
    printf '%s\n' --no-blocking
  fi
}
