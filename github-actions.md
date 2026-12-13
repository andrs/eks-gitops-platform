# Despliegue con GitHub Actions

> **Workflow:** `.github/workflows/deploy.yaml` (`name: validate-and-deploy`)
> **Repositorio:** `andrs/eks-gitops-platform` · **Rama de despliegue:** `eks-gitops-app`
> **Destino:** clúster Kubernetes (kubeadm) sobre instancias EC2 en `vpc-0b3ae8c11f347fef6`

---

## 1. Visión general

El pipeline tiene dos jobs:

| Job | Runner | Cuándo se ejecuta | Qué hace |
|---|---|---|---|
| `validate` | GitHub-hosted `ubuntu-latest` | `push` y `pull_request` a `main` o `eks-gitops-app`, y `workflow_dispatch` | Valida todos los manifiestos y charts **sin acceso al clúster** |
| `deploy` | **Self-hosted** en el bastion, etiquetas `[self-hosted, linux, ec2-kubeadm-deployer]` | Solo `push` o ejecución manual sobre `refs/heads/eks-gitops-app`, si `validate` pasó | Ejecuta `./installation.sh install` y espera a que Argo CD despliegue **ese commit** |

```mermaid
flowchart LR
    E[push / PR / manual] --> V[validate<br/>ubuntu-latest]
    V --> C{¿push o manual<br/>en eks-gitops-app?}
    C -- no --> F([Fin: solo validación])
    C -- sí --> D[deploy<br/>runner bastion]
    D --> I[./installation.sh install<br/>EXPECTED_REVISION = github.sha]
    I --> A[Argo CD sincroniza el commit]
    A --> S[Job summary:<br/>URLs + código HTTP]
    D --> ST[./installation.sh status<br/>siempre]
```

**Por qué hace falta un runner self-hosted:** la API de Kubernetes (`:6443`) solo es accesible desde
dentro de la VPC, y los runners alojados por GitHub no la alcanzan. El job `deploy` corre en el
bastion (subred pública `subnet-02317cc49500f6b41`), que tiene `kubectl` y credenciales AWS.

---

## 2. Disparadores y protecciones

```yaml
on:
  push:
    branches: [eks-gitops-app, main]
  pull_request:
    branches: [eks-gitops-app, main]
  workflow_dispatch:

permissions:
  contents: read
```

Condición del job `deploy`:

```yaml
if: >-
  github.repository == 'andrs/eks-gitops-platform' &&
  github.event_name != 'pull_request' &&
  github.ref == 'refs/heads/eks-gitops-app'
```

| Protección | Efecto |
|---|---|
| `permissions: contents: read` | El `GITHUB_TOKEN` del workflow solo puede leer |
| `github.event_name != 'pull_request'` | Un PR nunca ejecuta `deploy` ni llega al runner del bastion |
| `github.repository == …` | Los forks no despliegan |
| `concurrency: deploy-ec2-kubeadm` (`cancel-in-progress: false`) | Los despliegues van en serie, sin cancelarse a medias |
| `environment: ec2-kubeadm` | Permite añadir revisores obligatorios o restricciones de rama en GitHub |
| `timeout-minutes: 45` | Límite del job |
| Aprobación de forks (`approval_policy: all_external_contributors`) | Configurada en el repositorio: los workflows de colaboradores externos requieren aprobación manual |

---

## 3. Job `validate`

| Paso | Comando / herramienta | Valida |
|---|---|---|
| Install kubeconform | `kubeconform v0.7.0` (release de GitHub) | — |
| Kustomize build + schema validation | `kubectl kustomize` de cada `kustomization.yaml` en `apps/`, `argocd/`, `clusters/`, `platform/`, más `bootstrap/*.yaml`; `kubeconform -strict -kubernetes-version 1.35.0` con esquemas por defecto y el catálogo de CRDs `datreeio/CRDs-catalog` | Sintaxis, *build* de overlays, esquema de recursos nativos y CRDs (`Application`, `ApplicationSet`, `AppProject`, `ExternalSecret`, `ClusterSecretStore`, `HTTPRoute`); `-strict` rechaza campos desconocidos |
| Helm template platform charts | `helm template` de `eks/aws-load-balancer-controller 3.7.1`, `external-secrets/external-secrets 2.15.0` y `aws-ebs-csi-driver 2.70.0` y `traefik/traefik 43.2.0` con cada archivo de values | Que los values sean válidos para cada chart |
| Shell syntax | `bash -n installation.sh` y `scripts/*.sh` | Sintaxis de los scripts |

Para reproducirlo en local (con acceso al clúster):

```bash
./scripts/validate.sh                  # kustomize build + kubectl --dry-run=client --validate=strict
DRY_RUN=server ./scripts/validate.sh   # dry-run en servidor
```

---

## 4. Job `deploy`

