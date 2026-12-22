#!/bin/bash
set -euo pipefail

# Usage: gcp-wif-bucket.sh setup TEMPO_SERVICEACCOUNT
#        gcp-wif-bucket.sh cleanup

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

CLUSTER_ID=$(oc get clusterversion version -o jsonpath='{.spec.clusterID}') || { echo "Failed to get cluster ID"; exit 1; }
CLUSTER_ISSUER=$(oc get authentication cluster -o jsonpath='{.spec.serviceAccountIssuer}')

if [ -n "${CLUSTER_PROFILE_DIR:-}" ]; then
    # Prow CI: Use the service account key of the cluster profile, in a temporary gcloud configuration
    export CLOUDSDK_CONFIG="${TMP_DIR}/gcloud"
    gcloud auth activate-service-account --key-file "${CLUSTER_PROFILE_DIR}/gce.json" --quiet || { echo "Failed to activate service account"; exit 1; }
    export CLOUDSDK_CORE_PROJECT=$(jq -r .project_id "${CLUSTER_PROFILE_DIR}/gce.json")
    # Use the workload identity pool of the cluster, created by 'ccoctl gcp create-all --name NAME' when installing the cluster:
    # ccoctl names the pool NAME and sets the issuer to https://storage.googleapis.com/NAME-oidc
    POOL_ID=$(basename "$CLUSTER_ISSUER" -oidc)
else
    # Otherwise use the local gcloud CLI login and project
    export CLOUDSDK_CORE_PROJECT=$(gcloud config get project 2>/dev/null)
    [ -n "$CLOUDSDK_CORE_PROJECT" ] || { echo "No GCP project configured, please run 'gcloud config set project PROJECT_ID'"; exit 1; }
    # Use the workload identity pool created by 'hack/install-cco-in-crc.sh setup-gcp-provider'
    POOL_ID="openshift-crc-sts-$(whoami)"
fi

GCP_LOCATION="us-east1"
GCP_NAME_PREFIX="tempo-operator-e2e-${NAMESPACE}-${CLUSTER_ID:0:8}"
BUCKET_NAME="${GCP_NAME_PREFIX}"
# Service account IDs must be 6-30 characters long
SHORT_NAME="tempo-e2e-$(echo -n "$GCP_NAME_PREFIX" | sha1sum | cut -c1-16)"
SERVICE_ACCOUNT_EMAIL="${SHORT_NAME}@${CLOUDSDK_CORE_PROJECT}.iam.gserviceaccount.com"
TEMPO_SERVICEACCOUNT="${2:-}"

echo "GCP resources managed by this script:"
echo "  GCS bucket:                     ${BUCKET_NAME} (location ${GCP_LOCATION})"
echo "  Service account:                ${SERVICE_ACCOUNT_EMAIL}"
echo

# IAM changes are eventually consistent, retry commands which use a newly created service account
retry() {
    for _ in $(seq 10); do
        "$@" && return 0
        sleep 5
    done
    return 1
}

