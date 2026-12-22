# Object storage e2e tests

Each test creates its own cloud resources (shared scripts in `_common/`) and deletes them in the cleanup step.

## Prerequisites

Install the CLIs (Fedora):
```bash
# AWS and Azure
sudo dnf install awscli2 azure-cli

# gcloud is not packaged in Fedora, use Google's repository
sudo tee /etc/yum.repos.d/google-cloud-sdk.repo <<EOF
[google-cloud-cli]
name=Google Cloud CLI
baseurl=https://packages.cloud.google.com/yum/repos/cloud-sdk-el9-x86_64
enabled=1
gpgcheck=1
repo_gpgcheck=0
gpgkey=https://packages.cloud.google.com/yum/doc/rpm-package-key.gpg
EOF
sudo dnf install google-cloud-cli

# ibmcloud is not packaged in Fedora
curl -fsSL https://clis.cloud.ibm.com/install/linux | sh
```

Log in:
```bash
aws login
az login
gcloud auth login && gcloud config set project PROJECT_ID
ibmcloud login --sso
```

Setup CRC:
```bash
crc start
oc login -u kubeadmin https://api.crc.testing:6443
hack/install-cco-in-crc.sh setup
hack/install-cco-in-crc.sh setup-gcp-provider
PLATFORM=openshift-olm hack/deploy-tempo-operator.sh # or operator-sdk run bundle -n openshift-tempo-operator <bundle_image>
```

## Short Lived Token Tests (AWS STS and WIF)

Run the token tests on CRC:
```bash
chainsaw test --config .chainsaw-openshift.yaml --test-dir tests/e2e-openshift-object-stores --selector type=token
```

## Static Credentials Tests

On Prow and on IPI clusters (e.g. cluster-bot) the scripts read the credentials from the cluster profile or the cluster. Otherwise:

AWS needs a long-lived access key (`aws login` and SSO credentials don't work):
```bash
aws iam create-user --user-name tempo-operator-e2e
aws iam attach-user-policy --user-name tempo-operator-e2e --policy-arn arn:aws:iam::aws:policy/AmazonS3FullAccess
aws iam create-access-key --user-name tempo-operator-e2e
export AWS_ACCESS_KEY_ID=...      # AccessKeyId from the output
export AWS_SECRET_ACCESS_KEY=...  # SecretAccessKey from the output
```

GCP needs a service account key:
```bash
PROJECT=$(gcloud config get project)
gcloud iam service-accounts create tempo-operator-e2e
gcloud projects add-iam-policy-binding $PROJECT --member serviceAccount:tempo-operator-e2e@$PROJECT.iam.gserviceaccount.com --role roles/storage.admin
gcloud iam service-accounts keys create tempo-operator-e2e.json --iam-account tempo-operator-e2e@$PROJECT.iam.gserviceaccount.com
export GOOGLE_APPLICATION_CREDENTIALS=$PWD/tempo-operator-e2e.json
```

Run the static credentials tests:
```bash
chainsaw test --config .chainsaw-openshift.yaml --test-dir tests/e2e-openshift-object-stores --selector type=static
```
