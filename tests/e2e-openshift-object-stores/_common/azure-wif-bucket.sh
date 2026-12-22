#!/bin/bash
set -euo pipefail

# Usage: azure-wif-bucket.sh setup TEMPO_SERVICEACCOUNT
#        azure-wif-bucket.sh cleanup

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
# The logged-in account must be allowed to create role assignments (e.g. Owner or User Access Administrator).

AZURE_LOCATION="eastus"
CLUSTER_ID=$(oc get clusterversion version -o jsonpath='{.spec.clusterID}') || { echo "Failed to get cluster ID"; exit 1; }
AZURE_NAME_PREFIX="tempo-operator-e2e-${NAMESPACE}-${CLUSTER_ID:0:8}"
RESOURCE_GROUP_NAME="${AZURE_NAME_PREFIX}"
# Storage account names must be globally unique, 3-24 characters long and contain only lowercase letters and numbers
STORAGE_ACCOUNT_NAME="tempoe2e$(echo -n "$AZURE_NAME_PREFIX" | sha1sum | cut -c1-16)"
CONTAINER_NAME="tempo"
IDENTITY_NAME="${AZURE_NAME_PREFIX}"
AUDIENCE="api://AzureADTokenExchange"
TEMPO_SERVICEACCOUNT="${2:-}"

echo "Azure resources managed by this script:"
echo "  Resource group:   ${RESOURCE_GROUP_NAME} (location ${AZURE_LOCATION})"
echo "  Storage account:  ${STORAGE_ACCOUNT_NAME}"
echo "  Container:        ${CONTAINER_NAME}"
echo "  Managed identity: ${IDENTITY_NAME}"
echo

setup() {
    if [ -z "$TEMPO_SERVICEACCOUNT" ]; then
        echo "Usage: $0 setup TEMPO_SERVICEACCOUNT"
        exit 1
    fi

    # Delete leftovers of a previous run
    cleanup

    # New subscriptions do not have all resource providers registered.
    # Without the Microsoft.Storage provider, 'az storage account create' fails with a misleading 'SubscriptionNotFound' error.
    for provider in Microsoft.Storage Microsoft.ManagedIdentity; do
        if [ "$(az provider show --namespace "$provider" --query registrationState -o tsv)" != "Registered" ]; then
            echo "Registering resource provider $provider"
            az provider register --namespace "$provider" --wait || { echo "Failed to register resource provider $provider"; exit 1; }
        fi
    done

    # Create the resource group, which contains all resources of this test
    az group create --name "$RESOURCE_GROUP_NAME" --location "$AZURE_LOCATION" >/dev/null \
        || { echo "Failed to create resource group"; exit 1; }
    echo "Resource group $RESOURCE_GROUP_NAME created successfully"

    # Create the storage account
    STORAGE_ACCOUNT_ID=$(az storage account create \
      --name "$STORAGE_ACCOUNT_NAME" \
      --resource-group "$RESOURCE_GROUP_NAME" \
      --location "$AZURE_LOCATION" \
      --sku Standard_LRS \
      --query id -o tsv \
      --only-show-errors) \
        || { echo "Failed to create storage account"; exit 1; }
    echo "Storage account $STORAGE_ACCOUNT_NAME created successfully"

    # Create the container via the management API, Tempo authenticates with the managed identity and doesn't need the account key
    az storage container-rm create \
      --name "$CONTAINER_NAME" \
      --storage-account "$STORAGE_ACCOUNT_NAME" \
      --resource-group "$RESOURCE_GROUP_NAME" >/dev/null \
        || { echo "Failed to create storage container"; exit 1; }
    echo "Container $CONTAINER_NAME created successfully"

    # The managed identity lives in the test resource group, therefore deleting the resource group also deletes
    # the identity, its federated credentials and the role assignment scoped to the storage account.
    IDENTITY=$(az identity create \
      --name "$IDENTITY_NAME" \
      --resource-group "$RESOURCE_GROUP_NAME" \
      --location "$AZURE_LOCATION") \
        || { echo "Failed to create managed identity"; exit 1; }
    CLIENT_ID=$(echo "$IDENTITY" | jq -r .clientId)
    PRINCIPAL_ID=$(echo "$IDENTITY" | jq -r .principalId)
    TENANT_ID=$(echo "$IDENTITY" | jq -r .tenantId)
    echo "Managed identity $IDENTITY_NAME created successfully"

    # Trust the service account tokens of the cluster (the query-frontend of TempoStack uses a separate service account)
    CLUSTER_ISSUER=$(oc get authentication cluster -o jsonpath='{.spec.serviceAccountIssuer}')
    for serviceaccount in "$TEMPO_SERVICEACCOUNT" "${TEMPO_SERVICEACCOUNT}-query-frontend"; do
        az identity federated-credential create \
          --name "$serviceaccount" \
          --identity-name "$IDENTITY_NAME" \
          --resource-group "$RESOURCE_GROUP_NAME" \
          --issuer "$CLUSTER_ISSUER" \
          --subject "system:serviceaccount:${NAMESPACE}:${serviceaccount}" \
          --audiences "$AUDIENCE" >/dev/null \
            || { echo "Failed to create federated credential"; exit 1; }
    done
    echo "Federated credentials for issuer $CLUSTER_ISSUER created successfully"

    # Grant access to this storage account only.
    # --assignee-object-id and --assignee-principal-type avoid failures while the new identity propagates in Microsoft Entra ID.
    az role assignment create \
      --role "Storage Blob Data Contributor" \
      --assignee-object-id "$PRINCIPAL_ID" \
      --assignee-principal-type ServicePrincipal \
      --scope "$STORAGE_ACCOUNT_ID" >/dev/null \
        || { echo "Failed to create role assignment"; exit 1; }
    echo "Role assignment for managed identity $IDENTITY_NAME created successfully"

    # Create the secret with the storage account and managed identity for Tempo
    kubectl -n "$NAMESPACE" create secret generic azure-secret \
      --from-literal=container="$CONTAINER_NAME" \
      --from-literal=account_name="$STORAGE_ACCOUNT_NAME" \
      --from-literal=client_id="$CLIENT_ID" \
      --from-literal=audience="$AUDIENCE" \
      --from-literal=tenant_id="$TENANT_ID" \
        || { echo "Failed to create secret"; exit 1; }
}

cleanup() {
    # Deleting the resource group also deletes all resources inside it and the role assignments scoped to them.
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
    echo "Usage: $0 <setup TEMPO_SERVICEACCOUNT|cleanup>"
    exit 1
    ;;
esac
