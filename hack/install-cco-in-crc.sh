#!/bin/bash
# Run the Cloud Credential Operator (CCO) in AWS STS mode on an OpenShift Local (CRC) cluster, so that CredentialsRequests with an STS role ARN get provisioned.
# Optionally register the cluster's OIDC issuer in GCP, for the GCP Workload Identity Federation e2e tests.
#
# Usage:
#   ./hack/install-cco-in-crc.sh setup        # steps 1-7; safe to rerun, e.g. after the CCO pod restarted (crc stop/start)
#   ./hack/install-cco-in-crc.sh smoke-test   # step 7 only
#   ./hack/install-cco-in-crc.sh cleanup      # delete the S3 bucket and the IAM OIDC provider created by ccoctl
#   ./hack/install-cco-in-crc.sh setup-gcp-provider    # create a GCP workload identity pool and provider for the issuer (after setup)
#   ./hack/install-cco-in-crc.sh cleanup-gcp-provider  # delete the GCP workload identity pool and provider
#
# Settings (not configurable):
#   AWS region   us-east-2 (same as the e2e tests)
#   OIDC bucket  openshift-crc-sts-<local username>-oidc (and the matching IAM OIDC provider)
#   GCP project  the project of the gcloud CLI (gcloud config get project)
#   GCP pool     openshift-crc-sts-<local username> with the OIDC provider "cluster"
#   Work dir     ./.cco-setup (ccoctl binary and its output; deleted when the command succeeds)
#
# WARNING: unsupported workarounds, only for throwaway CRC instances. Enabling the CloudCredential
# capability cannot be undone; use `crc delete && crc start` to get a clean cluster.
set -euo pipefail

declare -rx AWS_PAGER=""
declare -rx AWS_REGION=us-east-2
readonly CRC_SERVER=https://api.crc.testing:6443
readonly AWS_NAME_PREFIX="openshift-crc-sts-$(whoami)"
# ccoctl names the S3 bucket "<name>-oidc" and the IAM OIDC provider after the bucket URL.
readonly OIDC_NAME="${AWS_NAME_PREFIX}"
readonly OIDC_BUCKET="${OIDC_NAME}-oidc"
readonly OIDC_URL="https://${OIDC_BUCKET}.s3.${AWS_REGION}.amazonaws.com"
readonly WORKDIR="$PWD/.cco-setup"
readonly CCOCTL="$WORKDIR/ccoctl"
readonly CCO_NS=openshift-cloud-credential-operator
readonly GCP_POOL_ID="${AWS_NAME_PREFIX}"
readonly GCP_PROVIDER_ID=cluster

