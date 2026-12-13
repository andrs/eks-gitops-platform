# Arquitectura técnica: GitOps sobre Kubernetes en instancias EC2

> **Ámbito:** rama `eks-gitops-app` de `https://github.com/andrs/eks-gitops-platform.git`.
> Destino: clúster **Kubernetes autogestionado (kubeadm) sobre instancias EC2** en la VPC
> `vpc-0b3ae8c11f347fef6` (región `eu-west-1`). Todo lo descrito está definido en el repositorio; las
> rutas se indican entre `backticks`.

---

## 1. Visión general

### 1.1 Propósito

El repositorio despliega, con Argo CD y el patrón *App of Apps*, una plataforma y tres aplicaciones
de demostración sobre un clúster Kubernetes que corre en instancias EC2. Se usan servicios nativos de
AWS para balanceo, almacenamiento y secretos:

| Capa | Componentes |
|---|---|
| Plataforma | Gateway API (CRDs v1.7.0) + Traefik v3.8.1, AWS Load Balancer Controller, External Secrets Operator (ESO), Amazon EBS CSI Driver, `StorageClass` `gp3`, `ClusterSecretStore` de AWS Secrets Manager |
| Aplicaciones | `httpd-demo`, `pacman` (+ MongoDB), `guestbook` (+ Redis leader/followers) |
| Entrega | Argo CD `v3.6.6`, `installation.sh`, GitHub Actions (`.github/workflows/deploy.yaml`) |

### 1.2 Diseño en EC2

| Decisión | Implementación | Motivo |
|---|---|---|
| Raíz GitOps propia del clúster | `bootstrap/root-application-ec2-kubeadm.yaml` → `clusters/ec2-kubeadm/` | Reutiliza `argocd/` y aplica parches específicos para EC2 |
| Overlay de workloads | `apps/*/overlays/ec2-kubeadm` (incluye `../eks`, la capa común de AWS) | Hereda almacenamiento `gp3`, `ExternalSecret`, *scheduling* y PDB |
| **Gateway API** con un único NLB | `Gateway traefik/public-gateway` (Traefik), Service `traefik/traefik` `type: LoadBalancer` en la subred pública `subnet-02317cc49500f6b41`; un `HTTPRoute` por aplicación | Un solo punto de entrada y enrutado L7 por ruta. NLB porque solo hay una subred pública (una AZ) y un ALB exige dos |
| Destinos `instance` (NodePort) | `nlb-target-type: instance`, `defaultTargetType: instance` | Las IP de pod (Cilium, overlay VXLAN) no son enrutables en la VPC |
| Credenciales AWS por **instance profile** | Rol `ec2-kubeadm-node-role` asociado a los nodos | kubeadm no tiene emisor OIDC de EKS, así que no hay IRSA |
| EBS CSI Driver por Helm | `clusters/ec2-kubeadm/aws-ebs-csi-driver.yaml` (chart `2.70.0`) | No existe el add-on gestionado |

---

## 2. Flujos de la aplicación

### 2.1 Tráfico de usuario (Gateway API, un único NLB)

```mermaid
flowchart LR
    U([Usuario / navegador]) -->|HTTP :80| NLB
    subgraph PUB["Subred pública subnet-02317cc49500f6b41 (eu-west-1a)"]
        NLB{{NLB único<br/>Service traefik/traefik}}
    end
    subgraph NODES["Nodos EC2 (subred privada)"]
        NLB -->|NodePort| TR[Traefik ×2<br/>entrypoint web :8000]
        TR --> GW[Gateway public-gateway<br/>listener web · HTTP]
        GW -->|/httpd-demo/*| R1[HTTPRoute httpd-demo] --> H[Service httpd-demo :8080]
        GW -->|/pacman/*| R2[HTTPRoute pacman] --> P[Service pacman :8080] -->|27017| M[(mongo)]
        GW -->|/guestbook/*| R3[HTTPRoute guestbook] --> G[Service guestbook :8080]
        RF[redis-follower ×2] -->|6379| RL[(redis-leader)]
    end
```

1. **Un único NLB** *internet-facing* (puerto 80), creado por el AWS Load Balancer Controller para el
   `Service traefik/traefik` (`platform/helm-values/ec2-kubeadm/traefik.yaml`). Destinos `instance`:
   el NLB entrega en el NodePort de los nodos y `kube-proxy` lo reenvía a Traefik (`:8000`).
2. Traefik implementa Gateway API (`GatewayClass traefik`). El `Gateway public-gateway`
   (namespace `traefik`) tiene un listener `web` (HTTP) que solo admite rutas de namespaces con la
   etiqueta `gateway-access: public`.
