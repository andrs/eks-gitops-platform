# Estrategia de despliegue (GitOps): Kubernetes en instancias EC2

> **Ámbito:** rama `eks-gitops-app` de `https://github.com/andrs/eks-gitops-platform.git`.
> Destino: clúster kubeadm sobre instancias EC2 (`vpc-0b3ae8c11f347fef6`, `eu-west-1`).
> Arquitectura: [`arquitectura.md`](arquitectura.md). CI/CD: [`../github-actions.md`](../github-actions.md).

---

## 1. Flujo GitOps con Argo CD

### 1.1 Patrón: App of Apps + ApplicationSet

```mermaid
flowchart TD
    B["installation.sh<br/>kubectl apply -n argocd -f bootstrap/root-application-ec2-kubeadm.yaml"] --> ROOT
    ROOT["Application demo-apps-root<br/>path: clusters/ec2-kubeadm"]
    ROOT -->|wave -20| P1[AppProject platform]
    ROOT -->|wave -20| P2[AppProject demo-apps]
    ROOT -->|wave -15| A0[gateway-api-crds<br/>Gateway API v1.7.0]
    ROOT -->|wave -10| A1[aws-load-balancer-controller 3.7.1]
    ROOT -->|wave -10| A2[external-secrets 2.15.0]
    ROOT -->|wave -10| A3[aws-ebs-csi-driver 2.70.0]
    ROOT -->|wave -8| A5[traefik 43.2.0<br/>Gateway public-gateway + NLB]
    ROOT -->|wave -5| A4[eks-cluster-config<br/>platform/cluster-config-ec2-kubeadm]
    ROOT -->|wave 10| AS[ApplicationSet demo-apps<br/>apps/*/overlays/ec2-kubeadm]
    AS --> W1[httpd-demo]
    AS --> W2[pacman]
    AS --> W3[guestbook]
```

- **Raíz:** `demo-apps-root` renderiza `clusters/ec2-kubeadm/kustomization.yaml`. Ese archivo incluye
  `../../argocd`, añade `aws-ebs-csi-driver.yaml` y aplica parches JSON6902:
  - fuente Helm del EBS CSI en el `AppProject platform`;
  - values `ec2-kubeadm` del LB Controller y de ESO;
  - `path` de `eks-cluster-config`;
  - generador del `ApplicationSet`.
- **ApplicationSet:** `demo-apps` (generador `git.directories`, `goTemplate: true`) crea una
  `Application` por cada `apps/<app>/overlays/ec2-kubeadm`. El nombre y el namespace coinciden con
  `<app>`.
- **Helm multi-source:** cada add-on combina su chart con `ref: values` de este repositorio
  (`$values/platform/helm-values/ec2-kubeadm/<chart>.yaml`).

### 1.2 Sincronización desde `eks-gitops-app`

Todas las fuentes Git usan `repoURL: https://github.com/andrs/eks-gitops-platform.git` y
`targetRevision: eks-gitops-app`. Argo CD consulta Git cada 3 minutos (valor por defecto).
`installation.sh` fuerza la detección inmediata con la anotación
`argocd.argoproj.io/refresh=normal`.

### 1.3 Políticas de sincronización

