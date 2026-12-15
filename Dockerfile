# SBOM upload to Dependency-Track as one image for GitHub Actions, Bitbucket pipes and GitLab CI (NXIIT-376)
FROM anchore/syft:v1.57.2 AS syft

FROM alpine:3.25
# Links the GHCR package to the repository
LABEL org.opencontainers.image.source=https://github.com/nxiglobal/dt-sbom-upload
# php only evaluates importmap.php of Symfony AssetMapper projects
RUN apk add --no-cache bash git curl jq php85 \
    && ln -s /usr/bin/php85 /usr/local/bin/php \
    # CI systems mount the checkout with a different owner than root
    && git config --system --add safe.directory '*'
COPY --from=syft /syft /usr/local/bin/syft
COPY dt-sbom-upload.sh /usr/local/bin/dt-sbom-upload.sh
ENTRYPOINT ["/usr/local/bin/dt-sbom-upload.sh"]
