# dt-sbom-upload

Docker-Image, das den deployten Stand eines Repos als CycloneDX-SBOM an Dependency-Track (https://dt.nxi.global) meldet. Es ersetzt die Kopie von `scripts/pipelines/dt-sbom-upload.sh` in jedem Projekt. Jira-Epic NXIIT-376.

Konzept mit Struktur, Tags und Variablen: `../dependency-track/docs/plans/2026-12-04-projekte-anbinden.md`. Das Skript in diesem Verzeichnis ist die Quelle, die Kopie in factro-mcp ist der Stand vor dem Image.

## Inhalt

| Datei | Zweck |
| --- | --- |
| `Dockerfile` | Alpine 3.25 mit bash, git, curl, jq, PHP 8.5 (nur für `importmap.php`) und Syft 1.55.0 aus `anchore/syft` |
| `dt-sbom-upload.sh` | Entrypoint: SBOM erzeugen, hochladen, Tags, Links und Beschreibung per PATCH setzen |
| `test/smoke.sh`, `test/fixture/` | Probelauf gegen ein Mini-Symfony-Projekt, prüft Tags und Komponentenzahlen |
| `.github/workflows/image.yml` | Baut und testet bei jedem Push und Pull Request, pusht bei einem Tag `x.y.z` nach GHCR |
| `.github/dependabot.yml` | Wöchentliche Updates für `alpine`, `anchore/syft` und die Actions |

Gegenüber der Kopie in factro-mcp:

- Projekt und Umgebung kommen als Argumente oder als `DT_PROJECT` und `DT_ENVIRONMENT`. Eine Bitbucket-Pipe kennt keine Argumente.
- Ist `BITBUCKET_EXIT_CODE` ungleich 0, endet das Skript ohne Upload mit Exit 0. Damit darf die Pipe im `after-script` stehen.
- Syft ist im Image, das Skript lädt es nicht mehr herunter. Die Version steht nur noch im `Dockerfile`.
- `safe.directory` ist systemweit gesetzt, weil die CI das Checkout mit einem anderen Besitzer als root einhängt.

## Bauen und prüfen

```bash
docker build -t dt-sbom-upload:dev .
bash test/smoke.sh dt-sbom-upload:dev

# Dry run against a project checkout, prints tags and component counts per ecosystem
docker run --rm -v "$PWD/../../symfony/factro-mcp/mcp:/repo:ro" -w /repo \
  -e DT_DRY_RUN=1 -e DT_CUSTOMER=nxi -e DT_MAINTENANCE=1 \
  -e NXI_DEPLOYER_HOSTNAME=ssh.frotheim.project.host \
  dt-sbom-upload:dev nxi__factro__mcp staging
```

Erwartet für factro-mcp: Tags `kunde:nxi env:qs hoster:mittwald wartung:ja framework:symfony symfony:8.1 php:8.4 server:frotheim`, 123 `pkg:composer` (gleich `composer show --locked --no-dev`) und 3 `pkg:npm` aus der Importmap. Geprüft am 2026-12-15.

## Einbindung

Das Image wird immer mit fester Version eingebunden, nie mit `latest`. Die Beispiele nehmen `ghcr.io/nxiglobal/dt-sbom-upload:1.0.0` an (siehe Offen).

GitHub Actions, im Deploy-Job nach dem Schritt "Deploy":

```yaml
      # Inventory of the deployed state for Dependency-Track (NXIIT-376); never fails the deployment.
      - name: Upload SBOM to Dependency-Track
        continue-on-error: true
        uses: docker://ghcr.io/nxiglobal/dt-sbom-upload:1.0.0
        with:
          args: ${{ github.event.repository.name }} ${{ env.NXI_DEPLOYER_STAGE }}
        env:
          DT_URL: ${{ vars.DT_URL }}
          DT_API_KEY: ${{ secrets.DT_API_KEY }}
          DT_CUSTOMER: ${{ vars.DT_CUSTOMER }}
          DT_HOSTER: ${{ vars.DT_HOSTER }}
          DT_MAINTENANCE: ${{ vars.DT_MAINTENANCE }}
          NXI_DEPLOYER_HOSTNAME: ${{ env.NXI_DEPLOYER_HOSTNAME }}
          NXI_WEBSITE_URL: ${{ env.NXI_WEBSITE_URL }}
```

Bitbucket Pipelines, im bestehenden Deploy-Schritt. Eine Pipe bekommt nur die Variablen, die unter `variables` stehen:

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
      DT_HOSTER: $DT_HOSTER
      DT_MAINTENANCE: $DT_MAINTENANCE
      NXI_DEPLOYER_HOSTNAME: $NXI_DEPLOYER_HOSTNAME
      NXI_WEBSITE_URL: $NXI_WEBSITE_URL
      BITBUCKET_GIT_HTTP_ORIGIN: $BITBUCKET_GIT_HTTP_ORIGIN
```

GitLab CI (beim Kunden), als eigener Job nach dem Deploy-Job. GitLab braucht die Shell des Images, deshalb wird der Entrypoint geleert:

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

Optionale Variablen wie `DT_TAGS` und `DT_SBOM_EXCLUDES` kommen bei Bedarf dazu. Den Wert von `DT_API_KEY` nie in Dateien, Tickets oder Chats schreiben.

## Neue Version

1. Skript oder `Dockerfile` ändern, oder ein Dependabot-Update mergen.
2. Smoke-Test und Probelauf gegen ein echtes Projekt wie oben.
3. Tag `x.y.z` auf `main` setzen und pushen: `git tag 1.0.1 && git push origin 1.0.1`. Der Workflow pusht `ghcr.io/nxiglobal/dt-sbom-upload:1.0.1`.
4. Version in den Projekten anheben.

## Offen

- Nach dem ersten Release das Package `dt-sbom-upload` in GHCR öffentlich stellen, falls es nicht schon öffentlich ist. Bitbucket-Pipes und das GitLab beim Kunden ziehen ohne Anmeldung.
- Das Image ist nur für amd64 gebaut.
- Nicht getestet: die drei Einbindungen in echten Pipelines, insbesondere ob `BITBUCKET_EXIT_CODE` im `after-script` an die Pipe durchgereicht wird.
- Nach dem ersten erfolgreichen Upload über das Image: Kopie in factro-mcp entfernen und den Anbindungsplan auf das Image umstellen.
