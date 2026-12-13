#!/usr/bin/env bash
# Local validation of every kustomization and Helm values file in this repo.
#  - kustomize build (kubectl kustomize) for every kustomization
#  - kubectl apply --dry-run=client (or =server with DRY_RUN=server) for built-in kinds
#  - helm template for the platform charts (if helm is installed)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DRY_RUN="${DRY_RUN:-client}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
fail=0

echo "== kustomize build"
while IFS= read -r k; do
  dir="$(dirname "$k")"; name="${dir#"$ROOT"/}"; file="$OUT/$(echo "$name" | tr / _).yaml"
  if kubectl kustomize "$dir" > "$file"; then echo "  OK   $name"; else echo "  FAIL $name"; fail=1; fi
done < <(find "$ROOT/apps" "$ROOT/argocd" "$ROOT/clusters" "$ROOT/platform" -name kustomization.yaml | sort)

echo "== kubectl apply --dry-run=$DRY_RUN (built-in kinds only)"
for target in httpd-demo:eks guestbook:eks pacman:eks httpd-demo:ec2-kubeadm guestbook:ec2-kubeadm pacman:ec2-kubeadm whoami:eks whoami:ec2-kubeadm; do
  app="${target%%:*}"; ov="${target##*:}"
  f="$OUT/apps_${app}_overlays_${ov}.yaml"
  python3 -I - "$f" "$DRY_RUN" > "$OUT/$app-$ov-builtin.yaml" <<'PY'
import sys, yaml
server = sys.argv[2] == "server"
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
builtin = [d for d in docs if "." not in d["apiVersion"].split("/")[0] or d["apiVersion"].startswith(("apps/","policy/","networking.k8s.io/","storage.k8s.io/"))]
out = []
for d in builtin:
    if server:
        # Server-side dry-run cannot create the Namespace and use it in the same call:
        # validate Namespaces as-is (cluster-scoped) and namespaced objects in "default".
        if d["kind"] != "Namespace":
            d["metadata"]["namespace"] = "default"
    out.append(d)
print(yaml.safe_dump_all(out))
PY
  if kubectl apply --dry-run="$DRY_RUN" --validate=strict -f "$OUT/$app-$ov-builtin.yaml" >/dev/null; then echo "  OK   $app ($ov)"; else echo "  FAIL $app ($ov)"; fail=1; fi
done
if kubectl apply --dry-run="$DRY_RUN" --validate=strict -f "$ROOT/platform/cluster-config/storageclass-gp3.yaml" >/dev/null; then echo "  OK   storageclass-gp3"; else echo "  FAIL storageclass-gp3"; fail=1; fi

if command -v helm >/dev/null; then
  echo "== helm template"
  helm repo add eks https://aws.github.io/eks-charts >/dev/null 2>&1 || true
  helm repo add external-secrets https://charts.external-secrets.io >/dev/null 2>&1 || true
  helm repo update >/dev/null
  helm template aws-load-balancer-controller eks/aws-load-balancer-controller --version 3.7.1 -n kube-system \
    -f "$ROOT/platform/helm-values/aws-load-balancer-controller.yaml" >/dev/null && echo "  OK   aws-load-balancer-controller" || fail=1
  helm template external-secrets external-secrets/external-secrets --version 2.15.0 -n external-secrets \
    -f "$ROOT/platform/helm-values/external-secrets.yaml" >/dev/null && echo "  OK   external-secrets" || fail=1
  helm repo add aws-ebs-csi-driver https://kubernetes-sigs.github.io/aws-ebs-csi-driver >/dev/null 2>&1 || true
  helm repo update >/dev/null
  helm template aws-ebs-csi-driver aws-ebs-csi-driver/aws-ebs-csi-driver --version 2.70.0 -n kube-system \
    -f "$ROOT/platform/helm-values/ec2-kubeadm/aws-ebs-csi-driver.yaml" >/dev/null && echo "  OK   aws-ebs-csi-driver" || fail=1
else
  echo "== helm not installed: skipping helm template"
fi

exit $fail
