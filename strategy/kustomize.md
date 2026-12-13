# Cómo funciona Kustomize en este repositorio

> **Ámbito:** rama `eks-gitops-app`, clúster kubeadm sobre instancias EC2 (`eu-west-1`).
> Todo lo descrito sale de los `kustomization.yaml` reales del repositorio.

---

## 1. Qué es Kustomize

Kustomize genera manifiestos de Kubernetes **sin plantillas**. Parte de YAML válido (la *base*) y
le aplica capas (*overlays*) que añaden recursos, borran objetos o aplican *patches*. El resultado
es YAML plano listo para `kubectl apply`.

- Está integrado en `kubectl` (`kubectl kustomize <dir>`, `kubectl apply -k <dir>`).
- **Argo CD lo detecta solo:** si el `path` de una `Application` contiene un `kustomization.yaml`,
  Argo CD ejecuta `kustomize build` y aplica el resultado. No hace falta ninguna configuración extra.
- En este repositorio Kustomize se usa en **dos niveles**:
  1. **Aplicaciones** (`apps/`): qué se despliega en cada namespace de demo.
  2. **Argo CD / plataforma** (`argocd/`, `clusters/`, `platform/`): qué `Application` existen y
     con qué configuración.

```mermaid
flowchart LR
    B[base<br/>YAML genérico] --> O1[overlay eks<br/>+ AWS: gp3, ExternalSecret, Ingress ALB, PDB]
    O1 --> O2[overlay ec2-kubeadm<br/>- Ingress, + HTTPRoute, + etiqueta namespace]
    O2 --> R[[kustomize build<br/>YAML final]]
    R --> A[Argo CD aplica al clúster]
```

---

## 2. Piezas de un `kustomization.yaml` usadas aquí

| Campo | Qué hace | Ejemplo en el repo |
|---|---|---|
| `resources` | Ficheros YAML o **directorios** con otro `kustomization.yaml` que se incluyen | `apps/pacman/overlays/ec2-kubeadm` incluye `../eks` y `httproute.yaml` |
| `namespace` | Fuerza el `metadata.namespace` de todos los objetos con namespace | `namespace: pacman` / `namespace: argocd` |
| `labels` + `includeSelectors: false` | Añade etiquetas a todos los objetos **sin tocar los `selector`** (que son inmutables en Deployments) | `app.kubernetes.io/part-of: pacman-app` |
| `patches` con fichero (*strategic merge*) | Fusiona un YAML parcial sobre el objeto destino | `pacman-scheduling-patch.yaml` añade `nodeSelector` y `topologySpreadConstraints` |
| `patches` JSON 6902 (`op: add/replace`) | Cambia una ruta exacta del objeto | `mongodb-pvc-gp3-patch.yaml` fija `storageClassName: gp3` y `5Gi` |
| `patches` con `$patch: delete` | Elimina un objeto heredado de la capa inferior | El overlay `ec2-kubeadm` borra el `Ingress` ALB |
| `target` | Selecciona a qué objeto se aplica el patch (`kind`, `name`) | `target: {kind: Deployment, name: mongo}` |
| `configMapGenerator` | Genera un `ConfigMap` con sufijo `<hash>` y reescribe las referencias para forzar rollouts al cambiar valores | `mongo-config` en `apps/pacman/base/kustomization.yaml` |
---

## 3. Nivel 1: aplicaciones (`apps/<app>/`)

Cada aplicación (`httpd-demo`, `pacman`, `guestbook`) tiene tres capas encadenadas:

```text
apps/pacman/
├── base/                     ← genérico, sin nada de AWS
│   ├── kustomization.yaml    (namespace: pacman, labels part-of)
│   ├── namespace.yaml, serviceaccount.yaml
│   ├── mongodb-*.yaml        (ConfigMap, PVC, Deployment, Service)
│   └── pacman-*.yaml         (Deployment, Service)
└── overlays/
    ├── eks/                  ← capa AWS (reutilizada en EC2)
    │   ├── kustomization.yaml   resources: ../../base + externalsecret + ingress + pdb
    │   ├── externalsecret-mongodb.yaml
    │   ├── ingress.yaml           (ALB, no se usa en EC2)
    │   ├── pdb.yaml
    │   ├── mongodb-pvc-gp3-patch.yaml
    │   ├── mongodb-scheduling-patch.yaml
    │   └── pacman-scheduling-patch.yaml
    └── ec2-kubeadm/          ← capa del clúster EC2 (la que despliega Argo CD)
        ├── kustomization.yaml   resources: ../eks + httproute.yaml
        └── httproute.yaml
```

