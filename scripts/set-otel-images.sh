#!/usr/bin/env bash
# Replace component images with OTel-instrumented builds.
#
# Two mechanisms, because the two operators are built differently
# (see docs/image-overrides.md for the full analysis):
#
#   policy-controller webhook
#       -> spec.policy-controller.webhook.image on the PolicyController CR
#          (first-class, operator-reconciled, survives upgrades)
#   RHTAS components (Fulcio, Rekor, Trillian, CT log, TUF, TSA)
#       -> RELATED_IMAGE_* env vars in the rhtas-operator CSV
#          (OLM generates the operator deployment from the CSV and
#          reverts direct deployment patches within minutes — patching
#          the deployment itself does NOT work. The CSV patch makes OLM
#          roll the operator with the new env; the operator then
#          re-reconciles all component deployments. A subscription
#          upgrade to a new CSV drops the patch — re-run this script.)
#
# OTel exporter env vars are set on both the webhook (via the CR) and the
# RHTAS component deployments (via oc set env — a name-keyed merge that
# survives operator reconciles, but is lost if a deployment is recreated;
# this script is idempotent, just re-run it).
#
# DEFAULTS: running this script with no arguments rolls out the
# instrumented builds from ghcr.io/miyunari (tag "tracing-1") — see the
# DEFAULT_*_IMAGE variables below. Override any component with its
# <COMPONENT>_IMAGE variable; set it to an empty string to keep the stock
# image for that component. Set USE_INSTRUMENTED_DEFAULTS=0 to keep all
# stock images (only the OTel env vars are applied).
#
# Image refs may be repo:tag or repo@sha256:<digest>.
#
# Env overrides: OTEL_ENDPOINT, RHTAS_NS, POLICY_CONTROLLER_NS, PC_CR_NAME,
#                RHTAS_OPERATOR_DEPLOYMENT, USE_INSTRUMENTED_DEFAULTS
set -euo pipefail

OTEL_ENDPOINT="${OTEL_ENDPOINT:-http://tracing-collector.observability.svc.cluster.local:4317}"
RHTAS_NS="${RHTAS_NS:-rhtas}"
PC_NS="${POLICY_CONTROLLER_NS:-policy-controller-operator}"
PC_CR_NAME="${PC_CR_NAME:-policy-controller}"
RHTAS_OP_DEPLOY="${RHTAS_OPERATOR_DEPLOYMENT:-rhtas-operator-controller-manager}"
RHTAS_OP_NS="${RHTAS_OPERATOR_NS:-openshift-operators}"
USE_INSTRUMENTED_DEFAULTS="${USE_INSTRUMENTED_DEFAULTS:-1}"

# Default instrumented builds (ghcr.io/miyunari, built from the tracing
# branches of the miyunari forks). rekor-server is NOT included: its image
# has no ENTRYPOINT, which the RHTAS operator requires (args start with
# "serve"). Swap it in once a fixed build is pushed.
if [ "$USE_INSTRUMENTED_DEFAULTS" = "1" ]; then
    DEFAULT_FULCIO_IMAGE="ghcr.io/miyunari/fulcio-server:tracing-1"
    DEFAULT_TRILLIAN_LOG_SERVER_IMAGE="ghcr.io/miyunari/trillian-logserver:tracing-1"
    DEFAULT_TIMESTAMP_AUTHORITY_IMAGE="ghcr.io/miyunari/timestamp-server:tracing-1"
    DEFAULT_POLICY_CONTROLLER_IMAGE="ghcr.io/miyunari/policy-controller-webhook:tracing-2"
    # Cluster-built (pre/10; rebuild per cluster with
    # `oc start-build -n rhtas tuf-otel --from-dir=images/tuf-otel`).
    # Fixed internal-registry service DNS name — same on every cluster.
    DEFAULT_TUF_IMAGE="image-registry.openshift-image-registry.svc:5000/rhtas/tuf-otel:tracing"
    # DEFAULT_REKOR_IMAGE="ghcr.io/miyunari/rekor-server:tracing-1"  # needs ENTRYPOINT fix first
else
    DEFAULT_FULCIO_IMAGE=""
    DEFAULT_TRILLIAN_LOG_SERVER_IMAGE=""
    DEFAULT_TIMESTAMP_AUTHORITY_IMAGE=""
    DEFAULT_POLICY_CONTROLLER_IMAGE=""
