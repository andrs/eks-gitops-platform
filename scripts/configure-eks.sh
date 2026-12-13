#!/usr/bin/env bash
# Replace the placeholder AWS values used throughout the manifests with real ones.
#
# Usage:
#   AWS_ACCOUNT_ID=123456789012 AWS_REGION=eu-west-1 EKS_CLUSTER_NAME=my-eks \
#   VPC_ID=vpc-0abc... ACM_CERT_ARN=arn:aws:acm:eu-west-1:123456789012:certificate/... \
#   APP_DOMAIN=apps.mycompany.com ./scripts/configure-eks.sh
set -euo pipefail

: "${AWS_ACCOUNT_ID:?set AWS_ACCOUNT_ID}"
: "${AWS_REGION:?set AWS_REGION}"
: "${EKS_CLUSTER_NAME:?set EKS_CLUSTER_NAME}"
: "${VPC_ID:?set VPC_ID}"
: "${ACM_CERT_ARN:?set ACM_CERT_ARN}"
: "${APP_DOMAIN:?set APP_DOMAIN}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PH_CERT='arn:aws:acm:us-east-1:111122223333:certificate/00000000-0000-0000-0000-000000000000'

mapfile -t FILES < <(grep -rlE '111122223333|us-east-1|eks-gitops-demo|vpc-0123456789abcdef0|example\.com' \
  "$ROOT/apps" "$ROOT/platform")

for f in "${FILES[@]}"; do
  sed -i \
    -e "s#${PH_CERT}#${ACM_CERT_ARN}#g" \
    -e "s#111122223333#${AWS_ACCOUNT_ID}#g" \
    -e "s#us-east-1#${AWS_REGION}#g" \
    -e "s#vpc-0123456789abcdef0#${VPC_ID}#g" \
    -e "s#role/eks-gitops-demo-#role/${EKS_CLUSTER_NAME}-#g" \
    -e "s#^clusterName: eks-gitops-demo#clusterName: ${EKS_CLUSTER_NAME}#" \
    -e "s#\.example\.com#.${APP_DOMAIN}#g" \
    "$f"
  echo "updated: ${f#"$ROOT"/}"
done
