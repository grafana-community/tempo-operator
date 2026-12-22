#!/bin/bash
set -euo pipefail

# Usage: aws-sts-bucket.sh setup TEMPO_SERVICEACCOUNT
#        aws-sts-bucket.sh cleanup

if [ -n "${CLUSTER_PROFILE_DIR:-}" ]; then
    # Prow CI: Use AWS credentials from CLUSTER_PROFILE_DIR
    export AWS_SHARED_CREDENTIALS_FILE="${CLUSTER_PROFILE_DIR}/.awscred"
fi
# Otherwise use local AWS CLI credentials (env vars, or the configured profile).
# Temporary credentials (e.g. from 'aws login' or SSO) are fine, Tempo uses the IAM role created below.

export AWS_PAGER=""
export AWS_REGION="us-east-2"
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text) || { echo "Failed to get AWS account ID"; exit 1; }
CLUSTER_ID=$(oc get clusterversion version -o jsonpath='{.spec.clusterID}') || { echo "Failed to get cluster ID"; exit 1; }
AWS_NAME_PREFIX="tempo-operator-e2e-${NAMESPACE}-${CLUSTER_ID:0:8}"
BUCKET_NAME="${AWS_NAME_PREFIX}"
ROLE_NAME="${AWS_NAME_PREFIX}"
TEMPO_SERVICEACCOUNT="${2:-}"

echo "AWS resources managed by this script:"
echo "  S3 bucket: ${BUCKET_NAME} (region ${AWS_REGION})"
echo "  IAM role:  ${ROLE_NAME}"
echo

setup() {
    if [ -z "$TEMPO_SERVICEACCOUNT" ]; then
        echo "Usage: $0 setup TEMPO_SERVICEACCOUNT"
        exit 1
    fi

    # Delete leftovers of a previous run
    cleanup

    # Create the S3 bucket
    aws s3api create-bucket --bucket "$BUCKET_NAME" --create-bucket-configuration LocationConstraint="$AWS_REGION" \
        || { echo "Failed to create bucket"; exit 1; }
    echo "Bucket $BUCKET_NAME created successfully"

    # Allow the Tempo service accounts to assume the IAM role (the query-frontend of TempoStack uses a separate service account)
    OIDC_PROVIDER=$(oc get authentication cluster -o jsonpath='{.spec.serviceAccountIssuer}' | sed 's~http[s]*://~~g')
    TRUST_POLICY=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::${AWS_ACCOUNT_ID}:oidc-provider/${OIDC_PROVIDER}"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "${OIDC_PROVIDER}:sub": [
            "system:serviceaccount:${NAMESPACE}:${TEMPO_SERVICEACCOUNT}",
            "system:serviceaccount:${NAMESPACE}:${TEMPO_SERVICEACCOUNT}-query-frontend"
          ]
        }
      }
    }
  ]
}
EOF
)

    # Create the IAM role
    ROLE_ARN=$(aws iam create-role --role-name "$ROLE_NAME" --assume-role-policy-document "$TRUST_POLICY" --query Role.Arn --output text) \
        || { echo "Failed to create IAM role"; exit 1; }
    # Minimal permissions required by Tempo, see https://grafana.com/docs/tempo/v2.10.x/configuration/hosted-storage/s3/
    S3_POLICY=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "TempoPermissions",
      "Effect": "Allow",
      "Action": [
        "s3:PutObject",
        "s3:GetObject",
        "s3:ListBucket",
        "s3:DeleteObject",
        "s3:GetObjectTagging",
        "s3:PutObjectTagging"
      ],
      "Resource": ["arn:aws:s3:::${BUCKET_NAME}/*", "arn:aws:s3:::${BUCKET_NAME}"]
    }
  ]
}
EOF
)
    aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name tempo-s3 --policy-document "$S3_POLICY" \
        || { echo "Failed to add policy to IAM role"; exit 1; }
    echo "IAM role $ROLE_NAME created successfully"

    # Create the secret with the bucket name and IAM role ARN for Tempo
    kubectl -n "$NAMESPACE" create secret generic aws-sts \
      --from-literal=bucket="$BUCKET_NAME" \
      --from-literal=region="$AWS_REGION" \
      --from-literal=role_arn="$ROLE_ARN" \
        || { echo "Failed to create secret"; exit 1; }

}

cleanup() {
    # Delete the IAM role and its policy, if it exists
    if aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
        aws iam delete-role-policy --role-name "$ROLE_NAME" --policy-name tempo-s3 2>/dev/null || true
        aws iam delete-role --role-name "$ROLE_NAME" || { echo "Failed to remove IAM role"; exit 1; }
        echo "IAM role $ROLE_NAME removed successfully"
    fi

    # Delete the bucket and all objects in it, if it exists
    if aws s3api head-bucket --bucket "$BUCKET_NAME" 2>/dev/null; then
        aws s3 rb "s3://$BUCKET_NAME" --force || { echo "Failed to remove bucket"; exit 1; }
        aws s3api wait bucket-not-exists --bucket "$BUCKET_NAME"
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
