#!/usr/bin/env bash

first_enabled_module() {
  local module status
  for module in "$@"; do
    status="$(bin/clinotty bin/magento module:status "$module" 2>/dev/null || true)"
    if [[ "$status" == *"Module is enabled"* ]]; then
      printf '%s\n' "$module"
      return 0
    fi
  done
  echo "None of these modules is enabled: $*. Is Magento installed and running?" >&2
  return 1
}

set_search_engine() {
  local engine host port
  case "$1" in
    Magento_OpenSearch) engine=opensearch ;;
    Magento_Elasticsearch8) engine=elasticsearch8 ;;
    Magento_Elasticsearch7) engine=elasticsearch7 ;;
    *) echo "Unsupported search module: $1" >&2; return 1 ;;
  esac
  host="$2"
  port="$3"

  echo "Setting search engine to ${engine} at ${host}:${port} in app/etc/env.php"
  bin/clinotty bin/magento config:set --lock-env catalog/search/engine "$engine"
  bin/clinotty bin/magento config:set --lock-env "catalog/search/${engine}_server_hostname" "$host"
  bin/clinotty bin/magento config:set --lock-env "catalog/search/${engine}_server_port" "$port"
  bin/clinotty bin/magento config:set --lock-env "catalog/search/${engine}_enable_auth" 0
  echo "Run 'bin/magento indexer:reindex catalogsearch_fulltext' to rebuild the search index."
}
