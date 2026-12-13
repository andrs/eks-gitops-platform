# Runner self-hosted de GitHub Actions en el bastion

> **Ámbito:** workflow `.github/workflows/deploy.yaml` del repositorio `andrs/eks-gitops-platform`,
> clúster kubeadm sobre EC2 (`eu-west-1`). Guía de instalación paso a paso:
> [`../github-actions.md`](../github-actions.md) §5.

---

## 1. Para qué se usa

El workflow tiene dos jobs, y cada uno corre en un sitio distinto:

| Job | Dónde corre | Qué hace | Por qué ahí |
|---|---|---|---|
| `validate` | Runner **hospedado por GitHub** (`ubuntu-latest`) | `kustomize build`, `kubeconform`, `helm template`, `bash -n` | No necesita acceso al clúster ni a AWS |
| `deploy` | Runner **self-hosted en el bastion** (`[self-hosted, linux, ec2-kubeadm-deployer]`) | `./installation.sh install` + `./installation.sh status` | Necesita llegar al API de Kubernetes y usar credenciales AWS |

El runner self-hosted es **el puente entre GitHub y la red privada**:

```mermaid
flowchart LR
    GH[GitHub Actions<br/>cola de jobs] <-- "HTTPS saliente (long-poll)<br/>el runner pregunta si hay trabajo" --> RN
    subgraph VPC["VPC vpc-0b3ae8c11f347fef6"]
        subgraph PUB["Subred pública"]
            RN["Bastion i-067cf6c86164721af<br/>runner ec2-kubeadm-deployer"]
        end
        subgraph PRIV["Subred privada"]
            API["API server kubeadm<br/>10.0.110.18:6443"]
        end
    end
    RN -->|kubectl| API
    RN -->|aws cli| AWS[(APIs AWS<br/>IAM · EC2 · ELB · Secrets Manager)]
```

Motivos:

1. **El API de Kubernetes es privado** (`10.0.110.18:6443`, subred privada; el SG solo admite
   `6443` desde la VPC). Un runner de GitHub en Internet no puede conectarse. El bastion sí.
2. **`installation.sh` necesita lo que tiene el bastion:** `kubectl` con el kubeconfig de
   administrador (`kubernetes-admin@kubernetes`), `aws` CLI con permisos IAM/EC2/ELB/Secrets Manager
   y las herramientas `curl`, `openssl`, `python3`, `git` y `envsubst`.
3. **Sin puertos de entrada:** el runner abre conexiones **salientes** HTTPS hacia GitHub y pregunta
   si hay trabajo. No hay que abrir nada en el security group del bastion.
4. **No se guardan credenciales en GitHub:** ni kubeconfig ni claves AWS en *secrets* del repo. Las
   credenciales se quedan en el bastion.

---

## 2. Qué ejecuta exactamente

Solo en **push** (o `workflow_dispatch`) a la rama **`eks-gitops-app`** del repo
`andrs/eks-gitops-platform`. Nunca en *pull requests* ni *forks* (condición `if:` del job):

```yaml
deploy:
  needs: validate
  if: github.repository == 'andrs/eks-gitops-platform' &&
      github.event_name != 'pull_request' &&
      github.ref == 'refs/heads/eks-gitops-app'
  runs-on: [self-hosted, linux, ec2-kubeadm-deployer]
  environment: { name: ec2-kubeadm }
  concurrency: { group: deploy-ec2-kubeadm, cancel-in-progress: false }
  timeout-minutes: 45
  steps:
    - uses: actions/checkout@v4
    - run: ./installation.sh install      # EXPECTED_REVISION=${{ github.sha }}
    - run: ./installation.sh status
```

| Paso | Efecto |
|---|---|
| `checkout` | Copia del commit en `_work/` del runner |
| `installation.sh install` | Prerrequisitos AWS, Argo CD, root app y **espera a que Argo CD despliegue ese mismo commit** (`EXPECTED_REVISION`). Corrige solo los problemas de reinstalación (secreto pendiente de borrado, CA del webhook, syncs atascados) |
| `installation.sh status` | Estado de las `Application` y URLs. También se publican en el *Job summary* (`GITHUB_STEP_SUMMARY`) |

- **`concurrency`**: nunca hay dos despliegues a la vez; el segundo espera.
- **`environment: ec2-kubeadm`**: permite exigir aprobación manual o restringir ramas desde
  *Settings → Environments*.
- **Push a `main`**: solo corre `validate`; `deploy` aparece como *skipped*.

> El runner **no** sustituye a Argo CD. Argo CD sigue aplicando los cambios desde Git (*pull*). El
> runner solo garantiza la infraestructura previa (idempotente) y espera a que el commit esté
> desplegado, para que el *check* de GitHub refleje el resultado real.

