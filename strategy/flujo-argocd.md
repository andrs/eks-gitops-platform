# Flujo de Argo CD en este repositorio

> **Ámbito:** rama `eks-gitops-app`, clúster kubeadm sobre instancias EC2 (`eu-west-1`), Argo CD
> `v3.6.6`. Describe el recorrido desde `installation.sh` hasta las aplicaciones en ejecución.
> Cómo se generan los manifiestos: [`kustomize.md`](kustomize.md).

---

## 1. Idea general: App of Apps

Argo CD compara continuamente **lo que dice Git** (estado deseado) con **lo que hay en el clúster**
(estado real) y aplica las diferencias. En este repositorio se aplica una sola `Application` a mano,
el *root*. Todo lo demás lo crea Argo CD leyendo Git:

```mermaid
flowchart TD
    I[installation.sh<br/>kubectl apply bootstrap/root-application-ec2-kubeadm.yaml] --> R
    R["Application <b>demo-apps-root</b><br/>path: clusters/ec2-kubeadm"] -->|kustomize build| K{{2 AppProject<br/>6 Application<br/>1 ApplicationSet}}
    K --> P1[gateway-api-crds · wave -15]
    K --> P2[aws-load-balancer-controller · wave -10]
    K --> P3[external-secrets · wave -10]
    K --> P4[aws-ebs-csi-driver · wave -10]
    K --> P5[traefik · wave -8]
    K --> P6[eks-cluster-config · wave -5]
    K --> AS[ApplicationSet <b>demo-apps</b> · wave 10]
    AS -->|git directories<br/>apps/*/overlays/ec2-kubeadm| A1[httpd-demo]
    AS --> A2[pacman]
    AS --> A3[guestbook]
```

| Nivel | Objeto | Fuente en Git | Qué despliega |
|---|---|---|---|
| 0 | `Application demo-apps-root` (proyecto `default`) | `clusters/ec2-kubeadm` (Kustomize) | Los objetos de Argo CD del nivel 1 |
| 1 | `AppProject platform`, `AppProject demo-apps` | `argocd/projects/` | Permisos (repos, namespaces, kinds) |
| 1 | 6 `Application` de plataforma | `argocd/platform/` + `clusters/ec2-kubeadm/` | Charts Helm, CRDs y configuración de clúster |
| 1 | `ApplicationSet demo-apps` | `argocd/workloads/` | Genera las `Application` del nivel 2 |
| 2 | `Application httpd-demo / pacman / guestbook` | `apps/<app>/overlays/ec2-kubeadm` (Kustomize) | Las aplicaciones de demo |

---

## 2. Paso a paso

### 2.1 Arranque (`installation.sh install`)

1. Prepara AWS y el clúster (IAM, regla del SG, CoreDNS, secreto en Secrets Manager).
2. Instala Argo CD `v3.6.6` (manifiesto oficial `install.yaml`) en el namespace `argocd`.
3. Comprueba que la rama `eks-gitops-app` existe en GitHub (Argo CD lee **GitHub**, no el disco local).
4. `kubectl apply -f bootstrap/root-application-ec2-kubeadm.yaml` y fuerza un *refresh*.
5. Espera a que todas las `Application` estén `Synced/Healthy`. Mientras espera, corrige los
   problemas conocidos de una reinstalación (ver §5) y muestra las URLs.

### 2.2 Root app → objetos de Argo CD

El root (`automated: prune + selfHeal`) ejecuta `kustomize build clusters/ec2-kubeadm` y aplica en
`argocd` 2 `AppProject`, 6 `Application` y 1 `ApplicationSet`, ordenados por **sync waves**:

| Wave | Objeto | Motivo del orden |
|---|---|---|
| `-20` | `AppProject platform`, `demo-apps` | Las `Application` no pueden existir sin su proyecto |
| `-15` | `gateway-api-crds` | CRDs `Gateway`/`HTTPRoute` antes que Traefik y las apps |
| `-10` | `aws-load-balancer-controller`, `external-secrets`, `aws-ebs-csi-driver` | Controladores y CRDs base |
| `-8` | `traefik` | Necesita CRDs Gateway API y el LB Controller (para su NLB) |
| `-5` | `eks-cluster-config` | `ClusterSecretStore` necesita el CRD de External Secrets |
| `10` | `ApplicationSet demo-apps` | Las apps usan todo lo anterior |

> ⚠️ Las waves ordenan la **creación de los objetos `Application`** dentro del root. Argo CD 3.x no
> espera a que cada `Application` hija esté *Healthy* antes de pasar a la siguiente wave (no hay
> *health check* personalizado para `Application`). Las dependencias reales se resuelven con
> `SkipDryRunOnMissingResource=true` (si un CRD aún no existe, no falla el *dry-run*) y con
> `retry` + *backoff* exponencial en cada `Application`.

### 2.3 Aplicaciones de plataforma