log() { echo -e "\n==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
usage() { sed -n '/^set -euo/q; 2,$s/^# \{0,1\}//p' "$0"; exit 1; }

check_prereqs() {
  local cmd server
  for cmd in oc jq curl base64; do
    command -v "$cmd" >/dev/null || die "$cmd not found in PATH"
  done
  server=$(oc whoami --show-server) && oc whoami >/dev/null || die "oc is not logged in"
  [ "$server" = "$CRC_SERVER" ] || die "oc points at $server, not a CRC cluster (expected $CRC_SERVER)"
  [ "$(oc auth can-i '*' '*' --all-namespaces)" = "yes" ] || die "oc user is not cluster-admin"
  mkdir -p "$WORKDIR"
}

check_aws_prereqs() {
  command -v aws >/dev/null || die "aws not found in PATH"
  aws sts get-caller-identity >/dev/null || die "aws CLI is not logged in"
  [ "${#OIDC_BUCKET}" -le 63 ] || die "S3 bucket name $OIDC_BUCKET is longer than 63 characters"
}

check_gcp_prereqs() {
  command -v gcloud >/dev/null || die "gcloud not found in PATH"
  GCP_PROJECT=$(gcloud config get project 2>/dev/null)
  [ -n "$GCP_PROJECT" ] || die "no GCP project configured, run 'gcloud config set project PROJECT_ID'"
  export CLOUDSDK_CORE_PROJECT="$GCP_PROJECT"
  # Workload identity pool IDs must be 4-32 characters long
  [ "${#GCP_POOL_ID}" -le 32 ] || die "workload identity pool ID $GCP_POOL_ID is longer than 32 characters"
}

confirm() {
  local account
  account=$(aws sts get-caller-identity --query Account --output text)
  cat <<EOF
Cluster:     $CRC_SERVER
AWS account: $account
AWS region:  $AWS_REGION

Changes on the cluster:
  - enable the CloudCredential capability (permanent) and remove CRC's CVO overrides for CCO
  - set the service account issuer to ${OIDC_URL}
    (kube-apiserver rollout)
  - set cloudcredential/cluster credentialsMode to Manual
  - temporarily report the platform as AWS to restart CCO (MCP master paused meanwhile)

AWS resources created in account $account (by ccoctl):
  - S3 bucket ${OIDC_BUCKET}, publicly readable through a bucket policy
  - IAM OIDC provider ${OIDC_BUCKET} (audiences: openshift, sts.amazonaws.com)

Remove the AWS resources with: $0 cleanup

EOF
  read -r -p "Continue? [y/N] " answer
  [[ "$answer" =~ ^[yY]$ ]] || die "aborted"
}

# The CCO log line telling which actuator the running pod uses.
cco_actuator() {
  oc logs -n "$CCO_NS" deploy/cloud-credential-operator -c cloud-credential-operator 2>/dev/null \
    | grep -oE 'initializing (AWS|no-op) actuator' | tail -1
}

step1_enable_cco() {
  log "Step 1: enable the CloudCredential capability"
  # Add the capability, and drop CRC's CVO overrides that mark the CCO Deployment and
  # ClusterOperator as unmanaged (otherwise CVO never creates them). Idempotent.
  oc patch clusterversion version --type merge -p "$(oc get clusterversion version -o json | jq -c '{spec: {
    capabilities: {additionalEnabledCapabilities: (.spec.capabilities.additionalEnabledCapabilities // []
      | if index("CloudCredential") then . else . + ["CloudCredential"] end)},
    overrides: [.spec.overrides[]? | select(.name != "cloud-credential-operator" and .name != "cloud-credential")]
  }}')"
  oc wait --for=create clusteroperator/cloud-credential --timeout=15m
  oc wait --for=condition=Available clusteroperator/cloud-credential --timeout=10m
  oc wait --for=create cloudcredential/cluster --timeout=5m
}

step2_get_ccoctl() {
  log "Step 2: get ccoctl"
  if [ -x "$CCOCTL" ]; then
    echo "using $CCOCTL"
    return
  fi
  # ccoctl ships in the operator image, so copy it out of the running CCO pod.
  local pod
  pod=$(oc get pod -n "$CCO_NS" -l app=cloud-credential-operator -o jsonpath='{.items[0].metadata.name}')
  [ -n "$pod" ] || die "no cloud-credential-operator pod found in $CCO_NS"
  oc cp -n "$CCO_NS" -c cloud-credential-operator "$pod:/usr/bin/ccoctl.rhel9" "$CCOCTL"
  chmod +x "$CCOCTL"
  "$CCOCTL" --help >/dev/null
}

step3_create_identity_provider() {
  log "Step 3: publish the service account signing key as an OIDC provider"
  local cm pubkey="$WORKDIR/serviceaccount-signer.public"
  cm=$(oc get configmap bound-sa-token-signing-certs -n openshift-kube-apiserver -o json)
  [ "$(jq '.data | length' <<<"$cm")" -eq 1 ] \
    || die "more than one signing key found; keys.json must contain all of them, merge it by hand"
  jq -r '.data[]' <<<"$cm" > "$pubkey"

  # Always run ccoctl, it is idempotent: it reuses the bucket and IAM provider if they exist
  # (and are ours), and re-uploads keys.json so it matches this cluster's current signing key.
  echo "creating (or reusing) S3 bucket (public read) and IAM OIDC provider ${OIDC_BUCKET},"
  echo "uploading .well-known/openid-configuration and keys.json"
  "$CCOCTL" aws create-identity-provider --name "$OIDC_NAME" --region "$AWS_REGION" \
    --public-key-file "$pubkey" --output-dir "$WORKDIR/ccoctl-out"

  curl -fsS "$OIDC_URL/.well-known/openid-configuration" >/dev/null \
    || die "$OIDC_URL/.well-known/openid-configuration is not publicly readable (S3 Block Public Access?)"
}