3. Cada aplicación publica un `HTTPRoute`
   (`apps/<app>/overlays/ec2-kubeadm/httproute.yaml`) que enruta las peticiones por **prefijo de
   ruta**:

   | Petición | Acción |
   |---|---|
   | `GET /<app>` (exacta) | `301` → `/<app>/` (las URLs relativas de las apps necesitan la barra final) |
   | `GET /<app>/<ruta>` | `URLRewrite ReplacePrefixMatch /` → `Service <app>:8080/<ruta>` |

4. `pacman` usa llamadas AJAX relativas (`highscores/list`, `user/stats`…), así que funciona bajo
   `/pacman/` sin modificar la imagen. Persiste las puntuaciones en MongoDB (`mongo:27017`, base
   `pacman`).
5. En `guestbook`, el frontend es `nginx-unprivileged`. `redis-follower` resuelve el leader por DNS
   (`GET_HOSTS_FROM=dns`).

### 2.2 Secretos

```mermaid
flowchart LR
    SM[(AWS Secrets Manager<br/>eks-gitops-app/pacman/mongodb)] -->|GetSecretValue<br/>instance profile vía IMDS| ESO[External Secrets Operator]
    ESO --> CSS[ClusterSecretStore aws-secrets-manager<br/>region eu-west-1]
    CSS --> ES[ExternalSecret pacman-mongodb<br/>refresh 1h · sync-wave -1]
    ES --> S[Secret pacman-mongodb]
    S --> MG[mongo: usuario root + usuario app]
    S --> PM[pacman: MONGO_AUTH_USER / MONGO_AUTH_PWD]
    CM[ConfigMap mongo-init] --> MG
```

- `installation.sh` crea el secreto `eks-gitops-app/pacman/mongodb` con contraseñas aleatorias
  (`openssl rand -hex 16`) y las claves `root-username`, `root-password`, `username`, `password`.
- `ExternalSecret/pacman-mongodb` (`apps/pacman/overlays/eks/externalsecret-mongodb.yaml`) genera el
  `Secret` `pacman-mongodb` (`creationPolicy: Owner`, `deletionPolicy: Retain`).
- En el primer arranque, MongoDB crea el usuario root y el script `01-create-app-user.sh` crea el
  usuario de aplicación (`readWrite` sobre `pacman`).

### 2.3 Credenciales AWS de los controladores

```mermaid
flowchart LR
    POD[Pod controlador<br/>LB Controller · EBS CSI · ESO] -->|IMDSv2 · hop limit 3| IMDS[169.254.169.254]
    IMDS -->|credenciales temporales| ROLE[ec2-kubeadm-node-role]
    ROLE --> API[(APIs AWS: ELBv2 / EC2 / Secrets Manager)]
```

Los pods llegan a IMDS atravesando un salto de red adicional (Cilium). Por eso `installation.sh` sube
`HttpPutResponseHopLimit` a **3**: con 2, la respuesta del token IMDSv2 se descarta.

---

## 3. Diagrama de arquitectura

```mermaid
flowchart LR
    subgraph GH["GitHub"]
        GIT[("andrs/eks-gitops-platform<br/>rama eks-gitops-app")]
        GHA[GitHub Actions<br/>validate / deploy]
    end
    subgraph HELM["Repositorios Helm"]
        C1[eks-charts<br/>aws-load-balancer-controller 3.7.1]
        C2[external-secrets 2.15.0]
        C3[aws-ebs-csi-driver 2.70.0]
        C4[traefik 43.2.0]
    end

    subgraph AWS["AWS · eu-west-1 · VPC vpc-0b3ae8c11f347fef6"]
        subgraph PUB["Subred pública subnet-02317cc49500f6b41"]
            BAS[Bastion<br/>kubectl · aws · runner self-hosted]
            NLB{{1 × NLB internet-facing<br/>Service traefik/traefik}}
        end
        IAM[IAM: instance profile<br/>ec2-kubeadm-node-role]
        SM[(Secrets Manager)]
        EBS[(EBS gp3 cifrado)]

        subgraph K8S["Clúster kubeadm en EC2 (subred privada, Cilium)"]
            subgraph ARGO["ns argocd"]
                ROOT[demo-apps-root] --> PRJ[AppProjects]
                ROOT --> PAPPS[Applications plataforma]
                ROOT --> AS[ApplicationSet demo-apps]
            end
            LBC[AWS LB Controller<br/>kube-system]
            CSI[EBS CSI Driver<br/>kube-system]
            ESO[External Secrets<br/>external-secrets]
            TRF[Traefik · Gateway public-gateway<br/>ns traefik]
            SC[StorageClass gp3]
            CSS[ClusterSecretStore]
            subgraph WL["Workloads (HTTPRoute por app)"]
                HD[httpd-demo]
                PM[pacman + mongo]
                GB[guestbook + redis]
            end
        end
    end

    GHA -->|deploy job| BAS
    BAS -->|kubectl :6443| K8S
    GIT -->|pull| ROOT
    PAPPS -->|Helm + $values| C1 & C2 & C3 & C4
    PAPPS --> LBC & CSI & ESO & SC & CSS & TRF
    AS -->|apps/*/overlays/ec2-kubeadm| HD & PM & GB
    LBC & CSI & ESO -.->|IMDS| IAM
    LBC -->|crea| NLB
    NLB -->|NodePort| TRF
    TRF -->|/httpd-demo/ · /pacman/ · /guestbook/| HD & PM & GB
    ESO -->|GetSecretValue| SM
    PM -->|PVC mongo-storage| SC --> CSI -->|CreateVolume / Attach| EBS
```

