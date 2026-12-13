#!/usr/bin/env bash
# =============================================================================
# cleanup.sh - delete EVERY component the eks-gitops-app solution created,
# inside the cluster and in AWS, and leave the EC2/VPC environment as it was.
#
#   ./cleanup.sh --dry-run     list what would be deleted, change nothing
#   ./cleanup.sh               delete (asks for confirmation)
#   ./cleanup.sh --yes         delete without asking
#
# Options:
#   --force-delete-secret  delete the Secrets Manager secret immediately
#                          (default: scheduled deletion with 7-day recovery)
#   --restore-coredns      put CoreDNS back to "forward . /etc/resolv.conf".
#                          WARNING: in this cluster that breaks external DNS
#                          (VPC resolver 10.0.0.2 overlaps the pod CIDR).
#   --keep-imds            keep the IMDSv2 hop limit at 3 (default: restore 2)
#
# Deletion order matters:
#   1. Argo CD root/ApplicationSet  -> stops GitOps from recreating anything
#   2. demo apps + namespaces       -> EBS CSI deletes the MongoDB EBS volume
#   3. traefik                      -> AWS LB Controller deletes the NLB, target group, SGs
#   4. remaining platform apps, Argo CD, CRDs, webhooks, cluster-scoped objects
#   5. AWS sweep: leftovers tagged for the cluster (NLB, TG, SG, EBS), IAM, SG rule,
#      secret, IMDS hop limit
#   6. verification
#
# NOT deleted (pre-existing): EC2 instances, VPC, subnets, IGW, NAT, route tables,
# VPC endpoints, the node security group itself, root volumes, AWS-managed KMS keys,
# Cilium, and the node spec.providerID (immutable).
# =============================================================================
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-ec2-kubeadm}"
AWS_REGION="${AWS_REGION:-$(aws configure get region 2>/dev/null || true)}"
AWS_REGION="${AWS_REGION:-eu-west-1}"
VPC_ID="${VPC_ID:-vpc-0b3ae8c11f347fef6}"
ARGOCD_VERSION="${ARGOCD_VERSION:-v3.6.6}"
IMDS_HOP_LIMIT_ORIGINAL="${IMDS_HOP_LIMIT_ORIGINAL:-2}"
DELETE_TIMEOUT="${DELETE_TIMEOUT:-600}"

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
NODE_ROLE="${CLUSTER_NAME}-node-role"
ALB_POLICY="${CLUSTER_NAME}-AWSLoadBalancerControllerIAMPolicy"
ESO_POLICY="${CLUSTER_NAME}-ExternalSecretsIAMPolicy"
APP_SECRET="eks-gitops-app/pacman/mongodb"
SG_RULE_MARK="eks-gitops-app installation"
APPS=(httpd-demo pacman guestbook whoami)
# Reverse dependency order: traefik (owns the NLB) before the LB controller,
# eks-cluster-config (StorageClass, ClusterSecretStore) before EBS CSI / ESO.
PLATFORM_APPS=(traefik eks-cluster-config external-secrets aws-ebs-csi-driver aws-load-balancer-controller gateway-api-crds)
NAMESPACES=("${APPS[@]}" traefik external-secrets argocd)
CRD_GROUPS='argoproj\.io|external-secrets\.io|elbv2\.k8s\.aws|gateway\.k8s\.aws|aga\.k8s\.aws|traefik\.io|gateway\.networking\.k8s\.io|gateway\.networking\.x-k8s\.io'
WEBHOOKS=(aws-load-balancer-webhook externalsecret-validate secretstore-validate)

DRY_RUN=false; ASSUME_YES=false; FORCE_SECRET=false; RESTORE_COREDNS=false; KEEP_IMDS=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    --yes|-y) ASSUME_YES=true ;;
    --force-delete-secret) FORCE_SECRET=true ;;
    --restore-coredns) RESTORE_COREDNS=true ;;
    --keep-imds) KEEP_IMDS=true ;;
    -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg (see --help)" >&2; exit 2 ;;
  esac
done

