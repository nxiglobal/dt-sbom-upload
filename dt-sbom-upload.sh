#!/usr/bin/env bash
#
# dt-sbom-upload.sh - report the deployed commit of a repository to Dependency-Track.
#
# Generates a CycloneDX SBOM of the committed source (not the build directory), uploads it
# to Dependency-Track v5 below a parent project, and keeps tags, links and the description of
# the project current. Meant to run as the last step of a deployment; it never needs to fail
# one, so an unknown environment or a failed deployment ends with exit 0 and no upload.
#
# Usage:
#   dt-sbom-upload.sh <project-name> <environment>
#   DT_PROJECT=<project-name> DT_ENVIRONMENT=<environment> dt-sbom-upload.sh
#     The second form exists for Bitbucket pipes, which cannot pass arguments.
#
# Arguments:
#   project-name   Project name in Dependency-Track, usually the repository name.
#   environment    Environment name as the CI knows it, see normalize_environment().
#
# Environment:
#   DT_CUSTOMER            Required. Customer slug, becomes the customer tag.
#   DT_PARENT              Name of the parent project, which must already exist. Default DT_CUSTOMER;
#                          set it when the parent has a display name, e.g. "ACME Corp" for slug acme.
#   DT_URL, DT_API_KEY     Required unless DT_DRY_RUN=1. Base URL and API key of a service account
#                          with BOM_UPLOAD, PROJECT_CREATION_UPLOAD, VIEW_PORTFOLIO and
#                          PORTFOLIO_MANAGEMENT_UPDATE.
#   DT_MAINTENANCE         1 or 0, becomes the tag maintenance:yes or maintenance:no.
#   DT_HOSTER              Value of the hosting tag, default mittwald.
#   DT_TAGS                Extra tags, comma-separated.
#   DT_SBOM_EXCLUDES       Extra syft exclude globs, space-separated.
#   DT_DRY_RUN             1 builds the SBOM and prints tags and component counts, no upload.
#   SYFT_BIN               syft binary, default syft on PATH (pinned in the Dockerfile).
#   DT_SERVER              Server of the deployment, becomes the server tag, see server_name().
#   DT_WEBSITE_URL         Public URL of the deployment, becomes the "website" external reference.
#   BITBUCKET_EXIT_CODE    Exit code of the deployment step when run in a Bitbucket after-script.
#   GITHUB_SERVER_URL, GITHUB_REPOSITORY, BITBUCKET_GIT_HTTP_ORIGIN, CI_PROJECT_URL
#                          Read to build the "vcs" external reference.
#
# Exit status:
#   0  Uploaded, dry run done, or skipped on purpose (failed deployment, unknown environment).
#   1  Missing required input, or syft, the upload or the PATCH failed.

set -euo pipefail

#######################################
# Writes a message to stderr, prefixed with the script name.
# Arguments:
#   Message words.
# Outputs:
#   The message on stderr.
#######################################
log() {
  echo "dt-sbom-upload: $*" >&2
}

#######################################
# Maps the environment name of the CI to the shared vocabulary dev, staging and prod.
# One vocabulary across all projects lets tag filters, the parent collection (env:prod)
# and alert rules work portfolio-wide, whatever the pipelines call their environments.
# Arguments:
#   Environment name from the CI, case-insensitive.
# Outputs:
#   dev, staging or prod on stdout.
# Returns:
#   0 if the name is known, 1 otherwise.
#######################################
normalize_environment() {
  case "${1,,}" in
    development|dev) echo dev ;;
    staging|stage|qs|test) echo staging ;;
    production|prod|live) echo prod ;;
    *) return 1 ;;
  esac
}

#######################################
# Translates the maintenance contract flag into the value of the maintenance: tag.
# The input is a 0/1 flag like DT_DRY_RUN; the tag value stays readable in the UI and in
# alert rules. A wrong value does not stop the upload: the inventory matters more than the tag.
# Globals:
#   DT_MAINTENANCE (read)
# Outputs:
#   yes, no or unknown on stdout; a warning on stderr for values other than 0, 1 or empty.
#######################################
maintenance_value() {
  case "${DT_MAINTENANCE:-}" in
    1) echo yes ;;
    0) echo no ;;
    "") echo unknown ;;
    *)
      log "DT_MAINTENANCE must be 0 or 1, got '$DT_MAINTENANCE', tagging maintenance:unknown"
      echo unknown
      ;;
  esac
}

