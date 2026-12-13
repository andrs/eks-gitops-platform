# ArgoCD App of Apps Demo — Amazon EKS edition

EKS port of [`rich-p-ai/argo-apps-demo`](https://github.com/rich-p-ai/argo-apps-demo)
(originally written for OpenShift / OpenShift GitOps). Every ArgoCD object points at
`https://github.com/andrs/eks-gitops-platform.git`, revision **`eks-gitops-app`**,
and the paths assume the contents of this folder are the root of that branch.

## Architecture

```
ArgoCD (namespace argocd, running in the EKS cluster)
└── demo-apps-root  (bootstrap/root-application.yaml  ->  path: argocd/)
    ├── AppProject platform           wave -20
    ├── AppProject demo-apps          wave -20
    ├── Application aws-load-balancer-controller  (Helm, kube-system)       wave -10
    ├── Application external-secrets              (Helm, external-secrets)  wave -10
    ├── Application eks-cluster-config  (gp3 StorageClass + ClusterSecretStore) wave -5
    └── ApplicationSet demo-apps  (git generator: apps/*/overlays/eks)       wave 10
        ├── Application httpd-demo  -> ns httpd-demo
        ├── Application pacman      -> ns pacman
        └── Application guestbook   -> ns guestbook

All destinations: https://kubernetes.default.svc (the in-cluster EKS API server)

Internet ─► ALB (IngressGroup "eks-gitops-demo", HTTPS/ACM, HTTP→HTTPS redirect)
              ├── httpd-demo.<domain> ─► svc httpd-demo:8080 (ip targets)
              ├── pacman.<domain>     ─► svc pacman:8080  ─► mongo (EBS gp3 PVC)
              └── guestbook.<domain>  ─► svc guestbook:8080
```

## Repository layout

```
.
├── bootstrap/
│   └── root-application.yaml           # the only thing applied by hand
├── argocd/                             # App of Apps (rendered by demo-apps-root)
│   ├── kustomization.yaml
│   ├── projects/{platform,demo-apps}.yaml
│   ├── platform/                       # Applications for EKS add-ons
│   │   ├── aws-load-balancer-controller.yaml
│   │   ├── external-secrets.yaml
│   │   └── eks-cluster-config.yaml
│   └── workloads/demo-apps-applicationset.yaml
├── platform/
│   ├── helm-values/                    # Helm values (consumed via multi-source $values)
│   │   ├── aws-load-balancer-controller.yaml
│   │   └── external-secrets.yaml
│   └── cluster-config/                 # gp3 StorageClass, AWS Secrets Manager ClusterSecretStore
├── apps/<app>/
│   ├── base/                           # portable: Namespace, ServiceAccount, Deployment, Service (+PVC)
│   └── overlays/eks/                   # EKS: ALB Ingress, gp3, ExternalSecret, scheduling, PDB
└── scripts/
    ├── configure-eks.sh                # replaces placeholder AWS values
    └── validate.sh                     # kustomize build + kubectl dry-run (+ helm template)
```

## Placeholders to replace

| Placeholder | Meaning | Files |
|---|---|---|
| `111122223333` | AWS account ID | helm-values, Ingresses (ACM ARN) |
| `us-east-1` | AWS region | helm-values, ClusterSecretStore, ACM ARN |
| `eks-gitops-demo` | EKS cluster name (also prefix of IAM role names) | ALB helm values, IRSA ARNs |
| `vpc-0123456789abcdef0` | VPC of the cluster | ALB helm values |
| `arn:aws:acm:…:certificate/0000…` | ACM certificate covering the app hostnames | 3 × `ingress.yaml` |
| `*.example.com` | Public DNS names of the apps | 3 × `ingress.yaml` |

```bash
AWS_ACCOUNT_ID=123456789012 AWS_REGION=eu-west-1 EKS_CLUSTER_NAME=my-eks \
VPC_ID=vpc-0abc123 ACM_CERT_ARN=arn:aws:acm:eu-west-1:123456789012:certificate/xxxx \
APP_DOMAIN=apps.mycompany.com ./scripts/configure-eks.sh
```

## AWS prerequisites (before syncing)

1. **EKS cluster** with an **IAM OIDC provider** associated (needed for IRSA):
   `eksctl utils associate-iam-oidc-provider --cluster <name> --approve`
2. **Amazon VPC CNI** (default on EKS). The Ingresses use `target-type: ip`, so pod IPs have to be VPC-routable.
3. **Subnet tags** so the ALB controller can find subnets:
   public subnets `kubernetes.io/role/elb=1`, private subnets `kubernetes.io/role/internal-elb=1`.
4. **Amazon EBS CSI driver** EKS managed add-on (`aws-ebs-csi-driver`), with an IRSA role or
   Pod Identity association that has `AmazonEBSCSIDriverPolicy`. The `gp3` StorageClass depends on it.
5. **IAM role `<cluster>-aws-load-balancer-controller`**: the
   [AWS Load Balancer Controller IAM policy](https://github.com/kubernetes-sigs/aws-load-balancer-controller/blob/main/docs/install/iam_policy.json),
   with a trust policy for `system:serviceaccount:kube-system:aws-load-balancer-controller`.
6. **IAM role `<cluster>-external-secrets`** with
   `secretsmanager:GetSecretValue`, `secretsmanager:DescribeSecret` on
   `arn:aws:secretsmanager:<region>:<account>:secret:eks-gitops-app/*`
   (plus `kms:Decrypt` if you use a customer-managed KMS key), with a trust policy for
   `system:serviceaccount:external-secrets:external-secrets`.
7. **AWS Secrets Manager secret** `eks-gitops-app/pacman/mongodb`:
   ```bash
   aws secretsmanager create-secret --name eks-gitops-app/pacman/mongodb \
     --secret-string '{"root-username":"root","root-password":"<strong>","username":"pacman","password":"<strong>"}'
   ```
8. **ACM certificate** (same region as the cluster) covering `httpd-demo.`, `pacman.` and
   `guestbook.<domain>` (a wildcard `*.<domain>` works).
9. **DNS**: once the ALB exists, point the three hostnames (CNAME or Route 53 alias) at it.
   ExternalDNS is not part of this repo. To find the ALB hostname:
   `kubectl get ingress -A`
10. **ArgoCD** installed in the `argocd` namespace, e.g.
    `kubectl create ns argocd && kubectl apply -n argocd --server-side -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml`
11. If the cluster still has the legacy `gp2` StorageClass marked as default, remove that annotation:
    `kubectl annotate sc gp2 storageclass.kubernetes.io/is-default-class-`
12. **Nodes**: at least one **linux/amd64 EC2** node. `pacman` and `redis-follower` images are amd64-only,
    and MongoDB needs EBS, which Fargate doesn't support. httpd-demo, guestbook frontend and redis-leader
    can also run on Graviton (arm64) or Fargate.

## Deploy

```bash
# 1. Push this folder as branch eks-gitops-app of github.com/andrs/eks-gitops-platform
# 2. Bootstrap
kubectl apply -n argocd -f bootstrap/root-application.yaml
# 3. Watch
kubectl get applications -n argocd
for ns in httpd-demo pacman guestbook; do kubectl get ingress,pods,pvc -n $ns; done
```

To target a remote EKS cluster from a central ArgoCD, register it
(`argocd cluster add <context> --name <eks-name>`) and replace `server: https://kubernetes.default.svc`
with `name: <eks-name>` in `argocd/` and `bootstrap/` (and in the AppProject destinations).

## Current target: self-managed Kubernetes (kubeadm) on EC2

The cluster this repo is deployed to today is **not EKS**: it is a kubeadm cluster
(nodes `cp` / `worker`, Cilium) in `vpc-0b3ae8c11f347fef6`, eu-west-1a. It uses
`bootstrap/root-application-ec2-kubeadm.yaml` → `clusters/ec2-kubeadm/` → `apps/*/overlays/ec2-kubeadm`:

| EKS overlay | ec2-kubeadm overlay |
|---|---|
| ALB Ingress, HTTPS (ACM), shared IngressGroup | internet-facing **NLB** per app (`<app>-public` Service) in public subnet `subnet-02317cc49500f6b41` (only one AZ, and an ALB needs two), HTTP :80 |
| IRSA roles on ServiceAccounts | EC2 instance profile `ec2-kubeadm-node-role` on the nodes (no EKS OIDC issuer) |
| EBS CSI managed add-on | EBS CSI Helm chart installed by ArgoCD (`clusters/ec2-kubeadm/aws-ebs-csi-driver.yaml`) |

`installation.sh` provisions everything for this target (`install` | `status` | `uninstall`).

## CI/CD (GitHub Actions)

`.github/workflows/deploy.yaml`:

| Job | Runs on | When | What |
|---|---|---|---|
| `validate` | GitHub-hosted `ubuntu-latest` | every push / PR to `main` or `eks-gitops-app` | kustomize build of every kustomization, `kubeconform -strict` (built-in + CRD schemas), `helm template` for each chart/values pair, `bash -n` |
| `deploy` | self-hosted runner `ec2-kubeadm-deployer` on the bastion (10.0.10.69) | push to `eks-gitops-app`, or manual *Run workflow* on that branch | `./installation.sh install` with `EXPECTED_REVISION=<commit>`: waits until ArgoCD has synced that commit and all apps are Healthy, then writes the app URLs to the job summary |

The Kubernetes API is private, so deploys go through the self-hosted runner. It runs as
`ubuntu` on the bastion, using that user's kubeconfig and AWS credentials. Pull requests never
reach it, and the repo requires approval before workflows from outside contributors run.
The runner is installed as a systemd service under `/home/ubuntu/actions-runner`:

```bash
sudo systemctl status 'actions.runner.andrs-eks-gitops-platform.*'
```

## What changed from the OpenShift version

| OpenShift original | EKS version |
|---|---|
| `route.openshift.io/v1 Route` (edge TLS + redirect) | `Ingress` with `ingressClassName: alb`, a shared ALB IngressGroup, ACM cert, `ssl-redirect: 443` |
| `openshift-gitops` namespace | `argocd` namespace |
| `targetRevision: HEAD`, path `base/` | `targetRevision: eks-gitops-app`, root path `argocd/` |
| 3 hand-written Applications | 1 ApplicationSet (git directory generator over `apps/*/overlays/eks`) |
| — | Platform Applications: AWS Load Balancer Controller 3.7.1, External Secrets Operator 2.15.0 |
| Unused PVC (no StorageClass), Mongo on `emptyDir` | Mongo on PVC `mongo-storage` (`gp3`, 5Gi, encrypted EBS), `Recreate` strategy |
| Hard-coded `MONGO_AUTH_USER/PWD=pacman` (and Mongo without auth) | AWS Secrets Manager → `ExternalSecret` → Secret `pacman-mongodb`; Mongo runs with auth and an init script creates the app user |
| `openshift.io/*` namespace annotations | Pod Security Admission labels (`restricted` for httpd-demo, `baseline` for the rest) |
| `nginx-unprivileged:alpine`, `nodejs-pacman-app:latest` (floating tags) | `nginx-unprivileged:1.29-alpine`; pacman pinned by digest; `imagePullPolicy: IfNotPresent` everywhere |
| No scheduling constraints | `kubernetes.io/os: linux`, arch affinity per image, no Fargate for EBS-backed Mongo, AZ/host topology spread, PDBs |
| Default ServiceAccount | Dedicated ServiceAccounts with `automountServiceAccountToken: false` (no AWS access needed, so no IRSA role on workloads) |
| `commonLabels` (deprecated) | `labels` with `includeSelectors: false` |

## Validation

```bash
./scripts/validate.sh                  # kustomize build + kubectl --dry-run=client --validate=strict
DRY_RUN=server ./scripts/validate.sh   # same, but server-side dry-run against the current context
```
`helm template` runs automatically when `helm` is installed.

## Troubleshooting

- **Ingress has no ADDRESS**: `kubectl logs -n kube-system deploy/aws-load-balancer-controller`.
  Usual causes: subnet tags, the IRSA role, or a wrong ACM ARN.
- **`pacman-mongodb` Secret missing**: `kubectl describe externalsecret -n pacman pacman-mongodb`.
  Check the Secrets Manager secret name/keys and the `external-secrets` IRSA role.
- **PVC Pending**: check that the EBS CSI add-on is installed and its role has `AmazonEBSCSIDriverPolicy`.
- **Mongo app user not created**: the init script only runs on an empty volume. Delete the PVC to re-initialise.
- **Pods Pending on Graviton/Fargate-only clusters**: add a linux/amd64 EC2 node group (see prerequisite 12).

## License

Apache 2.0