---

## 4. Componentes

### 4.1 Objetos de Argo CD

| Objeto | Origen | Rol |
|---|---|---|
| `Application/demo-apps-root` | `bootstrap/root-application-ec2-kubeadm.yaml` | Raíz; `path: clusters/ec2-kubeadm`, auto-sync (`prune`, `selfHeal`) |
| `AppProject/platform` | `argocd/projects/platform.yaml` + parche en `clusters/ec2-kubeadm` | Fuentes: repo Git, `eks-charts`, `external-secrets`, `aws-ebs-csi-driver`, `traefik`. Destinos `kube-system`, `external-secrets` y `traefik`. Recursos de clúster sin restricción |
| `AppProject/demo-apps` | `argocd/projects/demo-apps.yaml` | Solo el repo Git. Destinos `httpd-demo`, `pacman`, `guestbook`. Único recurso de clúster: `Namespace` |
| `Application/aws-load-balancer-controller` | `argocd/platform/…` + parche de values | values `platform/helm-values/ec2-kubeadm/aws-load-balancer-controller.yaml`, wave `-10` |
| `Application/external-secrets` | `argocd/platform/…` + parche de values | values `platform/helm-values/ec2-kubeadm/external-secrets.yaml`, wave `-10` |
| `Application/aws-ebs-csi-driver` | `clusters/ec2-kubeadm/aws-ebs-csi-driver.yaml` | values `platform/helm-values/ec2-kubeadm/aws-ebs-csi-driver.yaml`, wave `-10` |
| `Application/gateway-api-crds` | `clusters/ec2-kubeadm/gateway-api-crds.yaml` | CRDs Gateway API v1.7.0 (`platform/gateway-api`), wave `-15`, `prune: false` |
| `Application/traefik` | `clusters/ec2-kubeadm/traefik.yaml` | Chart `traefik` `43.2.0`, values `platform/helm-values/ec2-kubeadm/traefik.yaml`, namespace `traefik`, wave `-8` |
| `Application/eks-cluster-config` | `argocd/platform/…` + parche de `path` | `platform/cluster-config-ec2-kubeadm`, wave `-5` |
| `ApplicationSet/demo-apps` | `argocd/workloads/…` + parche | Directorios `apps/*/overlays/ec2-kubeadm`, etiqueta `cluster: ec2-kubeadm`, wave `10` |

### 4.2 Add-ons de plataforma

| Componente | Namespace | Versión | Configuración (values `ec2-kubeadm`) | Dependencia AWS |
|---|---|---|---|---|
| **AWS Load Balancer Controller** | `kube-system` | chart `3.7.1` | `clusterName: ec2-kubeadm`, `replicaCount: 1`, `defaultTargetType: instance`, `createIngressClassResource: true`, `defaultTags`; región y VPC detectadas por IMDS; requests `100m/128Mi`, limit `256Mi` | Política `ec2-kubeadm-AWSLoadBalancerControllerIAMPolicy` (`infra/iam/aws-load-balancer-controller-policy.json`). Nodos con `spec.providerID` |
| **External Secrets Operator** | `external-secrets` | chart `2.15.0` | `installCRDs: true`, sin anotación IRSA; requests `50m/64Mi` (controller), `25m/32Mi` (webhook, cert-controller) | Política `ec2-kubeadm-ExternalSecretsIAMPolicy` (`infra/iam/external-secrets-policy.json`) |
| **Amazon EBS CSI Driver** | `kube-system` | chart `2.70.0` | `controller.replicaCount: 1`, `k8sTagClusterId: ec2-kubeadm`, `extraVolumeTags.project`, `node.tolerateAllTaints: true`, `storageClasses: []` | `AmazonEBSCSIDriverPolicy` (gestionada por AWS) |
| **Gateway API CRDs** | clúster | `v1.7.0` (standard) | `GatewayClass`, `Gateway`, `HTTPRoute`, `GRPCRoute`, `ReferenceGrant`, `BackendTLSPolicy`, `ListenerSet`, `TCPRoute`, `TLSRoute`, `UDPRoute` + `ValidatingAdmissionPolicy safe-upgrades` (`platform/gateway-api/standard-install-v1.7.0.yaml`) | — |
| **Traefik** (implementación Gateway API) | `traefik` | chart `43.2.0` (Traefik `v3.8.1`) | `replicas: 2`, solo el proveedor `kubernetesGateway`, `GatewayClass traefik`, `Gateway public-gateway` (listener `web` :8000 HTTP, `namespacePolicy` por etiqueta `gateway-access: public`), Service :80 → :8000 como NLB `internet-facing`, `instance`, subred `subnet-02317cc49500f6b41`; PDB `maxUnavailable: 1`; requests `100m/64Mi`, limit `256Mi` | NLB creado por el AWS LB Controller |
| **StorageClass `gp3`** | clúster | — | Default, `ebs.csi.aws.com`, `gp3`, `ext4`, cifrado, `Delete`, expansible, `WaitForFirstConsumer` (`platform/cluster-config/storageclass-gp3.yaml`) | EBS CSI Driver |
| **ClusterSecretStore `aws-secrets-manager`** | clúster | `external-secrets.io/v1` | `SecretsManager`, `region: eu-west-1`, limitado a los 3 namespaces de demo | ESO |

