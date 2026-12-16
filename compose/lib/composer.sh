#!/usr/bin/env bash

composer_no_blocking() {
  local help
  help="$(bin/clinotty composer update --help --no-ansi </dev/null 2>/dev/null | tr -d '\r')"
  if grep -qE -- '--no-blocking([^-]|$)' <<< "$help"; then
    printf '%s\n' --no-blocking
  elif grep -qE -- '--no-security-blocking([^-]|$)' <<< "$help"; then
    printf '%s\n' --no-security-blocking
  fi
}
