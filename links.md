# 🔗 Links

> All applications sit behind **one load balancer** (NLB → Traefik Gateway API → `HTTPRoute` per app).
> Gateway hostname: `k8s-traefik-traefik-1fa30eb72b-1371d21b6cfe83e2.elb.eu-west-1.amazonaws.com`

## 🚀 Applications

| App | URL | Notes |
|---|---|---|
| 🌐 httpd-demo | http://k8s-traefik-traefik-1fa30eb72b-1371d21b6cfe83e2.elb.eu-west-1.amazonaws.com/httpd-demo/ | nginx web server |
| 👾 pacman | http://k8s-traefik-traefik-1fa30eb72b-1371d21b6cfe83e2.elb.eu-west-1.amazonaws.com/pacman/ | Game; scores stored in MongoDB |
| 📒 guestbook | http://k8s-traefik-traefik-1fa30eb72b-1371d21b6cfe83e2.elb.eu-west-1.amazonaws.com/guestbook/ | Frontend + Redis |
| 🪪 whoami | http://k8s-traefik-traefik-1fa30eb72b-1371d21b6cfe83e2.elb.eu-west-1.amazonaws.com/whoami/ | Echoes the request (headers, client IP) |

### API endpoints

| Endpoint | URL |
|---|---|
| Pacman high scores (JSON) | http://k8s-traefik-traefik-1fa30eb72b-1371d21b6cfe83e2.elb.eu-west-1.amazonaws.com/pacman/highscores/list |

> 💡 Keep the trailing `/`. Without it (`/pacman`), the gateway answers `301` and redirects to `/pacman/`.
> Any other path (`/`, `/foo`) returns `404`.

## 🐙 Argo CD

Argo CD isn't exposed publicly. Open it from the bastion with a port-forward:

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:443
```

| Item | Value |
|---|---|
| URL (while port-forward runs) | https://localhost:8080 |
| User | `admin` |
| Password | `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' \| base64 -d` |

## 📦 GitHub

| Item | Link |
|---|---|
| Repository | https://github.com/andrs/eks-gitops-platform |
| Deploy branch `eks-gitops-app` | https://github.com/andrs/eks-gitops-platform/tree/eks-gitops-app |
| GitHub Actions workflow | https://github.com/andrs/eks-gitops-platform/actions/workflows/deploy.yaml |
| Self-hosted runners (setup) | https://github.com/andrs/eks-gitops-platform/settings/actions/runners |

## 📚 Documentation

| Document | Link |
|---|---|
| README | [README.md](README.md) |
| Arquitectura | [strategy/arquitectura.md](strategy/arquitectura.md) |
| Gateway API, Traefik y NLB | [strategy/gateway-api-traefik-nlb.md](strategy/gateway-api-traefik-nlb.md) |
| Componentes AWS | [strategy/componentes-aws.md](strategy/componentes-aws.md) |
| Kustomize | [strategy/kustomize.md](strategy/kustomize.md) |
| Flujo de Argo CD | [strategy/flujo-argocd.md](strategy/flujo-argocd.md) |
| Runner self-hosted | [strategy/runner-github-actions.md](strategy/runner-github-actions.md) |
| Despliegue | [strategy/despliegue.md](strategy/despliegue.md) |
| GitHub Actions | [github-actions.md](github-actions.md) |

## ☁️ AWS Console (eu-west-1)

| Resource | Link |
|---|---|
| Load balancer (gateway NLB) | https://eu-west-1.console.aws.amazon.com/ec2/home?region=eu-west-1#LoadBalancers:search=k8s-traefik-traefik |
| Secret `eks-gitops-app/pacman/mongodb` | https://eu-west-1.console.aws.amazon.com/secretsmanager/secret?name=eks-gitops-app%2Fpacman%2Fmongodb&region=eu-west-1 |
| IAM role `ec2-kubeadm-node-role` | https://console.aws.amazon.com/iam/home#/roles/details/ec2-kubeadm-node-role |
| VPC `vpc-0b3ae8c11f347fef6` | https://eu-west-1.console.aws.amazon.com/vpcconsole/home?region=eu-west-1#VpcDetails:VpcId=vpc-0b3ae8c11f347fef6 |
| EBS volumes (project tag) | https://eu-west-1.console.aws.amazon.com/ec2/home?region=eu-west-1#Volumes:tag:project=eks-gitops-app |

## 🧪 Quick check

```bash
GW=k8s-traefik-traefik-1fa30eb72b-1371d21b6cfe83e2.elb.eu-west-1.amazonaws.com
for app in httpd-demo pacman guestbook whoami; do
  echo "$app: $(curl -s -o /dev/null -w '%{http_code}' http://$GW/$app/)"
done
```

> ⚠️ The gateway hostname is tied to the current NLB. If the `traefik` Service is recreated, get the new one with
> `kubectl -n traefik get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'` or `./installation.sh status`.