### 3.1 `base`: el qué

Contiene solo recursos portables: namespace, ServiceAccount, Deployments, Services, PVC y ConfigMap.
No sabe nada de AWS, de balanceadores ni de clases de almacenamiento.

### 3.2 `overlays/eks`: lo específico de AWS

Sobre la base añade lo que depende de AWS (y sigue siendo válido en EC2):

| Cambio | Tipo | Efecto |
|---|---|---|
| `externalsecret-mongodb.yaml` | recurso nuevo | `ExternalSecret` que crea el `Secret pacman-mongodb` desde AWS Secrets Manager |
| `pdb.yaml` | recurso nuevo | `PodDisruptionBudget` |
| `ingress.yaml` | recurso nuevo | `Ingress` ALB (lo elimina la capa siguiente) |
| `mongodb-pvc-gp3-patch.yaml` | JSON 6902 | PVC `mongo-storage` → `storageClassName: gp3`, `5Gi` (volumen EBS) |
| `*-scheduling-patch.yaml` | strategic merge | `nodeSelector` `kubernetes.io/arch: amd64` (imágenes solo amd64) y reparto por zona/nodo |

### 3.3 `overlays/ec2-kubeadm`: lo específico de este clúster

```yaml
resources:
  - ../eks            # hereda base + capa AWS
  - httproute.yaml    # ruta Gateway API hacia traefik/public-gateway
patches:
  - target: {kind: Ingress, name: pacman}
    patch: |-
      $patch: delete          # sin ALB: entra por el NLB único + Traefik
      ...
  - target: {kind: Namespace, name: pacman}
    patch: |-
      - op: add
        path: /metadata/labels/gateway-access
        value: public         # permiso para enganchar rutas al Gateway
```

Resultado real de `kubectl kustomize apps/pacman/overlays/ec2-kubeadm`:

| Kind | Nº | Origen |
|---|---|---|
| Namespace | 1 | base + etiqueta `gateway-access: public` (ec2-kubeadm) |
| ServiceAccount | 2 | base |
| ConfigMap | 1 | base |
| PersistentVolumeClaim | 1 | base + patch gp3/5Gi (eks) |
| Deployment | 2 | base + patches de scheduling (eks) |
| Service | 2 | base |
| ExternalSecret | 1 | eks |
| PodDisruptionBudget | 1 | eks |
| HTTPRoute | 1 | ec2-kubeadm |
| Ingress | **0** | creado en eks, borrado en ec2-kubeadm |
| `configMapGenerator` | Genera un `ConfigMap` con sufijo `<hash>` y reescribe las referencias para forzar rollouts al cambiar valores | `mongo-config` en `apps/pacman/base/kustomization.yaml` |

`httpd-demo` y `guestbook` siguen el mismo patrón (sin ExternalSecret ni PVC).

---

## 4. Nivel 2: Argo CD y plataforma

Kustomize también genera los objetos de Argo CD (`Application`, `ApplicationSet`, `AppProject`).
El patrón es el mismo: una base reutilizable y un overlay por clúster.

```text
argocd/                       ← "base" de Argo CD (diseño EKS)
├── kustomization.yaml          namespace: argocd, labels app-of-apps
├── projects/                   AppProject platform y demo-apps
├── platform/                   Applications: LB controller, External Secrets, cluster-config
└── workloads/                  ApplicationSet demo-apps (apps/*/overlays/eks)

clusters/ec2-kubeadm/         ← "overlay" del clúster EC2 (lo que lee el root app)
├── kustomization.yaml          resources: ../../argocd + 3 Applications + 5 patches
├── aws-ebs-csi-driver.yaml     (en EKS sería un add-on gestionado)
├── gateway-api-crds.yaml
└── traefik.yaml
```

Patches JSON 6902 de `clusters/ec2-kubeadm/kustomization.yaml`:

