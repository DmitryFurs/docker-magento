#!/usr/bin/env bash
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
CONTAINER_ROOT="/var/www/html"
COMPOSER_SERVICE="phpfpm"
DEFAULT_PATCHES_ROOT="patches"
EXIT_ON_FAILURE_SETTING="composer-exit-on-patch-failure"
HUNK_REGEX='^@@ -[0-9]+(,([0-9]+))? \+[0-9]+(,([0-9]+))? @@'
VENDOR_PATH_REGEX='(^| )([ab]/)?vendor/([^/ ]+/[^/ ]+)/'
JQ_LIBRARY='
    def is_remote: test("^[A-Za-z][A-Za-z0-9+.-]*://");
    def clean_path:
        (if startswith($hostRoot + "/") then ltrimstr($hostRoot + "/")
            else ltrimstr($containerRoot + "/") end)
        | startswith("/") as $absolute
        | reduce (split("/")[] | select(. != "" and . != ".")) as $part ([];
            if $part == ".." and length > 0 and .[-1] != ".." then .[:-1] else . + [$part] end)
        | join("/")
        | if $absolute then "/" + . else . end;
    def directory: if contains("/") then sub("/[^/]*$"; "") else "." end;
    def path_kind:
        if is_remote then "remote"
        else clean_path
            | if startswith("/") or startswith("../") then "outside"
                elif startswith("vendor/") then "vendor"
                else "local" end
        end;
    def entries:
        [.patches | to_entries[] | .key as $package | .value | to_entries[]
            | {package: $package, label: .key, path: .value, kind: (.value | path_kind)}
            | .clean = (if .kind == "remote" then .path else (.path | clean_path) end)];
    def most_common: group_by(.) | sort_by([-length, .[0]]) | .[0][0] // empty;
    def patches_root:
        [entries[] | select(.kind == "local")] as $local
        | ([$local[] | ("/" + .package + "/") as $folder | .clean
            | select(contains($folder)) | .[:index($folder)]] | most_common)
            // ([$local[].clean | directory | select(. != ".")] | most_common)
            // $defaultRoot;
    def location_problem($root):
        ($root + "/" + .package) as $folder
        | if .kind == "remote" then null
            elif .kind == "vendor" then "belongs to an installed package, expected in " + $folder + "/"
            elif (.clean | directory) != $folder then "expected in " + $folder + "/"
            elif .path != .clean then "registered as " + .path
            else null end;
    def reserved_folders($composer):
        [$composer.repositories // [] | .[] | objects | select(.type == "artifact") | .url | strings | clean_path
            | select(. != "") | {folder: ., reason: "an artifact folder that Composer scans for packages"}]
        + [
            {folder: "lib/web", reason: "a folder of Magento core files"},
            {folder: "lib/internal", reason: "a folder of Magento core files"},
            {folder: "pub", reason: "a public folder, so the patches can be downloaded from the website"},
            {folder: "var", reason: "a folder of temporary files that may be wiped"},
            {folder: "generated", reason: "a folder of temporary files that may be wiped"}
        ];
    def reserved_folder($composer):
        (. + "/") as $path
        | first(reserved_folders($composer)[] | .folder as $folder | select($path | startswith($folder + "/"))) // null;
'

fail() {
    printf 'Error: %s\n' "$1" >&2
    exit 1
}

warn() {
    printf 'Warning: %s\n' "$1" >&2
}

require_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        fail "Required command not found: $1"
    fi
}

patches_jq() {
    local program="$1"
    shift

    jq --arg hostRoot "$MAGENTO_ROOT" --arg containerRoot "$CONTAINER_ROOT" \
        --arg defaultRoot "$DEFAULT_PATCHES_ROOT" "${JQ_LIBRARY}${program}" "$@"
}

find_magento_root() {
    if [[ -n "${1:-}" ]]; then
        MAGENTO_ROOT="$(cd "$1" && pwd -P)" || fail "Magento root not found: $1"
    elif [[ -f "${PROJECT_ROOT}/src/composer.json" ]]; then
        MAGENTO_ROOT="$(cd "${PROJECT_ROOT}/src" && pwd -P)"
    else
        MAGENTO_ROOT="$PROJECT_ROOT"
    fi
    COMPOSER_JSON="${MAGENTO_ROOT}/composer.json"
    COMPOSER_LOCK="${MAGENTO_ROOT}/composer.lock"
    [[ -f "$COMPOSER_JSON" ]] || fail "Composer file not found: $COMPOSER_JSON"
    jq -e 'type == "object"' "$COMPOSER_JSON" >/dev/null || fail "Invalid JSON: $COMPOSER_JSON"
}