| Application | Tipo de fuente | Namespace destino | Opciones relevantes |
|---|---|---|---|
| `gateway-api-crds` | Git: `platform/gateway-api` | cluster-scoped | `prune: false` (borrar CRDs borraría todos los `HTTPRoute`), `ServerSideApply` |
| `aws-load-balancer-controller` | Helm `eks-charts` `3.7.1` + values en Git (`$values`) | `kube-system` | `ignoreDifferences` en `caBundle` y `Secret aws-load-balancer-tls` |
| `external-secrets` | Helm `2.15.0` + `$values` | `external-secrets` | `ServerSideApply` (CRDs grandes) |
| `aws-ebs-csi-driver` | Helm `2.70.0` + `$values` | `kube-system` | `ServerSideApply` |
| `traefik` | Helm `43.2.0` (Traefik v3.8.1) + `$values` | `traefik` | `CreateNamespace`, etiqueta `gateway-access: public` en el namespace |
| `eks-cluster-config` | Git: `platform/cluster-config-ec2-kubeadm` | `external-secrets` | `StorageClass gp3` + `ClusterSecretStore`. `SkipDryRunOnMissingResource` |

**Multi-source con `$values`:** el chart viene del repositorio Helm y los values de este repositorio Git:

```yaml
sources:
  - repoURL: https://aws.github.io/eks-charts
    chart: aws-load-balancer-controller
    targetRevision: 3.7.1
    helm:
      valueFiles:
        - $values/platform/helm-values/ec2-kubeadm/aws-load-balancer-controller.yaml
  - repoURL: https://github.com/andrs/eks-gitops-platform.git
    targetRevision: eks-gitops-app
    ref: values          # ← "$values" apunta a la raíz de este repo
```

### 2.4 ApplicationSet → aplicaciones de demo

El generador `git directories` recorre `apps/*/overlays/ec2-kubeadm` y crea una `Application` por
directorio. El nombre y el namespace salen del segundo segmento de la ruta:

| Directorio encontrado | `{{ index .path.segments 1 }}` | Application / namespace |
|---|---|---|
| `apps/httpd-demo/overlays/ec2-kubeadm` | `httpd-demo` | `httpd-demo` |
| `apps/pacman/overlays/ec2-kubeadm` | `pacman` | `pacman` |
| `apps/guestbook/overlays/ec2-kubeadm` | `guestbook` | `guestbook` |

Añadir una aplicación = crear `apps/<nueva>/{base,overlays/eks,overlays/ec2-kubeadm}` y añadir el
namespace a `AppProject demo-apps`. El ApplicationSet la detecta solo.

Opciones de sincronización de las apps: `prune`, `selfHeal`, `CreateNamespace`,
`PrunePropagationPolicy=foreground`, `PruneLast`, `ApplyOutOfSyncOnly`,
`SkipDryRunOnMissingResource` (el CRD `ExternalSecret` puede no existir aún) y `retry` (10 intentos,
*backoff* de 10 s a 5 min).

### 2.5 Seguridad: AppProjects

| AppProject | Repos permitidos | Destinos | Kinds cluster-scoped |
|---|---|---|---|
| `platform` | este repo + charts de eks-charts, external-secrets, EBS CSI y Traefik | `kube-system`, `external-secrets`, `traefik`, cluster | Todos (CRDs, ClusterRoles, StorageClass…) |
| `demo-apps` | solo este repo | `httpd-demo`, `pacman`, `guestbook` | Solo `Namespace` |

Una app de demo no puede crear CRDs, ClusterRoles ni desplegar fuera de su namespace.

---

## 3. Ciclo de vida de un cambio

```mermaid
sequenceDiagram
    participant Dev as Desarrollador
    participant GH as GitHub (eks-gitops-app)
    participant CI as GitHub Actions
    participant AC as Argo CD
    participant K8s as Clúster EC2
    Dev->>GH: git push (main → eks-gitops-app)
    GH->>CI: workflow deploy.yaml
    CI->>CI: validate (kustomize, kubeconform, helm template)
    CI->>K8s: runner self-hosted: installation.sh (EXPECTED_REVISION=sha)
    AC->>GH: poll cada 3 min (o refresh forzado)
    AC->>AC: kustomize build / helm template → diff
    AC->>K8s: apply (automated sync) + prune
    K8s-->>AC: estado de salud (Healthy / Progressing / Degraded)
    AC->>K8s: selfHeal: revierte cambios manuales
```

| Situación | Comportamiento |
|---|---|
| Cambio en Git | Detectado en ≤ 3 min (o al instante con el *refresh* de `installation.sh`) y aplicado |
| Recurso borrado de Git | `prune: true`: Argo CD lo borra del clúster |
| Cambio manual con `kubectl` | `selfHeal: true`: Argo CD lo revierte |
| Error al aplicar | `retry` con *backoff*. Si se agotan los intentos, la operación queda `Failed` y el auto-sync **no reintenta la misma revisión** |

---