| Objetivo | Operación | Para qué |
|---|---|---|
| `AppProject platform` | `add /spec/sourceRepos/-` (×2), `add /spec/destinations/-` | Autoriza los charts de EBS CSI y Traefik y el namespace `traefik` |
| `Application aws-load-balancer-controller` | `replace .../valueFiles/0` | Values de `platform/helm-values/ec2-kubeadm/` (sin IRSA, `clusterName: ec2-kubeadm`) |
| `Application external-secrets` | `replace .../valueFiles/0` | Values sin IRSA (credenciales del instance profile) |
| `Application eks-cluster-config` | `replace /spec/source/path` | Apunta a `platform/cluster-config-ec2-kubeadm` |
| `ApplicationSet demo-apps` | `replace` del path del generador y de la etiqueta `cluster` | Genera las apps desde `apps/*/overlays/ec2-kubeadm` |

Salida de `kubectl kustomize clusters/ec2-kubeadm`: 2 `AppProject`, 6 `Application`
(`aws-ebs-csi-driver`, `aws-load-balancer-controller`, `eks-cluster-config`, `external-secrets`,
`gateway-api-crds`, `traefik`) y 1 `ApplicationSet` (`demo-apps`).

### Otras kustomizations de plataforma

| Directorio | Contenido | Técnica |
|---|---|---|
| `platform/cluster-config/` | `StorageClass gp3` + `ClusterSecretStore aws-secrets-manager` | `resources` + `labels` |
| `platform/cluster-config-ec2-kubeadm/` | Lo anterior con región `eu-west-1` | `resources: ../cluster-config` + JSON 6902 `replace /spec/provider/aws/region` |
| `platform/gateway-api/` | CRDs Gateway API v1.7.0 (fichero *vendorizado*) | Solo `resources` |

> Los charts Helm (LB Controller, External Secrets, EBS CSI, Traefik) **no** pasan por Kustomize:
> Argo CD los renderiza con Helm usando los values de `platform/helm-values/ec2-kubeadm/`. Kustomize
> solo decide *qué* `Application` existen y *qué fichero de values* usan.

---

## 5. Por qué Kustomize y no copiar YAML

| Ventaja | Cómo se ve aquí |
|---|---|
| **Sin duplicar** | Los Deployments existen una sola vez (`base`). EKS y EC2 los reutilizan |
| **Diferencias explícitas** | Todo lo que cambia entre EKS y EC2 está en 1 fichero por app y 1 por clúster |
| **YAML válido siempre** | No hay `{{ }}`: cada capa se valida con `kubectl` o `kubeconform` |
| **Nativo en Argo CD** | Basta con que el `path` contenga `kustomization.yaml` |
| **Añadir un clúster** | Nuevo `clusters/<nombre>/` + `apps/*/overlays/<nombre>/`, sin tocar las bases |

---

## 5. Añadir una variable de configuración

Cuando un pod necesita configuración no secreta (variables de entorno o flags), no se edita un
`ConfigMap` estático ni el script `mongo-init` (que solo corre en el primer arranque cuando
`/data/db` está vacío). Se usa `configMapGenerator` en el `kustomization.yaml` de `base`:

```yaml
# apps/pacman/base/kustomization.yaml
configMapGenerator:
  - name: mongo-config
    literals:
      - MONGO_LOG_VERBOSITY=0

---

Y se referencia por su nombre lógico en el Deployment mediante configMapKeyRef:
  
# apps/pacman/base/mongodb-deployment.yaml
env:
  - name: MONGO_LOG_VERBOSITY
    valueFrom:
      configMapKeyRef:
        name: mongo-config   # Kustomize lo reescribe a mongo-config-<hash>
        key: MONGO_LOG_VERBOSITY
        

## 6. Comandos útiles

```bash
# Ver lo que Argo CD aplicará para una app
kubectl kustomize apps/pacman/overlays/ec2-kubeadm

# Ver las Applications que crea el root app
kubectl kustomize clusters/ec2-kubeadm

# Comparar EKS vs EC2 para una app
diff <(kubectl kustomize apps/pacman/overlays/eks) <(kubectl kustomize apps/pacman/overlays/ec2-kubeadm)

# Validar todas las kustomizations del repo (build + dry-run)
./scripts/validate.sh

# Contra el clúster, sin aplicar
kubectl apply -k apps/pacman/overlays/ec2-kubeadm --dry-run=server
```




Ver también: [`flujo-argocd.md`](flujo-argocd.md) (cómo Argo CD consume estas kustomizations).
