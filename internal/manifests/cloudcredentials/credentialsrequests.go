package cloudcredentials

import (
	"fmt"

	"github.com/ViaQ/logerr/v2/kverrors"
	cloudcredentialv1 "github.com/openshift/cloud-credential-operator/pkg/apis/cloudcredential/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"

	"github.com/grafana-community/tempo-operator/internal/manifests/manifestutils"
)

// defaultAWSPartition is the partition assumed when the role ARN does not name a known one.
const defaultAWSPartition = "aws"

// BuildCredentialsRequest return new CCO object.
// The bucket is the object storage bucket of the Tempo instance, the requested cloud permissions
// are scoped to it.
func BuildCredentialsRequest(obj metav1.Object, serviceAccount string, bucket string, env *manifestutils.TokenCCOAuthConfig) ([]client.Object, error) {

	stack := client.ObjectKey{Name: obj.GetName(), Namespace: obj.GetNamespace()}

	providerSpec, err := encodeProviderSpec(env, bucket)
	if err != nil {
		return nil, kverrors.Wrap(err, "failed encoding credentialsrequest provider spec")
	}

	credentialRequest := &cloudcredentialv1.CredentialsRequest{
		ObjectMeta: metav1.ObjectMeta{
			Name:      stack.Name,
			Namespace: stack.Namespace,
		},
		Spec: cloudcredentialv1.CredentialsRequestSpec{
			SecretRef: corev1.ObjectReference{
				Name:      manifestutils.ManagedCredentialsSecretName(stack.Name),
				Namespace: stack.Namespace,
			},
			ProviderSpec: providerSpec,
			ServiceAccountNames: []string{
				serviceAccount,
			},
			CloudTokenPath: manifestutils.ServiceAccountTokenFilePath,
		},
	}

	return []client.Object{credentialRequest}, nil
}

func encodeProviderSpec(env *manifestutils.TokenCCOAuthConfig, bucket string) (*runtime.RawExtension, error) {
	var spec runtime.Object

	if env.AWS != nil {
		if bucket == "" {
			return nil, kverrors.New("cannot request cloud credentials without the name of the object storage bucket")
		}

		partition := env.AWS.Partition
		if partition == "" {
			partition = defaultAWSPartition
		}

		bucketARN := fmt.Sprintf("arn:%s:s3:::%s", partition, bucket)

		spec = &cloudcredentialv1.AWSProviderSpec{
			StatementEntries: []cloudcredentialv1.StatementEntry{
				{
					// s3:ListBucket acts on the bucket itself, the object actions below act on
					// the objects within it, therefore they need separate resource ARNs.
					Action:   []string{"s3:ListBucket"},
					Effect:   "Allow",
					Resource: bucketARN,
				},
				{
					Action: []string{
						"s3:PutObject",
						"s3:GetObject",
						"s3:DeleteObject",
					},
					Effect:   "Allow",
					Resource: fmt.Sprintf("%s/*", bucketARN),
				},
			},
			STSIAMRoleARN: env.AWS.RoleARN,
		}
	}

	if spec != nil {
		encodedSpec, err := cloudcredentialv1.Codec.EncodeProviderSpec(spec.DeepCopyObject())
		return encodedSpec, err
	} else {
		return nil, kverrors.New("unsupported CCO environment")
	}
}