fi
DEFAULT_REKOR_IMAGE="${DEFAULT_REKOR_IMAGE:-}"
DEFAULT_CTLOG_IMAGE="${DEFAULT_CTLOG_IMAGE:-}"
DEFAULT_TRILLIAN_LOG_SIGNER_IMAGE="${DEFAULT_TRILLIAN_LOG_SIGNER_IMAGE:-}"
DEFAULT_TRILLIAN_DB_IMAGE="${DEFAULT_TRILLIAN_DB_IMAGE:-}"
DEFAULT_TUF_IMAGE="${DEFAULT_TUF_IMAGE:-}"

say() { printf '\033[1m%s\033[0m\n' "$*"; }

# resolve <VAR_NAME> <default>: echo the value of the named variable if it
# is set (even empty = deliberately keep stock), else the default.
resolve() {
    if [ "${!1+x}" = "x" ]; then echo "${!1}"; else echo "$2"; fi
}

# ---------------------------------------------------------------------------
# 1. Policy-controller webhook image + OTel env (via the CR — persistent)
# ---------------------------------------------------------------------------
PC_IMAGE="$(resolve POLICY_CONTROLLER_IMAGE "$DEFAULT_POLICY_CONTROLLER_IMAGE")"
if [ -n "$PC_IMAGE" ]; then
    img="$PC_IMAGE"
    case "$img" in
        *@sha256:*) repo="${img%@*}"; version="sha256:${img#*@sha256:}" ;;
        *)          repo="${img%:*}"; version="${img##*:}" ;;
    esac
    # untagged ref -> chart default "latest" tag slot
    [ "$repo" = "$img" ] && version="latest"

    say "Patching PolicyController CR webhook image -> ${repo}:${version}"
    oc -n "$PC_NS" patch policycontroller "$PC_CR_NAME" --type merge -p "
spec:
  policy-controller:
    webhook:
      image:
        repository: ${repo}
        version: ${version}
        pullPolicy: Always
      env:
        OTEL_EXPORTER_OTLP_ENDPOINT: ${OTEL_ENDPOINT}
        OTEL_EXPORTER_OTLP_PROTOCOL: grpc
        OTEL_SERVICE_NAME: policy-controller-webhook"
    say "Waiting for the webhook rollout ..."
    oc -n "$PC_NS" rollout status deployment/policy-controller-webhook --timeout=300s
else
    say "policy-controller image: keeping current (no instrumented build yet)"
fi

# ---------------------------------------------------------------------------
# 2. RHTAS component images (via RELATED_IMAGE_* on the operator deployment)
#    Only components whose resolved image is non-empty are patched.
# ---------------------------------------------------------------------------
declare -A COMPONENT_ENV=(
    [FULCIO]="RELATED_IMAGE_FULCIO_SERVER"
    [REKOR]="RELATED_IMAGE_REKOR_SERVER"
    [REKOR_REDIS]="RELATED_IMAGE_REKOR_REDIS"
    [BACKFILL_REDIS]="RELATED_IMAGE_BACKFILL_REDIS"
    [TRILLIAN_LOG_SERVER]="RELATED_IMAGE_TRILLIAN_LOG_SERVER"
    [TRILLIAN_LOG_SIGNER]="RELATED_IMAGE_TRILLIAN_LOG_SIGNER"
    [TRILLIAN_DB]="RELATED_IMAGE_TRILLIAN_DB"
    [CREATETREE]="RELATED_IMAGE_CREATETREE"
    [TRILLIAN_NETCAT]="RELATED_IMAGE_TRILLIAN_NETCAT"
    [CTLOG]="RELATED_IMAGE_CTLOG"
    # NB: the tuf SERVER container uses the HttpServer image, not
    # RELATED_IMAGE_TUF (which is the tuf-repository-init job image) —
    # verified in secure-sign-operator internal/controller/tuf/actions.
    [TUF]="RELATED_IMAGE_HTTP_SERVER"
    [TIMESTAMP_AUTHORITY]="RELATED_IMAGE_TIMESTAMP_AUTHORITY"
)

patch_args=()
for comp in "${!COMPONENT_ENV[@]}"; do
    defvar="DEFAULT_${comp}_IMAGE"
    img="$(resolve "${comp}_IMAGE" "${!defvar:-}")"
    if [ -n "$img" ]; then
        say "Queueing ${COMPONENT_ENV[$comp]}=${img}"
        patch_args+=("${COMPONENT_ENV[$comp]}=${img}")
    fi
done

