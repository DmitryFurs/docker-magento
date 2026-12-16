#!/usr/bin/env bash
# shellcheck source=patches.sh
source "$(dirname "${BASH_SOURCE[0]}")/patches.sh"

DEFAULT_ARTIFACTS_FOLDER="lib/artifacts"
ARCHIVE_METADATA_REGEX='(^|/)(__MACOSX|\.DS_Store)(/|$)|(^|/)\._'
ARTIFACTS_JQ='
    def locked_artifacts:
        [(.packages // []) + (."packages-dev" // []) | .[]
            | select((.dist.type // "") | IN("zip", "tar"))
            | select((.dist.url // "") | is_remote | not)
            | {name, version, url: (.dist.url | clean_path), shasum: (.dist.shasum // "")}];
    def archive_extension:
        if test("\\.tar\\.gz$"; "i") then .[-6:] else (split(".") | last) end;
    def plain_version: ascii_downcase | ltrimstr("v");
    def expected_path:
        (.name | ascii_downcase) as $name
        | ($name | split("/")[0]) as $vendor
        | .folder + (if (.folder | split("/") | last) == $vendor then "" else "/" + $vendor end)
            + "/" + ($name | gsub("/"; "-")) + "-" + (.version | plain_version) + "." + (.file | archive_extension);
    def file_version:
        (.name | ascii_downcase | gsub("/"; "-") + "-") as $prefix
        | (.file | split("/") | last | ascii_downcase | sub("\\.(tar\\.gz|zip|tar|tgz|gz)$"; "")) as $base
        | if ($base | startswith($prefix)) then ($base | ltrimstr($prefix) | select(test("^v?[0-9]"))) else empty end;
'

init_temp_directory() {
    if [[ -n "${TEMP_DIRECTORY:-}" ]]; then
        return 0
    fi
    TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/$(basename "$0").XXXXXX")"
    trap 'rm -rf "$TEMP_DIRECTORY"' EXIT
}

artifacts_jq() {
    local program="$1"
    shift

    patches_jq "${ARTIFACTS_JQ}${program}" "$@"
}

load_artifacts() {
    require_command jq
    require_command unzip
    require_command tar
    if [[ -z "${MAGENTO_ROOT:-}" ]]; then
        find_magento_root "${1:-}"
    fi
    init_temp_directory
    ARTIFACT_FOLDERS="${TEMP_DIRECTORY}/artifact-folders"
    patches_jq '[.repositories // [] | .[] | objects | select(.type == "artifact") | .url | strings | clean_path
        | select(. != "")] | unique[]' -r "$COMPOSER_JSON" > "$ARTIFACT_FOLDERS"
    LOCKED_ARTIFACTS="${TEMP_DIRECTORY}/locked-artifacts.json"
    if [[ -f "$COMPOSER_LOCK" ]]; then
        artifacts_jq 'locked_artifacts' "$COMPOSER_LOCK" > "$LOCKED_ARTIFACTS"
    else
        printf '[]\n' > "$LOCKED_ARTIFACTS"
    fi
}

default_artifact_folder() {
    if [[ -s "$ARTIFACT_FOLDERS" ]]; then
        head -n 1 "$ARTIFACT_FOLDERS"
    else
        printf '%s\n' "$DEFAULT_ARTIFACTS_FOLDER"
    fi
}

file_sha1() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 1 "$1" | cut -d ' ' -f 1
    else
        sha1sum "$1" | cut -d ' ' -f 1
    fi
}

archive_type() {
    local lower
    lower="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    case "$lower" in
        *.zip) printf 'zip\n' ;;
        *.tar|*.gz|*.tgz) printf 'tar\n' ;;
        *) return 1 ;;
    esac
}

archive_entries() {
    if [[ "$(archive_type "$1")" == zip ]]; then
        unzip -Z1 "$1" 2>/dev/null
    else
        tar -tf "$1" 2>/dev/null
    fi
}

archive_read() {
    if [[ "$(archive_type "$1")" == zip ]]; then
        unzip -p "$1" "$2" 2>/dev/null
    else
        tar -xOf "$1" "$2" 2>/dev/null
    fi
}

archive_composer_json() {
    local archive="$1"
    local entries
    local top

    entries="$(archive_entries "$archive")" || {
        printf 'cannot be opened\n' >&2
        return 1
    }
    entries="$(grep -Ev "$ARCHIVE_METADATA_REGEX" <<< "$entries" || true)"
    for top in composer.json ./composer.json; do
        if grep -qxF "$top" <<< "$entries"; then
            archive_read "$archive" "$top"
            return
        fi
    done
    top="$(awk -F/ '{ sub(/^\.\//, "") } NF > 0 && $1 != "" { print $1 (NF > 1 ? "/" : "") }' <<< "$entries" | sort -u)"
    if [[ "$(grep -c . <<< "$top")" -eq 1 && "$top" == */ ]]; then
        for top in "${top}composer.json" "./${top}composer.json"; do
            if grep -qxF "$top" <<< "$entries"; then
                archive_read "$archive" "$top"
                return
            fi
        done
    fi
    printf 'has no composer.json at the top level or in its only top folder\n' >&2
    return 1
}

archive_record() {
    local folder="$1"
    local file="$2"
    local json
    local error

    if json="$(archive_composer_json "$(host_path "$file")" 2> "${TEMP_DIRECTORY}/archive-error")"; then
        if jq -e 'type == "object"' <<< "$json" >/dev/null 2>&1; then
            jq -c --arg folder "$folder" --arg file "$file" --arg sha "$(file_sha1 "$(host_path "$file")")" '
                {folder: $folder, file: $file, sha: $sha, error: null,
                    name: (.name | if type == "string" then . else null end),
                    version: (.version | if type == "string" then . elif type == "number" then tostring else null end)}
            ' <<< "$json"
            return
        fi
        error="has a composer.json that is not valid JSON"
    else
        error="$(cat "${TEMP_DIRECTORY}/archive-error")"
    fi
    jq -nc --arg folder "$folder" --arg file "$file" --arg error "$error" \
        '{folder: $folder, file: $file, sha: null, error: $error, name: null, version: null}'
}

scan_artifacts() {
    local folder
    local host_folder
    local file
    local records="${TEMP_DIRECTORY}/archives.jsonl"

    ARCHIVES="${TEMP_DIRECTORY}/archives.json"
    : > "$records"
    while IFS= read -r folder; do
        host_folder="$(host_path "$folder")"
        [[ -d "$host_folder" ]] || continue
        while IFS= read -r -d '' file; do
            archive_record "$folder" "${folder}/${file#"${host_folder}/"}" >> "$records"
        done < <(find -L "$host_folder" -type f \( -iname '*.zip' -o -iname '*.tar' -o -iname '*.gz' -o -iname '*.tgz' \) \
            -print0 | LC_ALL=C sort -z)
    done < "$ARTIFACT_FOLDERS"
    jq -s 'group_by(.file) | map(min_by(.folder | length)) | sort_by(.file)' "$records" > "$ARCHIVES"
}

artifacts_report() {
    local docker_problems="${TEMP_DIRECTORY}/artifact-docker-problems"

    : > "$docker_problems"
    if load_container_mounts > "$docker_problems"; then
        check_container_paths >> "$docker_problems" < <(
            printf 'composer.json\ncomposer.lock\n'
            cat "$ARTIFACT_FOLDERS"
        )
    fi
    ARTIFACTS_REPORT="${TEMP_DIRECTORY}/artifacts-report.json"
    # shellcheck disable=SC2016
    artifacts_jq '
        def problem($status; $path; $details): {status: $status, path: $path, details: $details};
        ($composer[0] | [(.require // {}), (."require-dev" // {}) | keys[]]) as $required
        | ($locked[0] | map({key: .url, value: .}) | from_entries) as $byUrl
        | ($lock[0] | if . == null then null else [(.packages // []) + (."packages-dev" // []) | .[]
            | {key: .name, value: .}] | from_entries end) as $lockByName
        | . as $archives
        | [$docker[] | problem("docker"; .path; .details)]
        + [$folders[] | select(. != "") as $folder
            | if ($exists | index($folder)) == null then
                problem("no-folder"; $folder + "/"; ["the artifact repository folder does not exist, so every Composer command fails"])
            else
                ($folders[] | select(. as $outer | $folder | startswith($outer + "/"))) as $outer
                | problem("nested"; $folder + "/"; ["inside the artifact folder " + $outer + "/, so Composer reads these archives twice"])
            end]
        + [$archives[] | . as $archive
            | if .error != null then problem("unreadable"; .file; [.error + ", so Composer skips it"])
            elif .name == null then problem("invalid"; .file; ["composer.json has no name, so every Composer command fails"])
            elif .version == null then problem("invalid"; .file; ["composer.json has no version, so every Composer command fails"])
            elif (.file | archive_extension) != (.file | archive_extension | ascii_downcase) then
                problem("bad-extension"; .file; ["Composer accepts only lower-case extensions, so every Composer command fails"])
            else
                ($byUrl[.file]) as $entry
                | (.name | ascii_downcase) as $name
                | [file_version] as $fileVersion
                | (if $fileVersion != [] and ($fileVersion[0] | plain_version) != (.version | plain_version) then
                    [problem("wrong-version"; .file; ["the file name says " + $fileVersion[0] + ", composer.json says " + .version,
                        "expected " + expected_path])]
                  elif .file != expected_path then [problem("misplaced"; .file; [$name + " " + .version + ", expected " + expected_path])]
                  else [] end)
                + (if $lockByName == null then []
                    elif $entry != null then
                        (if $entry.shasum != "" and $entry.shasum != $archive.sha then
                            [problem("changed"; .file; ["differs from the archive in composer.lock, so bin/composer install fails",
                                "run bin/composer update " + $name + " if the new archive is intended"])]
                        else [] end)
                    elif ($lockByName[$name] == null) and ($required | index($name)) != null then
                        [problem("not-locked"; .file; [$name + " is required in composer.json, but not in composer.lock",
                            "run bin/composer update " + $name])]
                    elif $lockByName[$name] == null then
                        [problem("unused"; .file; [$name + " is not in composer.lock"])]
                    else
                        [problem("unused"; .file; ["composer.lock has " + $name + " " + $lockByName[$name].version
                            + " from " + ($lockByName[$name].dist.url // $lockByName[$name].source.url // "another source")])]
                    end)
                | .[]
            end]
        + [$locked[0][] | select(.url as $url | $exists_files | index($url) | not)
            | problem("missing"; .url; [.name + " " + .version + " is locked from this archive, but it does not exist,"
                + " so bin/composer install fails"])]
    ' --slurpfile docker "$docker_problems" --slurpfile composer "$COMPOSER_JSON" \
        --slurpfile locked "$LOCKED_ARTIFACTS" \
        --slurpfile lock <(if [[ -f "$COMPOSER_LOCK" ]]; then cat "$COMPOSER_LOCK"; else printf 'null\n'; fi) \
        --argjson folders "$(jq -R . "$ARTIFACT_FOLDERS" | jq -s .)" \
        --argjson exists "$(existing_artifact_folders | jq -R . | jq -s .)" \
        --argjson exists_files "$(existing_locked_files | jq -R . | jq -s .)" \
        "$ARCHIVES" > "$ARTIFACTS_REPORT"
}

existing_artifact_folders() {
    local folder
    while IFS= read -r folder; do
        if [[ -d "$(host_path "$folder")" ]]; then
            printf '%s\n' "$folder"
        fi
    done < "$ARTIFACT_FOLDERS"
}

existing_locked_files() {
    local file
    while IFS= read -r file; do
        if [[ -f "$(host_path "$file")" ]]; then
            printf '%s\n' "$file"
        fi
    done < <(jq -r '.[].url' "$LOCKED_ARTIFACTS")
}

empty_artifact_folders() {
    local folder
    local directory
    local last
    while IFS= read -r folder; do
        [[ "$folder" != /* && "$folder" != ..* && "$folder" != . && -d "${MAGENTO_ROOT}/${folder}" ]] || continue
        last=""
        while IFS= read -r directory; do
            if [[ -n "$last" && "$directory" == "$last/"* ]]; then
                continue
            fi
            if folder_is_empty "$directory"; then
                printf '%s\n' "$directory"
                last="$directory"
            fi
        done < <(cd "$MAGENTO_ROOT" && find "$folder" -mindepth 1 -type d | LC_ALL=C sort)
    done < "$ARTIFACT_FOLDERS"
    return 0
}

artifact_file_name() {
    printf '%s-%s.zip\n' "${1//\//-}" "$2"
}