export AWS_DEFAULT_REGION="$AWS_REGION" AWS_REGION AWS_PAGER=""

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33m[warn] %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31m[error] %s\033[0m\n' "$*" >&2; exit 1; }
k()    { kubectl --request-timeout=30s "$@"; }

# ---------------------------------------------------------------------------
preflight() {
  log "Preflight"
  for c in aws kubectl python3; do command -v "$c" >/dev/null || die "required command not found: $c"; done
  AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)" || die "AWS credentials not working"
  if k version >/dev/null 2>&1; then CLUSTER_OK=true; else CLUSTER_OK=false; warn "cluster not reachable - only AWS resources will be cleaned"; fi
  info "AWS account: $AWS_ACCOUNT_ID  region: $AWS_REGION  cluster: $CLUSTER_NAME  VPC: $VPC_ID"
  [[ $CLUSTER_OK == true ]] && info "kube context: $(kubectl config current-context)"
  return 0
}

# Cluster EC2 instances: instances in the VPC that use the node instance profile, or
# (if the cluster is reachable) the instances behind the Kubernetes nodes.
discover() {
  INSTANCE_IDS=()
  if [[ $CLUSTER_OK == true ]]; then
    for ip in $(k get nodes -o jsonpath='{.items[*].status.addresses[?(@.type=="InternalIP")].address}'); do
      iid="$(aws ec2 describe-instances --filters "Name=private-ip-address,Values=$ip" "Name=vpc-id,Values=$VPC_ID" \
        --query 'Reservations[0].Instances[0].InstanceId' --output text)"
      [[ "$iid" == i-* ]] && INSTANCE_IDS+=("$iid")
    done
  fi
  if [[ ${#INSTANCE_IDS[@]} -eq 0 ]]; then
    read -ra INSTANCE_IDS < <(aws ec2 describe-instances --filters "Name=vpc-id,Values=$VPC_ID" \
      "Name=iam-instance-profile.arn,Values=arn:aws:iam::${AWS_ACCOUNT_ID}:instance-profile/$NODE_ROLE" \
      --query 'Reservations[].Instances[].InstanceId' --output text) || true
  fi
  NODE_SG=""
  [[ ${#INSTANCE_IDS[@]} -gt 0 ]] && NODE_SG="$(aws ec2 describe-instances --instance-ids "${INSTANCE_IDS[0]}" \
    --query 'Reservations[0].Instances[0].SecurityGroups[0].GroupId' --output text)"

  LB_ARNS="$(tagged_elbv2 loadbalancer)"
  TG_ARNS="$(tagged_elbv2 targetgroup)"
  LB_SGS="$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" \
    "Name=tag:elbv2.k8s.aws/cluster,Values=$CLUSTER_NAME" --query 'SecurityGroups[].GroupId' --output text)"
  VOLUMES="$(aws ec2 describe-volumes --filters "Name=tag:kubernetes.io/cluster/$CLUSTER_NAME,Values=owned" \
    "Name=tag-key,Values=ebs.csi.aws.com/cluster" --query 'Volumes[].VolumeId' --output text)"
  SG_RULES="$( [[ -n "$NODE_SG" ]] && aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$NODE_SG" \
    --query "SecurityGroupRules[?!IsEgress && contains(Description || '', '$SG_RULE_MARK')].SecurityGroupRuleId" --output text || true)"
}

# ELBv2 resources tagged elbv2.k8s.aws/cluster=<cluster> (created by the AWS LB Controller)
tagged_elbv2() { # loadbalancer|targetgroup
  aws resourcegroupstaggingapi get-resources --resource-type-filters "elasticloadbalancing:$1" \
    --tag-filters "Key=elbv2.k8s.aws/cluster,Values=$CLUSTER_NAME" \
    --query 'ResourceTagMappingList[].ResourceARN' --output text
}

exists_policy() { aws iam get-policy --policy-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:policy/$1" >/dev/null 2>&1; }

inventory() {
  log "Components that will be deleted"
  if [[ $CLUSTER_OK == true ]]; then
    info "Kubernetes:"
    k -n argocd get applications.argoproj.io,applicationsets.argoproj.io --no-headers 2>/dev/null | awk '{print "      argocd/"$1}' || true
    for ns in "${NAMESPACES[@]}"; do k get ns "$ns" >/dev/null 2>&1 && info "  namespace $ns"; done
    info "  CRDs: $(k get crd -o name | grep -cE "($CRD_GROUPS)\$" || true) ($(echo "$CRD_GROUPS" | tr -d '\\' | tr '|' ' '))"
    info "  StorageClass gp3, CSIDriver ebs.csi.aws.com, IngressClass alb/traefik, GatewayClass traefik, ClusterSecretStore, webhooks"
  fi
  info "AWS:"
  for a in $LB_ARNS; do info "  NLB            ${a##*:loadbalancer/}"; done
  for a in $TG_ARNS; do info "  target group   ${a##*:targetgroup/}"; done
  for s in $LB_SGS;  do info "  LB SG          $s"; done
  for v in $VOLUMES; do info "  EBS volume     $v"; done
  for r in $SG_RULES; do info "  SG rule        $r (node SG $NODE_SG)"; done
  aws iam get-instance-profile --instance-profile-name "$NODE_ROLE" >/dev/null 2>&1 && info "  IAM instance profile $NODE_ROLE (instances: ${INSTANCE_IDS[*]:-none})"
  aws iam get-role --role-name "$NODE_ROLE" >/dev/null 2>&1 && info "  IAM role       $NODE_ROLE"
  for p in "$ALB_POLICY" "$ESO_POLICY"; do exists_policy "$p" && info "  IAM policy     $p"; done
  aws secretsmanager describe-secret --secret-id "$APP_SECRET" >/dev/null 2>&1 && info "  secret         $APP_SECRET"
  [[ $KEEP_IMDS == false && ${#INSTANCE_IDS[@]} -gt 0 ]] && info "  IMDS hop limit -> $IMDS_HOP_LIMIT_ORIGINAL on ${INSTANCE_IDS[*]}"
  return 0
}

# ---------------------------------------------------------------------------
# Delete an Argo CD Application (cascading). If it is stuck, strip its finalizer.
delete_app() {
  local app="$1"
  k -n argocd get applications.argoproj.io "$app" >/dev/null 2>&1 || return 0
  info "application $app"
  if ! k -n argocd delete applications.argoproj.io "$app" --timeout="${DELETE_TIMEOUT}s" >/dev/null 2>&1; then
    warn "$app did not finish deleting - removing its finalizer"
    k -n argocd patch applications.argoproj.io "$app" --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  fi
}

delete_ns() {
  local ns="$1"
  k get ns "$ns" >/dev/null 2>&1 || return 0
  info "namespace $ns"
  k delete ns "$ns" --timeout="${DELETE_TIMEOUT}s" >/dev/null 2>&1 && return 0
  warn "namespace $ns stuck - removing finalizers of its remaining objects"
  for r in $(k api-resources --verbs=list --namespaced -o name 2>/dev/null); do
    k -n "$ns" get "$r" -o name 2>/dev/null | xargs -r -I{} kubectl -n "$ns" patch {} --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  k delete ns "$ns" --timeout=120s >/dev/null 2>&1 || warn "namespace $ns still terminating"
}

wait_aws_gone() { # description, command printing remaining ids
  local what="$1"; shift
  for _ in $(seq 1 $((DELETE_TIMEOUT / 10))); do
    [[ -z "$("$@")" ]] && { info "$what deleted in AWS"; return 0; }
    sleep 10
  done
  warn "$what still present in AWS - the AWS sweep will remove it"
}

cleanup_cluster() {
  [[ $CLUSTER_OK == true ]] || return 0
  log "1/4 Stopping GitOps reconciliation (root app, ApplicationSet)"
  if k get crd applications.argoproj.io >/dev/null 2>&1; then
    # Turn off auto-sync everywhere so nothing is recreated while we delete
    for app in $(k -n argocd get applications.argoproj.io -o name 2>/dev/null); do
      k -n argocd patch "$app" --type json -p '[{"op":"remove","path":"/spec/syncPolicy/automated"}]' >/dev/null 2>&1 || true
    done
    # Delete the root without cascading (children are deleted one by one, in order)
    k -n argocd patch applications.argoproj.io demo-apps-root --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
    k -n argocd delete applications.argoproj.io demo-apps-root --ignore-not-found >/dev/null 2>&1 || true
    k -n argocd delete applicationsets.argoproj.io demo-apps --cascade=orphan --ignore-not-found >/dev/null 2>&1 || true

    log "2/4 Demo applications (the EBS CSI driver deletes the MongoDB volume)"
    for app in "${APPS[@]}"; do delete_app "$app"; done
    for ns in "${APPS[@]}"; do delete_ns "$ns"; done
    [[ -n "$VOLUMES" ]] && wait_aws_gone "EBS volume(s) $VOLUMES" \
      aws ec2 describe-volumes --filters "Name=tag:kubernetes.io/cluster/$CLUSTER_NAME,Values=owned" \
      "Name=tag-key,Values=ebs.csi.aws.com/cluster" --query 'Volumes[].VolumeId' --output text

    log "3/4 Platform (Traefik first: the AWS LB Controller deletes the NLB)"
    delete_app traefik
    k -n traefik delete service traefik --ignore-not-found --timeout=300s >/dev/null 2>&1 || true
    [[ -n "$LB_ARNS" ]] && wait_aws_gone "NLB" tagged_elbv2 loadbalancer
    for app in "${PLATFORM_APPS[@]:1}"; do delete_app "$app"; done
    # Any other Application (e.g. added later) - delete as well
    for app in $(k -n argocd get applications.argoproj.io -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do delete_app "$app"; done
  fi

  log "4/4 Argo CD, namespaces, CRDs and cluster-scoped objects"
  k delete -n argocd --ignore-not-found --timeout=300s \
    -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" >/dev/null 2>&1 \
    || warn "could not delete the Argo CD install manifest (offline?) - namespace/CRD deletion follows"
  for ns in traefik external-secrets argocd; do delete_ns "$ns"; done
  # Webhooks whose backing service is gone would block every new Service/Secret
  for w in "${WEBHOOKS[@]}"; do
    k delete validatingwebhookconfiguration "$w" --ignore-not-found >/dev/null 2>&1 || true
    k delete mutatingwebhookconfiguration "$w" --ignore-not-found >/dev/null 2>&1 || true
  done
  for crd in $(k get crd -o name | grep -E "($CRD_GROUPS)\$" || true); do
    k delete "$crd" --timeout=60s >/dev/null 2>&1 || {
      k patch "$crd" --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1; true; }
  done
  info "CRDs deleted (Argo CD, External Secrets, AWS LB Controller, Traefik, Gateway API)"
  k delete validatingadmissionpolicybinding safe-upgrades.gateway.networking.k8s.io --ignore-not-found >/dev/null 2>&1 || true
  k delete validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io --ignore-not-found >/dev/null 2>&1 || true
  k delete storageclass gp3 --ignore-not-found >/dev/null 2>&1 || true
  k delete csidriver ebs.csi.aws.com --ignore-not-found >/dev/null 2>&1 || true
  k delete ingressclass alb traefik --ignore-not-found >/dev/null 2>&1 || true
  # Cluster-scoped RBAC left by the Helm charts (Argo CD deletes its own via the manifest)
  for kind in clusterrole clusterrolebinding; do
    k get "$kind" -o name | grep -E 'aws-load-balancer|ebs-csi|external-secrets|traefik' \
      | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1 || true
  done
  k label nodes --all topology.kubernetes.io/region- topology.kubernetes.io/zone- >/dev/null 2>&1 || true

  if [[ $RESTORE_COREDNS == true ]]; then
    k -n kube-system get cm coredns -o json | python3 -I -c '
import json, sys
cm = json.load(sys.stdin)
cm["data"]["Corefile"] = cm["data"]["Corefile"].replace("forward . 169.254.169.253", "forward . /etc/resolv.conf")
for key in ("resourceVersion", "uid", "creationTimestamp", "managedFields"): cm["metadata"].pop(key, None)
print(json.dumps(cm))' | k apply -f - >/dev/null
    k -n kube-system rollout restart deploy/coredns >/dev/null
    info "CoreDNS restored to forward . /etc/resolv.conf"
  else
    info "CoreDNS kept on 169.254.169.253 (use --restore-coredns to revert)"
  fi
}

# ---------------------------------------------------------------------------
cleanup_aws() {
  log "AWS: leftovers of the load balancer controller and EBS CSI driver"
  for a in $(tagged_elbv2 loadbalancer); do
    aws elbv2 delete-load-balancer --load-balancer-arn "$a" && info "NLB ${a##*:loadbalancer/} deleted"
    aws elbv2 wait load-balancers-deleted --load-balancer-arns "$a" || true
  done
  for a in $(tagged_elbv2 targetgroup); do
    aws elbv2 delete-target-group --target-group-arn "$a" && info "target group ${a##*:targetgroup/} deleted"
  done
  for sg in $(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" \
      "Name=tag:elbv2.k8s.aws/cluster,Values=$CLUSTER_NAME" --query 'SecurityGroups[].GroupId' --output text); do
    # First revoke the rules that reference it (e.g. NodePort rule on the node SG)
    for ref in $(aws ec2 describe-security-group-rules --filters "Name=referenced-group-info.group-id,Values=$sg" \
        --query 'SecurityGroupRules[].[GroupId,SecurityGroupRuleId,IsEgress]' --output text | tr '\t' ','); do
      IFS=, read -r gid rid egress <<<"$ref"
      if [[ "$egress" == "True" ]]; then aws ec2 revoke-security-group-egress --group-id "$gid" --security-group-rule-ids "$rid" >/dev/null
      else aws ec2 revoke-security-group-ingress --group-id "$gid" --security-group-rule-ids "$rid" >/dev/null; fi
      info "rule $rid on $gid (references $sg) revoked"
    done
    for _ in 1 2 3 4 5 6; do   # ENIs of a just-deleted NLB take a moment to go away
      aws ec2 delete-security-group --group-id "$sg" 2>/dev/null && { info "security group $sg deleted"; break; }
      sleep 20
    done
  done
  for v in $(aws ec2 describe-volumes --filters "Name=tag:kubernetes.io/cluster/$CLUSTER_NAME,Values=owned" \
      "Name=tag-key,Values=ebs.csi.aws.com/cluster" --query 'Volumes[].VolumeId' --output text); do
    state="$(aws ec2 describe-volumes --volume-ids "$v" --query 'Volumes[0].State' --output text)"
    if [[ "$state" == "in-use" ]]; then
      aws ec2 detach-volume --volume-id "$v" >/dev/null || true
      aws ec2 wait volume-available --volume-ids "$v" || true
    fi
    aws ec2 delete-volume --volume-id "$v" && info "EBS volume $v deleted"
  done

  log "AWS: IAM (instance profile, role, policies)"
  for iid in "${INSTANCE_IDS[@]}"; do
    aid="$(aws ec2 describe-iam-instance-profile-associations --filters "Name=instance-id,Values=$iid" \
      --query "IamInstanceProfileAssociations[?ends_with(IamInstanceProfile.Arn, '/$NODE_ROLE')].AssociationId | [0]" --output text)"
    if [[ "$aid" != "None" && -n "$aid" ]]; then
      aws ec2 disassociate-iam-instance-profile --association-id "$aid" >/dev/null && info "$iid: instance profile disassociated"
    fi
  done
  if aws iam get-instance-profile --instance-profile-name "$NODE_ROLE" >/dev/null 2>&1; then
    aws iam remove-role-from-instance-profile --instance-profile-name "$NODE_ROLE" --role-name "$NODE_ROLE" 2>/dev/null || true
    aws iam delete-instance-profile --instance-profile-name "$NODE_ROLE" && info "instance profile $NODE_ROLE deleted"
  fi
  if aws iam get-role --role-name "$NODE_ROLE" >/dev/null 2>&1; then
    for p in $(aws iam list-attached-role-policies --role-name "$NODE_ROLE" --query 'AttachedPolicies[].PolicyArn' --output text); do
      aws iam detach-role-policy --role-name "$NODE_ROLE" --policy-arn "$p"
    done
    for p in $(aws iam list-role-policies --role-name "$NODE_ROLE" --query 'PolicyNames' --output text); do
      aws iam delete-role-policy --role-name "$NODE_ROLE" --policy-name "$p"
    done
    aws iam delete-role --role-name "$NODE_ROLE" && info "role $NODE_ROLE deleted"
  fi
  for p in "$ALB_POLICY" "$ESO_POLICY"; do
    arn="arn:aws:iam::${AWS_ACCOUNT_ID}:policy/$p"
    exists_policy "$p" || continue
    for vid in $(aws iam list-policy-versions --policy-arn "$arn" --query 'Versions[?!IsDefaultVersion].VersionId' --output text); do
      aws iam delete-policy-version --policy-arn "$arn" --version-id "$vid"
    done
    aws iam delete-policy --policy-arn "$arn" && info "policy $p deleted"
  done

  log "AWS: node security group rule, secret, IMDS"
  for r in $SG_RULES; do
    aws ec2 revoke-security-group-ingress --group-id "$NODE_SG" --security-group-rule-ids "$r" >/dev/null \
      && info "node SG $NODE_SG: rule $r revoked"
  done
  if aws secretsmanager describe-secret --secret-id "$APP_SECRET" --query DeletedDate --output text 2>/dev/null | grep -q None; then
    if [[ $FORCE_SECRET == true ]]; then
      aws secretsmanager delete-secret --secret-id "$APP_SECRET" --force-delete-without-recovery >/dev/null
      info "secret $APP_SECRET deleted (no recovery)"
    else
      aws secretsmanager delete-secret --secret-id "$APP_SECRET" --recovery-window-in-days 7 >/dev/null
      info "secret $APP_SECRET scheduled for deletion in 7 days (restore: aws secretsmanager restore-secret --secret-id $APP_SECRET)"
    fi
  fi
  if [[ $KEEP_IMDS == false ]]; then
    for iid in "${INSTANCE_IDS[@]}"; do
      aws ec2 modify-instance-metadata-options --instance-id "$iid" \
        --http-put-response-hop-limit "$IMDS_HOP_LIMIT_ORIGINAL" >/dev/null && info "$iid: IMDS hop limit -> $IMDS_HOP_LIMIT_ORIGINAL"
    done
  fi
}

# ---------------------------------------------------------------------------
verify() {
  log "Verification"
  local left=0
  for a in $(tagged_elbv2 loadbalancer) $(tagged_elbv2 targetgroup); do warn "still present: $a"; left=1; done
  for r in $(aws resourcegroupstaggingapi get-resources --tag-filters Key=project,Values=eks-gitops-app \
      --query 'ResourceTagMappingList[].ResourceARN' --output text); do
    # The tagging API can list just-deleted resources for a while; double-check EC2 volumes/SGs
    case "$r" in
      *:volume/*) aws ec2 describe-volumes --volume-ids "${r##*/}" >/dev/null 2>&1 || continue ;;
      *:security-group/*) aws ec2 describe-security-groups --group-ids "${r##*/}" >/dev/null 2>&1 || continue ;;
      *:secret:*) aws secretsmanager describe-secret --secret-id "$r" --query DeletedDate --output text 2>/dev/null | grep -qv None && continue ;;
      *:loadbalancer/*|*:targetgroup/*) aws elbv2 describe-tags --resource-arns "$r" >/dev/null 2>&1 || continue ;;
    esac
    warn "still present: $r"; left=1
  done
  aws iam get-role --role-name "$NODE_ROLE" >/dev/null 2>&1 && { warn "still present: IAM role $NODE_ROLE"; left=1; }
  if [[ $CLUSTER_OK == true ]]; then
    for ns in "${NAMESPACES[@]}"; do k get ns "$ns" >/dev/null 2>&1 && { warn "namespace $ns still exists"; left=1; }; done
    local crds; crds="$(k get crd -o name | grep -cE "($CRD_GROUPS)\$" || true)"
    [[ "$crds" != 0 ]] && { warn "$crds CRDs still present"; left=1; }
  fi
  if [[ $left == 0 ]]; then log "Cleanup complete - no components of the solution remain"
  else warn "some components remain (see above); re-run ./cleanup.sh to retry"; return 1; fi
}

# ---------------------------------------------------------------------------
main() {
  preflight
  discover
  inventory
  if [[ $DRY_RUN == true ]]; then log "Dry run - nothing was changed"; exit 0; fi
  if [[ $ASSUME_YES == false ]]; then
    printf '\nThis permanently deletes the components listed above. Type "delete" to continue: '
    read -r answer; [[ "$answer" == "delete" ]] || die "aborted"
  fi
  cleanup_cluster
  discover            # refresh: controllers may already have removed NLB/volumes
  cleanup_aws
  verify
}

main "$@"
