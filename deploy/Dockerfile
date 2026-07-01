# Recommended production path: bake the script and its dependencies into an
# immutable image instead of downloading them at runtime.
#
#   docker build -t your-registry/kasten-validate:3.0.0 -f deploy/Dockerfile .
#   docker push your-registry/kasten-validate:3.0.0
#
# The base image already ships `oc` (and `kubectl` compatibility). We only add
# jq. bash on this image is >= 4.4, satisfying the script's 4.3+ requirement.
FROM quay.io/openshift/origin-cli:4.16

USER root
RUN microdnf install -y jq && microdnf clean all

COPY validateaction.sh /usr/local/bin/validateaction.sh
RUN chmod +x /usr/local/bin/validateaction.sh

USER 1001
ENTRYPOINT ["/usr/local/bin/validateaction.sh"]