### 4.3 Cargas de trabajo

| Componente | Namespace | Imagen | Réplicas | Requests → Limits | Arquitectura |
|---|---|---|---|---|---|
| `httpd-demo` | `httpd-demo` | `nginxinc/nginx-unprivileged:1.29-alpine` | 2 | `50m/64Mi` → `100m/128Mi` | amd64, arm64 |
| `guestbook` | `guestbook` | `nginxinc/nginx-unprivileged:1.29-alpine` | 2 | `50m/64Mi` → `100m/128Mi` | amd64, arm64 |
| `redis-leader` | `guestbook` | `redis:7.2-alpine` | 1 | `50m/64Mi` → `100m/128Mi` | amd64, arm64 |
| `redis-follower` | `guestbook` | `gcr.io/google_samples/gb-redis-follower:v2` | 2 | `50m/64Mi` → `100m/128Mi` | solo amd64 |
| `pacman` | `pacman` | `quay.io/jpacker/nodejs-pacman-app@sha256:b9dfb6a3…fa4c` | 2 | `50m/64Mi` → `200m/256Mi` | solo amd64 |
| `mongo` | `pacman` | `mongo:5.0` | 1 (`Recreate`) | `100m/256Mi` → `500m/512Mi` | amd64, arm64 |

Cada aplicación tiene un `Service` `ClusterIP` (`<app>`, 8080) y un `HTTPRoute` (`<app>`) adjunto a
`traefik/public-gateway`. Su namespace lleva la etiqueta `gateway-access: public`.
Todas usan `imagePullPolicy: IfNotPresent`, *probes*, `nodeSelector kubernetes.io/os: linux` y un
`ServiceAccount` dedicado sin token montado. `httpd-demo`, `guestbook` y `pacman` tienen
`PodDisruptionBudget` (`maxUnavailable: 1`) y *topology spread* por zona y nodo (`ScheduleAnyway`).

---

## 5. Redes, seguridad y almacenamiento

### 5.1 Red

| Elemento | Valor / configuración |
|---|---|
| VPC | `vpc-0b3ae8c11f347fef6` (`VPC_ID` en `installation.sh`) |
| Subred pública (NLB del Gateway, bastion) | `subnet-02317cc49500f6b41`, ruta `0.0.0.0/0` → Internet Gateway (`installation.sh` lo valida) |
| Nodos | Subred privada con salida a Internet (imágenes, charts, GitHub) |
| CNI | Cilium en modo VXLAN. Pool de pods por defecto `10.0.0.0/8` (`/24` por nodo) |
| Security group de nodos | `installation.sh` añade una regla **autorreferenciada** (todo el tráfico entre nodos del mismo SG): kubelet `10250`, VXLAN `8472/udp`, DNS y webhooks |
| DNS del clúster | CoreDNS reenvía a `169.254.169.253` (Amazon DNS). El resolver `10.0.0.2` de la VPC cae dentro del CIDR de pods de un nodo y no es alcanzable |

Punto de entrada único: `Service traefik/traefik` (values de Traefik):

| Anotación / campo | Valor |
|---|---|
| `service.beta.kubernetes.io/aws-load-balancer-type` | `external` |
| `service.beta.kubernetes.io/aws-load-balancer-scheme` | `internet-facing` |
| `service.beta.kubernetes.io/aws-load-balancer-nlb-target-type` | `instance` |
| `service.beta.kubernetes.io/aws-load-balancer-subnets` | `subnet-02317cc49500f6b41` |
| `service.beta.kubernetes.io/aws-load-balancer-additional-resource-tags` | `app=traefik-gateway,project=eks-gitops-app` |
| `spec.loadBalancerClass` | `service.k8s.aws/nlb` |
| Puertos | `80` (NLB) → `8000` (entrypoint `web` de Traefik) |

Enrutado L7 (Gateway API):

