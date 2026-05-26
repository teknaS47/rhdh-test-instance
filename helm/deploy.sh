#!/bin/bash
set -e

# Check if the required parameters are provided
if [[ $# -ne 2 ]]; then
    echo "Usage: $0 <namespace> <version>"
    exit 1
fi

namespace="$1"
version="$2"
github=0 # by default don't use the Github repo unless the chart doesn't exist in the OCI registry

# Validate version and determine chart version
if [[ "$version" =~ ^([0-9]+(\.[0-9]+)?)$ ]]; then
    CV=$(curl -s "https://quay.io/api/v1/repository/rhdh/chart/tag/?onlyActiveTags=true&limit=600" | jq -r '.tags[].name' | grep "^${version}-" | sort -V | tail -n 1)
elif [[ "$version" == "next" ]]; then
    # 'next' is an OCI tag alias for the latest CI build; resolve to actual chart version
    CONFIG_DIGEST=$(curl -s -H "Accept: application/vnd.oci.image.manifest.v1+json" \
        "https://quay.io/v2/rhdh/chart/manifests/next" | jq -r '.config.digest')
    CV=$(curl -sL "https://quay.io/v2/rhdh/chart/blobs/$CONFIG_DIGEST" | jq -r '.version')
    echo "Resolved 'next' to chart version: ${CV}"
elif [[ "$version" =~ CI$ ]]; then
    CV=$version
else
    echo "Error: Invalid helm chart version: $version"
    [[ "$OPENSHIFT_CI" == "true" ]] && gh_comment "❌ **Error: Invalid helm chart version** 🚫\n\n📝 **Provided version:** \`$version\`\n\nPlease check your version and try again! 🔄"
    exit 1
fi

echo "Using Helm chart version: ${CV}"

# Catalog index tag defaults to the major.minor version, or "next" for next
if [[ "$version" == "next" ]]; then
    CATALOG_INDEX_TAG="${CATALOG_INDEX_TAG:-next}"
else
    CATALOG_INDEX_TAG="${CATALOG_INDEX_TAG:-$(echo "$version" | grep -oE '^[0-9]+\.[0-9]+')}"
fi
echo "Using catalog index tag: ${CATALOG_INDEX_TAG}"

CHART_URL="oci://quay.io/rhdh/chart"
if ! helm show chart $CHART_URL --version $CV &> /dev/null; then github=1; fi
if [[ $github -eq 1 ]]; then
    CHART_URL="https://github.com/rhdh-bot/openshift-helm-charts/raw/redhat-developer-hub-${CV}/charts/redhat/redhat/redhat-developer-hub/${CV}/redhat-developer-hub-${CV}.tgz"
    oc apply -f "https://github.com/rhdh-bot/openshift-helm-charts/raw/redhat-developer-hub-${CV}/installation/rhdh-next-ci-repo.yaml"
fi

echo "Using ${CHART_URL} to install Helm chart"

# Install orchestrator infrastructure if requested
if [[ "${WITH_ORCHESTRATOR}" == "1" ]]; then
    echo "Installing orchestrator infrastructure chart..."
    # Check if operators are already installed on the cluster (cluster-scoped, shared across namespaces)
    if oc get pods -n openshift-serverless --no-headers 2>/dev/null | grep -q . && \
       oc get pods -n openshift-serverless-logic --no-headers 2>/dev/null | grep -q .; then
        echo "Serverless operators already running on cluster, skipping infra chart."
    else
        INFRA_ARGS=(--version "$CV" --namespace "$namespace"
            --wait --timeout=5m
            --set serverlessLogicOperator.subscription.spec.installPlanApproval=Automatic
            --set serverlessOperator.subscription.spec.installPlanApproval=Automatic)
        # Skip CRDs if they already exist (e.g. installed by OLM)
        if oc get crd knativeservings.operator.knative.dev &>/dev/null; then
            INFRA_ARGS+=(--skip-crds)
        fi
        helm upgrade --install orchestrator-infra oci://quay.io/rhdh/orchestrator-infra-chart "${INFRA_ARGS[@]}"
        echo "Orchestrator infrastructure chart installed successfully."
    fi

    # Wait for operator pods to appear
    echo "Waiting for serverless operator pods..."
    until [[ "$(oc get pods -n openshift-serverless --no-headers 2>/dev/null | wc -l)" -gt 0 ]]; do sleep 5; done
    until [[ "$(oc get pods -n openshift-serverless-logic --no-headers 2>/dev/null | wc -l)" -gt 0 ]]; do sleep 5; done
    echo "Serverless operator pods are running."
fi

# Build dynamic plugins value file.
# Read from the cluster ConfigMap seeded in deploy.sh and augmented by any
# plugin setup scripts. Fall back to config/dynamic-plugins.yaml if the
# ConfigMap is not available (e.g. standalone helm/deploy.sh execution).
DYNAMIC_PLUGINS_FILE=$(mktemp)
trap "rm -f $DYNAMIC_PLUGINS_FILE" EXIT
echo "global:" > "$DYNAMIC_PLUGINS_FILE"
echo "  dynamic:" >> "$DYNAMIC_PLUGINS_FILE"
# Escape {{inherit}} for Helm's Go template engine: {{inherit}} -> {{ "{{inherit}}" }}
if oc get configmap dynamic-plugins --namespace "$namespace" &>/dev/null; then
    oc get configmap dynamic-plugins \
        --namespace "$namespace" \
        -o jsonpath='{.data.dynamic-plugins\.yaml}' \
        | sed -e 's/^/    /' -e 's/{{inherit}}/{{ "{{inherit}}" }}/g' \
        >> "$DYNAMIC_PLUGINS_FILE"
else
    sed -e 's/^/    /' -e 's/{{inherit}}/{{ "{{inherit}}" }}/g' \
        config/dynamic-plugins.yaml >> "$DYNAMIC_PLUGINS_FILE"
fi
# Lightspeed and scorecard plugins use chart defaults via {{inherit}}.
# No custom version overrides are appended here.

# Build helm install arguments
HELM_ARGS=(
    -f "helm/value_file.yaml"
    -f "$DYNAMIC_PLUGINS_FILE"
    --set global.clusterRouterBase="${CLUSTER_ROUTER_BASE}"
    --set global.catalogIndex.image.registry="quay.io"
    --set global.catalogIndex.image.repository="rhdh/plugin-catalog-index"
    --set global.catalogIndex.image.tag="${CATALOG_INDEX_TAG}"
    --namespace "$namespace"
)

if [[ "${WITH_ORCHESTRATOR}" == "1" ]]; then
    HELM_ARGS+=(--set orchestrator.enabled=true)
fi


# Enable New Frontend System if requested
if [[ "${WITH_NFS}" == "1" ]]; then
    echo "Enabling New Frontend System (app-next)..."
    NFS_VALUES_FILE=$(mktemp)
    trap "rm -f $DYNAMIC_PLUGINS_FILE $NFS_VALUES_FILE" EXIT
    cat > "$NFS_VALUES_FILE" <<'EOF'
upstream:
  backstage:
    extraEnvVars:
      - name: BACKEND_SECRET
        valueFrom:
          secretKeyRef:
            key: backend-secret
            name: '{{ include "rhdh.backend-secret-name" $ }}'
      - name: POSTGRESQL_ADMIN_PASSWORD
        valueFrom:
          secretKeyRef:
            key: postgres-password
            name: '{{- include "rhdh.postgresql.secretName" . }}'
      - name: APP_CONFIG_app_packageName
        value: app-next
      - name: ENABLE_STANDARD_MODULE_FEDERATION
        value: "true"
EOF
    HELM_ARGS+=(-f "$NFS_VALUES_FILE")
fi

# Lightspeed and scorecard use chart defaults — no version overrides needed.
if [[ "${WITH_LIGHTSPEED}" == "1" ]]; then
    echo "Enabling Lightspeed (chart default version)..."
    if [[ -z "${LIGHTSPEED_SERVER_URL:-}" ]]; then
        echo "Warning: LIGHTSPEED_SERVER_URL not set. Lightspeed plugin will load but won't connect to an LLM."
    fi
fi

# Override RHDH container image if RHDH_IMAGE is set (e.g. quay.io/rhdh-community/rhdh:pr-1234)
if [[ -n "${RHDH_IMAGE}" ]]; then
    IMAGE_TAG="${RHDH_IMAGE##*:}"
    IMAGE_WITHOUT_TAG="${RHDH_IMAGE%:*}"
    IMAGE_REGISTRY="${IMAGE_WITHOUT_TAG%%/*}"
    IMAGE_REPOSITORY="${IMAGE_WITHOUT_TAG#*/}"
    echo "Overriding RHDH image: registry=${IMAGE_REGISTRY} repository=${IMAGE_REPOSITORY} tag=${IMAGE_TAG}"
    HELM_ARGS+=(
        --set upstream.backstage.image.registry="${IMAGE_REGISTRY}"
        --set upstream.backstage.image.repository="${IMAGE_REPOSITORY}"
        --set upstream.backstage.image.tag="${IMAGE_TAG}"
    )
fi

# Install or upgrade Helm chart
helm upgrade --install redhat-developer-hub "${CHART_URL}" --version "$CV" "${HELM_ARGS[@]}"


# Scale down and up to ensure fresh pods (helm does not monitor config changes)
oc scale deployment -l 'app.kubernetes.io/instance in (redhat-developer-hub,developer-hub)' --replicas=0 -n "$namespace"
oc wait --for=delete pod -l 'app.kubernetes.io/instance in (redhat-developer-hub,developer-hub),app.kubernetes.io/name!=postgresql' -n "$namespace" --timeout=120s || true
oc scale deployment -l 'app.kubernetes.io/instance in (redhat-developer-hub,developer-hub)' --replicas=1 -n "$namespace"