| Application | `automated` | `syncOptions` | `retry` |
|---|---|---|---|
| `demo-apps-root` | `prune`, `selfHeal` | `CreateNamespace=true` | 5 (`5s ×2`, máx. `3m`) |
| `aws-load-balancer-controller` | `prune`, `selfHeal` | `ServerSideApply`, `RespectIgnoreDifferences` | 5 (`10s ×2`, máx. `5m`) |
| `external-secrets` | `prune`, `selfHeal` | `CreateNamespace`, `ServerSideApply` | 5 (`10s ×2`, máx. `5m`) |
| `aws-ebs-csi-driver` | `prune`, `selfHeal` | `ServerSideApply` | 5 (`10s ×2`, máx. `5m`) |
| `gateway-api-crds` | **`prune: false`**, `selfHeal` | `ServerSideApply` | 5 (`10s ×2`, máx. `5m`) |
| `traefik` | `prune`, `selfHeal` | `CreateNamespace` (etiqueta `gateway-access: public` vía `managedNamespaceMetadata`), `ServerSideApply`, `SkipDryRunOnMissingResource` | 10 (`10s ×2`, máx. `5m`) |
| `eks-cluster-config` | `prune`, `selfHeal` | `SkipDryRunOnMissingResource` | 10 (`15s ×2`, máx. `5m`) |
| `httpd-demo`, `pacman`, `guestbook` | `prune`, `selfHeal`, `allowEmpty: false` | `Validate`, `CreateNamespace`, `PrunePropagationPolicy=foreground`, `PruneLast`, `RespectIgnoreDifferences`, `ApplyOutOfSyncOnly`, `SkipDryRunOnMissingResource` | 10 (`10s ×2`, máx. `5m`) |

- **auto-sync:** cada commit en la rama se aplica sin intervención.
- **selfHeal:** se revierte cualquier cambio manual en el clúster.
- **prune:** lo eliminado de Git se elimina del clúster.
- **ignoreDifferences** (LB Controller): `caBundle` de los webhooks y `Secret aws-load-balancer-tls`,
  que el chart regenera en cada renderizado.
- **Finalizers** `resources-finalizer.argocd.argoproj.io`: al borrar una `Application` se borran sus
  recursos, incluidos el NLB del Gateway y los volúmenes EBS.

### 1.4 Orden (sync waves)

| Wave | Objetos | Motivo |
|---|---|---|
| `-20` | `AppProject` `platform`, `demo-apps` | Prerrequisito de las `Application` |
| `-15` | `gateway-api-crds` | CRDs de Gateway API, antes de Traefik y de los `HTTPRoute` |
| `-10` | LB Controller, ESO, EBS CSI | CRDs, webhooks, `IngressClass`, driver CSI |
| `-8` | `traefik` | `GatewayClass`, `Gateway public-gateway` y el NLB único |
| `-5` | `eks-cluster-config` | Necesita la CRD `ClusterSecretStore` |
| `10` | `ApplicationSet demo-apps` | Workloads |
| `-1` (en `pacman`) | `ExternalSecret pacman-mongodb` | El `Secret` debe existir antes que los pods |

> ⚠️ Argo CD no espera a que las `Application` hijas estén `Healthy`. Durante el primer despliegue
> hay errores transitorios (por ejemplo, el webhook `mservice.elbv2.k8s.aws` o el de ESO aún no
> responden) y los `retry` los resuelven.

---

## 2. Estructura de directorios

```text
.
├── installation.sh                        # install | status | uninstall
├── bootstrap/root-application-ec2-kubeadm.yaml
├── clusters/ec2-kubeadm/
│   ├── kustomization.yaml                 # ../../argocd + parches para EC2
│   ├── aws-ebs-csi-driver.yaml            # Application del driver EBS CSI
│   ├── gateway-api-crds.yaml              # Application: CRDs Gateway API (platform/gateway-api)
│   └── traefik.yaml                       # Application: Traefik (Gateway API) + NLB único
├── argocd/                                # App of Apps común
│   ├── kustomization.yaml
│   ├── projects/{platform,demo-apps}.yaml
│   ├── platform/                          # LB Controller, ESO, eks-cluster-config
│   └── workloads/demo-apps-applicationset.yaml
├── platform/
│   ├── cluster-config/                    # StorageClass gp3 + ClusterSecretStore
│   ├── cluster-config-ec2-kubeadm/        # Parche: region eu-west-1
│   ├── gateway-api/                       # CRDs Gateway API v1.7.0 (standard-install, vendorizado)
│   └── helm-values/ec2-kubeadm/           # values de LB Controller, ESO, EBS CSI y Traefik (sin IRSA)
├── apps/<app>/
│   ├── base/                              # Namespace, ServiceAccount, Deployment, Service (+PVC/ConfigMap)
│   └── overlays/
│       ├── eks/                           # Capa AWS común: gp3, ExternalSecret, scheduling, PDB
│       └── ec2-kubeadm/                   # resources ../eks + httproute.yaml, elimina el Ingress, etiqueta el ns
├── infra/iam/                             # Políticas IAM usadas por installation.sh
├── scripts/validate.sh                    # Validación local
└── .github/workflows/deploy.yaml          # CI/CD
```

