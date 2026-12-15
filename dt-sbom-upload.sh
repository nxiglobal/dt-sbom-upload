#!/usr/bin/env bash
# Generates a CycloneDX SBOM of the deployed commit and uploads it to Dependency-Track.
# Usage: dt-sbom-upload.sh <project-name> <environment>, or DT_PROJECT and DT_ENVIRONMENT (for Bitbucket pipes)
# Required env: DT_CUSTOMER, and DT_URL plus DT_API_KEY unless DT_DRY_RUN=1
# Optional env: DT_HOSTER (default mittwald), DT_MAINTENANCE (1|0), DT_TAGS (comma-separated extras),
#   DT_SBOM_EXCLUDES (space-separated syft globs), SYFT_BIN (default: syft on PATH, pinned in the Dockerfile),
#   NXI_DEPLOYER_HOSTNAME, NXI_WEBSITE_URL (set by the deploy job)
# DT_DRY_RUN=1 builds the SBOM and prints tags and component counts without uploading.
set -euo pipefail

# In a Bitbucket after-script the pipe also runs after a failed deployment
if [[ "${BITBUCKET_EXIT_CODE:-0}" != 0 ]]; then
  echo "dt-sbom-upload: deployment failed (exit code $BITBUCKET_EXIT_CODE), no upload" >&2
  exit 0
fi

PROJECT="${1:-${DT_PROJECT:-}}"
ENVIRONMENT_INPUT="${2:-${DT_ENVIRONMENT:-}}"
: "${PROJECT:?project name is required (argument 1 or DT_PROJECT)}"
# One vocabulary across all projects, so tag filters and alert rules work portfolio-wide
case "${ENVIRONMENT_INPUT,,}" in
  development|dev) ENVIRONMENT=dev ;;
  staging|stage|qs|test) ENVIRONMENT=qs ;;
  production|prod|live) ENVIRONMENT=prod ;;
  *) echo "dt-sbom-upload: unknown environment '$ENVIRONMENT_INPUT', no upload" >&2; exit 0 ;;
esac
: "${DT_CUSTOMER:?DT_CUSTOMER is required}"
if [[ "${DT_DRY_RUN:-0}" != 1 ]]; then
  : "${DT_URL:?DT_URL is required}" "${DT_API_KEY:?DT_API_KEY is required}"
fi

cd "$(git rev-parse --show-toplevel)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

SYFT="${SYFT_BIN:-syft}"

# Scan a clean export of the deployed commit, not the build directory with vendor/ and node_modules/
SRC="$WORK/src"
mkdir "$SRC"
git archive HEAD | tar -x -C "$SRC"
# CI workflows and bundled phars never run on the server
EXCLUDES=(--exclude './tests/**' --exclude './.github/**' --exclude './bin/*.phar')
# read -a splits on spaces without glob expansion of patterns like ./tests/e2e/**
read -ra EXTRA <<< "${DT_SBOM_EXCLUDES:-}"
for pattern in "${EXTRA[@]}"; do EXCLUDES+=(--exclude "$pattern"); done
# "-file" drops file entries, they only carry absolute paths of the temp directory
"$SYFT" scan "dir:$SRC" "${EXCLUDES[@]}" --select-catalogers "-file" -q -o "cyclonedx-json=$WORK/bom.json"

# Symfony AssetMapper: syft does not read importmap.php and assets/vendor/ is not committed
if [[ -f "$SRC/importmap.php" ]] && command -v php >/dev/null; then
  php -r '
    $packages = [];
    foreach (require $argv[1] as $import => $entry) {
        if (!isset($entry["version"])) {
            continue; // local file, no package
        }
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
  ' "$SRC/importmap.php" > "$WORK/importmap.json"
  jq --slurpfile js "$WORK/importmap.json" '.components += $js[0]' "$WORK/bom.json" > "$WORK/bom.merged.json"
  mv "$WORK/bom.merged.json" "$WORK/bom.json"
fi

# Tags: <key>:<value> is a naming convention only, Dependency-Track treats a tag as a plain name
# Input is a 0/1 flag like DT_DRY_RUN, the tag stays readable in the UI and in alert rules
case "${DT_MAINTENANCE:-}" in
  1) MAINTENANCE=ja ;;
  0) MAINTENANCE=nein ;;
  "") MAINTENANCE=unbekannt ;;
  *) echo "dt-sbom-upload: DT_MAINTENANCE must be 0 or 1, got '$DT_MAINTENANCE', tagging wartung:unbekannt" >&2
     MAINTENANCE=unbekannt ;;
