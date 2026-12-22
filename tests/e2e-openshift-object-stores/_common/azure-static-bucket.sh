#!/bin/bash
set -euo pipefail

# Usage: azure-static-bucket.sh setup
#        azure-static-bucket.sh cleanup

if ! az account show >/dev/null 2>&1; then
    if [ -n "${CLUSTER_PROFILE_DIR:-}" ] && [ -f "${CLUSTER_PROFILE_DIR}/osServicePrincipal.json" ]; then
        # Prow CI: Log in with the service principal of the cluster profile
        SP_FILE="${CLUSTER_PROFILE_DIR}/osServicePrincipal.json"
        az login --service-principal \
          --username "$(jq -r .clientId "$SP_FILE")" \
          --password "$(jq -r .clientSecret "$SP_FILE")" \
          --tenant "$(jq -r .tenantId "$SP_FILE")" >/dev/null \
            || { echo "Failed to log in to Azure"; exit 1; }
        az account set --subscription "$(jq -r .subscriptionId "$SP_FILE")"
    else
        echo "Not logged in to Azure, please run 'az login' and re-run the test."
        exit 1
    fi
fi
# Otherwise use the local Azure CLI login.

AZURE_LOCATION="eastus"
CLUSTER_ID=$(oc get clusterversion version -o jsonpath='{.spec.clusterID}') || { echo "Failed to get cluster ID"; exit 1; }
AZURE_NAME_PREFIX="tempo-operator-e2e-${NAMESPACE}-${CLUSTER_ID:0:8}"
RESOURCE_GROUP_NAME="${AZURE_NAME_PREFIX}"
# Storage account names must be globally unique, 3-24 characters long and contain only lowercase letters and numbers
STORAGE_ACCOUNT_NAME="tempoe2e$(echo -n "$AZURE_NAME_PREFIX" | sha1sum | cut -c1-16)"
CONTAINER_NAME="tempo"

echo "Azure resources managed by this script:"
echo "  Resource group:  ${RESOURCE_GROUP_NAME} (location ${AZURE_LOCATION})"
echo "  Storage account: ${STORAGE_ACCOUNT_NAME}"
echo "  Container:       ${CONTAINER_NAME}"
echo

setup() {
    # Delete leftovers of a previous run
    cleanup

    # New subscriptions do not have all resource providers registered.
    # Without the Microsoft.Storage provider, 'az storage account create' fails with a misleading 'SubscriptionNotFound' error.
    if [ "$(az provider show --namespace Microsoft.Storage --query registrationState -o tsv)" != "Registered" ]; then
        echo "Registering resource provider Microsoft.Storage"
        az provider register --namespace Microsoft.Storage --wait || { echo "Failed to register resource provider Microsoft.Storage"; exit 1; }
    fi

    # Create the resource group, which contains all resources of this test
    az group create --name "$RESOURCE_GROUP_NAME" --location "$AZURE_LOCATION" >/dev/null \
        || { echo "Failed to create resource group"; exit 1; }
    echo "Resource group $RESOURCE_GROUP_NAME created successfully"

    # Create the storage account
    az storage account create \
      --name "$STORAGE_ACCOUNT_NAME" \
      --resource-group "$RESOURCE_GROUP_NAME" \
      --location "$AZURE_LOCATION" \
      --sku Standard_LRS \
      --only-show-errors >/dev/null \
        || { echo "Failed to create storage account"; exit 1; }
    echo "Storage account $STORAGE_ACCOUNT_NAME created successfully"

    # Get the account key, Tempo authenticates with it
    ACCOUNT_KEY=$(az storage account keys list --account-name "$STORAGE_ACCOUNT_NAME" --resource-group "$RESOURCE_GROUP_NAME" --query "[0].value" -o tsv) \
        || { echo "Failed to list storage account keys"; exit 1; }

    # Create the container
    az storage container create \
      --name "$CONTAINER_NAME" \
      --account-name "$STORAGE_ACCOUNT_NAME" \
      --account-key "$ACCOUNT_KEY" \
      --auth-mode key \
      --fail-on-exist >/dev/null \
        || { echo "Failed to create storage container"; exit 1; }
    echo "Container $CONTAINER_NAME created successfully"

    # Create the secret with the storage account and account key for Tempo
    kubectl -n "$NAMESPACE" create secret generic azure-secret \
      --from-literal=container="$CONTAINER_NAME" \
      --from-literal=account_name="$STORAGE_ACCOUNT_NAME" \
      --from-literal=account_key="$ACCOUNT_KEY" \
        || { echo "Failed to create secret"; exit 1; }
}

cleanup() {
    # Deleting the resource group also deletes the storage account and container.
    # 'az group delete' waits until the deletion is complete.
    if [ "$(az group exists --name "$RESOURCE_GROUP_NAME")" == "true" ]; then
        az group delete --name "$RESOURCE_GROUP_NAME" --yes || { echo "Failed to remove resource group"; exit 1; }
        echo "Resource group $RESOURCE_GROUP_NAME removed successfully"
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