**Convenciones:**
- `base/` no depende del proveedor. Lo específico de AWS va en los overlays.
- `overlays/ec2-kubeadm` hereda de `overlays/eks` y solo cambia la exposición: borra el `Ingress` con
  `$patch: delete`, añade un `HTTPRoute` hacia `traefik/public-gateway` y etiqueta el namespace con
  `gateway-access: public`.
- Las etiquetas comunes se aplican con `labels` + `includeSelectors: false`, sin alterar los
  selectores inmutables.

---

## 3. Prerrequisitos

### 3.1 Infraestructura existente

| # | Prerrequisito | Comprobación |
|---|---|---|
| 1 | Clúster kubeadm operativo, nodos `Ready`, `kubectl` con permisos de administrador desde el bastion | `kubectl get nodes` |
| 2 | Nodos EC2 en `vpc-0b3ae8c11f347fef6`, `running`, con salida a Internet | `installation.sh` los localiza por `InternalIP` |
| 3 | Subred pública `subnet-02317cc49500f6b41` con ruta `0.0.0.0/0` → IGW | Validada por `installation.sh` |
| 4 | Nodos **sin** *instance profile* previo (o con uno al que se le añadan las políticas) | `installation.sh` aborta si encuentra otro perfil |
| 5 | Al menos un nodo **linux/amd64** | `pacman` y `redis-follower` solo publican amd64 |
| 6 | Rama `eks-gitops-app` publicada en GitHub | `git ls-remote --heads <repo> eks-gitops-app` |

### 3.2 Herramientas y permisos en el bastion

- Binarios: `aws`, `kubectl`, `git`, `curl`, `openssl`, `python3`, `envsubst` (comprobados en
  `preflight`).
- Credenciales AWS con permisos para:
  - IAM: `CreatePolicy`, `CreateRole`, `AttachRolePolicy`, `CreateInstanceProfile`,
    `AddRoleToInstanceProfile`, `PassRole`;
  - EC2: `Describe*`, `AssociateIamInstanceProfile`, `ModifyInstanceMetadataOptions`,
    `AuthorizeSecurityGroupIngress`;
  - Secrets Manager: `CreateSecret`, `DescribeSecret`.

### 3.3 Recursos AWS que crea `installation.sh`

| Recurso | Nombre |
|---|---|
| Políticas IAM | `ec2-kubeadm-AWSLoadBalancerControllerIAMPolicy`, `ec2-kubeadm-ExternalSecretsIAMPolicy` |
| Rol + instance profile | `ec2-kubeadm-node-role` (+ `AmazonEBSCSIDriverPolicy`), asociado a cada nodo |
| Ajuste de instancias | `HttpPutResponseHopLimit = 3` |
| Regla de security group | Autorreferenciada en el SG de los nodos (descripción `... eks-gitops-app installation`) |
| Secreto | `eks-gitops-app/pacman/mongodb` (contraseñas aleatorias) |
| Ajustes en Kubernetes | `spec.providerID` y etiquetas `topology.kubernetes.io/{region,zone}` en los nodos; CoreDNS → `169.254.169.253` |

---

## 4. Guía de despliegue (bootstrap)

### 4.1 Automática (recomendada)

```bash
git clone -b eks-gitops-app https://github.com/andrs/eks-gitops-platform.git
cd eks-gitops-platform
./scripts/validate.sh                  # validación local opcional

export VPC_ID=vpc-0b3ae8c11f347fef6
export PUBLIC_SUBNET_ID=subnet-02317cc49500f6b41
export AWS_REGION=eu-west-1
./installation.sh install
```