esac
TAGS=("kunde:$DT_CUSTOMER" "env:$ENVIRONMENT" "hoster:${DT_HOSTER:-mittwald}" "wartung:$MAINTENANCE")
# First match wins: Drupal and Shopware also ship symfony/* packages
FRAMEWORK_TAGS="$(jq -r 'first(
    ("drupal/core:drupal", "shopware/core:shopware", "statamic/cms:statamic", "laravel/framework:laravel", "symfony/framework-bundle:symfony") as $c
    | ($c | split(":")) as [$pkg, $fw]
    | .components[] | select((.purl // "") | startswith("pkg:composer/\($pkg)@"))
    | "framework:\($fw) \($fw):\(.version | ltrimstr("v") | split(".")[:2] | join("."))"
  ) // empty' "$WORK/bom.json")"
read -ra FT <<< "$FRAMEWORK_TAGS"
TAGS+=("${FT[@]}")
# PHP comes from the repo (platform config or DDEV), it is not read from the server
PHP_VERSION="$(jq -r '.config.platform.php // empty' "$SRC/composer.json" 2>/dev/null || true)"
if [[ -z "$PHP_VERSION" && -f "$SRC/.ddev/config.yaml" ]]; then
  PHP_VERSION="$(sed -n 's/^php_version: *"\{0,1\}\([0-9.]*\).*/\1/p' "$SRC/.ddev/config.yaml")"
fi
[[ -n "$PHP_VERSION" ]] && TAGS+=("php:$(cut -d. -f1-2 <<< "$PHP_VERSION")")
SERVER="${NXI_DEPLOYER_HOSTNAME:-}"
# mittwald SSH hosts are ssh.<cluster>.project.host, the cluster is what an incident names
[[ "$SERVER" =~ ^ssh\.([^.]+)\.project\.host$ ]] && SERVER="${BASH_REMATCH[1]}"
[[ -n "$SERVER" ]] && TAGS+=("server:$SERVER")
IFS=',' read -ra EXTRA_TAGS <<< "${DT_TAGS:-}"
for tag in "${EXTRA_TAGS[@]}"; do [[ -n "${tag// }" ]] && TAGS+=("${tag// }"); done
TAGS=("${TAGS[@],,}")

VCS_URL="${BITBUCKET_GIT_HTTP_ORIGIN:-${CI_PROJECT_URL:-}}"
[[ -n "${GITHUB_REPOSITORY:-}" ]] && VCS_URL="${GITHUB_SERVER_URL:-https://github.com}/$GITHUB_REPOSITORY"
DESCRIPTION="Deploy $(git describe --tags --exact-match 2>/dev/null || git rev-parse --short HEAD), $(date -u '+%F %H:%M') UTC"

if [[ "${DT_DRY_RUN:-0}" == 1 ]]; then
  echo "project: $PROJECT / $ENVIRONMENT (parent $DT_CUSTOMER)"
  echo "tags: ${TAGS[*]}"
  echo "description: $DESCRIPTION, vcs: $VCS_URL, website: ${NXI_WEBSITE_URL:-}"
  jq -c '[.components[] | (.purl // "none") | split("/")[0]] | group_by(.) | map({(.[0]): length}) | add' "$WORK/bom.json"
  exit 0
fi

PROJECT_UUID="$(curl -fsS -X POST "$DT_URL/api/v1/bom" \
  -H "X-Api-Key: $DT_API_KEY" \
  -F autoCreate=true \
  -F parentName="$DT_CUSTOMER" \
  -F projectName="$PROJECT" \
  -F projectVersion="$ENVIRONMENT" \
  -F projectTags="$(IFS=,; echo "${TAGS[*]}")" \
  -F bom=@"$WORK/bom.json" | jq -r '.projectUuid')"

# projectTags only applies when the project is created; keep tags, links and deployed state current
jq -n --arg description "$DESCRIPTION" --arg vcs "$VCS_URL" --arg website "${NXI_WEBSITE_URL:-}" '{
    description: $description,
    tags: ($ARGS.positional | map({name: .})),
    externalReferences: ([{type: "vcs", url: $vcs}, {type: "website", url: $website}] | map(select(.url != "")))
  }' --args "${TAGS[@]}" \
  | curl -fsS -X PATCH "$DT_URL/api/v1/project/$PROJECT_UUID" \
      -H "X-Api-Key: $DT_API_KEY" -H "Content-Type: application/json" --data-binary @- >/dev/null
echo "dt-sbom-upload: $PROJECT / $ENVIRONMENT uploaded, tags: ${TAGS[*]}"
