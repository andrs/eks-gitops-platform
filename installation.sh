#!/usr/bin/env bash
# =============================================================================
# installation.sh - deploy the ArgoCD GitOps demo onto the CURRENT kubectl cluster:
# a self-managed (kubeadm) Kubernetes cluster running on EC2 in AWS.
#
# It provisions the AWS pieces that EKS would normally provide, installs ArgoCD,
# and bootstraps the App of Apps from Git:
#   1. Sets spec.providerID on the nodes (needed by the AWS Load Balancer Controller)
#   2. IAM: policies + node role + instance profile attached to the cluster nodes
#      (no EKS OIDC issuer -> no IRSA; controllers use the instance profile)
#   3. Network: node-to-node SG rule, CoreDNS upstream fix; validates the target VPC and the public (bastion) subnet used for the
#      internet-facing NLBs (one subnet / one AZ -> NLB, since an ALB needs two AZs)
#   4. AWS Secrets Manager secret with generated MongoDB credentials
#   5. ArgoCD (pinned version) in namespace argocd
#   6. Root Application -> clusters/ec2-kubeadm (from Git) and waits until all
#      apps are Synced/Healthy, then prints the application URLs
#
# Usage:
#   ./installation.sh            # install / reconcile (idempotent, safe to re-run)
#   ./installation.sh status     # show ArgoCD apps and URLs
#   ./installation.sh uninstall  # remove apps, ArgoCD and every AWS resource created here
#
# Overridable environment variables (defaults in brackets):
#   CLUSTER_NAME [ec2-kubeadm]  AWS_REGION [aws configure / eu-west-1]
#   ARGOCD_VERSION [v3.6.6]     GIT_REPO_URL [https://github.com/andrs/eks-gitops-platform.git]
#   GIT_REVISION [eks-gitops-app]  WAIT_TIMEOUT [1800 seconds]
#   EXPECTED_REVISION [unset; commit SHA ArgoCD must have synced, set by GitHub Actions]
#   VPC_ID [vpc-0b3ae8c11f347fef6]  PUBLIC_SUBNET_ID [subnet-02317cc49500f6b41]
#   (PUBLIC_SUBNET_ID is also referenced in apps/*/overlays/ec2-kubeadm/service-public.yaml)
# =============================================================================
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-ec2-kubeadm}"
AWS_REGION="${AWS_REGION:-$(aws configure get region 2>/dev/null || true)}"
AWS_REGION="${AWS_REGION:-eu-west-1}"
ARGOCD_VERSION="${ARGOCD_VERSION:-v3.6.6}"
GIT_REPO_URL="${GIT_REPO_URL:-https://github.com/andrs/eks-gitops-platform.git}"
GIT_REVISION="${GIT_REVISION:-eks-gitops-app}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-1800}"
EXPECTED_REVISION="${EXPECTED_REVISION:-}"
VPC_ID="${VPC_ID:-vpc-0b3ae8c11f347fef6}"
PUBLIC_SUBNET_ID="${PUBLIC_SUBNET_ID:-subnet-02317cc49500f6b41}"

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_APP="$ROOT_DIR/bootstrap/root-application-ec2-kubeadm.yaml"
NODE_ROLE="${CLUSTER_NAME}-node-role"
ALB_POLICY="${CLUSTER_NAME}-AWSLoadBalancerControllerIAMPolicy"
ESO_POLICY="${CLUSTER_NAME}-ExternalSecretsIAMPolicy"
EBS_POLICY_ARN="arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
APP_SECRET="eks-gitops-app/pacman/mongodb"
CREATED_TAG="created-by=eks-gitops-app-installation"
APPS=(httpd-demo pacman guestbook whoami)
PLATFORM_APPS=(gateway-api-crds aws-load-balancer-controller external-secrets aws-ebs-csi-driver traefik eks-cluster-config)
GATEWAY_NS=traefik
GATEWAY_SVC=traefik

