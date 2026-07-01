# Air-gapped build.
#
# Nothing is fetched from the internet at run time. For disconnected clusters,
# prepare this image on a host that can reach your INTERNAL mirror registry
# (not the public internet), then push it to that same registry.
#
#   # 1. Point the base image at your mirror (mirror it once with skopeo):
#   #    skopeo copy docker://quay.io/openshift/origin-cli:4.16 \
#   #      docker://internal-registry.example.com/openshift/origin-cli:4.16
#   # 2. Build against the mirror and (optionally) a vendored jq binary:
#   docker build \
#     --build-arg BASE_IMAGE=internal-registry.example.com/openshift/origin-cli:4.16 \
#     --build-arg JQ_MODE=vendored \
#     -t internal-registry.example.com/kasten-validate:3.0.0 \
#     -f deploy/Dockerfile .
#   docker push internal-registry.example.com/kasten-validate:3.0.0
#
# JQ_MODE:
#   vendored  (default) - copy a jq binary from the build context (deploy/jq).
#             Download it once on a connected host, drop it at deploy/jq.
#             This makes the build itself fully offline.
#   dnf       - install jq via the base image's package repos. Only works if the
#             builder can reach those repos (e.g. a connected/mirror host).

ARG BASE_IMAGE=quay.io/openshift/origin-cli:4.16
FROM ${BASE_IMAGE}

ARG JQ_MODE=vendored
USER root

# Bring the deploy/ dir (which may contain a vendored jq binary) into the image.
COPY deploy/ /tmp/deploy/
RUN set -eux; \
    if [ "$JQ_MODE" = "dnf" ]; then \
        microdnf install -y jq && microdnf clean all; \
    else \
        if [ ! -f /tmp/deploy/jq ]; then \
            echo "ERROR: JQ_MODE=vendored but deploy/jq is missing. Fetch the static jq binary first (see the README air-gapped section) or build with --build-arg JQ_MODE=dnf." >&2; \
            exit 1; \
        fi; \
        install -m 0755 /tmp/deploy/jq /usr/local/bin/jq; \
    fi; \
    rm -rf /tmp/deploy; \
    jq --version

COPY validateaction.sh /usr/local/bin/validateaction.sh
RUN chmod +x /usr/local/bin/validateaction.sh

USER 1001
ENTRYPOINT ["/usr/local/bin/validateaction.sh"]