| Objeto | Namespace | Función |
|---|---|---|
| `GatewayClass traefik` | clúster | Controlador Traefik |
| `Gateway public-gateway` | `traefik` | Listener `web` HTTP :8000; `allowedRoutes.namespaces.from: Selector` (`gateway-access: public`) |
| `HTTPRoute httpd-demo` / `pacman` / `guestbook` | namespace de cada app | `/<app>` → `301 /<app>/`; `/<app>/*` → `URLRewrite` a `/` → `Service <app>:8080` |

El controlador identifica las instancias destino por `spec.providerID`
(`aws:///<az>/<instance-id>`), que `installation.sh` asigna a cada nodo. kubeadm no lo rellena.

> ⚠️ **Riesgo conocido:** el pool de pods de Cilium (`10.0.0.0/8`) se solapa con la VPC
> (`10.0.0.0/16`). Los pods no alcanzan IP de la VPC que coincidan con el `/24` de pods de algún nodo.
> Para un clúster de larga vida conviene reinstalar Cilium con un pool que no se solape.

### 5.2 Almacenamiento

| Recurso | Definición |
|---|---|
| `PVC mongo-storage` | `ReadWriteOnce`, `gp3`, `5Gi` (base `1Gi` + parche `mongodb-pvc-gp3-patch.yaml`) |
| `StorageClass gp3` | EBS cifrado, expansible, `reclaimPolicy: Delete`, `WaitForFirstConsumer` |
| `Deployment mongo` | `strategy: Recreate`; monta `/data/db` (PVC) e `/docker-entrypoint-initdb.d` (`ConfigMap mongo-init`) |
| Redis | `emptyDir` (efímero) |

El volumen EBS se crea en la AZ del nodo donde se programa `mongo` y se adjunta a esa instancia EC2.

### 5.3 Identidad y permisos

| Identidad | Ámbito | Permisos |
|---|---|---|
| Instance profile `ec2-kubeadm-node-role` (todos los nodos) | Cualquier pod con acceso a IMDS | `ec2-kubeadm-AWSLoadBalancerControllerIAMPolicy`, `ec2-kubeadm-ExternalSecretsIAMPolicy` (lectura de `secret:eks-gitops-app/*`), `AmazonEBSCSIDriverPolicy` |
| `ServiceAccount aws-load-balancer-controller` | `kube-system` | RBAC del chart |
| `ServiceAccount external-secrets` | `external-secrets` | RBAC del chart |
| `ServiceAccount` `httpd-demo`, `guestbook`, `pacman`, `mongo` | namespaces de app | Sin permisos. `automountServiceAccountToken: false` |

> 🔒 Sin IRSA, los permisos del *instance profile* son accesibles para **todos** los pods de los
> nodos. Los workloads de demo no los usan, pero no existe aislamiento por pod.

### 5.4 Seguridad de pods y de Argo CD

| Namespace | Pod Security Admission |
|---|---|
| `httpd-demo` | `enforce: restricted` (nginx UID 101, `drop: ["ALL"]`) |
| `guestbook`, `pacman` | `enforce: baseline`, `warn: restricted` (imágenes que arrancan como root) |

- Todos los pods: `seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation: false`.
- `AppProject demo-apps` impide que las aplicaciones creen recursos de clúster (CRDs, RBAC, webhooks).
- No hay secretos en Git. Las credenciales se generan en Secrets Manager y ESO las sincroniza.

---

## 6. Enrutado HTTP con Gateway API: el objeto `HTTPRoute`

### 6.1 Modelo de objetos

Gateway API separa responsabilidades en tres objetos. En este repositorio cada uno tiene un dueño
distinto:

| Objeto | API | Dueño en el repo | Definido en |
|---|---|---|---|
| `GatewayClass traefik` | `gateway.networking.k8s.io/v1` | Plataforma (Traefik) | Chart Traefik: `gatewayClass.name: traefik` |
| `Gateway public-gateway` (ns `traefik`) | `gateway.networking.k8s.io/v1` | Plataforma | Chart Traefik: `gateway.*` en `platform/helm-values/ec2-kubeadm/traefik.yaml` |
| `HTTPRoute <app>` (ns de cada app) | `gateway.networking.k8s.io/v1` | Cada aplicación | `apps/<app>/overlays/ec2-kubeadm/httproute.yaml` |

```mermaid
flowchart LR
    GC["GatewayClass traefik<br/>controller traefik.io/gateway-controller"] --> GW
    GW["Gateway traefik/public-gateway<br/>listener web · HTTP :8000<br/>allowedRoutes: gateway-access=public"]
    R1["HTTPRoute httpd-demo/httpd-demo"] -->|parentRefs| GW
    R2["HTTPRoute pacman/pacman"] -->|parentRefs| GW
    R3["HTTPRoute guestbook/guestbook"] -->|parentRefs| GW
    R1 -->|backendRefs| S1[Service httpd-demo:8080]
    R2 -->|backendRefs| S2[Service pacman:8080]
    R3 -->|backendRefs| S3[Service guestbook:8080]
    NLB{{NLB único}} --> SVC[Service traefik/traefik :80] --> GW
```