#######################################
# Scans the exported source with syft and writes a CycloneDX SBOM.
# Syft leaves out Composer and npm dev packages by itself. Tests, CI workflows and bundled
# phars never run on the server and are excluded; without the .github exclude GitHub Actions
# show up as pkg:github, without the phar exclude bin/composer.phar as pkg:generic.
# Globals:
#   SYFT_BIN, DT_SBOM_EXCLUDES (read)
# Arguments:
#   Source directory to scan.
#   Path of the SBOM to write.
#######################################
build_sbom() {
  local src="$1" bom="$2"
  local excludes=(--exclude './tests/**' --exclude './.github/**' --exclude './bin/*.phar')
  local extra pattern
  # read -a splits on spaces without glob expansion of patterns like ./tests/e2e/**
  read -ra extra <<< "${DT_SBOM_EXCLUDES:-}"
  for pattern in "${extra[@]}"; do
    excludes+=(--exclude "$pattern")
  done
  # "-file" drops file entries, they only carry absolute paths of the temp directory
  "${SYFT_BIN:-syft}" scan "dir:$src" "${excludes[@]}" --select-catalogers "-file" -q \
    -o "cyclonedx-json=$bom"
}

#######################################
# Adds the packages of a Symfony AssetMapper importmap.php to the SBOM as pkg:npm components.
# Syft does not read importmap.php, and assets/vendor/ with the downloaded files is not
# committed, so without this step these packages are missing. Local entries (no "version")
# are skipped; a package imported through several paths is listed once.
# Does nothing if the repository has no importmap.php or php is not installed.
# Arguments:
#   Source directory that may contain importmap.php.
#   Path of the SBOM, updated in place.
#######################################
add_importmap_components() {
  local src="$1" bom="$2"
  if [[ ! -f "$src/importmap.php" ]] || ! command -v php >/dev/null; then
    return 0
  fi
  php -r '
    $packages = [];
    foreach (require $argv[1] as $import => $entry) {
        if (!isset($entry["version"])) {
            continue; // local file, no package
        }
        // "@scope/name/path" or "name/path": the package name without the path
        $parts = explode("/", $entry["package_specifier"] ?? $import);
        $name = str_starts_with($parts[0], "@") ? $parts[0]."/".$parts[1] : $parts[0];
        $packages[$name."@".$entry["version"]] = [$name, $entry["version"]];
    }
    $components = [];
    foreach ($packages as [$name, $version]) {
        $purl = "pkg:npm/".str_replace("@", "%40", $name)."@".$version;
        [$group, $short] = str_contains($name, "/") ? explode("/", $name, 2) : [null, $name];
        $components[] = array_filter(["type" => "library", "bom-ref" => $purl, "group" => $group, "name" => $short, "version" => $version, "purl" => $purl]);
    }
    echo json_encode($components);
  ' "$src/importmap.php" > "$bom.importmap.json"
  jq --slurpfile js "$bom.importmap.json" '.components += $js[0]' "$bom" > "$bom.merged.json"
  mv "$bom.merged.json" "$bom"
}