## 4. Borrado: finalizers y orden

Todas las `Application` tienen `resources-finalizer.argocd.argoproj.io`: al borrarlas, Argo CD borra
primero sus recursos (borrado en cascada). `cleanup.sh` aprovecha esto en un orden concreto:

1. Desactiva el auto-sync y borra el root **sin cascada** (para controlar el orden).
2. Apps de demo → el EBS CSI Driver borra el volumen EBS de MongoDB.
3. `traefik` → el AWS LB Controller borra el NLB, el target group y sus SGs.
4. Resto de plataforma, Argo CD, CRDs y webhooks. Después, barrido de restos en AWS.

Si se borrara antes el controlador que el recurso que gestiona (por ejemplo, el LB Controller antes que
el `Service` de Traefik), el NLB quedaría huérfano en AWS. Por eso `cleanup.sh` termina con un barrido
por etiquetas.

---

## 5. Reinstalar tras un borrado: problemas conocidos y corrección automática

Al ejecutar `installation.sh install` después de `cleanup.sh`, se detectaron dos problemas.
`installation.sh` ya los corrige solo:

### 5.1 Secreto de Secrets Manager pendiente de borrado

| | |
|---|---|
| **Causa** | `cleanup.sh` programa el borrado del secreto con 7 días de recuperación. Durante ese tiempo el secreto "existe" (`describe-secret` responde), pero `GetSecretValue` falla |
| **Síntoma** | `ExternalSecret pacman-mongodb` no se sincroniza. MongoDB y Pacman no arrancan |
| **Corrección** | `setup_secret` comprueba `DeletedDate` y, si está fijado, ejecuta `aws secretsmanager restore-secret` (se conservan las contraseñas anteriores) |

### 5.2 CA del webhook del AWS Load Balancer Controller desalineada

| | |
|---|---|
| **Causa** | El chart genera una CA autofirmada **nueva en cada render**. Si Argo CD aplica el `Secret aws-load-balancer-tls` y las `*WebhookConfiguration` desde renders distintos (por ejemplo, en un reintento), el `caBundle` no corresponde al certificado que sirve el pod. El `ignoreDifferences` de la `Application` (necesario para que no esté siempre `OutOfSync`) impide que Argo CD lo corrija |
| **Síntoma** | `failed calling webhook "mservice.elbv2.k8s.aws": x509: certificate signed by unknown authority`. Ese webhook intercepta **todos los `Service`**, así que fallan en cadena `external-secrets` (sin `Service` de su webhook), `eks-cluster-config`, `pacman` (webhooks de External Secrets), `traefik` (sin `Service` → sin NLB → `Gateway` nunca *Programmed*) y las apps |
| **Corrección** | `fix_lbc_webhook_ca` (en cada vuelta de espera) compara el `caBundle` de ambas configuraciones con `ca.crt` del Secret y, si difieren, las parchea con la CA del Secret, que es la que usa el pod |

### 5.3 Reintento de sincronizaciones atascadas

Tras corregir la causa, las operaciones de Argo CD pueden quedar bloqueadas:

- **`Failed`**: el auto-sync no reintenta una revisión que ya falló.
- **`Running` + `OutOfSync`**: esperando un *backoff* de hasta 5 min, o la salud de objetos que nunca
  se crearon.

`retry_failed_syncs` termina las operaciones `Running/OutOfSync` (si se acaba de corregir el
webhook), como `argocd app terminate-op`, y lanza una sincronización nueva en las `Failed`/`Error`
con las mismas `syncOptions` y `retry` de cada `Application`.

Manualmente, el equivalente es:

```bash
# CA del webhook = CA del Secret
CA=$(kubectl -n kube-system get secret aws-load-balancer-tls -o jsonpath='{.data.ca\.crt}')
for k in mutatingwebhookconfiguration validatingwebhookconfiguration; do
  kubectl get $k aws-load-balancer-webhook -o json \
   | jq --arg ca "$CA" '.webhooks[].clientConfig.caBundle=$ca' | kubectl apply -f -
done
# Terminar una operación atascada y volver a sincronizar
kubectl -n argocd patch application <app> --type merge -p '{"status":{"operationState":{"phase":"Terminating"}}}'
kubectl -n argocd patch application <app> --type merge -p '{"operation":{"sync":{}}}'
# Secreto pendiente de borrado
aws secretsmanager restore-secret --secret-id eks-gitops-app/pacman/mongodb
```

---

## 6. Comandos de observación

```bash
# Estado de todas las aplicaciones
kubectl -n argocd get applications -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,OP:.status.operationState.phase

# Por qué falla una sincronización
kubectl -n argocd get application <app> -o jsonpath='{.status.operationState.message}'

# Forzar lectura de Git
kubectl -n argocd annotate applications --all argocd.argoproj.io/refresh=hard --overwrite

# Interfaz web (usuario admin)
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
kubectl -n argocd port-forward svc/argocd-server 8080:443
```