step4_set_issuer() {
  log "Step 4: set the service account issuer"
  if [ "$(oc get authentication.config.openshift.io cluster -o jsonpath='{.spec.serviceAccountIssuer}')" = "$OIDC_URL" ]; then
    echo "already set"
  else
    oc patch authentication.config.openshift.io cluster --type merge -p "{\"spec\":{\"serviceAccountIssuer\":\"$OIDC_URL\"}}"
    echo "waiting for the kube-apiserver rollout to start..."
    oc wait --for=condition=Progressing=True clusteroperator/kube-apiserver --timeout=3m || true
  fi
  echo "waiting for the kube-apiserver rollout to finish (can take 10+ minutes on CRC)..."
  oc wait --for=condition=Progressing=False clusteroperator/kube-apiserver --timeout=30m
  oc wait --for=condition=Available clusteroperator/kube-apiserver --timeout=5m

  # The kube-apiserver's discovery document names the issuer it puts into new tokens.
  local iss
  iss=$(oc get --raw /.well-known/openid-configuration | jq -r .issuer)
  [ "$iss" = "$OIDC_URL" ] || die "kube-apiserver issues tokens for '$iss', expected '$OIDC_URL'"
  echo "new tokens use issuer $iss"
}

step5_set_manual_mode() {
  log "Step 5: set CCO to manual mode"
  oc patch cloudcredential cluster --type merge -p '{"spec":{"credentialsMode":"Manual"}}'
}

step6_start_cco_with_aws_actuator() {
  log "Step 6: start CCO with the AWS actuator"
  if [ "$(cco_actuator)" = "initializing AWS actuator" ]; then
    echo "CCO already runs the AWS actuator"
    return
  fi

  # CCO picks its actuator at startup from the infrastructure platform. Report AWS while it
  # restarts, with MCP master paused so MCO doesn't roll AWS-specific config onto the node.
  local rendered actuator
  rendered=$(oc get mcp master -o jsonpath='{.spec.configuration.name}')
  echo "pausing MCP master (rendered config: $rendered)"
  oc patch mcp master --type merge -p '{"spec":{"paused":true}}'

  restore_platform() {
    echo "switching the platform back to None"
    oc patch infrastructure cluster --subresource=status --type merge -p '{"status":{"platformStatus":{"type":"None","aws":null}}}'

    # Unpause only once MCO has fully processed the switch back. The pool alone is not enough:
    # right after the switch it still shows $rendered because MCO has not rendered the AWS config
    # yet, and that config lands moments later. Applied, it reboots the node into AWS kubelet units
    # that need EC2 metadata, and kubelet never comes back.
    echo "waiting for MCO to re-render from platform None and stay on $rendered for 30s..."
    local stable=0 deadline=$((SECONDS + 600)) platform generation observed templates pool
    while [ "$stable" -lt 3 ]; do
      if [ $SECONDS -ge $deadline ]; then
        echo "ERROR: MCO did not settle on $rendered; MCP master is LEFT PAUSED." >&2
        echo "Unpause once 'oc get mcp master' targets $rendered: oc patch mcp master --type merge -p '{\"spec\":{\"paused\":false}}'" >&2
        return 1
      fi
      sleep 10

      read -r platform generation observed templates <<<"$(oc get controllerconfig machine-config-controller -o jsonpath='{.spec.infra.status.platformStatus.type} {.metadata.generation} {.status.observedGeneration} {.status.conditions[?(@.type=="TemplateControllerCompleted")].status}' || true)"
      pool=$(oc get mcp master -o jsonpath='{.spec.configuration.name}' || true)
      echo "  platform=$platform generation=$observed/$generation templates=$templates pool=$pool"

      if [ "$platform" = None ] &&            # MCO picked up the switch back to None,
         [ "$observed" = "$generation" ] &&   # its template controller processed that change
         [ "$templates" = True ] &&           # and finished rendering,
         [ "$pool" = "$rendered" ]; then      # and the pool is back on the original config
        stable=$((stable + 1))
      else
        stable=0
      fi
    done
    oc patch mcp master --type merge -p '{"spec":{"paused":false}}'
  }
  trap restore_platform EXIT

  oc patch infrastructure cluster --subresource=status --type merge \
    -p "{\"status\":{\"platformStatus\":{\"type\":\"AWS\",\"aws\":{\"region\":\"$AWS_REGION\"}}}}"
  oc delete pod -n "$CCO_NS" -l app=cloud-credential-operator --wait=true
  oc rollout status deployment/cloud-credential-operator -n "$CCO_NS" --timeout=5m
  for _ in {1..18}; do
    actuator=$(cco_actuator) && [ -n "$actuator" ] && break
    sleep 10
  done
  echo "CCO: ${actuator:-no actuator logged after 3 minutes}"

  trap - EXIT
  restore_platform
  [ "$actuator" = "initializing AWS actuator" ] || die "CCO did not start the AWS actuator"
}

