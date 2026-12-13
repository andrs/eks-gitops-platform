# CLAUDE.md

GitOps demo (Argo CD App-of-Apps) running on a **self-managed kubeadm cluster on EC2** (not EKS)
in `eu-west-1`, VPC `vpc-0b3ae8c11f347fef6`. Three demo apps (`httpd-demo`, `pacman`, `guestbook`) are
exposed through **one NLB** → Traefik (Gateway API) → `HTTPRoute` per app (`http://<nlb>/<app>/`).

## Install

Run from the bastion (`kubectl` pointing at the cluster, AWS credentials with IAM/EC2/ELB/Secrets Manager rights):

```bash
./installation.sh install     # idempotent: IAM, SG rule, CoreDNS fix, secret, Argo CD, root app, wait, print URLs
./installation.sh status      # Argo CD apps + application URLs
```

- Argo CD syncs from **GitHub**, `https://github.com/andrs/eks-gitops-platform.git`, branch
  `eks-gitops-app`. Push changes there before installing, because local edits are not deployed.
- Useful overrides (env vars): `AWS_REGION`, `VPC_ID`, `PUBLIC_SUBNET_ID`, `GIT_REPO_URL`,
  `GIT_REVISION`, `EXPECTED_REVISION` (wait until Argo CD runs this commit), `WAIT_TIMEOUT`.
- Reinstalling after `cleanup.sh` is handled by `installation.sh`: it restores the Secrets Manager
  secret if it is pending deletion, realigns the AWS LB Controller webhook `caBundle` with
  `Secret kube-system/aws-load-balancer-tls` (the chart makes a new CA per render, and a mismatch
  blocks every Service with `x509: certificate signed by unknown authority`), and terminates and
  restarts stuck Argo CD syncs. Details: `strategy/flujo-argocd.md` §5.
- CI: `.github/workflows/deploy.yaml` validates on `ubuntu-latest`, then runs `installation.sh` on a
  self-hosted runner labelled `ec2-kubeadm-deployer` (see `github-actions.md`).

## Destroy

```bash
./cleanup.sh --dry-run        # ALWAYS run first: lists everything that will be deleted
./cleanup.sh                  # asks to type "delete"; --yes skips the prompt
```

`cleanup.sh` deletes, in order: Argo CD root/ApplicationSet → demo apps (EBS CSI removes the MongoDB
volume) → Traefik (LB controller removes the NLB) → platform apps, Argo CD, namespaces, CRDs, webhooks
→ AWS leftovers tagged `elbv2.k8s.aws/cluster=ec2-kubeadm` / `kubernetes.io/cluster/ec2-kubeadm`,
IAM role/profile/policies, node SG self-rule, secret, IMDS hop limit (3 → 2). It finishes with a
verification and exits non-zero if anything remains. Re-running it is safe.

Flags: `--force-delete-secret` (no 7-day recovery), `--restore-coredns` (breaks external DNS in
this cluster, avoid), `--keep-imds`.

It does **not** touch pre-existing infra: EC2 instances, VPC, subnets, IGW, NAT, route tables, node
SG, root volumes, Cilium. `./installation.sh uninstall` is an older, lighter variant. Prefer `cleanup.sh`.

> Destructive commands (`cleanup.sh` without `--dry-run`, `installation.sh uninstall`) need explicit
> user confirmation each time.

## Validate before committing

```bash
./scripts/validate.sh                       # kustomize build + client dry-run (DRY_RUN=server for server-side)
bash -n installation.sh cleanup.sh
kubectl kustomize clusters/ec2-kubeadm      # what the root app deploys
```

## Layout

- `bootstrap/root-application-ec2-kubeadm.yaml`: root app → `clusters/ec2-kubeadm` (EC2 entry point)
- `clusters/ec2-kubeadm/`: patches `argocd/` for EC2 and adds EBS CSI, Gateway API CRDs and Traefik
- `argocd/`: projects, platform apps, ApplicationSet (`apps/*/overlays/<cluster>`)
- `platform/helm-values/ec2-kubeadm/`: chart values. `platform/gateway-api/` holds vendored CRDs v1.7.0
- `apps/<app>/{base,overlays/eks,overlays/ec2-kubeadm}`: the EC2 overlay replaces Ingress with `httproute.yaml`
- `infra/iam/`: IAM policy documents used by `installation.sh`
- Docs: `README.md` (EN), `strategy/*.md` and `github-actions.md` (Spanish, describe EC2, not EKS), `links.md`

## Rules

- The repository is **public**. Never commit tokens, keys, passwords or the AWS account ID (use `<account>`).
  The MongoDB passwords live only in Secrets Manager (`eks-gitops-app/pacman/mongodb`).
- Pin versions (charts, CRDs, Argo CD). Keep `repoURL`/`targetRevision` consistent across Applications.
- Push to remote `origin1`, both branches: `git push origin1 main:main main:eks-gitops-app`.
  `origin` (rich-p-ai) is the upstream source and must not be pushed to.