export AWS_DEFAULT_REGION="$AWS_REGION" AWS_REGION
export AWS_PAGER=""

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33m[warn] %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31m[error] %s\033[0m\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
preflight() {
  log "Preflight checks"
  for c in aws kubectl curl openssl python3 git envsubst; do
    command -v "$c" >/dev/null || die "required command not found: $c"
  done
  kubectl version --request-timeout=10s >/dev/null 2>&1 || die "kubectl cannot reach the current cluster"
  AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)" || die "AWS credentials not working"
  export AWS_ACCOUNT_ID
  # GitHub Actions logs of a public repo are public: hide the account ID
  [[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::add-mask::$AWS_ACCOUNT_ID"
  info "kube context : $(kubectl config current-context)"
  info "AWS account  : $AWS_ACCOUNT_ID   region: $AWS_REGION"
  info "cluster name : $CLUSTER_NAME"
  info "git source   : $GIT_REPO_URL @ $GIT_REVISION"
}

# ---------------------------------------------------------------------------
# Map every Kubernetes node to its EC2 instance (by InternalIP)
discover_nodes() {
  log "Discovering EC2 instances behind the Kubernetes nodes"
  NODE_NAMES=(); INSTANCE_IDS=(); NODE_AZS=()
  while read -r name ip; do
    read -r iid az vpc sg < <(aws ec2 describe-instances \
      --filters "Name=private-ip-address,Values=$ip" "Name=instance-state-name,Values=running" \
      --query 'Reservations[0].Instances[0].[InstanceId,Placement.AvailabilityZone,VpcId,SecurityGroups[0].GroupId]' \
      --output text)
    [[ "$iid" == i-* ]] || die "no running EC2 instance found for node $name ($ip) in $AWS_REGION"
    [[ "$vpc" == "$VPC_ID" ]] || die "node $name ($iid) is in $vpc, expected VPC_ID=$VPC_ID"
    NODE_NAMES+=("$name"); INSTANCE_IDS+=("$iid"); NODE_AZS+=("$az"); NODE_SG="$sg"
    info "$name  $ip  -> $iid ($az)"
  done < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name} {.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')
  info "VPC: $VPC_ID   node security group: $NODE_SG"
}

# spec.providerID is how the AWS Load Balancer Controller maps nodes to EC2 targets.
# kubeadm without the AWS cloud provider leaves it empty; it can be set once.
set_provider_ids() {
  log "Setting node spec.providerID (aws:///<az>/<instance-id>)"
  for i in "${!NODE_NAMES[@]}"; do
    local n="${NODE_NAMES[$i]}" want="aws:///${NODE_AZS[$i]}/${INSTANCE_IDS[$i]}" cur
    cur="$(kubectl get node "$n" -o jsonpath='{.spec.providerID}')"
    if [[ -z "$cur" ]]; then
      kubectl patch node "$n" --type merge -p "{\"spec\":{\"providerID\":\"$want\"}}" >/dev/null
      info "$n: set $want"
    elif [[ "$cur" == "$want" ]]; then
      info "$n: already $cur"
    else
      warn "$n has providerID '$cur' (expected $want) - leaving it unchanged"
    fi
    kubectl label node "$n" --overwrite topology.kubernetes.io/region="$AWS_REGION" \
      topology.kubernetes.io/zone="${NODE_AZS[$i]}" >/dev/null
  done
}

# ---------------------------------------------------------------------------
ensure_policy() { # name file
  local arn="arn:aws:iam::${AWS_ACCOUNT_ID}:policy/$1"
  if aws iam get-policy --policy-arn "$arn" >/dev/null 2>&1; then
    info "policy $1 exists"
  else
    aws iam create-policy --policy-name "$1" --policy-document "file://$2" \
      --tags Key=created-by,Value=eks-gitops-app-installation >/dev/null
    info "policy $1 created"
  fi
}

setup_iam() {
  log "IAM: policies, node role and instance profile"
  ensure_policy "$ALB_POLICY" "$ROOT_DIR/infra/iam/aws-load-balancer-controller-policy.json"
  local eso_doc; eso_doc="$(mktemp)"
  envsubst '${AWS_REGION} ${AWS_ACCOUNT_ID}' < "$ROOT_DIR/infra/iam/external-secrets-policy.json" > "$eso_doc"
  ensure_policy "$ESO_POLICY" "$eso_doc"; rm -f "$eso_doc"

  if ! aws iam get-role --role-name "$NODE_ROLE" >/dev/null 2>&1; then
    aws iam create-role --role-name "$NODE_ROLE" \
      --description "Kubernetes nodes of $CLUSTER_NAME (ALB controller, EBS CSI, External Secrets)" \
      --tags Key=created-by,Value=eks-gitops-app-installation \
      --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
    info "role $NODE_ROLE created"
  else
    info "role $NODE_ROLE exists"
  fi
  for p in "arn:aws:iam::${AWS_ACCOUNT_ID}:policy/$ALB_POLICY" "arn:aws:iam::${AWS_ACCOUNT_ID}:policy/$ESO_POLICY" "$EBS_POLICY_ARN"; do
    aws iam attach-role-policy --role-name "$NODE_ROLE" --policy-arn "$p"
  done
  if ! aws iam get-instance-profile --instance-profile-name "$NODE_ROLE" >/dev/null 2>&1; then
    aws iam create-instance-profile --instance-profile-name "$NODE_ROLE" >/dev/null
    aws iam add-role-to-instance-profile --instance-profile-name "$NODE_ROLE" --role-name "$NODE_ROLE"
    info "instance profile $NODE_ROLE created"
    sleep 15   # IAM eventual consistency before the profile can be associated
  fi

  for iid in "${INSTANCE_IDS[@]}"; do
    local assoc
    assoc="$(aws ec2 describe-iam-instance-profile-associations \
      --filters "Name=instance-id,Values=$iid" "Name=state,Values=associated,associating" \
      --query 'IamInstanceProfileAssociations[0].IamInstanceProfile.Arn' --output text)"
    if [[ "$assoc" == "None" || -z "$assoc" ]]; then
      for attempt in 1 2 3 4 5 6; do
        if aws ec2 associate-iam-instance-profile --instance-id "$iid" \
             --iam-instance-profile "Name=$NODE_ROLE" >/dev/null 2>&1; then
          info "$iid: instance profile associated"; break
        fi
        [[ $attempt == 6 ]] && die "could not associate instance profile with $iid"
        sleep 10
      done
    elif [[ "$assoc" == */"$NODE_ROLE" ]]; then
      info "$iid: instance profile already associated"
    else
      die "$iid already has instance profile $assoc - attach these policies to its role instead: $ALB_POLICY, $ESO_POLICY, AmazonEBSCSIDriverPolicy"
    fi
  done

  # Pods reach IMDS through Cilium's extra routing hop; IMDSv2 token replies need hop limit >= 3
  for iid in "${INSTANCE_IDS[@]}"; do
    local hop
    hop="$(aws ec2 describe-instances --instance-ids "$iid" --query 'Reservations[0].Instances[0].MetadataOptions.HttpPutResponseHopLimit' --output text)"
    if (( hop < 3 )); then
      aws ec2 modify-instance-metadata-options --instance-id "$iid" --http-put-response-hop-limit 3 --http-endpoint enabled >/dev/null
      info "$iid: IMDS hop limit $hop -> 3"
    fi
  done
}

# ---------------------------------------------------------------------------
setup_network() {
  log "Network: public subnet $PUBLIC_SUBNET_ID in $VPC_ID for the internet-facing NLBs"
  local vpc az rtb
  read -r vpc az < <(aws ec2 describe-subnets --subnet-ids "$PUBLIC_SUBNET_ID" \
    --query 'Subnets[0].[VpcId,AvailabilityZone]' --output text) || die "subnet $PUBLIC_SUBNET_ID not found"
  [[ "$vpc" == "$VPC_ID" ]] || die "subnet $PUBLIC_SUBNET_ID belongs to $vpc, not $VPC_ID"
  rtb="$(aws ec2 describe-route-tables --filters "Name=association.subnet-id,Values=$PUBLIC_SUBNET_ID" \
    --query 'RouteTables[0].Routes[?DestinationCidrBlock==`0.0.0.0/0`].GatewayId | [0]' --output text)"
  [[ "$rtb" == igw-* ]] || die "subnet $PUBLIC_SUBNET_ID has no 0.0.0.0/0 route to an internet gateway"
  info "subnet $PUBLIC_SUBNET_ID ($az) routes to $rtb - OK"
  printf '%s\n' "${NODE_AZS[@]}" | grep -qx "$az" || warn "no worker node in $az; enable NLB cross-zone load balancing"

  # Node-to-node traffic (kubelet 10250, Cilium VXLAN UDP 8472, CoreDNS, webhooks) must be
  # allowed between the cluster nodes. Self-referencing rule: nodes in the SG only.
  if aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$NODE_SG" \
       --query "SecurityGroupRules[?!IsEgress && IpProtocol=='-1' && ReferencedGroupInfo.GroupId=='$NODE_SG'] | [0].SecurityGroupRuleId" \
       --output text | grep -q '^sgr-'; then
    info "node SG $NODE_SG already allows node-to-node traffic"
  else
    aws ec2 authorize-security-group-ingress --group-id "$NODE_SG" --ip-permissions \
      "IpProtocol=-1,UserIdGroupPairs=[{GroupId=$NODE_SG,Description=\"k8s node-to-node (kubelet, Cilium VXLAN, DNS) - eks-gitops-app installation\"}]" >/dev/null
    info "node SG $NODE_SG: added self-referencing node-to-node rule"
  fi
}

# CoreDNS forwards to the node's resolver (VPC DNS 10.0.0.2). With Cilium's default pod pool
# (10.0.0.0/8, /24 per node) that IP falls inside a node's pod CIDR and is unreachable, so
# point CoreDNS at the link-local Amazon DNS endpoint instead (same resolver, no overlap).
fix_coredns() {
  log "CoreDNS upstream -> 169.254.169.253 (Amazon-provided DNS)"
  local cf
  cf="$(kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}')"
  if grep -q 'forward . 169.254.169.253' <<<"$cf"; then
    info "already configured"
  elif grep -q 'forward . /etc/resolv.conf' <<<"$cf"; then
    kubectl -n kube-system get cm coredns -o json | python3 -I -c '
import json, sys
cm = json.load(sys.stdin)
cm["data"]["Corefile"] = cm["data"]["Corefile"].replace("forward . /etc/resolv.conf", "forward . 169.254.169.253")
for k in ("resourceVersion", "uid", "creationTimestamp", "managedFields"): cm["metadata"].pop(k, None)
print(json.dumps(cm))' | kubectl apply -f - >/dev/null 2>&1
    kubectl -n kube-system rollout restart deploy/coredns >/dev/null
    kubectl -n kube-system rollout status deploy/coredns --timeout=180s >/dev/null
    info "CoreDNS updated and restarted"
  else
    warn "unexpected CoreDNS forward configuration - left unchanged"
  fi
}

# ---------------------------------------------------------------------------
setup_secret() {
  log "AWS Secrets Manager secret $APP_SECRET"
  local deleted
  if deleted="$(aws secretsmanager describe-secret --secret-id "$APP_SECRET" --query DeletedDate --output text 2>/dev/null)"; then
    if [[ "$deleted" != "None" ]]; then
      # A previous cleanup.sh / uninstall scheduled it for deletion (7-day recovery window):
      # it still "exists", but GetSecretValue fails and the ExternalSecret never becomes Ready.
      aws secretsmanager restore-secret --secret-id "$APP_SECRET" >/dev/null
      info "was scheduled for deletion - restored"
    else
      info "exists (left unchanged)"
    fi
  else
    local doc
    doc="$(printf '{"root-username":"root","root-password":"%s","username":"pacman","password":"%s"}' \
      "$(openssl rand -hex 16)" "$(openssl rand -hex 16)")"
    aws secretsmanager create-secret --name "$APP_SECRET" \
      --description "MongoDB credentials for the pacman demo (eks-gitops-app)" \
      --tags Key=created-by,Value=eks-gitops-app-installation \
      --secret-string "$doc" >/dev/null
    info "created with generated passwords"
  fi
}

# ---------------------------------------------------------------------------
install_argocd() {
  log "Installing ArgoCD $ARGOCD_VERSION"
  kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl apply -n argocd --server-side --force-conflicts \
    -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" >/dev/null
  for d in argocd-server argocd-repo-server argocd-applicationset-controller argocd-redis; do
    kubectl -n argocd rollout status deploy/"$d" --timeout=600s >/dev/null
  done
  kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=600s >/dev/null
  info "ArgoCD is running"
}

check_git() {
  log "Checking Git source"
  if git ls-remote --exit-code --heads "$GIT_REPO_URL" "$GIT_REVISION" >/dev/null 2>&1; then
    info "branch $GIT_REVISION found in $GIT_REPO_URL"
  else
    cat >&2 <<EOF

[error] Branch '$GIT_REVISION' does not exist in $GIT_REPO_URL.
ArgoCD deploys from Git, so push this folder first, e.g.:

  cd $ROOT_DIR
  git push -u origin $GIT_REVISION

then re-run ./installation.sh (everything done so far is kept; the script is idempotent).
EOF
    exit 2
  fi
}

bootstrap() {
  log "Bootstrapping App of Apps (clusters/ec2-kubeadm)"
  kubectl apply -n argocd -f "$ROOT_APP" >/dev/null
  info "root application demo-apps-root applied"
  # Ask ArgoCD to re-read Git now instead of waiting for the 3-minute poll
  kubectl -n argocd annotate applications.argoproj.io --all argocd.argoproj.io/refresh=normal --overwrite >/dev/null
  info "refresh requested for all applications"
}

# ---------------------------------------------------------------------------
app_status() { kubectl -n argocd get applications.argoproj.io "$1" \
  -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null || echo "Missing/Missing"; }
app_revision() { kubectl -n argocd get applications.argoproj.io "$1" \
  -o jsonpath='{.status.sync.revision}' 2>/dev/null || true; }

# The aws-load-balancer-controller chart generates a new self-signed CA on EVERY Helm render.
# If Argo CD applies the TLS Secret and the webhook configurations from different renders
# (e.g. a sync retry after a reinstall), the API server rejects the webhook certificate:
#   failed calling webhook "mservice.elbv2.k8s.aws": x509: certificate signed by unknown authority
# That webhook intercepts every Service, so External Secrets, Traefik and the apps cannot sync.
# Argo CD ignores caBundle/Secret data on purpose (ignoreDifferences) and will not fix it, so we
# align both webhook configurations with the CA in the Secret the controller actually serves.
fix_lbc_webhook_ca() {
  local ca kind n cur ops i
  ca="$(kubectl -n kube-system get secret aws-load-balancer-tls -o jsonpath='{.data.ca\.crt}' 2>/dev/null)" || return 0
  [[ -n "$ca" ]] || return 0
  for kind in mutatingwebhookconfiguration validatingwebhookconfiguration; do
    cur="$(kubectl get "$kind" aws-load-balancer-webhook -o jsonpath='{.webhooks[*].clientConfig.caBundle}' 2>/dev/null)" || continue
    [[ -n "$cur" ]] || continue
    n="$(wc -w <<<"$cur")"
    [[ "$(tr ' ' '\n' <<<"$cur" | sort -u)" == "$ca" ]] && continue
    ops="["; for ((i = 0; i < n; i++)); do
      ops+="{\"op\":\"replace\",\"path\":\"/webhooks/$i/clientConfig/caBundle\",\"value\":\"$ca\"},"
    done; ops="${ops%,}]"
    kubectl patch "$kind" aws-load-balancer-webhook --type json -p "$ops" >/dev/null
    info "aws-load-balancer-webhook ($kind): caBundle realigned with Secret aws-load-balancer-tls"
    LBC_CA_FIXED=1
  done
}

# Automated sync does not retry a revision whose sync already failed. After fixing a
# cause (webhook CA, deleted secret...) start a new sync for the applications that failed.
retry_failed_syncs() {
  local a phase op
  if [[ "${LBC_CA_FIXED:-0}" == 1 ]]; then
    # In-flight syncs started while the webhook was broken either wait up to 5m per retry
    # backoff or wait for health of objects that were never created (e.g. the Traefik
    # Service -> Gateway never Programmed). Stop them so they restart now.
    for a in "${PLATFORM_APPS[@]}" "${APPS[@]}"; do
      kubectl -n argocd get applications.argoproj.io "$a" \
        -o jsonpath='{.status.operationState.phase}/{.status.sync.status}' 2>/dev/null \
        | grep -qx 'Running/OutOfSync' || continue
      kubectl -n argocd patch applications.argoproj.io "$a" --type merge \
        -p '{"status":{"operationState":{"phase":"Terminating"}}}' >/dev/null && info "$a: stuck sync terminated"
    done
    LBC_CA_FIXED=0
    sleep 15
  fi
  for a in "${PLATFORM_APPS[@]}" "${APPS[@]}"; do
    phase="$(kubectl -n argocd get applications.argoproj.io "$a" -o jsonpath='{.status.operationState.phase}' 2>/dev/null || true)"
    [[ "$phase" == "Failed" || "$phase" == "Error" ]] || continue
    # New sync operation with the application's own syncOptions (Running syncs retry by themselves)
    op="$(kubectl -n argocd get applications.argoproj.io "$a" -o json | python3 -I -c '
import json, sys
app = json.load(sys.stdin)
opts = app["spec"].get("syncPolicy", {}).get("syncOptions", [])
print(json.dumps({"operation": {"initiatedBy": {"username": "installation.sh"},
                                "retry": app["spec"].get("syncPolicy", {}).get("retry", {}),
                                "sync": {"syncOptions": opts}}}))')"
    kubectl -n argocd patch applications.argoproj.io "$a" --type merge -p "$op" >/dev/null 2>&1 \
      && info "$a: sync re-triggered (previous sync $phase)"
  done
}

wait_for_apps() {
  log "Waiting for ArgoCD applications to become Synced/Healthy (timeout ${WAIT_TIMEOUT}s)"
  local end=$((SECONDS + WAIT_TIMEOUT)) all line
  while :; do
    all=1; line=""
    for a in "${PLATFORM_APPS[@]}" "${APPS[@]}"; do
      local s; s="$(app_status "$a")"
      line+="$a=$s  "
      [[ "$s" == "Synced/Healthy" ]] || all=0
    done
    # Workloads and root must be synced to the commit being deployed (single-source apps)
    if [[ -n "$EXPECTED_REVISION" ]]; then
      for a in demo-apps-root eks-cluster-config "${APPS[@]}"; do
        local r; r="$(app_revision "$a")"
        [[ "$r" == "$EXPECTED_REVISION" ]] || { all=0; line+="[$a@${r:0:7}!=${EXPECTED_REVISION:0:7}] "; }
      done
    fi
    info "$line"
    (( all )) && break
    fix_lbc_webhook_ca
    retry_failed_syncs
    (( SECONDS > end )) && { kubectl -n argocd get applications.argoproj.io; die "timed out waiting for applications"; }
    sleep 30
  done
}

gateway_host() { kubectl -n "$GATEWAY_NS" get service "$GATEWAY_SVC" \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true; }

# One NLB (Traefik Gateway) for all apps; each app is routed by path: http://<nlb>/<app>/
print_urls() {
  log "Application URLs (Gateway API: one NLB, path-based HTTPRoutes)"
  local end=$((SECONDS + 600)) host=""
  until [[ -n "$host" ]] || (( SECONDS > end )); do
    host="$(gateway_host)"; [[ -n "$host" ]] || sleep 10
  done
  [[ -n "$host" ]] || { warn "gateway NLB hostname not assigned yet"; return; }
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '### Deployed %s\n\nGateway NLB: `%s`\n\n| App | URL | HTTP |\n|---|---|---|\n' \
      "${EXPECTED_REVISION:-$GIT_REVISION}" "$host" >> "$GITHUB_STEP_SUMMARY"
  fi
  info "gateway NLB: $host"
  for app in "${APPS[@]}"; do
    local url="http://$host/$app/" code="000"
    until [[ "$code" =~ ^[23] ]] || (( SECONDS > end )); do
      code="$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$url" || true)"
      [[ "$code" =~ ^[23] ]] || sleep 15
    done
    printf '    %-11s %s   (HTTP %s)\n' "$app" "$url" "$code"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
      printf '| %s | %s | %s |\n' "$app" "$url" "$code" >> "$GITHUB_STEP_SUMMARY"
    fi
  done
  info ""
  info "ArgoCD UI: kubectl -n argocd port-forward svc/argocd-server 8080:443  ->  https://localhost:8080"
  info "           user: admin   password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
}

status() {
  kubectl -n argocd get applications.argoproj.io 2>/dev/null || echo "ArgoCD not installed"
  local host; host="$(gateway_host)"
  echo "gateway NLB: ${host:--}"
  kubectl get httproutes.gateway.networking.k8s.io -A 2>/dev/null || true
  for app in "${APPS[@]}"; do printf '%-11s http://%s/%s/\n' "$app" "${host:--}" "$app"; done
}

# ---------------------------------------------------------------------------
uninstall() {
  preflight
  discover_nodes
  log "Removing ArgoCD applications (gateway NLB, EBS volumes and Secrets are deleted by their controllers)"
  if kubectl get ns argocd >/dev/null 2>&1; then
    kubectl -n argocd delete application demo-apps-root --ignore-not-found --wait=false
    # Workloads first (controllers must still be running to delete NLBs / EBS volumes)
    kubectl -n argocd delete applicationset demo-apps --ignore-not-found --wait=false || true
    for app in "${APPS[@]}"; do kubectl -n argocd delete application "$app" --ignore-not-found --timeout=600s || true; done
    for app in "${APPS[@]}"; do kubectl delete ns "$app" --ignore-not-found --timeout=600s || true; done
    # Reverse order: traefik (owns the NLB) is removed before the AWS LB controller that deletes it
    for ((i=${#PLATFORM_APPS[@]}-1; i>=0; i--)); do
      kubectl -n argocd delete application "${PLATFORM_APPS[$i]}" --ignore-not-found --timeout=600s || true
    done
    kubectl delete -n argocd --ignore-not-found \
      -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" >/dev/null || true
    kubectl delete ns argocd external-secrets traefik --ignore-not-found --timeout=300s || true
  fi

  log "Removing AWS resources created by installation.sh"
  for iid in "${INSTANCE_IDS[@]}"; do
    local aid
    aid="$(aws ec2 describe-iam-instance-profile-associations --filters "Name=instance-id,Values=$iid" \
      --query "IamInstanceProfileAssociations[?ends_with(IamInstanceProfile.Arn, '/$NODE_ROLE')].AssociationId | [0]" --output text)"
    [[ "$aid" != "None" && -n "$aid" ]] && aws ec2 disassociate-iam-instance-profile --association-id "$aid" >/dev/null && info "$iid: instance profile removed"
  done
  if aws iam get-instance-profile --instance-profile-name "$NODE_ROLE" >/dev/null 2>&1; then
    aws iam remove-role-from-instance-profile --instance-profile-name "$NODE_ROLE" --role-name "$NODE_ROLE" || true
    aws iam delete-instance-profile --instance-profile-name "$NODE_ROLE"
  fi
  if aws iam get-role --role-name "$NODE_ROLE" >/dev/null 2>&1; then
    for p in $(aws iam list-attached-role-policies --role-name "$NODE_ROLE" --query 'AttachedPolicies[].PolicyArn' --output text); do
      aws iam detach-role-policy --role-name "$NODE_ROLE" --policy-arn "$p"
    done
    aws iam delete-role --role-name "$NODE_ROLE" && info "role $NODE_ROLE deleted"
  fi
  for p in "$ALB_POLICY" "$ESO_POLICY"; do
    aws iam delete-policy --policy-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:policy/$p" 2>/dev/null && info "policy $p deleted" || true
  done
  local sgr
  sgr="$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$NODE_SG" \
    --query "SecurityGroupRules[?!IsEgress && ReferencedGroupInfo.GroupId=='$NODE_SG' && contains(Description || '', 'eks-gitops-app installation')].SecurityGroupRuleId" --output text)"
  [[ -n "$sgr" ]] && aws ec2 revoke-security-group-ingress --group-id "$NODE_SG" --security-group-rule-ids $sgr >/dev/null && info "node SG rule $sgr revoked"
  aws secretsmanager delete-secret --secret-id "$APP_SECRET" --recovery-window-in-days 7 >/dev/null 2>&1 && info "secret $APP_SECRET scheduled for deletion (7 days)" || true
  info "node spec.providerID values are immutable and were left in place"
  log "Uninstall complete"
}

# ---------------------------------------------------------------------------
case "${1:-install}" in
  install)
    preflight
    discover_nodes
    set_provider_ids
    setup_iam
    setup_network
    fix_coredns
    setup_secret
    install_argocd
    check_git
    bootstrap
    wait_for_apps
    print_urls
    log "Done"
    ;;
  status)    status ;;
  uninstall) uninstall ;;
  *) die "usage: $0 [install|status|uninstall]" ;;
esac