step7_smoke_test() {
  log "Step 7: smoke-test CCO"
  local ns=cco-smoke
  oc delete namespace "$ns" --ignore-not-found --wait=true
  oc create namespace "$ns"
  oc apply -f - <<EOF
apiVersion: cloudcredential.openshift.io/v1
kind: CredentialsRequest
metadata:
  name: smoke
  namespace: $ns
spec:
  cloudTokenPath: /var/run/secrets/storage/serviceaccount/token
  serviceAccountNames: [smoke]
  secretRef:
    name: smoke-managed-credentials
    namespace: $ns
  providerSpec:
    apiVersion: cloudcredential.openshift.io/v1
    kind: AWSProviderSpec
    stsIAMRoleARN: arn:aws:iam::123456789012:role/smoke
    statementEntries:
    - action: ["s3:GetObject"]
      effect: Allow
      resource: "arn:aws:s3:*:*:*"
EOF
  if ! oc wait credentialsrequest/smoke -n "$ns" --for=jsonpath='{.status.provisioned}'=true --timeout=2m; then
    echo "CCO actuator: $(cco_actuator)" >&2
    oc logs -n "$CCO_NS" deploy/cloud-credential-operator -c cloud-credential-operator --tail=30 >&2
    die "CredentialsRequest was not provisioned"
  fi
  oc get secret smoke-managed-credentials -n "$ns" -o jsonpath='{.data.credentials}' | base64 -d
  echo
  oc delete namespace "$ns" --wait=false
  echo "smoke test passed"
}

