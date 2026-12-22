#!/bin/bash
set -euo pipefail

# Usage: ibm-static-bucket.sh setup
#        ibm-static-bucket.sh cleanup

export IBMCLOUD_VERSION_CHECK=false
IBM_REGION="us-east"

if ! ibmcloud iam oauth-tokens >/dev/null 2>&1; then
    if [ -n "${CLUSTER_PROFILE_DIR:-}" ] && [ -f "${CLUSTER_PROFILE_DIR}/ibmcloud-api-key" ]; then
        # Prow CI: Use the API key of the cluster profile
        export IBMCLOUD_API_KEY=$(cat "${CLUSTER_PROFILE_DIR}/ibmcloud-api-key")
    elif oc get secret qe-ibmcloud-creds -n kube-system >/dev/null 2>&1; then
        # QE IBM Cloud clusters
        export IBMCLOUD_API_KEY=$(oc get secret qe-ibmcloud-creds -n kube-system -o jsonpath='{.data.apiKey}' | base64 -d)
    fi

    if [ -n "${IBMCLOUD_API_KEY:-}" ]; then
        # Log in with the API key from the IBMCLOUD_API_KEY environment variable
        ibmcloud login -r "$IBM_REGION" -q >/dev/null || { echo "Failed to log in to IBM Cloud"; exit 1; }
    else
        echo "Not logged in to IBM Cloud, please run 'ibmcloud login --sso' and re-run the test."
        exit 1
    fi
fi
# Otherwise use the local ibmcloud CLI login.

if ! ibmcloud plugin show cloud-object-storage >/dev/null 2>&1; then
    ibmcloud plugin install -f cloud-object-storage >/dev/null || { echo "Failed to install cloud-object-storage plugin"; exit 1; }
fi

CLUSTER_ID=$(oc get clusterversion version -o jsonpath='{.spec.clusterID}') || { echo "Failed to get cluster ID"; exit 1; }
IBM_NAME_PREFIX="tempo-operator-e2e-${NAMESPACE}-${CLUSTER_ID:0:8}"
# Resource group names are limited to 40 characters
RESOURCE_GROUP_NAME="tempo-e2e-$(echo -n "$IBM_NAME_PREFIX" | sha1sum | cut -c1-16)"
SERVICE_INSTANCE_NAME="${IBM_NAME_PREFIX}"
SERVICE_KEY_NAME="${IBM_NAME_PREFIX}"
# The name of a deleted bucket is reserved for 15 minutes, therefore use a new bucket name for every test run.
# Bucket names are limited to 63 characters.
BUCKET_NAME_PREFIX="tempo-e2e-${NAMESPACE}-${CLUSTER_ID:0:8}"

echo "IBM Cloud resources managed by this script:"
echo "  Resource group:       ${RESOURCE_GROUP_NAME}"
echo "  COS service instance: ${SERVICE_INSTANCE_NAME}"
echo "  COS service key:      ${SERVICE_KEY_NAME}"
echo "  COS bucket:           ${BUCKET_NAME_PREFIX}-<timestamp> (region ${IBM_REGION})"
echo

# The resource group and COS region are passed to every command (-g and --region),
# to not modify the targeted resource group and the COS plugin configuration of the local ibmcloud CLI.

