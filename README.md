<div align="center">

# 🚀 EKS GitOps Platform

**Argo CD "App of Apps" + ApplicationSet that deploys three demo workloads onto AWS Kubernetes, with AWS-native load balancing, storage and secrets.**

[![validate-and-deploy](https://github.com/andrs/eks-gitops-platform/actions/workflows/deploy.yaml/badge.svg?branch=eks-gitops-app)](https://github.com/andrs/eks-gitops-platform/actions/workflows/deploy.yaml)
![Kubernetes](https://img.shields.io/badge/Kubernetes-1.35-326CE5?logo=kubernetes&logoColor=white)
![Amazon EKS](https://img.shields.io/badge/Amazon%20EKS-ready-FF9900?logo=amazoneks&logoColor=white)
![AWS](https://img.shields.io/badge/AWS-NLB%20%7C%20ALB%20%7C%20EBS%20%7C%20Secrets%20Manager-232F3E?logo=amazonwebservices&logoColor=white)
![Argo CD](https://img.shields.io/badge/Argo%20CD-v3.6.6-EF7B4D?logo=argo&logoColor=white)
![Kustomize](https://img.shields.io/badge/Kustomize-v5-326CE5?logo=kubernetes&logoColor=white)
![Helm](https://img.shields.io/badge/Helm-charts-0F1689?logo=helm&logoColor=white)
![External Secrets](https://img.shields.io/badge/External%20Secrets-2.15.0-4B32C3)
![GitHub Actions](https://img.shields.io/badge/GitHub%20Actions-CI%2FCD-2088FF?logo=githubactions&logoColor=white)
![Gateway API](https://img.shields.io/badge/Gateway%20API-v1.7.0-326CE5?logo=kubernetes&logoColor=white)
![Traefik](https://img.shields.io/badge/Traefik-v3.8.1-24A1C1?logo=traefikproxy&logoColor=white)
![Cilium](https://img.shields.io/badge/CNI-Cilium-F8C517?logo=cilium&logoColor=black)
![MongoDB](https://img.shields.io/badge/MongoDB-5.0-47A248?logo=mongodb&logoColor=white)
![Redis](https://img.shields.io/badge/Redis-7.2-DC382D?logo=redis&logoColor=white)
![NGINX](https://img.shields.io/badge/NGINX-1.29-009639?logo=nginx&logoColor=white)
![License](https://img.shields.io/badge/License-Apache%202.0-blue)

<p align="center">
  <a href="https://argo-cd.readthedocs.io/"><img src="https://raw.githubusercontent.com/argoproj/argo-cd/master/docs/assets/argo.png" alt="Argo CD logo" height="90"></a>
  &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;
  <a href="https://kubernetes.io/"><img src="https://raw.githubusercontent.com/kubernetes/kubernetes/master/logo/logo.png" alt="Kubernetes logo" height="90"></a>
  &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;
  <a href="https://traefik.io/"><img src="https://raw.githubusercontent.com/traefik/traefik/master/docs/content/assets/img/traefik.logo.png" alt="Traefik logo" height="90"></a>
</p>
<p align="center">
  <sub><b>Argo CD</b>: GitOps continuous delivery &nbsp;·&nbsp; <b>Kubernetes</b>: container orchestration &nbsp;·&nbsp; <b>Traefik</b>: Gateway API implementation and ingress proxy</sub>
</p>

</div>

---

## 📖 Overview

This repository is a GitOps port of the OpenShift
[`argo-apps-demo`](https://github.com/rich-p-ai/argo-apps-demo) to AWS. One bootstrap
`Application` brings up the whole stack from Git:

- **Platform add-ons:** AWS Load Balancer Controller, External Secrets Operator, Amazon EBS CSI driver, a `gp3` StorageClass and an AWS Secrets Manager `ClusterSecretStore`.
- **Demo workloads:** `httpd-demo`, `pacman` (with MongoDB) and `guestbook` (with Redis).

Two deployment targets share the same manifests through Kustomize overlays:

| 🎯 Target | Bootstrap | Workload overlay | Exposure |
|---|---|---|---|
| **Amazon EKS** | `bootstrap/root-application.yaml` | `apps/*/overlays/eks` | ALB `Ingress` (HTTPS/ACM, shared IngressGroup) |
| **Self-managed kubeadm on EC2** *(current deployment)* | `bootstrap/root-application-ec2-kubeadm.yaml` | `apps/*/overlays/ec2-kubeadm` | **One** internet-facing NLB → Gateway API (Traefik) → path-based `HTTPRoute` per app |

> 💡 **Tip:** All Argo CD sources point to `https://github.com/andrs/eks-gitops-platform.git` at revision **`eks-gitops-app`**. Argo CD deploys whatever is on that branch.

---

## ✨ Key Features

- 🔁 **GitOps end-to-end**: App of Apps, sync waves and an `ApplicationSet` git generator. Every `apps/*/overlays/<target>` directory becomes an Argo CD Application.
- 🚪 **Gateway API with a single load balancer**: on EC2, Traefik implements Gateway API behind **one** NLB. Each app attaches an `HTTPRoute` that routes `/<app>/*` to its Service.
- ⚖️ **AWS Load Balancer Controller**: ALB Ingress on EKS, and the gateway's NLB on the single-AZ kubeadm cluster.
- 💾 **Encrypted EBS `gp3` storage**: MongoDB data lives on a CSI-provisioned volume created with `WaitForFirstConsumer` (in the AZ where the pod is scheduled).
- 🔒 **No hard-coded secrets**: MongoDB credentials come from AWS Secrets Manager through an `ExternalSecret`.
- 🪪 **IAM per target**: IRSA roles on EKS, EC2 instance profile on kubeadm (which has no OIDC issuer).
- 🛡️ **Hardened workloads**: Pod Security Admission labels, `seccompProfile: RuntimeDefault`, non-root where the image allows it, dropped capabilities, no automounted SA tokens.
- 🧭 **Architecture-aware scheduling**: amd64-only images pinned to amd64 nodes, EBS-backed pods kept off Fargate, zone/host topology spread, PodDisruptionBudgets.
- 🧪 **CI validation**: `kustomize build`, `kubeconform -strict` (including CRD schemas), `helm template` and `bash -n` run on every push and PR.
- 🤖 **One-command install**: an idempotent `installation.sh` with `install`, `status` and `uninstall` modes.

---

## 🏗️ Architecture Overview

### Traffic flow: kubeadm on EC2 (current deployment)

```mermaid
flowchart LR
    user([👤 User / Browser]) -->|HTTP :80| nlb

    subgraph VPC["☁️ VPC vpc-0b3ae8c11f347fef6 (eu-west-1)"]
        subgraph PUB["🌐 Public subnet subnet-02317cc49500f6b41 (eu-west-1a)"]
            nlb{{"⚖️ ONE NLB<br/>Service traefik/traefik"}}
            bastion[🖥️ Bastion<br/>kubectl · aws · GH runner]
        end
        subgraph PRIV["🔐 Private subnet 10.0.110.0/24"]
            subgraph WORKER["worker node"]
                traefik["🚪 Traefik ×2<br/>Gateway public-gateway<br/>listener web :8000"]
                httpd[httpd-demo ×2<br/>nginx :8080]
                pacman[pacman ×2<br/>node.js :8080]
                mongo[(MongoDB 5.0)]
                gb[guestbook ×2<br/>nginx :8080]
                rl[(redis-leader)]
                rf[(redis-follower ×2)]
            end
            cp[control-plane node<br/>API server · CoreDNS]
        end
    end

    nlb -->|NodePort · instance targets| traefik
    traefik -->|"HTTPRoute /httpd-demo/*"| httpd
    traefik -->|"HTTPRoute /pacman/*"| pacman --> mongo
    traefik -->|"HTTPRoute /guestbook/*"| gb
    rf --> rl
    mongo -.-> ebs[(💾 EBS gp3 5Gi<br/>encrypted)]
    bastion -->|:6443| cp
```

| Request | HTTPRoute behaviour |
|---|---|
| `GET /<app>` | `301` → `/<app>/` (apps use relative asset/API URLs) |
| `GET /<app>/<path>` | `URLRewrite` prefix → `/<path>` → `Service <app>:8080` |
| any other path | `404` from Traefik |

### Traffic flow: Amazon EKS

```mermaid
flowchart LR
    user([👤 User]) -->|HTTPS :443<br/>HTTP→HTTPS redirect| alb

    subgraph AWS["☁️ AWS"]
        acm[🔒 ACM certificate] -.-> alb
        alb[ALB · IngressGroup eks-gitops-demo<br/>host-based routing]
        subgraph EKS["Amazon EKS"]
            alb -->|httpd-demo.&lt;domain&gt;| s1[svc httpd-demo] --> p1[pods · ip targets]
            alb -->|pacman.&lt;domain&gt;| s2[svc pacman] --> p2[pods] --> m[(MongoDB)]
            alb -->|guestbook.&lt;domain&gt;| s3[svc guestbook] --> p3[pods]
        end
        m -.-> ebs[(EBS gp3)]
    end
```

### Platform components

| Component | Version | Namespace | Installed by | AWS credentials |
|---|---|---|---|---|
| Argo CD | `v3.6.6` | `argocd` | `installation.sh` | – |
| AWS Load Balancer Controller | chart `3.7.1` | `kube-system` | Argo CD (Helm) | IRSA (EKS) / instance profile (kubeadm) |
| External Secrets Operator | chart `2.15.0` | `external-secrets` | Argo CD (Helm) | IRSA (EKS) / instance profile (kubeadm) |
| Amazon EBS CSI driver | managed add-on (EKS) / chart `2.70.0` (kubeadm) | `kube-system` | EKS / Argo CD | IRSA / instance profile |
| `gp3` StorageClass + `ClusterSecretStore` | – | cluster-scoped | Argo CD (Kustomize) | – |
| Gateway API CRDs *(kubeadm)* | `v1.7.0` standard | cluster-scoped | Argo CD (`platform/gateway-api`) | – |
| Traefik, Gateway API implementation *(kubeadm)* | chart `43.2.0` / `v3.8.1` | `traefik` | Argo CD (Helm) | NLB via AWS LB Controller |

---

## 🔀 Flows

### 1️⃣ GitOps reconciliation (App of Apps)

```mermaid
sequenceDiagram
    autonumber
    participant Git as 📦 GitHub<br/>eks-gitops-app
    participant Root as demo-apps-root
    participant Argo as Argo CD
    participant K8s as Kubernetes

    Argo->>Git: poll / refresh
    Root->>K8s: wave -20 · AppProjects (platform, demo-apps)
    Root->>K8s: wave -10 · Apps: LB controller, External Secrets, EBS CSI
    Root->>K8s: wave  -5 · App: cluster config (gp3, ClusterSecretStore)
    Root->>K8s: wave  10 · ApplicationSet demo-apps
    K8s-->>Argo: ApplicationSet generates httpd-demo, pacman, guestbook
    Argo->>K8s: sync each app (auto-prune, self-heal, retry)
```

| Sync wave | Resources |
|---|---|
| `-20` | `AppProject/platform`, `AppProject/demo-apps` |
| `-15` | `gateway-api-crds` *(kubeadm only)* |
| `-10` | `aws-load-balancer-controller`, `external-secrets`, `aws-ebs-csi-driver` *(kubeadm only)* |
| `-8` | `traefik`: GatewayClass, Gateway `public-gateway`, single NLB *(kubeadm only)* |
| `-5` | `eks-cluster-config` (gp3 StorageClass, ClusterSecretStore) |
| `10` | `ApplicationSet/demo-apps` → one Application per app |
| `-1` *(inside pacman)* | `ExternalSecret/pacman-mongodb`, so the Secret exists before the pods start |

### 2️⃣ Secret delivery

```mermaid
flowchart LR
    sm[(🔐 AWS Secrets Manager<br/>eks-gitops-app/pacman/mongodb)] -->|GetSecretValue| eso[External Secrets Operator]
    eso -->|ClusterSecretStore aws-secrets-manager| es[ExternalSecret pacman-mongodb]
    es --> sec[Secret pacman-mongodb]
    sec --> mongo[MongoDB<br/>root user + init script]
    sec --> pac[pacman<br/>MONGO_AUTH_USER / PWD]
```

### 3️⃣ CI/CD (GitHub Actions)

```mermaid
flowchart LR
    push[git push] --> v[🧪 validate<br/>ubuntu-latest]
    v -->|kustomize · kubeconform · helm template| ok{branch ==<br/>eks-gitops-app?}
    ok -- no / PR --> stop([done])
    ok -- yes --> d[🚀 deploy<br/>self-hosted runner on bastion]
    d -->|./installation.sh<br/>EXPECTED_REVISION=sha| argo[Argo CD syncs commit]
    argo --> sum[📋 Job summary with app URLs]
```

> 🔒 **Security:** The Kubernetes API is private, so the `deploy` job needs a **self-hosted runner inside the VPC**. Pull requests never run `deploy`, and the repository requires approval before workflows from outside contributors can run.

---

## ⚡ Quick Start / Installation

### ✅ Prerequisites

| Tool | Used for |
|---|---|
| `kubectl` (cluster-admin context) | applying Argo CD, bootstrap, status |
| `aws` CLI with IAM permissions for IAM, EC2, Secrets Manager | AWS prerequisites |
| `git`, `curl`, `openssl`, `python3`, `envsubst` | used by `installation.sh` |

### 🖥️ Option A: self-managed kubeadm cluster on EC2 *(current target)*

1. **Clone the repository on the bastion**
   ```bash
   git clone -b eks-gitops-app https://github.com/andrs/eks-gitops-platform.git
   cd eks-gitops-platform
   ```

2. **Review the target network**. The defaults match the current environment:
   ```bash
   export VPC_ID=vpc-0b3ae8c11f347fef6
   export PUBLIC_SUBNET_ID=subnet-02317cc49500f6b41   # also in platform/helm-values/ec2-kubeadm/traefik.yaml
   export AWS_REGION=eu-west-1
   ```

3. **Run the installer**. It is idempotent and safe to re-run:
   ```bash
   ./installation.sh install
   ```
   It performs these steps:
   - 🏷️ sets each node's `spec.providerID` (needed for LB instance targets)
   - 🪪 creates IAM policies and the `ec2-kubeadm-node-role` instance profile on the nodes
   - 📡 raises the IMDS hop limit to `3`, so pods behind Cilium can get IMDSv2 tokens
   - 🔌 adds a self-referencing node-to-node rule to the node security group (kubelet `10250`, Cilium VXLAN, DNS)
   - 🧭 points CoreDNS upstream at `169.254.169.253`, because the VPC resolver `10.0.0.2` falls inside Cilium's pod CIDR
   - 🔐 creates the Secrets Manager secret with generated passwords
   - 🐙 installs Argo CD and bootstraps the root app, then waits for `Synced/Healthy` and prints the URLs

4. **Check status at any time**
   ```bash
   ./installation.sh status
   ```

#### ⚙️ `installation.sh` configuration

| Variable | Default | Description |
|---|---|---|
| `CLUSTER_NAME` | `ec2-kubeadm` | Prefix for IAM resources and the AWS LB controller cluster tag |
| `AWS_REGION` | `aws configure` → `eu-west-1` | Region of the cluster |
| `VPC_ID` | `vpc-0b3ae8c11f347fef6` | VPC the nodes must belong to |
| `PUBLIC_SUBNET_ID` | `subnet-02317cc49500f6b41` | Public subnet (with an IGW route) for the gateway NLB |
| `ARGOCD_VERSION` | `v3.6.6` | Argo CD release manifest to install |
| `GIT_REPO_URL` | `https://github.com/andrs/eks-gitops-platform.git` | Git source checked before bootstrap |
| `GIT_REVISION` | `eks-gitops-app` | Branch Argo CD tracks |
| `EXPECTED_REVISION` | *(unset)* | Commit SHA Argo CD must have synced (set by CI) |
| `WAIT_TIMEOUT` | `1800` | Seconds to wait for `Synced/Healthy` |

### ☸️ Option B: Amazon EKS

1. **Fill in the placeholders** (account, region, cluster, VPC, ACM cert, domain):
   ```bash
   AWS_ACCOUNT_ID=123456789012 AWS_REGION=eu-west-1 EKS_CLUSTER_NAME=my-eks \
   VPC_ID=vpc-0abc123 ACM_CERT_ARN=arn:aws:acm:eu-west-1:123456789012:certificate/xxxx \
   APP_DOMAIN=apps.example.com ./scripts/configure-eks.sh
   ```
2. **Create the AWS prerequisites**:
   - IAM OIDC provider on the cluster.
   - The `aws-ebs-csi-driver` add-on.
   - IRSA roles `<cluster>-aws-load-balancer-controller` (policy in `infra/iam/aws-load-balancer-controller-policy.json`) and `<cluster>-external-secrets` (policy in `infra/iam/external-secrets-policy.json`).
   - Subnet tags `kubernetes.io/role/elb=1`.
   - The Secrets Manager secret `eks-gitops-app/pacman/mongodb`.
   - An ACM certificate for the three hostnames.
3. **Install Argo CD and bootstrap**
   ```bash
   kubectl create namespace argocd
   kubectl apply -n argocd --server-side -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.6/manifests/install.yaml
   kubectl apply -n argocd -f bootstrap/root-application.yaml
   ```
4. **Point DNS** for `httpd-demo.`, `pacman.` and `guestbook.<domain>` at the ALB shown by `kubectl get ingress -A`.

### 🤖 Option C: GitHub Actions (continuous deployment)

1. **Register the self-hosted runner on the bastion**. Get a registration token from
   *Settings → Actions → Runners → New self-hosted runner*:
   ```bash
   mkdir -p ~/actions-runner && cd ~/actions-runner
   curl -sSfL https://github.com/actions/runner/releases/download/v2.339.0/actions-runner-linux-x64-2.339.0.tar.gz | tar xz
   ./config.sh --unattended --url https://github.com/andrs/eks-gitops-platform \
     --token <REGISTRATION_TOKEN> --name bastion-ec2-kubeadm --labels ec2-kubeadm-deployer --work _work
   sudo ./svc.sh install ubuntu && sudo ./svc.sh start
   ```
2. **Push to `eks-gitops-app`**, or start the workflow manually under *Actions → validate-and-deploy → Run workflow*:
   ```bash
   git push origin eks-gitops-app
   ```
3. **Read the URLs** in the run's **Job summary**.

---

## 🧪 Testing Connectivity

### 🌐 1. Get the application URLs

```bash
./installation.sh status
# or directly: one gateway NLB, one path per app
GW=$(kubectl -n traefik get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
for app in httpd-demo pacman guestbook; do echo "$app: http://$GW/$app/"; done
kubectl get gateway -A && kubectl get httproute -A
```

```bash
curl -I  http://$GW/httpd-demo/                  # HTTP/1.1 200 OK
curl -I  http://$GW/pacman                       # 301 -> /pacman/
curl -s  http://$GW/pacman/highscores/list       # JSON from MongoDB
```

> 💡 **Tip:** A new gateway NLB needs **3–5 minutes** after it gets a hostname before DNS resolves and the targets pass health checks.

### 🔑 2. Extract credentials

| Credential | Where it lives | Command |
|---|---|---|
| Argo CD `admin` password | Secret `argocd/argocd-initial-admin-secret` | `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' \| base64 -d` |
| MongoDB root + app users | AWS Secrets Manager `eks-gitops-app/pacman/mongodb` | `aws secretsmanager get-secret-value --secret-id eks-gitops-app/pacman/mongodb --query SecretString --output text` |
| MongoDB (in-cluster copy) | Secret `pacman/pacman-mongodb` (synced by ESO) | `kubectl -n pacman get secret pacman-mongodb -o jsonpath='{.data.username}' \| base64 -d` |

Open the Argo CD UI:

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:443
# https://localhost:8080  →  user: admin
```

### 🗄️ 3. Verify MongoDB authentication end-to-end

```bash
USER=$(kubectl -n pacman get secret pacman-mongodb -o jsonpath='{.data.username}' | base64 -d)
PASS=$(kubectl -n pacman get secret pacman-mongodb -o jsonpath='{.data.password}' | base64 -d)
kubectl -n pacman exec deploy/mongo -- \
  mongosh --quiet "mongodb://$USER:$PASS@localhost:27017/pacman" --eval 'db.runCommand({ping:1})'
# { ok: 1 }
```

### 🐍 4. Python smoke test (HTTP producer / consumer)

The repo doesn't ship a message broker, so there's no Kafka-style producer or consumer.
The snippet below uses only the Python standard library. Its "producer" generates HTTP requests
against every public endpoint and its "consumer" checks the responses:

```python
#!/usr/bin/env python3
"""Smoke-test the demo apps. Usage: python3 smoke_test.py"""
import json, subprocess, sys, time, urllib.request

APPS = ["httpd-demo", "pacman", "guestbook"]

def gateway_hostname() -> str:
    """Hostname of the single NLB in front of the Gateway API gateway."""
    out = subprocess.run(
        ["kubectl", "-n", "traefik", "get", "svc", "traefik",
         "-o", "jsonpath={.status.loadBalancer.ingress[0].hostname}"],
        capture_output=True, text=True, check=True)
    return out.stdout.strip()

def produce(url: str, n: int = 5):
    """Producer: send n requests, yield (status, latency)."""
    for _ in range(n):
        start = time.perf_counter()
        try:
            with urllib.request.urlopen(url, timeout=10) as r:
                yield r.status, time.perf_counter() - start
        except Exception as exc:  # noqa: BLE001
            yield str(exc), None

def consume(app: str, results) -> bool:
    """Consumer: aggregate results and report success."""
    results = list(results)
    ok = [lat for status, lat in results if status == 200]
    print(json.dumps({"app": app, "ok": len(ok), "total": len(results),
                      "avg_ms": round(1000 * sum(ok) / len(ok), 1) if ok else None}))
    return len(ok) == len(results)

if __name__ == "__main__":
    gw = gateway_hostname()
    passed = all(consume(a, produce(f"http://{gw}/{a}/")) for a in APPS)
    sys.exit(0 if passed else 1)
```

### 🧰 5. Validate manifests locally

```bash
./scripts/validate.sh                 # kustomize build + kubectl --dry-run=client --validate=strict
DRY_RUN=server ./scripts/validate.sh  # server-side dry-run against the current context
```

---

## 📁 Repository Structure

```text
.
├── 📄 installation.sh                     # install | status | uninstall (kubeadm-on-EC2 target)
├── ⚙️ .github/workflows/deploy.yaml       # validate (hosted) + deploy (self-hosted bastion runner)
├── 🚀 bootstrap/
│   ├── root-application.yaml              # App of Apps root → argocd/            (EKS)
│   └── root-application-ec2-kubeadm.yaml  # App of Apps root → clusters/ec2-kubeadm
├── 🐙 argocd/                             # App of Apps for EKS
│   ├── kustomization.yaml
│   ├── projects/                          # AppProjects: platform, demo-apps
│   ├── platform/                          # Apps: aws-load-balancer-controller, external-secrets, eks-cluster-config
│   └── workloads/demo-apps-applicationset.yaml
├── 🖥️ clusters/ec2-kubeadm/               # reuses argocd/ + EBS CSI, Gateway API CRDs, Traefik apps
├── 🧱 platform/
│   ├── cluster-config/                    # gp3 StorageClass, ClusterSecretStore (AWS Secrets Manager)
│   ├── cluster-config-ec2-kubeadm/        # region patch for eu-west-1
│   ├── gateway-api/                       # Gateway API v1.7.0 standard CRDs (vendored)
│   └── helm-values/                       # EKS values (IRSA) + ec2-kubeadm/ values (instance profile, Traefik)
├── 📦 apps/
│   ├── httpd-demo/   { base/, overlays/eks/, overlays/ec2-kubeadm/ }   # ec2-kubeadm: HTTPRoute
│   ├── pacman/       { base/, overlays/eks/, overlays/ec2-kubeadm/ }   # + MongoDB, PVC, ExternalSecret
│   └── guestbook/    { base/, overlays/eks/, overlays/ec2-kubeadm/ }   # + Redis leader/followers
├── 🔐 infra/iam/                          # IAM policy documents (LB controller, External Secrets)
└── 🛠️ scripts/
    ├── configure-eks.sh                   # replace EKS placeholders (account, region, cert, domain…)
    └── validate.sh                        # local kustomize / kubectl dry-run / helm validation
```

### 🧩 Demo applications

| App | Components | Image(s) | Arch | Notes |
|---|---|---|---|---|
| `httpd-demo` | web server ×2 | `nginxinc/nginx-unprivileged:1.29-alpine` | amd64 / arm64 | PSA `restricted` |
| `pacman` | game ×2 + MongoDB | `quay.io/jpacker/nodejs-pacman-app@sha256:b9df…`, `mongo:5.0` | amd64 (pacman) | EBS gp3 PVC, ExternalSecret |
| `guestbook` | frontend ×2 + Redis leader + 2 followers | `nginx-unprivileged`, `redis:7.2-alpine`, `gb-redis-follower:v2` | amd64 (follower) | – |

---

## 🩺 Troubleshooting

| Symptom | Cause / check |
|---|---|
| `kubectl logs` → `dial tcp <node>:10250: i/o timeout` | Node SG blocks node-to-node traffic. `installation.sh` adds a self-referencing all-traffic rule |
| App stuck `Unknown`, repo-server can't reach GitHub | Pod DNS. Cilium's pod pool `10.0.0.0/8` overlaps the VPC resolver `10.0.0.2`, so CoreDNS must forward to `169.254.169.253` |
| LB controller / EBS CSI: `failed to introspect region from EC2Metadata` | IMDSv2 token replies are dropped. Set the instance metadata hop limit to `3` |
| `traefik/traefik` Service has no hostname | `kubectl -n kube-system logs deploy/aws-load-balancer-controller`, the node `providerID`, and the instance profile |
| `404` on `/<app>/` | `kubectl get httproute -A` (`Accepted`/`ResolvedRefs`), the namespace label `gateway-access=public`, and `kubectl -n traefik logs deploy/traefik` |
| `pacman-mongodb` Secret missing | `kubectl -n pacman describe externalsecret pacman-mongodb`, the Secrets Manager secret, and IAM |
| PVC `Pending` | `kubectl -n kube-system get pods -l app.kubernetes.io/name=aws-ebs-csi-driver`, and `AmazonEBSCSIDriverPolicy` |
| Mongo app user missing | The init script only runs on an empty volume. Delete the PVC to re-initialise |

> ⚠️ **Warning:** Cilium's default pod pool (`10.0.0.0/8`, a `/24` per node) overlaps the VPC CIDR `10.0.0.0/16`. Pods can't reach VPC addresses that fall inside any node's pod CIDR. For a long-lived cluster, re-install Cilium with a non-overlapping `clusterPoolIPv4PodCIDRList` (e.g. `100.64.0.0/16`).

---

## 🧹 Uninstall

```bash
./installation.sh uninstall
```

This removes the Argo CD apps (and with them the gateway NLB, EBS volumes and Secrets), Argo CD itself,
the IAM role, instance profile and policies, and the node-to-node SG rule. It schedules the
Secrets Manager secret for deletion after a 7-day recovery window.

> ⚠️ **Warning:** Node `spec.providerID` values are immutable once set, so they stay on the nodes. The CoreDNS upstream change also stays, because it's harmless and needed for DNS to work.

---

## 🔒 Security Notes

> 🔐 **Credentials:** Never commit tokens or passwords. MongoDB passwords are generated into AWS Secrets Manager, and Git pushes in this setup use one-off auth headers instead of stored credentials. **Rotate any personal access token that has been shared in chat or logs.**

> ⚠️ **Instance-profile scope (kubeadm):** Without IRSA, every pod on the nodes can use the `ec2-kubeadm-node-role` permissions (LB controller, EBS CSI, read-only `eks-gitops-app/*` secrets). Use EKS + IRSA or Pod Identity for per-workload least privilege.

> 🤖 **Self-hosted runner:** It runs with the bastion's kubeconfig and AWS credentials. Keep `deploy` limited to the protected `eks-gitops-app` branch and keep approval required for outside contributors.

---

## 🤝 Contributing

1. 🍴 Fork the repo and create a feature branch from `eks-gitops-app`.
2. ✍️ Change the manifests. Keep platform-neutral changes in `base/` and target-specific ones in `overlays/<target>`.
3. 🧪 Run `./scripts/validate.sh` locally.
4. 📬 Open a pull request against `eks-gitops-app`. The `validate` job must pass, and merging deploys automatically.

**Adding a new app:** create `apps/<name>/base` and `apps/<name>/overlays/{eks,ec2-kubeadm}`, then add
the namespace to `argocd/projects/demo-apps.yaml` (and to the `ClusterSecretStore` conditions if it
needs secrets). The `ApplicationSet` picks the app up automatically.

---

## 📜 License

Released under the **Apache License 2.0**.

<div align="center">
<sub>Built with ☸️ Kubernetes · 🐙 Argo CD · ☁️ AWS</sub>
</div>
