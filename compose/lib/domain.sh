#!/usr/bin/env bash

stored_config() {
  bin/n98-magerun2 config:store:get "$1" --format=csv </dev/null 2>/dev/null | tr -d '\r' | grep "^$1," || true
}

main_domain() {
  local url domain
  url="$(bin/clinotty bin/magento config:show web/secure/base_url </dev/null 2>/dev/null | tr -d '\r' | tail -n 1 || true)"
  if [[ "$url" != http*://* ]]; then
    url="$(stored_config web/secure/base_url | awk -F, '$2 == "default" { print $4 }')"
  fi
  domain="${url#*://}"
  domain="${domain%%[/:]*}"
  [[ "$url" == http*://* && "$domain" =~ ^[A-Za-z0-9.-]+$ ]] || return 1
  printf '%s\n' "$domain"
}

listed_domains() {
  [ -f websites.tsv ] || return 0
  tr -d '\r' < websites.tsv | awk 'NF && $1 !~ /^#/ { print $1 }'
}

base_urls() {
  local urls domain
  urls="$(stored_config web/secure/base_url | sort -t, -k2,2 -k3,3n | awk -F, '{ gsub(/"/, "", $4) } $4 ~ /^https?:\/\// && !seen[$4]++ { print $4 }')"
  if [ -z "$urls" ]; then
    domain="$(main_domain)" || return 1
    urls="https://$domain/"
  fi
  printf '%s\n' "$urls"
}