setup() {
    # Delete leftovers of a previous run
    cleanup

    # Create the resource group, which contains all resources of this test
    ibmcloud resource group-create "$RESOURCE_GROUP_NAME" -q >/dev/null \
        || { echo "Failed to create resource group"; exit 1; }
    echo "Resource group $RESOURCE_GROUP_NAME created successfully"

    # Create the Cloud Object Storage service instance
    ibmcloud resource service-instance-create "$SERVICE_INSTANCE_NAME" cloud-object-storage standard global -d premium-global-deployment -g "$RESOURCE_GROUP_NAME" -q >/dev/null \
        || { echo "Failed to create COS service instance"; exit 1; }
    echo "COS service instance $SERVICE_INSTANCE_NAME created successfully"

    # Tempo uses the S3 API, which requires HMAC credentials
    SERVICE_KEY=$(ibmcloud resource service-key-create "$SERVICE_KEY_NAME" Writer --instance-name "$SERVICE_INSTANCE_NAME" --parameters '{"HMAC":true}' -g "$RESOURCE_GROUP_NAME" -o json) \
        || { echo "Failed to create COS service key"; exit 1; }
    echo "COS service key $SERVICE_KEY_NAME created successfully"

    # Create the secret before the bucket, because cleanup reads the bucket name from the secret
    BUCKET_NAME="${BUCKET_NAME_PREFIX}-$(date +%s)"
    kubectl -n "$NAMESPACE" create secret generic ibm-cos-secret \
      --from-literal=bucket="$BUCKET_NAME" \
      --from-literal=endpoint="https://s3.${IBM_REGION}.cloud-object-storage.appdomain.cloud" \
      --from-literal=access_key_id="$(echo "$SERVICE_KEY" | jq -r '.credentials.cos_hmac_keys.access_key_id')" \
      --from-literal=access_key_secret="$(echo "$SERVICE_KEY" | jq -r '.credentials.cos_hmac_keys.secret_access_key')" \
        || { echo "Failed to create secret"; exit 1; }

    # Create the bucket in the service instance
    SERVICE_INSTANCE_CRN=$(ibmcloud resource service-instance "$SERVICE_INSTANCE_NAME" -g "$RESOURCE_GROUP_NAME" -o json | jq -r '.[0].crn')
    ibmcloud cos bucket-create --bucket "$BUCKET_NAME" --ibm-service-instance-id "$SERVICE_INSTANCE_CRN" --class standard --region "$IBM_REGION" >/dev/null \
        || { echo "Failed to create bucket"; exit 1; }
    echo "Bucket $BUCKET_NAME created successfully"
}

cleanup() {
    # Nothing to delete if the resource group does not exist
    if ! ibmcloud resource group "$RESOURCE_GROUP_NAME" -q >/dev/null 2>&1; then
        return
    fi

    # Delete the bucket and the service instance, if they exist
    if ibmcloud resource service-instance "$SERVICE_INSTANCE_NAME" -g "$RESOURCE_GROUP_NAME" -q >/dev/null 2>&1; then
        # The bucket name is unique per test run, read it from the secret created by setup
        BUCKET_NAME=""
        if kubectl -n "$NAMESPACE" get secret ibm-cos-secret >/dev/null 2>&1; then
            BUCKET_NAME=$(kubectl -n "$NAMESPACE" get secret ibm-cos-secret -o jsonpath='{.data.bucket}' | base64 -d)
        fi

        if [ -n "$BUCKET_NAME" ] && ibmcloud cos bucket-head --bucket "$BUCKET_NAME" --region "$IBM_REGION" >/dev/null 2>&1; then
            # Delete all objects in the bucket, and the bucket
            ibmcloud cos objects --bucket "$BUCKET_NAME" --region "$IBM_REGION" --output json | jq -r '.Contents // [] | .[].Key' | xargs -r -I {} ibmcloud cos object-delete --bucket "$BUCKET_NAME" --region "$IBM_REGION" --key {} --force
            ibmcloud cos bucket-delete --bucket "$BUCKET_NAME" --region "$IBM_REGION" --force
        fi

        # Delete the service instance and service key
        ibmcloud resource service-instance-delete "$SERVICE_INSTANCE_NAME" -g "$RESOURCE_GROUP_NAME" --recursive --force
    fi

    # Delete the resource group
    ibmcloud resource group-delete "$RESOURCE_GROUP_NAME" --force
}

case "${1:-}" in
setup) setup ;;
cleanup) cleanup ;;
*)
    echo "Usage: $0 <setup|cleanup>"
    exit 1
    ;;
esac