Fases de `installation.sh install`:

| # | Función | Acción |
|---|---|---|
| 1 | `preflight` | Herramientas, acceso al clúster, identidad AWS |
| 2 | `discover_nodes` | Nodo → instancia EC2 (por `InternalIP`), comprueba la VPC |
| 3 | `set_provider_ids` | `spec.providerID` + etiquetas de topología |
| 4 | `setup_iam` | Políticas, rol, instance profile, asociación, hop limit IMDS = 3 |
| 5 | `setup_network` | Valida la subred pública y añade la regla SG nodo-a-nodo |
| 6 | `fix_coredns` | Upstream de CoreDNS → `169.254.169.253` |
| 7 | `setup_secret` | Secreto de MongoDB en Secrets Manager |
| 8 | `install_argocd` | Argo CD `v3.6.6` (*server-side apply*) y espera a los rollouts |
| 9 | `check_git` | Verifica que la rama existe en el remoto |
| 10 | `bootstrap` | Aplica la raíz y fuerza un `refresh` |
| 11 | `wait_for_apps` | Espera `Synced/Healthy` (y `EXPECTED_REVISION` si se indica) |
| 12 | `print_urls` | Muestra `http://<nlb-gateway>/<app>/` de cada app y comprueba que responde HTTP |

Variables: `CLUSTER_NAME` (`ec2-kubeadm`), `AWS_REGION`, `VPC_ID`, `PUBLIC_SUBNET_ID`,
`ARGOCD_VERSION` (`v3.6.6`), `GIT_REPO_URL`, `GIT_REVISION` (`eks-gitops-app`),
`EXPECTED_REVISION`, `WAIT_TIMEOUT` (`1800`).

### 4.2 Bootstrap manual de Argo CD (con los prerrequisitos AWS ya creados)

```bash
kubectl create namespace argocd
kubectl apply -n argocd --server-side --force-conflicts \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.6/manifests/install.yaml
kubectl -n argocd rollout status deploy/argocd-server --timeout=600s
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=600s

kubectl apply -n argocd -f bootstrap/root-application-ec2-kubeadm.yaml
kubectl -n argocd get applications -w
```

### 4.3 Verificación

```bash
./installation.sh status
kubectl -n argocd get applications
kubectl -n pacman get externalsecret,secret,pvc        # SecretSynced=True · PVC Bound (gp3)
kubectl get gatewayclass,gateway -A                     # Gateway public-gateway: PROGRAMMED=True
kubectl get httproute -A                                 # un HTTPRoute por app
h=$(kubectl -n traefik get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
for app in httpd-demo pacman guestbook; do
  echo "$app → http://$h/$app/"; curl -s -o /dev/null -w '%{http_code}\n' "http://$h/$app/"
done
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
kubectl -n argocd port-forward svc/argocd-server 8080:443     # UI https://localhost:8080 (admin)
```

> 💡 El NLB del Gateway tarda unos **3–5 minutos**, tras crearse, en resolver por DNS y en pasar los
> health checks.

---

## 5. Actualizaciones y rollback

### 5.1 Promoción de cambios

```mermaid
flowchart LR
    F[rama feature] -->|Pull Request| V{{validate<br/>kustomize · kubeconform · helm template}}
    V -->|merge| B[eks-gitops-app]
    B --> ARGO[Argo CD auto-sync]
    B --> D[deploy job · runner en bastion<br/>installation.sh + EXPECTED_REVISION]
    ARGO --> H{Synced + Healthy<br/>en el commit?}
    D --> H
    H -- sí --> OK([Promocionado])
    H -- no --> RB[git revert]
```

1. Rama de trabajo → PR contra `eks-gitops-app`. El job `validate` debe pasar.
2. Validar en local con `./scripts/validate.sh` o, contra el clúster, con
   `DRY_RUN=server ./scripts/validate.sh`.