Los CRDs (`HTTPRoute`, `Gateway`, `GatewayClass`, `ReferenceGrant`, …) proceden de Gateway API
**v1.7.0**, canal *standard* (`platform/gateway-api/standard-install-v1.7.0.yaml`). Es la versión con
la que está compilado Traefik v3.8.1.

### 6.2 El `Gateway` compartido

El chart de Traefik renderiza este objeto a partir de sus values:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: public-gateway
  namespace: traefik
spec:
  gatewayClassName: traefik
  listeners:
    - name: web                 # sectionName que referencian los HTTPRoute
      port: 8000                # entrypoint "web" de Traefik (el Service publica :80 -> :8000)
      protocol: HTTP
      allowedRoutes:
        namespaces:
          from: Selector        # solo namespaces con esta etiqueta pueden adjuntar rutas
          selector:
            matchLabels:
              gateway-access: public
```

La etiqueta `gateway-access: public` se añade a cada namespace de aplicación con un parche del overlay
(`apps/<app>/overlays/ec2-kubeadm/kustomization.yaml`). Al namespace `traefik` se la añade
`managedNamespaceMetadata` de la `Application traefik`.

### 6.3 Manifiesto `HTTPRoute` (ejemplo: `pacman`)

`apps/pacman/overlays/ec2-kubeadm/httproute.yaml`. Los tres `HTTPRoute` son idénticos salvo el nombre
de la aplicación:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: pacman
  namespace: pacman                       # lo fija Kustomize (namespace: pacman)
  labels:
    app: pacman
    app.kubernetes.io/name: pacman
spec:
  parentRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: public-gateway
      namespace: traefik
      sectionName: web
  rules:
    # Regla 1: /pacman (exacta) -> redirección a /pacman/
    - matches:
        - path:
            type: Exact
            value: /pacman
      filters:
        - type: RequestRedirect
          requestRedirect:
            path:
              type: ReplaceFullPath
              replaceFullPath: /pacman/
            statusCode: 301
    # Regla 2: /pacman/* -> Service pacman:8080, quitando el prefijo
    - matches:
        - path:
            type: PathPrefix
            value: /pacman/
      filters:
        - type: URLRewrite
          urlRewrite:
            path:
              type: ReplacePrefixMatch
              replacePrefixMatch: /
      backendRefs:
        - name: pacman
          port: 8080
```

### 6.4 Campos del `HTTPRoute`

| Campo | Valor | Significado |
|---|---|---|
| `spec.parentRefs[].name` / `namespace` | `public-gateway` / `traefik` | Gateway al que se adjunta la ruta (entre namespaces; lo autoriza `allowedRoutes`, no hace falta `ReferenceGrant`) |
| `spec.parentRefs[].sectionName` | `web` | Listener concreto del Gateway (HTTP :8000) |
| `spec.hostnames` | *(sin definir)* | La ruta acepta cualquier `Host`. Se accede por el hostname del NLB |
| `rules[0].matches[].path` | `Exact /pacman` | Petición sin barra final |
| `rules[0].filters[RequestRedirect]` | `ReplaceFullPath /pacman/`, `301` | Redirige a la ruta con barra; sin ella, las URLs relativas (`style.css`, `highscores/list`) se resolverían contra `/` |
| `rules[1].matches[].path` | `PathPrefix /pacman/` | Todo lo que está bajo el prefijo |
| `rules[1].filters[URLRewrite]` | `ReplacePrefixMatch /` | `/pacman/highscores/list` → `/highscores/list` antes de enviarlo al backend |
| `rules[1].backendRefs[]` | `Service pacman`, puerto `8080` | Destino. Mismo namespace que la ruta, sin `ReferenceGrant` |

**Precedencia:** si varias reglas coinciden, Gateway API da prioridad a la coincidencia `Exact` sobre
`PathPrefix`, y entre prefijos al más largo. Por eso `/pacman` siempre redirige y `/pacman/…` siempre
llega al backend. Las peticiones que no coinciden con ninguna ruta (`/`, `/otra`) reciben `404` de
Traefik.

### 6.5 Tabla de enrutado efectiva

| Petición al NLB | Regla | Resultado |
|---|---|---|
| `GET /httpd-demo` | `httpd-demo` · Exact | `301 Location: /httpd-demo/` |
| `GET /httpd-demo/` | `httpd-demo` · PathPrefix | `Service httpd-demo:8080 GET /` |
| `GET /pacman` | `pacman` · Exact | `301 Location: /pacman/` |
| `GET /pacman/` | `pacman` · PathPrefix | `Service pacman:8080 GET /` |
| `GET /pacman/highscores/list` | `pacman` · PathPrefix | `Service pacman:8080 GET /highscores/list` (JSON desde MongoDB) |
| `POST /pacman/highscores` | `pacman` · PathPrefix | `Service pacman:8080 POST /highscores` |
| `GET /guestbook` | `guestbook` · Exact | `301 Location: /guestbook/` |
| `GET /guestbook/` | `guestbook` · PathPrefix | `Service guestbook:8080 GET /` |
| `GET /` o cualquier otra ruta | — | `404` (Traefik) |