setup() {
    if [ -z "$TEMPO_SERVICEACCOUNT" ]; then
        echo "Usage: $0 setup TEMPO_SERVICEACCOUNT"
        exit 1
    fi

    # Delete leftovers of a previous run
    cleanup

    # Enable the APIs required for workload identity federation
    gcloud services enable iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com \
        || { echo "Failed to enable the IAM APIs"; exit 1; }

    # Find the workload identity provider which trusts the service account tokens of this cluster
    PROVIDER_NAME=$(gcloud iam workload-identity-pools providers list \
      --workload-identity-pool "$POOL_ID" \
      --location global \
      --filter "oidc.issuerUri=\"$CLUSTER_ISSUER\"" \
      --limit 1 \
      --format "value(name)" || true)
    if [ -z "$PROVIDER_NAME" ]; then
        echo "No workload identity provider for the issuer $CLUSTER_ISSUER found in the pool $POOL_ID"
        echo "On CRC, create it with: hack/install-cco-in-crc.sh setup-gcp-provider"
        exit 1
    fi
    echo "Using workload identity provider $PROVIDER_NAME"
    # PROVIDER_NAME is projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/POOL/providers/PROVIDER
    POOL_NAME="${PROVIDER_NAME%/providers/*}"

    # Without configured audiences, the provider accepts its own resource name as audience
    AUDIENCE=$(gcloud iam workload-identity-pools providers describe "$PROVIDER_NAME" --format "value(oidc.allowedAudiences[0])")
    [ -n "$AUDIENCE" ] || AUDIENCE="//iam.googleapis.com/${PROVIDER_NAME}"

    # Create the GCS bucket
    gcloud storage buckets create "gs://$BUCKET_NAME" --location "$GCP_LOCATION" \
        || { echo "Failed to create bucket"; exit 1; }
    echo "Bucket $BUCKET_NAME created successfully"

    # Create the GCP service account, which Tempo impersonates
    gcloud iam service-accounts create "$SHORT_NAME" --description "Tempo Operator e2e test ${NAMESPACE}" --quiet \
        || { echo "Failed to create service account"; exit 1; }
    echo "Service account $SERVICE_ACCOUNT_EMAIL created successfully"

    # Grant access to this bucket only
    retry gcloud storage buckets add-iam-policy-binding "gs://$BUCKET_NAME" \
      --role "roles/storage.admin" \
      --member "serviceAccount:$SERVICE_ACCOUNT_EMAIL" >/dev/null \
        || { echo "Failed to grant access to the bucket"; exit 1; }

    # Allow the Kubernetes service accounts to impersonate the GCP service account
    # (the query-frontend of TempoStack uses a separate service account)
    for serviceaccount in "$TEMPO_SERVICEACCOUNT" "${TEMPO_SERVICEACCOUNT}-query-frontend"; do
        retry gcloud iam service-accounts add-iam-policy-binding "$SERVICE_ACCOUNT_EMAIL" \
          --role "roles/iam.workloadIdentityUser" \
          --member "principal://iam.googleapis.com/${POOL_NAME}/subject/system:serviceaccount:${NAMESPACE}:${serviceaccount}" >/dev/null \
            || { echo "Failed to add workload identity binding"; exit 1; }
    done
    echo "Workload identity bindings created successfully"

    # Credential configuration for Tempo, the operator mounts the projected service account token at this path
    gcloud iam workload-identity-pools create-cred-config "$PROVIDER_NAME" \
      --service-account "$SERVICE_ACCOUNT_EMAIL" \
      --credential-source-file /var/run/secrets/storage/serviceaccount/token \
      --credential-source-type text \
      --output-file "${TMP_DIR}/key.json" \
        || { echo "Failed to create credential configuration"; exit 1; }

    # Create the secret with the bucket name, audience and credential configuration for Tempo
    kubectl -n "$NAMESPACE" create secret generic gcs-secret \
      --from-literal=bucketname="$BUCKET_NAME" \
      --from-literal=audience="$AUDIENCE" \
      --from-file=key.json="${TMP_DIR}/key.json" \
        || { echo "Failed to create secret"; exit 1; }
}

cleanup() {
    # Delete the service account, this also deletes its workload identity bindings
    if gcloud iam service-accounts describe "$SERVICE_ACCOUNT_EMAIL" >/dev/null 2>&1; then
        gcloud iam service-accounts delete "$SERVICE_ACCOUNT_EMAIL" --quiet || { echo "Failed to remove service account"; exit 1; }
        echo "Service account $SERVICE_ACCOUNT_EMAIL removed successfully"
    fi

    if gcloud storage buckets describe "gs://$BUCKET_NAME" >/dev/null 2>&1; then
        # Deletes all objects and the bucket itself
        gcloud storage rm --recursive "gs://$BUCKET_NAME" || { echo "Failed to remove bucket"; exit 1; }
        echo "Bucket $BUCKET_NAME removed successfully"
    fi
}

case "${1:-}" in
setup) setup ;;
cleanup) cleanup ;;
*)
    echo "Usage: $0 <setup TEMPO_SERVICEACCOUNT|cleanup>"
    exit 1
    ;;
esac
