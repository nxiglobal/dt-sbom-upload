# dt-sbom-upload

Docker image that reports the deployed state of a repository as a CycloneDX SBOM to [Dependency-Track](https://dependencytrack.org/) v5. It runs as the last step of a deployment in GitHub Actions, Bitbucket Pipelines or GitLab CI and replaces a copy of the upload script in every project.

## What it does

1. Scans `git archive HEAD` with [Syft](https://github.com/anchore/syft), not the build directory, so `vendor/` and `node_modules/` stay out. Syft omits Composer and npm dev packages by itself. `./tests/**`, `./.github/**` and `./bin/*.phar` are excluded.
2. Adds the packages of a Symfony AssetMapper `importmap.php` as `pkg:npm` components. Syft does not read that file.
3. Uploads the SBOM with `autoCreate=true` below the parent project of the customer, with the environment as project version.
4. Sends `PATCH /api/v1/project/{uuid}` with the full tag list, the repository and website links and a description `Deploy <tag or commit>, <time> UTC`. Tags passed on upload only apply when the project is created.

The environment name from the CI is normalized:

| CI environment | Version and tag |
| --- | --- |
| development, dev | `dev`, `env:dev` |
| staging, stage, qs, test | `staging`, `env:staging` |
| production, prod, live | `prod`, `env:prod` |
| anything else | no upload, warning, exit 0 |

Tags follow a `key:value` naming convention (Dependency-Track treats a tag as a plain name). They are lowercase:

| Tag | Source |
| --- | --- |
| `customer:<slug>` | `DT_CUSTOMER` |
| `env:<dev\|staging\|prod>` | environment, see above |
| `framework:<name>`, `<framework>:<major.minor>` | SBOM, first match of `drupal/core`, `shopware/core`, `statamic/cms`, `laravel/framework`, `symfony/framework-bundle` |
| `php:<major.minor>` | `config.platform.php` in `composer.json`, else `php_version` in `.ddev/config.yaml` |
| `hosting:<name>` | `DT_HOSTER`, default `mittwald` |
| `server:<name>` | `DT_SERVER`, for a mittwald SSH host `ssh.<cluster>.project.host` the cluster |
| `maintenance:<yes\|no\|unknown>` (maintenance contract) | `DT_MAINTENANCE` `1` or `0`, empty or anything else gives `unknown` |
| any | `DT_TAGS`, comma-separated |

## Configuration

| Variable | Required | Content |
| --- | --- | --- |
| argument 1 or `DT_PROJECT` | yes | project name in Dependency-Track, usually the repository name |
| argument 2 or `DT_ENVIRONMENT` | yes | environment name from the CI |
| `DT_URL` | yes | base URL of Dependency-Track |
| `DT_API_KEY` | yes | API key of a service account with `BOM_UPLOAD`, `PROJECT_CREATION_UPLOAD`, `VIEW_PORTFOLIO` and `PORTFOLIO_MANAGEMENT_UPDATE` |
| `DT_CUSTOMER` | yes | customer slug for the `customer:` tag, e.g. `acme` |
| `DT_PARENT` | no | name of the parent project, which must exist, e.g. `ACME Corp`; default `DT_CUSTOMER` |
| `DT_MAINTENANCE` | recommended | `1` or `0` |
| `DT_HOSTER` | no | default `mittwald` |
| `DT_TAGS` | no | extra tags, comma-separated |
| `DT_SBOM_EXCLUDES` | no | extra Syft exclude globs, space-separated, e.g. `./tests/e2e/**` |
| `DT_SERVER` | no | server or SSH host of the deployment, becomes the server tag |
| `DT_WEBSITE_URL` | no | public URL of the deployment, becomes the website link |
| `BITBUCKET_EXIT_CODE` | no | if not 0, the script exits 0 without upload, so the pipe may run in `after-script` |
| `DT_DRY_RUN` | no | `1` builds the SBOM and prints tags and component counts without uploading |

`DT_URL` and `DT_API_KEY` are not needed for a dry run. Keep `DT_API_KEY` in the CI's secret store only.

## Usage

Always pin a version, never `latest`. Map your own deployment variables to `DT_SERVER` and `DT_WEBSITE_URL`; `DEPLOY_HOST` and `WEBSITE_URL` below are placeholders.

GitHub Actions, in the deploy job after the deployment:

```yaml
      # Inventory of the deployed state for Dependency-Track; never fails the deployment.
      - name: Upload SBOM to Dependency-Track
        continue-on-error: true
        uses: docker://ghcr.io/nxiglobal/dt-sbom-upload:1.0.0
        with:
          # project name and environment of this job
          args: ${{ github.event.repository.name }} production
        env:
          DT_URL: ${{ vars.DT_URL }}
          DT_API_KEY: ${{ secrets.DT_API_KEY }}
          DT_CUSTOMER: ${{ vars.DT_CUSTOMER }}
          DT_PARENT: ${{ vars.DT_PARENT }}
          DT_HOSTER: ${{ vars.DT_HOSTER }}
          DT_MAINTENANCE: ${{ vars.DT_MAINTENANCE }}
          DT_SERVER: ${{ vars.DEPLOY_HOST }}
          DT_WEBSITE_URL: ${{ vars.WEBSITE_URL }}
```

Bitbucket Pipelines, in the existing deployment step. A pipe only receives the variables listed under `variables`:

```yaml
after-script:
  - pipe: docker://ghcr.io/nxiglobal/dt-sbom-upload:1.0.0
    variables:
      BITBUCKET_EXIT_CODE: $BITBUCKET_EXIT_CODE
      DT_PROJECT: $BITBUCKET_REPO_SLUG
      DT_ENVIRONMENT: $BITBUCKET_DEPLOYMENT_ENVIRONMENT
      DT_URL: $DT_URL
      DT_API_KEY: $DT_API_KEY
      DT_CUSTOMER: $DT_CUSTOMER
      DT_PARENT: $DT_PARENT
      DT_HOSTER: $DT_HOSTER
      DT_MAINTENANCE: $DT_MAINTENANCE
      DT_SERVER: $DEPLOY_HOST
      DT_WEBSITE_URL: $WEBSITE_URL
      BITBUCKET_GIT_HTTP_ORIGIN: $BITBUCKET_GIT_HTTP_ORIGIN
```

GitLab CI, as a separate job after the deploy job. GitLab runs its own shell in the image, so the entrypoint is cleared:

```yaml
dt-sbom-upload:
  stage: .post
  needs: [deploy-production]
  allow_failure: true
  image:
    name: ghcr.io/nxiglobal/dt-sbom-upload:1.0.0
    entrypoint: [""]
  script:
    - dt-sbom-upload.sh "$CI_PROJECT_NAME" production
```

## Development

```bash
docker build -t dt-sbom-upload:dev .
bash test/smoke.sh dt-sbom-upload:dev

# Dry run against any project checkout
docker run --rm -v "/path/to/project:/repo:ro" -w /repo \
  -e DT_DRY_RUN=1 -e DT_CUSTOMER=acme -e DT_MAINTENANCE=1 \
  dt-sbom-upload:dev my-project staging
```

`test/smoke.sh` runs a dry run against `test/fixture/`, a minimal Symfony project, and checks tags and component counts. The workflow `.github/workflows/image.yml` builds the image and runs the smoke test on every push and pull request. Dependabot proposes updates for the base images and the actions weekly.

## Release

1. Merge the change or Dependabot update into `main`.
2. Tag and push: `git tag 1.0.1 && git push origin 1.0.1`. The workflow pushes `ghcr.io/nxiglobal/dt-sbom-upload:1.0.1`.
3. Raise the version in the projects.

The image is built for amd64 only.