URLs del despliegue actual: `http://k8s-traefik-traefik-1fa30eb72b-1371d21b6cfe83e2.elb.eu-west-1.amazonaws.com/<app>/`.

### 6.6 Estado del `HTTPRoute`

El controlador (Traefik) informa en `status.parents[]` de cada ruta:

| Condición | Valor esperado | Si es `False` |
|---|---|---|
| `Accepted` | `True` | `NotAllowedByListeners` (falta la etiqueta `gateway-access: public`), `NoMatchingParent` (`sectionName` o Gateway erróneo) |
| `ResolvedRefs` | `True` | `BackendNotFound` (Service inexistente), `RefNotPermitted` (backend en otro namespace sin `ReferenceGrant`) |

En el `Gateway` deben estar `Accepted=True` y `Programmed=True`, con `status.addresses` igual al
hostname del NLB.

### 6.7 Seguridad del enrutado

- Solo los namespaces etiquetados `gateway-access: public` pueden publicar rutas en el Gateway. Un
  `HTTPRoute` en otro namespace queda `Accepted=False`.
- Cada `HTTPRoute` solo apunta a Services de **su propio** namespace. No hay `ReferenceGrant`, así que
  una ruta no puede exponer Services de otros namespaces.
- El `AppProject demo-apps` permite crear `HTTPRoute` (recurso namespaced) pero no `Gateway` ni
  `GatewayClass` en namespaces ajenos. La infraestructura de entrada pertenece al proyecto `platform`.
- El listener es **HTTP** (sin TLS) porque el entorno no tiene dominio ni certificado. Para HTTPS se
  añadiría un listener `HTTPS` con `certificateRefs` en los values de Traefik y `spec.hostnames` en
  las rutas.

## 7. Decisiones de diseño y preguntas frecuentes

### 7.1 ¿Por qué Argo CD con Kustomize?

- **Argo CD renderiza la aplicación completa** a partir del commit, compara cada objeto con el estado
  vivo del clúster y aplica solo los que difieren (`ApplyOutOfSyncOnly=true`, en el ApplicationSet).
  Un cambio de imagen en `httpd-demo` solo toca el Deployment; el Service, el PDB y el HTTPRoute
  renderizan igual y no se tocan.
- **Kustomize** da YAML válido y revisable en cada PR, sin plantillas. La base `apps/pacman/base` se
  reutiliza en EKS y en EC2 sin duplicar Deployments.
- **Límites**: Kustomize no tiene lógica (condicionales, bucles). Por eso los charts de terceros
  (LB Controller, External Secrets, EBS CSI, Traefik) se instalan con Helm a través de Argo CD.
- **Secretos**: nunca van en el repositorio. Se obtienen de Secrets Manager mediante External Secrets.

### 7.2 ¿Es adecuado para un clúster de microservicios?

Sí, mientras los servicios compartan una estructura parecida (Deployment, Service, PDB, ServiceAccount).
Cada servicio tiene su carpeta `apps/<servicio>/` con overlays por entorno, y el ApplicationSet crea una
Application por directorio. Conviene complementarlo con Helm cuando:

- hay muchos servicios casi idénticos y se quiere un chart genérico con un `values.yaml` por servicio;
- se necesita lógica (condicionales, valores calculados);
- se quieren publicar paquetes reutilizables entre equipos, con versionado.

### 7.3 ¿Para qué sirve el job `deploy` de GitHub Actions?

El job **no entrega los manifiestos**; eso lo hace Argo CD leyendo Git. Sus tareas son:

1. Ejecutar `installation.sh install`, idempotente, que prepara lo que Argo CD no gestiona: IAM, regla
   del security group, CoreDNS, secreto de Secrets Manager y la instalación de Argo CD.
2. Esperar a que Argo CD sincronice **ese commit exacto** (`EXPECTED_REVISION=github.sha`), para que el
   resultado del job refleje si el cambio llegó al clúster.
3. Publicar el estado y las URLs en el resumen del job.

**Estado actual**: el job queda `pending` porque no hay runner registrado en el bastion. Los cambios se
despliegan igualmente, porque Argo CD lee Git; lo que falta es la verificación automática.

### 7.4 ¿Por qué hace falta un bastion?

No es un requisito del pipeline, sino de la red:

