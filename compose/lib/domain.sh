#!/usr/bin/env bash

stored_config() {
  bin/n98-magerun2 config:store:get "$1" --format=csv </dev/null 2>/dev/null | tr -d '\r' | grep "^$1," || true
}

stored_base_urls() {
  bin/n98-magerun2 config:store:get 'web/*secure/base_url' --format=csv </dev/null 2>/dev/null \
    | tr -d '\r' \
    | awk -F, '$1 == "web/secure/base_url" || $1 == "web/unsecure/base_url" { gsub(/"/, "", $4); print ($1 == "web/secure/base_url" ? 0 : 1) "," $2 "," $3 "," $4 }' \
    | sort -t, -k1,1n \
    | awk -F, '$4 ~ /^https?:\/\// && !seen[$2 "," $3]++ { print $2 "," $3 "," $4 }'
}

main_domain() {
  local url domain path
  for path in web/secure/base_url web/unsecure/base_url; do
    url="$(bin/clinotty bin/magento config:show "$path" </dev/null 2>/dev/null | tr -d '\r' | tail -n 1 || true)"
    [[ "$url" != http*://* ]] || break
  done
  if [[ "$url" != http*://* ]]; then
    url="$(stored_base_urls | awk -F, '$1 == "default" { print $3 }')"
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
  urls="$(stored_base_urls | sort -t, -k1,1 -k2,2n | awk -F, '!seen[$3]++ { print $3 }')"
  if [ -z "$urls" ]; then
    domain="$(main_domain)" || return 1
    urls="https://$domain/"
  fi
  printf '%s\n' "$urls"
}
