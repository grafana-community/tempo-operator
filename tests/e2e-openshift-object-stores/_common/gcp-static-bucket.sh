#!/bin/bash
set -euo pipefail

# Usage: gcp-static-bucket.sh setup
#        gcp-static-bucket.sh cleanup

# Use a temporary gcloud configuration, to not modify the active account of the local gcloud CLI
export CLOUDSDK_CONFIG=$(mktemp -d)
trap 'rm -rf "$CLOUDSDK_CONFIG"' EXIT

if [ -n "${CLUSTER_PROFILE_DIR:-}" ]; then
    # Prow CI: Use the service account key of the cluster profile
    KEY_FILE="${CLUSTER_PROFILE_DIR}/gce.json"
elif oc get secret gcp-credentials -n kube-system >/dev/null 2>&1; then
    # cluster-bot, or any IPI GCP cluster
    KEY_FILE="${CLOUDSDK_CONFIG}/service_account.json"
    oc get secret gcp-credentials -n kube-system -o jsonpath='{.data.service_account\.json}' | base64 -d > "$KEY_FILE"
elif [ -n "${GOOGLE_APPLICATION_CREDENTIALS:-}" ]; then
    KEY_FILE="${GOOGLE_APPLICATION_CREDENTIALS}"
fi

# Tempo needs a service account key for this test
if [ -z "${KEY_FILE:-}" ] || [ ! -f "$KEY_FILE" ]; then
    echo "No GCP service account key found"
    cat <<'EOF'

To create a service account with a key, run:
  PROJECT=$(gcloud config get project)
  gcloud iam service-accounts create tempo-operator-e2e
  gcloud projects add-iam-policy-binding $PROJECT --member serviceAccount:tempo-operator-e2e@$PROJECT.iam.gserviceaccount.com --role roles/storage.admin
  gcloud iam service-accounts keys create tempo-operator-e2e.json --iam-account tempo-operator-e2e@$PROJECT.iam.gserviceaccount.com

Then export the path to the key file:
export GOOGLE_APPLICATION_CREDENTIALS=$PWD/tempo-operator-e2e.json
and re-run the test.
EOF
    exit 1
fi

gcloud auth activate-service-account --key-file "$KEY_FILE" --quiet || { echo "Failed to activate service account"; exit 1; }
# Not using 'gcloud config set project', because it validates the project using the Cloud Resource Manager API, which might not be enabled
export CLOUDSDK_CORE_PROJECT=$(jq -r .project_id "$KEY_FILE")

GCP_LOCATION="us-east1"
CLUSTER_ID=$(oc get clusterversion version -o jsonpath='{.spec.clusterID}') || { echo "Failed to get cluster ID"; exit 1; }
GCP_NAME_PREFIX="tempo-operator-e2e-${NAMESPACE}-${CLUSTER_ID:0:8}"
BUCKET_NAME="${GCP_NAME_PREFIX}"

echo "GCP resources managed by this script:"
echo "  GCS bucket: ${BUCKET_NAME} (location ${GCP_LOCATION})"
echo

setup() {
    # Delete leftovers of a previous run
    cleanup

    # Create the GCS bucket
    gcloud storage buckets create "gs://$BUCKET_NAME" --location "$GCP_LOCATION" \
        || { echo "Failed to create bucket"; exit 1; }
    echo "Bucket $BUCKET_NAME created successfully"

    # Create the secret with the bucket name and service account key for Tempo
    kubectl -n "$NAMESPACE" create secret generic gcs-secret \
      --from-literal=bucketname="$BUCKET_NAME" \
      --from-file=key.json="$KEY_FILE" \
        || { echo "Failed to create secret"; exit 1; }
}

cleanup() {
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
    echo "Usage: $0 <setup|cleanup>"
    exit 1
    ;;
esac