- El API de Kubernetes está en una subred privada y su security group solo admite `6443` desde la VPC.
- Los runners hospedados por GitHub corren fuera de la VPC y no pueden conectarse a ese API.
- Por eso el job `deploy` necesita un runner **dentro** de la red. El bastion es el sitio práctico porque
  ya tiene `kubectl`, `aws` y el kubeconfig.

Alternativas para que el despliegue sea completamente automático, sin acciones manuales en el bastion:

| Opción | Ventaja | Inconveniente |
|---|---|---|
| Runner self-hosted en una instancia privada dedicada (sin IP pública, salida por NAT) | Disparo automático en cada push; sin puertos de entrada | Una instancia más que mantener |
| GitHub Actions + AWS CodeBuild dentro de la VPC, con OIDC | Sin claves de larga duración; nada expuesto | Más piezas (roles IAM, proyecto de CodeBuild) |
| Exponer el API de Kubernetes a GitHub | Sin runner | No recomendado: el API quedaría accesible desde Internet |

Recomendación: Argo CD para la entrega, el job de GitHub solo para validar y verificar, y un runner en
una instancia privada para `installation.sh`. El bastion queda como acceso de administración.

### 7.5 ¿Por qué Traefik y qué alternativas existen?

**Por qué Traefik:**

- **Implementa Gateway API v1.7 (estándar)** con Traefik v3.8.1. Los manifiestos (`GatewayClass`, `Gateway`,
  `HTTPRoute`) son objetos de Kubernetes estándar, no propios de Traefik.
- **Un solo proxy dentro del clúster**, que recibe todo el tráfico del NLB y enruta por ruta. No depende de
  recursos adicionales de AWS.
- **Encaja con un NLB**: Traefik expone un Service `LoadBalancer` que el AWS Load Balancer Controller convierte
  en un NLB con un único punto de entrada para las tres aplicaciones.
- **Ligero** en este entorno (100m de CPU y 64Mi de memoria de request por réplica) y con un chart Helm
  sencillo de fijar a una versión.
- **Portabilidad**: los CRDs propios de Traefik (`IngressRoute`, `Middleware`) están desactivados, así que las
  rutas dependen solo de Gateway API.

**Por qué no un ALB:** un ALB necesita subredes públicas en al menos dos zonas, y este entorno solo tiene una
subred pública (en `eu-west-1a`). Por eso se usa un NLB, que es de capa 4 y necesita un proxy para el enrutado
por ruta. Ver `strategy/gateway-api-traefik-nlb.md`.

**Alternativas**

| Alternativa | Tipo | Ventajas | Inconvenientes | Cuándo elegirla |
|---|---|---|---|---|
| **Envoy Gateway** | Gateway API (Envoy, CNCF) | Muy completo en conformidad; mismo modelo que Traefik | Más piezas y configuración | Si quieres la implementación de referencia del ecosistema Envoy |
| **NGINX Gateway Fabric** | Gateway API (NGINX) | Familiar si ya usas NGINX | Menos opciones avanzadas que Envoy | Si el equipo ya opera NGINX |
| **Cilium Gateway API** | Gateway API integrado en Cilium | Sin pods de proxy adicionales si Cilium ya es el CNI | Requiere configuración de Cilium (p. ej. kube-proxy replacement) y afecta a la red | Si quieres reducir piezas y ya usas Cilium en profundidad |
| **Istio** | Malla de servicios con Gateway API | mTLS y telemetría entre servicios | Pesado para un clúster de dos nodos | Si necesitas una malla de servicios |
| **Contour** | Gateway API sobre Envoy | Sencillo y con buen soporte de Gateway API | Comunidad más pequeña | Como alternativa ligera a Envoy Gateway |
| **Ingress controllers** (p. ej. HAProxy Ingress, ingress-nginx) | API Ingress (anterior) | Muy extendidos y conocidos | La API Ingress está congelada; conviene verificar el estado del controlador antes de elegirlo | Migraciones de sistemas existentes |
| **Un Service `LoadBalancer` por aplicación** | Sin proxy | Muy simple | Un NLB por app (más coste), sin enrutado por ruta | Una o dos aplicaciones |
| **AWS Load Balancer Controller con Ingress (ALB)** | Balanceador de AWS en capa 7 | TLS con ACM y enrutado sin proxy propio | Requiere dos subredes públicas en zonas distintas | Entornos EKS con dos o más zonas (es el overlay `eks` del repositorio) |
| **AWS Load Balancer Controller con Gateway API** | Gateway API resuelto por AWS | Sin proxy propio; el balanceador lo crea AWS | Funciones detrás de feature gates en la versión usada; el NLB no enruta por ruta | Cuando el balanceador de AWS basta sin lógica de proxy |

**Cómo cambiar de implementación:** como las rutas son Gateway API estándar, basta con cambiar el
`gatewayClassName` del `Gateway` y el controlador instalado. Los `HTTPRoute` de las aplicaciones no cambian.