3. Previsualizar el cambio: `kubectl kustomize apps/<app>/overlays/ec2-kubeadm`, o
   `argocd app diff <app> --local apps/<app>/overlays/ec2-kubeadm` con el CLI de Argo CD.
4. Hacer merge. Argo CD sincroniza y el job `deploy` espera a que `demo-apps-root`,
   `eks-cluster-config` y las tres aplicaciones estén en el commit (`EXPECTED_REVISION`) y `Healthy`.
5. **Charts:** subir `targetRevision` en `argocd/platform/*.yaml` y
   `clusters/ec2-kubeadm/aws-ebs-csi-driver.yaml`, revisando las notas de versión.
6. **Imágenes:** tags inmutables o digest (`imagePullPolicy: IfNotPresent`).

### 5.2 Verificación de salud

```bash
kubectl -n argocd get applications
kubectl -n argocd get application pacman \
  -o jsonpath='{.status.sync.revision} {.status.sync.status} {.status.health.status}{"\n"}'
kubectl -n argocd get application pacman -o jsonpath='{.status.operationState.message}{"\n"}'
```

| Estado | Significado | Acción |
|---|---|---|
| `Synced` / `Healthy` | Clúster igual a Git, recursos sanos | — |
| `OutOfSync` | Sincronización pendiente o fallida | Revisar `operationState.message` |
| `Progressing` | Rollout en curso (NLB del Gateway sin hostname, PVC sin `Bound`) | Esperar o revisar eventos |
| `Degraded` | CrashLoop, probes fallidas | Rollback |
| `Unknown` | Argo CD no puede leer Git | DNS y red de `argocd-repo-server` (§5.4) |

### 5.3 Rollback

**Recomendado: revertir en Git**, porque queda trazado y no entra en conflicto con `selfHeal`.

```bash
git revert <sha>
git push origin eks-gitops-app      # dispara validate + deploy
kubectl -n argocd annotate application <app> argocd.argoproj.io/refresh=hard --overwrite
```

**Emergencia (CLI `argocd`):** hay que pausar el auto-sync, porque si no Argo CD vuelve a aplicar la
rama.

```bash
argocd app history pacman
argocd app set pacman --sync-policy none
argocd app rollback pacman <history-id>
# corregir en Git y reactivar:
argocd app set pacman --sync-policy automated --self-heal --auto-prune
```

> ⚠️ Las `Application` hijas las gestiona `demo-apps-root` / `ApplicationSet` con `selfHeal`, que
> puede revertir un cambio manual de `syncPolicy`. En incidentes largos, corrige en Git.

**Datos:**
- `ExternalSecret` con `deletionPolicy: Retain` conserva el `Secret`.
- El PVC `mongo-storage` (`reclaimPolicy: Delete`) se pierde si se borra la `Application pacman`.
- El script de inicialización de MongoDB solo actúa con el volumen vacío.

### 5.4 Incidencias propias del entorno EC2

| Síntoma | Causa | Corrección (incluida en `installation.sh`) |
|---|---|---|
| `dial tcp <nodo>:10250: i/o timeout` | El SG bloquea el tráfico nodo a nodo | Regla SG autorreferenciada |
| `Application` en `Unknown`, sin resolver `github.com` | El resolver `10.0.0.2` cae en el CIDR de pods | CoreDNS → `169.254.169.253` |
| `failed to introspect region from EC2Metadata` (LB Controller / EBS CSI) | Hop limit IMDS = 2 | Hop limit = 3 |
| `failed calling webhook mservice.elbv2.k8s.aws` / ESO durante el bootstrap | Los webhooks aún no están listos | Transitorio; lo resuelven los `retry` |

### 5.5 Desinstalación

```bash
./installation.sh uninstall
```

Elimina las aplicaciones (y con ellas el NLB del Gateway y los volúmenes EBS), Argo CD, el rol, el instance
profile, las políticas y la regla del SG, y programa el borrado del secreto (recuperable 7 días). Se
conservan `spec.providerID` (inmutable), el *upstream* de CoreDNS y el hop limit de IMDS.