#######################################
# Derives the framework tags from the SBOM, e.g. "framework:symfony symfony:8.1".
# The first match in the list wins: Drupal and Shopware also ship symfony/* packages, so the
# more specific framework comes first.
# Arguments:
#   Path of the SBOM.
# Outputs:
#   Two space-separated tags on stdout, or nothing if no known framework is found.
#######################################
framework_tags() {
  jq -r 'first(
      ("drupal/core:drupal", "shopware/core:shopware", "statamic/cms:statamic", "laravel/framework:laravel", "symfony/framework-bundle:symfony") as $c
      | ($c | split(":")) as [$pkg, $fw]
      | .components[] | select((.purl // "") | startswith("pkg:composer/\($pkg)@"))
      | "framework:\($fw) \($fw):\(.version | ltrimstr("v") | split(".")[:2] | join("."))"
    ) // empty' "$1"
}

#######################################
# Reads the PHP version of the repository as major.minor.
# Source is config.platform.php in composer.json, else php_version in .ddev/config.yaml.
# This is the state of the repository, not of the server: if the two differ, the tag is wrong.
# Arguments:
#   Source directory.
# Outputs:
#   The version, e.g. 8.4, on stdout, or nothing if neither file names one.
#######################################
php_version() {
  local src="$1" version
  version="$(jq -r '.config.platform.php // empty' "$src/composer.json" 2>/dev/null || true)"
  if [[ -z "$version" && -f "$src/.ddev/config.yaml" ]]; then
    version="$(sed -n 's/^php_version: *"\{0,1\}\([0-9.]*\).*/\1/p' "$src/.ddev/config.yaml")"
  fi
  if [[ -n "$version" ]]; then
    cut -d. -f1-2 <<< "$version"
  fi
}

#######################################
# Names the server of the deployment.
# mittwald SSH hosts look like ssh.<cluster>.project.host; the cluster is what an incident
# report names, so only the cluster is kept. Other values are used as they are.
# Globals:
#   DT_SERVER (read)
# Outputs:
#   The server name on stdout, or an empty line if the variable is empty.
#######################################
server_name() {
  local server="${DT_SERVER:-}"
  if [[ "$server" =~ ^ssh\.([^.]+)\.project\.host$ ]]; then
    server="${BASH_REMATCH[1]}"
  fi
  echo "$server"
}

#######################################
# Collects all project tags into the global array TAGS.
# Tags follow the naming convention <key>:<value>; Dependency-Track treats a tag as a plain
# name and filters on the exact string, so all tags are lowercased.
# Globals:
#   ENVIRONMENT, DT_CUSTOMER, DT_HOSTER, DT_TAGS (read)
#   TAGS (written)
# Arguments:
#   Source directory.
#   Path of the SBOM.
#######################################
collect_tags() {
  local src="$1" bom="$2"
  local framework php server tag
  local -a framework_list extra
  TAGS=("customer:$DT_CUSTOMER" "env:$ENVIRONMENT" "hosting:${DT_HOSTER:-mittwald}" "maintenance:$(maintenance_value)")

  framework="$(framework_tags "$bom")"
  read -ra framework_list <<< "$framework"
  TAGS+=("${framework_list[@]}")

  php="$(php_version "$src")"
  if [[ -n "$php" ]]; then
    TAGS+=("php:$php")
  fi

  server="$(server_name)"
  if [[ -n "$server" ]]; then
    TAGS+=("server:$server")
  fi

  # Free tags from DT_TAGS; blanks inside a tag are dropped, empty entries skipped
  IFS=',' read -ra extra <<< "${DT_TAGS:-}"
  for tag in "${extra[@]}"; do
    if [[ -n "${tag// }" ]]; then
      TAGS+=("${tag// }")
    fi
  done

  TAGS=("${TAGS[@],,}")
}

#######################################
# Builds the repository URL for the "vcs" external reference from the CI variables.
# GitHub Actions wins over Bitbucket Pipelines and GitLab CI if several are set.
# Globals:
#   GITHUB_SERVER_URL, GITHUB_REPOSITORY, BITBUCKET_GIT_HTTP_ORIGIN, CI_PROJECT_URL (read)
# Outputs:
#   The URL on stdout, or an empty line outside a known CI.
#######################################
vcs_url() {
  if [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
    echo "${GITHUB_SERVER_URL:-https://github.com}/$GITHUB_REPOSITORY"
  else
    echo "${BITBUCKET_GIT_HTTP_ORIGIN:-${CI_PROJECT_URL:-}}"
  fi
}

#######################################
# Uploads the SBOM. Creates the project below the parent if it does not exist yet.
# Globals:
#   DT_URL, DT_API_KEY, PARENT, PROJECT, ENVIRONMENT, TAGS (read)
# Arguments:
#   Path of the SBOM.
# Outputs:
#   The UUID of the project on stdout.
# Returns:
#   Non-zero if the request fails, e.g. 404 when the parent project does not exist.
#######################################
upload_bom() {
  local bom="$1" tag_list
  tag_list="$(IFS=,; echo "${TAGS[*]}")"
  curl -fsS -X POST "$DT_URL/api/v1/bom" \
    -H "X-Api-Key: $DT_API_KEY" \
    -F autoCreate=true \
    -F parentName="$PARENT" \
    -F projectName="$PROJECT" \
    -F projectVersion="$ENVIRONMENT" \
    -F projectTags="$tag_list" \
    -F bom=@"$bom" \
    | jq -r '.projectUuid'
}

#######################################
# Sets tags, external references and description of the project.
# projectTags of the upload only applies when the project is created; without this PATCH a
# PHP update or a server move would leave the old tag in place. The description names the
# deployed tag or commit and the time, so triage shows whether a fix is live.
# Globals:
#   DT_URL, DT_API_KEY, TAGS, DT_WEBSITE_URL (read)
# Arguments:
#   UUID of the project.
#   Description text.
#   Repository URL, may be empty.
#######################################
update_project() {
  local uuid="$1" description="$2" vcs="$3"
  jq -n --arg description "$description" --arg vcs "$vcs" --arg website "${DT_WEBSITE_URL:-}" '{
      description: $description,
      tags: ($ARGS.positional | map({name: .})),
      externalReferences: ([{type: "vcs", url: $vcs}, {type: "website", url: $website}] | map(select(.url != "")))
    }' --args "${TAGS[@]}" \
    | curl -fsS -X PATCH "$DT_URL/api/v1/project/$uuid" \
        -H "X-Api-Key: $DT_API_KEY" -H "Content-Type: application/json" --data-binary @- >/dev/null
}

#######################################
# Prints what an upload would send, and the number of components per package type.
# Globals:
#   PROJECT, ENVIRONMENT, PARENT, TAGS, DT_WEBSITE_URL (read)
# Arguments:
#   Path of the SBOM.
#   Description text.
#   Repository URL.
# Outputs:
#   Project, tags, description and links, then counts as JSON, e.g. {"pkg:composer":123}.
#######################################
print_dry_run() {
  local bom="$1" description="$2" vcs="$3"
  echo "project: $PROJECT / $ENVIRONMENT (parent $PARENT)"
  echo "tags: ${TAGS[*]}"
  echo "description: $description, vcs: $vcs, website: ${DT_WEBSITE_URL:-}"
  jq -c '[.components[] | (.purl // "none") | split("/")[0]] | group_by(.) | map({(.[0]): length}) | add' "$bom"
}

#######################################
# Checks the input, builds the SBOM and uploads it, or prints it in a dry run.
# Globals:
#   PROJECT, ENVIRONMENT, PARENT, WORK, TAGS (written; WORK stays global for the cleanup trap)
#   BITBUCKET_EXIT_CODE, DT_PROJECT, DT_ENVIRONMENT, DT_CUSTOMER, DT_PARENT, DT_URL,
#   DT_API_KEY, DT_DRY_RUN (read)
# Arguments:
#   Project name and environment, see the usage at the top.
#######################################
main() {
  # In a Bitbucket after-script the pipe also runs after a failed deployment
  if [[ "${BITBUCKET_EXIT_CODE:-0}" != 0 ]]; then
    log "deployment failed (exit code $BITBUCKET_EXIT_CODE), no upload"
    exit 0
  fi

  PROJECT="${1:-${DT_PROJECT:-}}"
  local environment_input="${2:-${DT_ENVIRONMENT:-}}"
  : "${PROJECT:?project name is required (argument 1 or DT_PROJECT)}"
  if ! ENVIRONMENT="$(normalize_environment "$environment_input")"; then
    log "unknown environment '$environment_input', no upload"
    exit 0
  fi
  : "${DT_CUSTOMER:?DT_CUSTOMER is required}"
  # The parent keeps its display name, the customer tag stays a filterable slug
  PARENT="${DT_PARENT:-$DT_CUSTOMER}"
  if [[ "${DT_DRY_RUN:-0}" != 1 ]]; then
    : "${DT_URL:?DT_URL is required}" "${DT_API_KEY:?DT_API_KEY is required}"
  fi

  cd "$(git rev-parse --show-toplevel)"
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT

  # Scan a clean export of the deployed commit, not the build directory with vendor/ and node_modules/
  local src="$WORK/src" bom="$WORK/bom.json"
  mkdir "$src"
  git archive HEAD | tar -x -C "$src"
  build_sbom "$src" "$bom"
  add_importmap_components "$src" "$bom"
  collect_tags "$src" "$bom"

  local description vcs
  description="Deploy $(git describe --tags --exact-match 2>/dev/null || git rev-parse --short HEAD), $(date -u '+%F %H:%M') UTC"
  vcs="$(vcs_url)"

  if [[ "${DT_DRY_RUN:-0}" == 1 ]]; then
    print_dry_run "$bom" "$description" "$vcs"
    exit 0
  fi

  local uuid
  uuid="$(upload_bom "$bom")"
  update_project "$uuid" "$description" "$vcs"
  echo "dt-sbom-upload: $PROJECT / $ENVIRONMENT uploaded, tags: ${TAGS[*]}"
}

main "$@"