if [ ${#patch_args[@]} -gt 0 ]; then
    csv_name="$(oc -n "$RHTAS_OP_NS" get csv -o custom-columns=:metadata.name --no-headers | grep -m1 '^rhtas-operator')"
    if [ -z "$csv_name" ]; then
        echo "rhtas-operator CSV not found in ${RHTAS_OP_NS}" >&2
        exit 1
    fi
    say "Patching RELATED_IMAGE_* in CSV ${csv_name} (OLM reverts direct"
    say "deployment patches; the CSV is the source it syncs from) ..."
    csv_file="$(mktemp)"
    oc -n "$RHTAS_OP_NS" get "csv/${csv_name}" -o json > "$csv_file"
    python3 - "$csv_file" "${patch_args[@]}" > "${csv_file}.patched" <<'PYEOF'
import json, sys
path, *overrides = sys.argv[1:]
csv = json.load(open(path))
env = csv["spec"]["install"]["spec"]["deployments"][0]["spec"]["template"]["spec"]["containers"][0]["env"]
omap = dict(o.split("=", 1) for o in overrides)
found = set()
for e in env:
    if e["name"] in omap:
        e["value"] = omap[e["name"]]
        found.add(e["name"])
missing = set(omap) - found
if missing:
    sys.exit(f"env vars not found in CSV: {sorted(missing)}")
json.dump(csv, sys.stdout)
PYEOF
    oc replace -f "${csv_file}.patched"
    rm -f "$csv_file" "${csv_file}.patched"
    say "Waiting for OLM to roll the operator with the new env ..."
    oc -n "$RHTAS_OP_NS" rollout status "deploy/${RHTAS_OP_DEPLOY}" --timeout=300s
else
    say "RHTAS images: keeping current"
fi

# ---------------------------------------------------------------------------
# 3. OTel exporter env on the RHTAS component deployments
#    (name-keyed list merge: survives operator reconciles, unlike images)
# ---------------------------------------------------------------------------
# deployment name in ns rhtas -> enablement env var (may be empty)
# The instrumented builds gate tracing behind a viper-backed flag that
# defaults to false. viper's AutomaticEnv reads it from an env var derived
# from the flag name — including names containing "-" or ".", which
# Kubernetes env vars legally allow. Verified against the miyunari/*
# tracing branches (June 2026):
#   fulcio: --tracing-enabled, env prefix FULCIO_SERVE -> FULCIO_SERVE_TRACING-ENABLED
#   rekor:  --tracing.enabled, no prefix               -> TRACING.ENABLED
#   tsa:    --tracing-enabled, no prefix               -> TRACING-ENABLED
# The OTLP endpoint needs no flag: the tracing pkg falls back to the OTel
# SDK's standard OTEL_EXPORTER_OTLP_ENDPOINT. tracing-insecure defaults to
# true, matching the in-cluster collector.
#
# fulcio additionally needs FULCIO_SERVE_FILECA-KEY-PASSWD (see below): the
# upstream build requires the fileca password flag to be "set", but the
# RHTAS operator passes no password for its unencrypted EC key. viper.IsSet
# is satisfied by any non-empty env value; the password is only consulted
# for RFC-1423-encrypted PEMs, so a dummy value is ignored at key load.
declare -A OTEL_DEPLOYMENTS=(
    [fulcio-server]="FULCIO_SERVE_TRACING-ENABLED=true FULCIO_SERVE_FILECA-KEY-PASSWD=unused-rhtas-key-is-unencrypted"
    [rekor-server]="TRACING.ENABLED=true"
    [trillian-logserver]=""
    [trillian-logsigner]=""
    [ctlog]=""
    [tuf]=""
    [tsa-server]="TRACING-ENABLED=true"
)

say "Setting OTel exporter env on RHTAS component deployments (${OTEL_ENDPOINT})"
for dep in "${!OTEL_DEPLOYMENTS[@]}"; do
    if oc -n "$RHTAS_NS" get "deploy/${dep}" >/dev/null 2>&1; then
        # shellcheck disable=SC2086  # each entry is a single KEY=VALUE token
        oc -n "$RHTAS_NS" set env "deploy/${dep}" \
            OTEL_EXPORTER_OTLP_ENDPOINT="${OTEL_ENDPOINT}" \
            OTEL_EXPORTER_OTLP_PROTOCOL=grpc \
            ${OTEL_DEPLOYMENTS[$dep]:+${OTEL_DEPLOYMENTS[$dep]}}
        echo "  ${dep}: env set${OTEL_DEPLOYMENTS[$dep]:+ (+ ${OTEL_DEPLOYMENTS[$dep]})}"
    else
        echo "  ${dep}: deployment not found (skipped)"
    fi
done

say "Done."
say "Check the result:"
say "  oc -n ${RHTAS_NS} get deploy -o custom-columns=NAME:.metadata.name,IMAGE:.spec.template.spec.containers[*].image"
say "  oc -n ${PC_NS} get deploy policy-controller-webhook -o jsonpath='{.spec.template.spec.containers[0].image}'"
say "  oc -n observability get pods  # tracing collector must be running to receive the traces"