has_patches() {
    jq -e '.extra.patches != null or .extra["patches-file"] != null' "$COMPOSER_JSON" >/dev/null
}

load_patches() {
    local patches_file
    local plugin_version

    require_command jq
    find_magento_root "${1:-}"
    has_patches || fail "No patches are configured: set extra.patches or extra.patches-file in $COMPOSER_JSON"
    if [[ -f "$COMPOSER_LOCK" ]]; then
        plugin_version="$(jq -r '(.packages + (."packages-dev" // []))[]
            | select(.name == "cweagans/composer-patches") | .version' "$COMPOSER_LOCK")"
        if [[ "$plugin_version" =~ ^v?([2-9]|[1-9][0-9]+)\. ]]; then
            fail "cweagans/composer-patches $plugin_version is not supported, only 1.x"
        fi
    fi

    TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/$(basename "$0").XXXXXX")"
    trap 'rm -rf "$TEMP_DIRECTORY"' EXIT
    REGISTRY="${TEMP_DIRECTORY}/registry.json"
    ENTRIES="${TEMP_DIRECTORY}/entries.json"

    if jq -e '.extra.patches != null' "$COMPOSER_JSON" >/dev/null; then
        PATCHES_INLINE=1
        PATCHES_TARGET="$COMPOSER_JSON"
        PATCHES_SOURCE="composer.json (extra.patches)"
        if jq -e '.extra["patches-file"] != null' "$COMPOSER_JSON" >/dev/null; then
            warn "Composer ignores extra.patches-file, because extra.patches is also set in composer.json"
        fi
    else
        PATCHES_INLINE=0
        patches_file="$(jq -r '.extra["patches-file"]' "$COMPOSER_JSON")"
        [[ "$patches_file" != *://* ]] || fail "A remote patches file is not supported: $patches_file"
        patches_file="$(patches_jq '.extra["patches-file"] | clean_path' -r "$COMPOSER_JSON")"
        PATCHES_SOURCE="$patches_file"
        PATCHES_TARGET="$(host_path "$patches_file")"
        [[ -f "$PATCHES_TARGET" ]] || fail "Composer patches file not found: $PATCHES_TARGET"
    fi

    jq --argjson inline "$PATCHES_INLINE" '
        def as_object: if type == "array"
            then (to_entries | map({key: (.key | tostring), value}) | from_entries) else . end;
        {patches: ((if $inline == 1 then .extra.patches else .patches end)
            | if . == null then error("no patches key") else . end
            | as_object | map_values(as_object))}
        | if all(.patches[][]; type == "string") then . else error("patch paths must be strings") end
    ' "$PATCHES_TARGET" > "$REGISTRY" || fail "Invalid list of patches in $PATCHES_TARGET"
    PATCHES_ROOT="$(patches_jq 'patches_root' -r "$REGISTRY")"
    refresh_entries
}

refresh_entries() {
    patches_jq 'entries' "$REGISTRY" > "$ENTRIES"
}

save_patches() {
    local new_registry="$1"
    local next_file="${TEMP_DIRECTORY}/next-target.json"

    jq --indent 4 --argjson inline "$PATCHES_INLINE" --slurpfile registry "$new_registry" '
        if $inline == 1 then .extra.patches = $registry[0].patches else .patches = $registry[0].patches end
    ' "$PATCHES_TARGET" > "$next_file" || fail "Could not update $PATCHES_TARGET"
    jq -e 'type == "object"' "$next_file" >/dev/null || fail "Could not update $PATCHES_TARGET"
    cat "$next_file" > "$PATCHES_TARGET"
    if [[ "$new_registry" != "$REGISTRY" ]]; then
        cat "$new_registry" > "$REGISTRY"
    fi
    refresh_entries
}

print_install_hint() {
    if [[ $PATCHES_INLINE -eq 1 ]]; then
        printf 'Run bin/composer update --lock: composer.json changed, so composer.lock is out of date.\n'
    fi
    printf 'Run bin/composer install to reinstall the affected packages.\n'
}

host_path() {
    if [[ "$1" == /* ]]; then
        printf '%s\n' "$1"
    else
        printf '%s/%s\n' "$MAGENTO_ROOT" "$1"
    fi
}

remove_empty_directories() {
    local directory="$1"

    while [[ "$directory" == */* && "$directory" != "$PATCHES_ROOT" ]]; do
        rmdir "${MAGENTO_ROOT}/${directory}" 2>/dev/null || break
        directory="$(dirname "$directory")"
    done
}

folder_is_empty() {
    [[ -z "$(find "${MAGENTO_ROOT}/$1" -mindepth 1 ! -type d ! -name .DS_Store -print -quit)" ]]
}

empty_patch_folders() {
    local vendor package
    [[ -n "$PATCHES_ROOT" && "$PATCHES_ROOT" != . && "$PATCHES_ROOT" != /* && "$PATCHES_ROOT" != *..* ]] || return 0
    [[ -d "${MAGENTO_ROOT}/${PATCHES_ROOT}" ]] || return 0
    while IFS= read -r vendor; do
        if folder_is_empty "$vendor"; then
            printf '%s\n' "$vendor"
            continue
        fi
        while IFS= read -r package; do
            folder_is_empty "$package" && printf '%s\n' "$package"
        done < <(cd "$MAGENTO_ROOT" && find "$vendor" -mindepth 1 -maxdepth 1 -type d | LC_ALL=C sort)
    done < <(cd "$MAGENTO_ROOT" && find "$PATCHES_ROOT" -mindepth 1 -maxdepth 1 -type d | LC_ALL=C sort)
    return 0
}

remove_empty_patch_folders() {
    local folder
    while IFS= read -r folder; do
        if [[ -z "$folder" ]] || ! folder_is_empty "$folder"; then
            continue
        fi
        rm -rf -- "${MAGENTO_ROOT:?}/${folder}"
        printf 'removed  %s/ (empty folder)\n' "$folder"
    done < <(empty_patch_folders)
}

docker_problem() {
    jq -nc --arg path "$1" --args '{path: $path, details: $ARGS.positional}' -- "${@:2}"
}

load_container_mounts() {
    local config="${TEMP_DIRECTORY}/docker-config.json"

    CONTAINER_MOUNTS="${TEMP_DIRECTORY}/docker-mounts"
    [[ -x "${PROJECT_ROOT}/bin/docker-compose" && "$MAGENTO_ROOT" == "${PROJECT_ROOT}"* ]] || return 1
    docker compose version >/dev/null 2>&1 || return 1
    if ! (cd "$PROJECT_ROOT" && bin/docker-compose config --format json) > "$config" 2> "${TEMP_DIRECTORY}/docker-error"; then
        docker_problem "compose.yaml" "cannot be read: $(grep . "${TEMP_DIRECTORY}/docker-error" | tail -n 1)"
        return 1
    fi
    jq -r --arg service "$COMPOSER_SERVICE" '.services[$service].volumes // []
        | sort_by(-(.target | length))[] | [.type, .source // "-", .target] | @tsv' "$config" > "$CONTAINER_MOUNTS"
    [[ -s "$CONTAINER_MOUNTS" ]]
}

check_container_paths() {
    local path
    local host_file
    local link
    local type
    local source
    local target

    while IFS= read -r path; do
        host_file="$(host_path "$path")"
        [[ -e "$host_file" ]] || continue
        link="./${host_file#"${PROJECT_ROOT}/"}:${CONTAINER_ROOT}/${path}:cached"
        while IFS=$'\t' read -r type source target; do
            [[ "${CONTAINER_ROOT}/${path}/" == "${target%/}/"* ]] || continue
            if [[ "$type" != "bind" ]]; then
                docker_problem "$path" "not linked to the container, so Composer does not see your changes" \
                    "add to the volumes in compose.override.yaml or compose.dev.yaml: - ${link}"
            else
                source="${source%/}$(printf '%s' "${CONTAINER_ROOT}/${path}" | cut -c "$((${#target} + 1))-")"
                if [[ ! "$source" -ef "$host_file" ]]; then
                    docker_problem "$path" "linked to another path: ${source#"${PROJECT_ROOT}/"}" \
                        "change it in compose.override.yaml or compose.dev.yaml to: - ${link}"
                fi
            fi
            break
        done < "$CONTAINER_MOUNTS"
    done
}

find_docker_problems() {
    local type
    local source
    local target

    load_container_mounts || return 0
    check_container_paths < <(
        printf 'composer.json\ncomposer.lock\n'
        if [[ $PATCHES_INLINE -eq 0 && "$PATCHES_SOURCE" != /* ]]; then
            printf '%s\n' "$PATCHES_SOURCE"
        fi
        patches_jq '[.[] | select(.kind == "local") | .clean
            | if startswith($root + "/") then $root elif contains("/") then directory else . end] | unique[]' \
            -r --arg root "$PATCHES_ROOT" "$ENTRIES"
    )

    while IFS=$'\t' read -r type source target; do
        if [[ "$type" == "bind" && "$target" == "${CONTAINER_ROOT}/"*patch* && ! -e "$source" ]]; then
            docker_problem "${target#"${CONTAINER_ROOT}/"}" "linked to a path that does not exist: ${source#"${PROJECT_ROOT}/"}" \
                "remove or correct it in compose.override.yaml or compose.dev.yaml"
        fi
    done < "$CONTAINER_MOUNTS"
}

git_strips_carriage_returns() {
    local directory
    local text
    local autocrlf

    directory="$(dirname "$1")"
    git -C "$directory" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
    text="$(git -C "$directory" check-attr text -- "$(basename "$1")" | awk -F ': ' '{print $NF}')"
    case "$text" in
        set|auto)
            return 0
            ;;
        unspecified)
            autocrlf="$(git -C "$directory" config core.autocrlf || true)"
            [[ "$autocrlf" == "true" || "$autocrlf" == "input" ]]
            return
            ;;
    esac
    return 1
}

find_line_ending_problems() {
    local path
    local file

    command -v git >/dev/null 2>&1 || return 0
    while IFS= read -r path; do
        file="$(host_path "$path")"
        [[ -f "$file" ]] || continue
        LC_ALL=C grep -q $'\r' "$file" || continue
        if git_strips_carriage_returns "$file"; then
            docker_problem "$path" "has CRLF lines, but git turns them into LF on commit and the patch stops applying" \
                "add to .gitattributes: *.patch -text"
        fi
    done < <(jq -r '[.[] | select(.kind == "local") | .clean] | unique[]' "$ENTRIES")
}

list_root_patches() {
    if [[ -d "${MAGENTO_ROOT}/${PATCHES_ROOT}" ]]; then
        (cd "$MAGENTO_ROOT" && find "$PATCHES_ROOT" -type f \( -name '*.patch' -o -name '*.diff' \) | LC_ALL=C sort)
    fi
}

load_locked_packages() {
    LOCKED_PACKAGES="${TEMP_DIRECTORY}/locked"
    [[ -f "$COMPOSER_LOCK" ]] || fail "Composer lock file not found: $COMPOSER_LOCK"
    jq -r '(.packages + (."packages-dev" // []))[].name' "$COMPOSER_LOCK" | sort -u > "$LOCKED_PACKAGES"
}

hunk_size() {
    if [[ -n "$1" ]]; then
        printf '%s\n' "$1"
    else
        printf '1\n'
    fi
}

rewrite_patch() {
    local source_patch="$1"
    local prefix="vendor/$2/"
    local target_patch="$3"
    local header_paths="$4"
    local line
    local old_left=0
    local new_left=0
    local old_prefixed=" a/${prefix}"
    local new_prefixed=" b/${prefix}"
    local plain_prefixed=" ${prefix}"

    : > "$header_paths"
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ $old_left -gt 0 || $new_left -gt 0 ]]; then
            case "$line" in
                '\'*)
                    ;;
                '-'*)
                    old_left=$((old_left - 1))
                    ;;
                '+'*)
                    new_left=$((new_left - 1))
                    ;;
                *)
                    old_left=$((old_left - 1))
                    new_left=$((new_left - 1))
                    ;;
            esac
            printf '%s\n' "$line"
            continue
        fi

        if [[ "$line" =~ $HUNK_REGEX ]]; then
            old_left="$(hunk_size "${BASH_REMATCH[2]}")"
            new_left="$(hunk_size "${BASH_REMATCH[4]}")"
            printf '%s\n' "$line"
            continue
        fi

        case "$line" in
            'diff --git '*|'--- '*|'+++ '*|'Binary files '*)
                line="${line//"$old_prefixed"/ a/}"
                line="${line//"$new_prefixed"/ b/}"
                printf '%s\n' "$line" >> "$header_paths"
                ;;
            'rename from '*|'rename to '*|'copy from '*|'copy to '*)
                line="${line/"$plain_prefixed"/ }"
                printf '%s\n' "$line" >> "$header_paths"
                ;;
            'Index: '*)
                printf '%s\n' "$line" >> "$header_paths"
                ;;
        esac
        printf '%s\n' "$line"
    done < "$source_patch" > "$target_patch"
}

foreign_packages() {
    local header_paths="$1"
    local own_package="$2"
    local line
    local candidate

    while IFS= read -r line; do
        while [[ "$line" =~ $VENDOR_PATH_REGEX ]]; do
            candidate="${BASH_REMATCH[3]}"
            if [[ "$candidate" != "$own_package" ]] && grep -Fqx "$candidate" "$LOCKED_PACKAGES"; then
                printf '%s\n' "$candidate"
            fi
            line="${line#*"${BASH_REMATCH[0]}"}"
        done
    done < "$header_paths" | sort -u
}

run_patches_engine() {
    local output_file="$1"
    local stage="${TEMP_DIRECTORY}/stage"
    local index=0
    local path
    local file
    shift

    require_command git
    require_command tar
    [[ -f "$COMPOSER_LOCK" ]] || fail "Composer lock file not found: $COMPOSER_LOCK"

    rm -rf "$stage"
    mkdir -p "${stage}/files"
    cat "${SCRIPT_DIR}/../lib/patches-engine.php" > "${stage}/engine.php"
    cat "$COMPOSER_LOCK" > "${stage}/composer.lock"
    : > "${TEMP_DIRECTORY}/staged"
    while IFS= read -r path; do
        file="$(host_path "$path")"
        [[ -f "$file" ]] || continue
        index=$((index + 1))
        cat "$file" > "${stage}/files/${index}"
        jq -nc --arg key "$path" --arg value "files/${index}" '{key: $key, value: $value}' >> "${TEMP_DIRECTORY}/staged"
    done < <(jq -r '[.[] | select(.kind != "remote") | .clean] | unique[]' "$ENTRIES")

    {
        printf 'composer.json\t%s\n' "$(git hash-object --no-filters "$COMPOSER_JSON")"
        printf 'composer.lock\t%s\n' "$(git hash-object --no-filters "$COMPOSER_LOCK")"
        if [[ $PATCHES_INLINE -eq 0 ]]; then
            printf '%s\t%s\n' "$PATCHES_SOURCE" "$(git hash-object --no-filters "$PATCHES_TARGET")"
        fi
    } > "${TEMP_DIRECTORY}/shared"

    jq -n \
        --slurpfile entries "$ENTRIES" \
        --slurpfile staged "${TEMP_DIRECTORY}/staged" \
        --slurpfile composer "$COMPOSER_JSON" \
        --rawfile shared "${TEMP_DIRECTORY}/shared" '
        ($staged | from_entries) as $files
        | {
            entries: [$entries[0][] | . + {file: $files[.clean]}],
            levels: ($composer[0].extra.patchLevel // {}),
            shared: ($shared | split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: .[1]}) | from_entries)
        }' > "${stage}/input.json"

    COPYFILE_DISABLE=1 tar --no-xattrs -C "$stage" -cf - . | (
        cd "$PROJECT_ROOT"
        bin/clinotty bash -c '
            directory="$(mktemp -d)" || exit 1
            trap '\''rm -rf "$directory"'\'' EXIT
            tar -xf - -C "$directory" && php "$directory/engine.php" "$@"
        ' patches-engine --root="$CONTAINER_ROOT" "$@"
    ) > "$output_file" || fail "Patches were not tested (the containers must be running, see bin/start)"
    jq -e 'type == "array"' "$output_file" >/dev/null 2>&1 || fail "Unexpected output of the patches engine"
}