setup_gcp_provider() {
  log "Create the GCP workload identity pool and provider"
  [ "$(oc get authentication.config.openshift.io cluster -o jsonpath='{.spec.serviceAccountIssuer}')" = "$OIDC_URL" ] \
    || die "the service account issuer is not $OIDC_URL, run '$0 setup' first"

  cat <<EOF
GCP project: $GCP_PROJECT

GCP resources created in project $GCP_PROJECT:
  - workload identity pool ${GCP_POOL_ID}
  - OIDC provider ${GCP_PROVIDER_ID} in this pool, trusting tokens of the issuer ${OIDC_URL}

Remove the GCP resources with: $0 cleanup-gcp-provider

EOF
  read -r -p "Continue? [y/N] " answer
  [[ "$answer" =~ ^[yY]$ ]] || die "aborted"

  gcloud services enable iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com

  # Deleted pools and providers are kept for 30 days and their IDs can't be reused, therefore undelete them if they exist.
  local pool_state provider_state
  pool_state=$(gcloud iam workload-identity-pools describe "$GCP_POOL_ID" --location global --format "value(state)" 2>/dev/null || true)
  if [ -z "$pool_state" ]; then
    gcloud iam workload-identity-pools create "$GCP_POOL_ID" --location global --quiet
  elif [ "$pool_state" = "DELETED" ]; then
    gcloud iam workload-identity-pools undelete "$GCP_POOL_ID" --location global --quiet
  fi

  provider_state=$(gcloud iam workload-identity-pools providers describe "$GCP_PROVIDER_ID" --workload-identity-pool "$GCP_POOL_ID" --location global --format "value(state)" 2>/dev/null || true)
  if [ -z "$provider_state" ]; then
    gcloud iam workload-identity-pools providers create-oidc "$GCP_PROVIDER_ID" \
      --workload-identity-pool "$GCP_POOL_ID" \
      --location global \
      --issuer-uri "$OIDC_URL" \
      --attribute-mapping "google.subject=assertion.sub" \
      --quiet
  else
    if [ "$provider_state" = "DELETED" ]; then
      gcloud iam workload-identity-pools providers undelete "$GCP_PROVIDER_ID" --workload-identity-pool "$GCP_POOL_ID" --location global --quiet
    fi
    # The issuer might have changed since the provider was created
    gcloud iam workload-identity-pools providers update-oidc "$GCP_PROVIDER_ID" \
      --workload-identity-pool "$GCP_POOL_ID" \
      --location global \
      --issuer-uri "$OIDC_URL" \
      --quiet
  fi
  echo "workload identity provider $GCP_PROVIDER_ID in pool $GCP_POOL_ID is ready"
}

cleanup_gcp_provider() {
  log "Delete the GCP workload identity pool and provider"
  # Deleting the pool also deletes its provider.
  if [ "$(gcloud iam workload-identity-pools describe "$GCP_POOL_ID" --location global --format "value(state)" 2>/dev/null || true)" = "ACTIVE" ]; then
    gcloud iam workload-identity-pools delete "$GCP_POOL_ID" --location global --quiet
    echo "workload identity pool $GCP_POOL_ID deleted"
  else
    echo "workload identity pool $GCP_POOL_ID does not exist"
  fi
}

cleanup() {
  log "Delete the OIDC bucket and IAM provider"
  step2_get_ccoctl
  echo "deleting S3 bucket (with its contents) and IAM OIDC provider ${OIDC_BUCKET}"
  "$CCOCTL" aws delete --name "$OIDC_NAME" --region "$AWS_REGION"
  echo "The CRC cluster itself cannot be fully reverted; use 'crc delete && crc start' for a clean cluster."
}

case "${1:-}" in
  setup|cleanup) check_prereqs; check_aws_prereqs ;;
  smoke-test) check_prereqs ;;
  setup-gcp-provider|cleanup-gcp-provider) check_prereqs; check_gcp_prereqs ;;
  *) usage ;;
esac

case "$1" in
  setup)
    confirm
    step1_enable_cco
    step2_get_ccoctl
    step3_create_identity_provider
    step4_set_issuer
    step5_set_manual_mode
    step6_start_cco_with_aws_actuator
    step7_smoke_test
    log "Done. Cloud Credential Operator is enabled in Manual credentials mode with AWS Security Token Service."
    echo "To delete the AWS resources (S3 bucket and IAM OIDC provider $OIDC_BUCKET), run: $0 cleanup"
    ;;
  smoke-test) step7_smoke_test ;;
  cleanup) cleanup ;;
  setup-gcp-provider) setup_gcp_provider ;;
  cleanup-gcp-provider) cleanup_gcp_provider ;;
esac

# Only reached on success; on failure the work dir is kept for debugging and reruns.
rm -rf "$WORKDIR"