---

## 3. Estado actual (verificado el 2026-12-13)

| Comprobación | Resultado |
|---|---|
| Proceso `Runner.Listener` en el bastion (`ip-10-0-10-69`, `i-067cf6c86164721af`) | ❌ No hay ninguno |
| Servicio systemd `actions.runner.*` | ❌ No existe |
| Directorio con `.runner` (búsqueda como root en todo el disco) | ❌ No existe |
| Contenedor Docker de runner | ❌ No hay Docker |
| Job `deploy` del run `49118492788` (rama `eks-gitops-app`, commit `fa68584`) | ⏳ `pending` desde 13:58 UTC: **ningún runner con la etiqueta `ec2-kubeadm-deployer` lo ha recogido** |
| Jobs `deploy` de pushes a `main` | `skipped` (comportamiento esperado) |

**Conclusión:** en este bastion no hay ningún runner registrado ni en ejecución. Si en GitHub
(*Settings → Actions → Runners*) aparece un runner *Idle*, está en **otra máquina** o tiene
**otras etiquetas**. En ese caso no recogerá este job, salvo que tenga exactamente las etiquetas
`self-hosted`, `linux` y `ec2-kubeadm-deployer`, y además llegue al API privado del clúster.

Hasta que haya runner, los despliegues se hacen a mano en el bastion con `./installation.sh install`,
que es exactamente lo que haría el job.

---

## 4. Cómo comprobarlo

```bash
# En el bastion: proceso y servicio
pgrep -af Runner.Listener
systemctl list-units --all | grep actions.runner

# Configuración del runner (nombre y URL del repo)
cat ~/actions-runner/.runner

# Desde cualquier sitio (repo público): estado del último job deploy
RID=$(curl -s "https://api.github.com/repos/andrs/eks-gitops-platform/actions/runs?branch=eks-gitops-app&per_page=1" \
      | python3 -c 'import json,sys;print(json.load(sys.stdin)["workflow_runs"][0]["id"])')
curl -s "https://api.github.com/repos/andrs/eks-gitops-platform/actions/runs/$RID/jobs" \
  | python3 -c 'import json,sys;[print(j["name"],j["status"],j["conclusion"],j["runner_name"]) for j in json.load(sys.stdin)["jobs"]]'
```

`runner_name` muestra qué runner ejecutó el job. Si es `None` con estado `queued`/`pending`, nadie
lo ha recogido.

---

## 5. Instalación (resumen)

En el bastion, como `ubuntu` (que ya tiene `kubectl` y `aws` configurados). El token de registro
se obtiene en *Settings → Actions → Runners → New self-hosted runner* y caduca en 1 hora:

```bash
mkdir -p ~/actions-runner && cd ~/actions-runner
# Descargar la versión que indica GitHub en esa misma página y descomprimir
./config.sh --url https://github.com/andrs/eks-gitops-platform \
            --token <REGISTRATION_TOKEN> \
            --name bastion-ec2-kubeadm \
            --labels ec2-kubeadm-deployer \
            --unattended
sudo ./svc.sh install ubuntu     # servicio systemd con el usuario ubuntu
sudo ./svc.sh start
```

Después, relanzar el job pendiente (*Re-run jobs*) o hacer push a `eks-gitops-app`.
Desinstalar: `sudo ./svc.sh stop && sudo ./svc.sh uninstall && ./config.sh remove --token <TOKEN>`.

---

## 6. Seguridad

| Riesgo | Mitigación aplicada / recomendada |
|---|---|
| Un runner self-hosted en un **repo público** ejecuta código de terceros | El job solo corre en `push`/`workflow_dispatch` a `eks-gitops-app` del repo original, nunca en `pull_request` ni forks. Recomendado: *Settings → Actions → Fork pull request workflows* → requerir aprobación |
| El runner tiene permisos de administrador del clúster y de AWS | Protege la rama `eks-gitops-app` (solo push de mantenedores) y añade *required reviewers* al environment `ec2-kubeadm` |
| Credenciales en el disco del bastion | Están en `~/.kube/config` y en el perfil AWS del usuario `ubuntu`. No se suben a GitHub. El `GITHUB_TOKEN` del job es de solo lectura (`permissions: contents: read`) |
| Restos entre ejecuciones | El checkout se hace en `~/actions-runner/_work`. `installation.sh` es idempotente, así que repetir un job no duplica recursos |
| Datos sensibles en los logs públicos | Los logs de Actions de un repo público son públicos. `installation.sh` enmascara el ID de cuenta AWS con `::add-mask::` cuando corre en Actions (`GITHUB_ACTIONS`): aparece como `***` |
