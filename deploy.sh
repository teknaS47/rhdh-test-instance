#!/usr/bin/env bash
set -e

# Default values
namespace="rhdh"
installation_method=""
CV=""
github=0 # by default don't use the Github repo unless the chart doesn't exist in the OCI registry
WITH_ORCHESTRATOR=0
WITH_NFS=0
WITH_LIGHTSPEED=0
WITH_SCORECARD=0

# Parse arguments
if [[ $# -lt 2 ]]; then
    echo "Usage: $0 <installation-method> <version> [--namespace <ns>] [--with-orchestrator] [--with-nfs] [--with-lightspeed] [--with-scorecard] [--all] [--plugins <list>]"
    echo "Installation methods: helm, operator"
    echo "Options:"
    echo "  --namespace <ns>       Deploy to specified namespace (default: rhdh)"
    echo "  --with-orchestrator    Deploy with orchestrator support"
    echo "  --with-nfs             Enable New Frontend System (app-next)"
    echo "  --with-lightspeed      Enable Lightspeed AI assistant plugin"
    echo "  --with-scorecard       Enable Scorecard plugin"
    echo "  --all                  Enable all optional components"
    echo "  --plugins <list>       Deploy with plugins support (default: none)"
    echo "Examples:"
    echo "  $0 helm 1.5-171-CI"
    echo "  $0 helm next"
    echo "  $0 operator 1.5"
    echo "  $0 helm 1.9 --with-orchestrator"
    echo "  $0 helm 1.9 --namespace rhdh-helm --with-orchestrator"
    echo "  $0 helm 1.9 --namespace rhdh-nfs --with-nfs"
    echo "  $0 helm next --all"
    echo "  $0 helm 1.9 --plugins keycloak,lighthouse"
    exit 1
fi

installation_method="$1"
version="$2"
shift 2

# Parse optional flags
while [[ $# -gt 0 ]]; do
    case "$1" in
        --namespace)
            namespace="$2"
            shift 2
            ;;
        --with-orchestrator)
            WITH_ORCHESTRATOR=1
            echo "Orchestrator support enabled"
            shift
            ;;
        --plugins)
            PLUGINS="$2"
            shift 2
            ;;
        --with-nfs)
            WITH_NFS=1
            echo "New Frontend System (NFS) enabled"
            shift
            ;;
        --with-lightspeed)
            WITH_LIGHTSPEED=1
            echo "Lightspeed plugin enabled"
            shift
            ;;
        --with-scorecard)
            WITH_SCORECARD=1
            echo "Scorecard plugin enabled"
            shift
            ;;
        --all)
            WITH_ORCHESTRATOR=1
            WITH_NFS=1
            WITH_LIGHTSPEED=1
            WITH_SCORECARD=1
            echo "All optional components enabled"
            shift
            ;;
        --no-orchestrator)
            WITH_ORCHESTRATOR=0
            shift
            ;;
        --no-nfs)
            WITH_NFS=0
            shift
            ;;
        --no-lightspeed)
            WITH_LIGHTSPEED=0
            shift
            ;;
        --no-scorecard)
            WITH_SCORECARD=0
            shift
            ;;
        *)
            echo "Error: Unknown option: $1"
            echo "Usage: $0 <installation-method> <version> [--namespace <ns>] [--with-orchestrator] [--with-nfs] [--with-lightspeed] [--with-scorecard] [--all] [--plugins <list>] [--no-<component>]"
            exit 1
            ;;
    esac
done

export WITH_ORCHESTRATOR
export WITH_NFS
export WITH_LIGHTSPEED
export WITH_SCORECARD

# Validate installation method
if [[ "$installation_method" != "helm" && "$installation_method" != "operator" ]]; then
    echo "Error: Installation method must be either 'helm' or 'operator'"
    echo "Usage: $0 <installation-method> <version>"
    [[ "$OPENSHIFT_CI" == "true" ]] && gh_comment "❌ **Error: Invalid installation method** 🚫\n\n📝 **Provided installation method:** \`$installation_method\`\n\nInstallation method must be either 'helm' or 'operator' 🔄"
    exit 1
fi

[[ "${OPENSHIFT_CI}" != "true" ]] && source .env
# source utils/utils.sh

# Create or switch to the specified namespace
oc new-project "$namespace" || oc project "$namespace"

# Resolve cluster router base and RHDH URL early so setup-resources.sh and
# plugin scripts have them available (e.g. for creating the rhdh-secrets Secret).
export CLUSTER_ROUTER_BASE
CLUSTER_ROUTER_BASE=$(oc get route console -n openshift-console -o=jsonpath='{.spec.host}' | sed 's/^[^.]*\.//')
if oc get route console -n openshift-console -o=jsonpath='{.spec.tls.termination}' 2>/dev/null | grep -q .; then
    RHDH_PROTOCOL="https"
else
    RHDH_PROTOCOL="http"
fi
if [[ "$installation_method" == "helm" ]]; then
    export RHDH_BASE_URL="${RHDH_PROTOCOL}://redhat-developer-hub-${namespace}.${CLUSTER_ROUTER_BASE}"
else
    export RHDH_BASE_URL="${RHDH_PROTOCOL}://backstage-developer-hub-${namespace}.${CLUSTER_ROUTER_BASE}"
fi
echo "RHDH URL: ${RHDH_BASE_URL}"

# Apply cluster resources that are always present (catalog entities, RBAC
# policies, app-config and dynamic-plugins ConfigMaps, image stream pre-imports,
# demo workloads). Run before plugin scripts so all base config exists before
# plugins append to it.
export NAMESPACE="$namespace"
source scripts/setup-resources.sh
setup_resources

export IS_AUTH_ENABLED="${IS_AUTH_ENABLED:-false}"

source scripts/config-plugins.sh
if [[ -n "${PLUGINS:-}" ]]; then
    main "$PLUGINS"
fi

if [[ "${WITH_ORCHESTRATOR}" == "1" ]]; then
    _append_plugin_dynamic_config "${PWD}/config/orchestrator-dynamic-plugins.yaml" "Orchestrator"
fi

# Guest login is disabled; Keycloak OIDC is the sole auth provider.
export GUEST_AUTH_CONFIG_MAP_ENTRY=""

if [[ "$installation_method" == "helm" ]]; then
    source helm/deploy.sh "$namespace" "$version"
else
    # In CI, auto-install the operator if not already present (CI has Linux tools available)
    # TODO(RHIDP-12127): move operator install and orchestrator support to CI step registry script
    if [[ "${OPENSHIFT_CI}" == "true" ]] && ! oc get crd/backstages.rhdh.redhat.com &>/dev/null; then
        echo "Operator not found, installing automatically (CI mode)..."
        source operator/install-operator.sh "$version"
    fi
    source operator/deploy.sh "$namespace" "$version"
fi

# Wait for the deployment to be ready
oc rollout status deployment -l 'app.kubernetes.io/instance in (redhat-developer-hub,developer-hub)' -n "$namespace" --timeout=500s || { echo "Error: Timed out waiting for deployment to be ready."; exit 1; }

echo "
RHDH_BASE_URL : 
$RHDH_BASE_URL
"