```yaml
deploy:
  needs: validate
  runs-on: [self-hosted, linux, ec2-kubeadm-deployer]
  environment:
    name: ec2-kubeadm
  steps:
    - uses: actions/checkout@v4
    - name: Deploy via ArgoCD (installation.sh)
      env:
        GIT_REPO_URL: https://github.com/${{ github.repository }}.git
        GIT_REVISION: eks-gitops-app
        EXPECTED_REVISION: ${{ github.sha }}
        WAIT_TIMEOUT: "1800"
      run: ./installation.sh install
    - name: Status
      if: always()
      run: ./installation.sh status
```

Qué ocurre en cada ejecución (`installation.sh` es idempotente, así que solo cambia lo que falte):

1. Comprueba herramientas, acceso al clúster e identidad AWS.
2. Reconcilia los prerrequisitos AWS y de red: `providerID`, IAM e instance profile, hop limit de
   IMDS, regla SG nodo-a-nodo, CoreDNS y el secreto de MongoDB.
3. Instala o actualiza Argo CD `v3.6.6`.
4. Verifica que la rama `eks-gitops-app` existe en el remoto.
5. Aplica `bootstrap/root-application-ec2-kubeadm.yaml` y fuerza un `refresh` de todas las
   `Application`.
6. **Espera** a que todas las `Application` estén `Synced/Healthy` y a que `demo-apps-root`,
   `eks-cluster-config`, `httpd-demo`, `pacman` y `guestbook` tengan
   `status.sync.revision == EXPECTED_REVISION`, es decir, el commit que disparó el workflow.
7. Escribe en el **Job summary** el hostname del NLB del Gateway y una tabla con la URL de cada app
   (`http://<nlb>/<app>/`) y su código HTTP.

Si se supera `WAIT_TIMEOUT` (1800 s), el job falla y muestra el estado de las `Application`.

---

## 5. Instalación del runner self-hosted (una sola vez, en el bastion)

1. En GitHub: **Settings → Actions → Runners → New self-hosted runner** (Linux x64). Copia el
   *registration token*, que es de un solo uso y caduca en 1 hora.
2. En el bastion, como usuario `ubuntu` (que tiene el `kubeconfig` y las credenciales AWS):

```bash
mkdir -p ~/actions-runner && cd ~/actions-runner
curl -sSfL https://github.com/actions/runner/releases/download/v2.339.0/actions-runner-linux-x64-2.339.0.tar.gz | tar xz
./config.sh --unattended \
  --url https://github.com/andrs/eks-gitops-platform \
  --token <REGISTRATION_TOKEN> \
  --name bastion-ec2-kubeadm \
  --labels ec2-kubeadm-deployer \
  --work _work
sudo ./svc.sh install ubuntu
sudo ./svc.sh start
```

3. Verifica que aparece como **Idle** en *Settings → Actions → Runners*:

```bash
sudo ./svc.sh status
```

> 🔒 El runner ejecuta los jobs con el `kubeconfig` y las credenciales AWS del usuario `ubuntu`.
> Mantenlo limitado a este repositorio, conserva la protección de PRs y forks, y considera reglas de
> protección en la rama `eks-gitops-app` y en el environment `ec2-kubeadm`.

---

## 6. Operación diaria

### Desplegar un cambio

```bash
git checkout -b feature/mi-cambio
# … editar manifiestos …
./scripts/validate.sh
git commit -am "Cambio X" && git push origin feature/mi-cambio
# Abrir PR contra eks-gitops-app → validate → merge → deploy automático
```

### Lanzar un despliegue manual

*Actions → validate-and-deploy → Run workflow → Branch: `eks-gitops-app`*. Con la API de GitHub:

```bash
curl -X POST -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" \
  https://api.github.com/repos/andrs/eks-gitops-platform/actions/workflows/deploy.yaml/dispatches \
  -d '{"ref":"eks-gitops-app"}'
```

### Ver el resultado

- **Job summary** del run: tabla `App | URL | HTTP`.
- Log del paso *Status*: salida de `./installation.sh status`.

### Rollback

```bash
git revert <sha> && git push origin eks-gitops-app   # validate + deploy del commit revertido
```

---

## 7. Solución de problemas

| Síntoma | Causa probable | Acción |
|---|---|---|
| `deploy` queda en *Queued* | No hay runner con la etiqueta `ec2-kubeadm-deployer` en línea | `sudo ./svc.sh status` en `~/actions-runner` |
| `deploy` se salta (*skipped*) | Evento `pull_request` o rama distinta de `eks-gitops-app` | Comportamiento esperado |
| `validate` falla en kubeconform | Campo desconocido o tipo inválido en un manifiesto | Corregir; reproducir con `./scripts/validate.sh` |
| `deploy` falla con `exit 2` | La rama no existe en `GIT_REPO_URL` | Publicar la rama |
| Timeout esperando `EXPECTED_REVISION` | Argo CD no ha leído el commit o la sync falla | `kubectl -n argocd get application <app> -o jsonpath='{.status.operationState.message}'` |
| No se crea el push run de una rama nueva | GitHub no siempre dispara `push` al crear una rama en un commit ya procesado | Usar *Run workflow* manual |
