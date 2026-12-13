# Persistencia de MongoDB en Pacman

> **Ámbito:** `mongo` en el namespace `pacman`, clúster kubeadm sobre EC2 (`eu-west-1a`). Los datos
> de este documento se obtuvieron del clúster y de AWS el 2026-12-13.

---

## 1. Resumen

Los datos de MongoDB (las puntuaciones de Pacman) viven en un **volumen EBS gp3 cifrado de 5 GiB**,
enlazado a un **PersistentVolumeClaim** (`mongo-storage`). El pod de MongoDB monta ese volumen en
`/data/db`. Si el pod se reinicia, se recrea o cambia de nodo dentro de la misma zona de disponibilidad,
los datos siguen ahí. Si se borra el PVC, **se borran también los datos**.

```mermaid
flowchart LR
    subgraph K8s["Kubernetes (namespace pacman)"]
        D["Deployment mongo<br/>strategy: Recreate"] --> P["Pod mongo-…"]
        P -->|"volumeMounts /data/db"| C["PVC mongo-storage<br/>5Gi · RWO"]
        C -->|"bound"| PV["PV pvc-7a57c0a0-…<br/>reclaimPolicy: Delete"]
        SC["StorageClass gp3<br/>ebs.csi.aws.com · WaitForFirstConsumer"] -.->|"crea el volumen"| PV
    end
    PV -->|"CSI attach"| EBS[("EBS vol-0f40b34bf6b5a60e5<br/>gp3 · 5 GiB · cifrado · eu-west-1a")]
    EBS -.->|"mkfs ext4 (1ª vez)"| FS["/dev/xvdaa montado en worker"]
```

---

## 2. Piezas y dónde están definidas

| Pieza | Fichero | Qué hace |
|---|---|---|
| Deployment `mongo` | `apps/pacman/base/mongodb-deployment.yaml` | Un pod, `strategy: Recreate`, monta `mongo-data` en `/data/db` |
| PVC `mongo-storage` | `apps/pacman/base/mongodb-pvc.yaml` (1Gi) y `apps/pacman/overlays/eks/mongodb-pvc-gp3-patch.yaml` (5Gi, `storageClassName: gp3`) | Pide el volumen |
| StorageClass `gp3` | `platform/cluster-config/storageclass-gp3.yaml` | Crea volúmenes EBS gp3 cifrados con el driver CSI |
| Driver EBS CSI | Application `aws-ebs-csi-driver` (chart `2.70.0`) | Crea, adjunta, formatea y monta el volumen |
| Script de primer arranque | `apps/pacman/base/mongodb-init-configmap.yaml` (`mongo-init`) | Crea el usuario de la app. Solo se ejecuta con `/data/db` vacío |

En el overlay de EC2 (`apps/pacman/overlays/ec2-kubeadm`) se hereda el patch de `eks`, así que el PVC
final pide **5Gi** con `gp3`. La base por sí sola pediría 1Gi y sin `storageClassName`.

---

## 3. Recorrido de la creación del volumen

1. Argo CD aplica el PVC. Como la StorageClass usa **`WaitForFirstConsumer`**, el PVC queda `Pending`
   hasta que un pod lo necesita.
2. El scheduler elige un nodo para el pod de `mongo` (aquí, `worker`).
3. El driver EBS CSI crea el volumen **en la zona de ese nodo** (`eu-west-1a`), cifrado con la clave
   gestionada `alias/aws/ebs`.
4. El volumen se adjunta a la instancia (`/dev/xvdaa`), se formatea como `ext4` (solo la primera vez) y se
   monta en el pod.
5. El PV `pvc-7a57c0a0-…` queda `Bound` al PVC `pacman/mongo-storage`.

`WaitForFirstConsumer` es necesario porque un volumen EBS solo puede adjuntarse a instancias de su
**misma zona**. Si el volumen se creara antes, el scheduler podría colocar el pod en otra zona donde no
puede montarse.

---

## 4. Qué ve MongoDB

- `/data/db` es el directorio de datos de `mongod`: `WiredTiger*.wt`, `journal/`, `diagnostic.data/`,
  `mongod.lock`.
- El arranque de la imagen `mongo:5.0` comprueba si `/data/db` está vacío:
  - **Vacío**: ejecuta `/docker-entrypoint-initdb.d/*`, o sea `mongo-init`, que crea el usuario `pacman`
    con `readWrite` sobre la base `pacman`. El usuario root se crea con `MONGO_INITDB_ROOT_*`.
  - **Con datos** (lo normal): no ejecuta el script. Por eso cambiar `mongo-init` no tiene efecto sobre
    una base existente.
- La variable `MONGO_LOG_VERBOSITY` (ConfigMap `mongo-config`) no altera los datos. Solo cambia el nivel
  de log.

Uso actual, medido en el pod: 302 MiB usados de 4.9 GiB disponibles (7 %).

---

## 5. Qué sobrevive a cada operación

| Operación | ¿Se conservan los datos? | Por qué |
|---|---|---|
| Reiniciar el pod (`kubectl delete pod`, crash) | ✅ | El PVC y el volumen son independientes del pod |
| Rollout del Deployment (cambio de imagen o de `mongo-config`) | ✅, con **parada** | `Recreate` para el pod antiguo antes de crear el nuevo, porque el volumen RWO solo admite un nodo |
| Reinicio de la instancia `worker` | ✅ | El volumen se vuelve a adjuntar en la misma AZ |
| Argo CD sincroniza la app | ✅ | No borra PVCs salvo que el recurso se quite de Git (`prune`) |
| Borrar la Application `pacman` en Argo CD | ❌ | El finalizador borra los recursos, incluido el PVC. El PV tiene `Delete`, así que el volumen EBS también se borra |
| `cleanup.sh` / `installation.sh uninstall` | ❌ | Borran el namespace `pacman` y con él el PVC |
| Cambiar la zona de los nodos | ❌ (sin migración) | Los EBS no pueden moverse entre AZ |
| Actualizar el secreto de MongoDB en Secrets Manager | ✅ | El usuario ya existe en la base; el script no se vuelve a ejecutar |

> ⚠️ **Hay que tenerlo en cuenta**: al ejecutar `cleanup.sh` (o reinstalar tras él), **las puntuaciones
> anteriores se pierden**. El volumen `vol-0ccf7992ccf66d63c` del PVC anterior se borró con ese proceso, y
> el actual (`vol-0f40b34bf6b5a60e5`) tiene 117 minutos de antigüedad. No hay copias de seguridad.

---

### 5.1 ¿En qué nodo vuelve a arrancar el pod?

El pod no vuelve necesariamente al mismo nodo: lo decide el scheduler. En este clúster, sin embargo, siempre
acaba en `worker`, por dos restricciones:

1. **Zona.** El PV tiene una `nodeAffinity` a `topology.kubernetes.io/zone: eu-west-1a`. Un EBS solo se
   puede adjuntar a instancias de su misma zona, así que solo los nodos de `eu-west-1a` son candidatos.
2. **Taint.** El nodo `cp` tiene el taint `node-role.kubernetes.io/control-plane`, y el pod de MongoDB no
   tiene tolerancia para él. El único nodo elegible es `worker`. El `VolumeAttachment` actual confirma que
   el volumen está adjunto a `worker`.

Consecuencias:

- **Con más workers en la misma zona**, el pod podría arrancar en cualquiera. El driver EBS CSI haría
  `detach` del nodo antiguo y `attach` al nuevo. Con `strategy: Recreate` el pod antiguo se borra antes, así
  que hay una parada mientras se desadjunta y vuelve a adjuntarse el volumen.
- **En otra zona no puede arrancar**: el volumen no se puede adjuntar allí.
- **Si `worker` falla**, el pod queda en `Pending` hasta que el nodo vuelva o se añada otro worker en
  `eu-west-1a`. Moverlo a `cp` exigiría quitar el taint o añadir una tolerancia, lo que no se recomienda.

## 6. Recuperación de datos

Por la política `Delete`, la única forma de conservar datos ante un borrado es hacer copias fuera del
volumen. Opciones, de menor a mayor esfuerzo:

1. **Cambiar la política a `Retain`** para la StorageClass de producción. Al borrar el PVC, el PV y el
   volumen EBS siguen existiendo, y se puede volver a enlazar manualmente. Requiere limpieza manual.
2. **`mongodump` periódico** a un bucket S3 cifrado (CronJob con una IAM role de solo escritura a ese
   prefijo). Restaurar con `mongorestore`.
3. **VolumeSnapshot** con el CSI driver de EBS (`VolumeSnapshotClass` + `VolumeSnapshot`). Copias
   puntuales del volumen completo, pero necesitan el CRD de snapshots instalado.

Para restaurar tras `mongodump`: crear el PVC vacío, dejar que el pod arranque (el script `mongo-init`
crea el usuario) y ejecutar `mongorestore` con las credenciales de root.

---

## 7. Límites de esta configuración

| Límite | Consecuencia | Mitigación posible |
|---|---|---|
| **1 réplica** y volumen RWO | Un único punto de fallo; el rollout tiene parada | Replica set de MongoDB (3 pods en zonas distintas) con un PVC por pod |
| **Una sola AZ** (`eu-west-1a`) | Si la zona cae, la base no está disponible | Dos o tres AZ, con un volumen por zona |
| **Sin copias de seguridad** | Un borrado o un fallo de disco pierde los datos | Ver §6 |
| **`reclaimPolicy: Delete`** | Un `kubectl delete pvc` o una sincronización con `prune` destruye el volumen | `Retain` en producción |
| **Sin snapshots** | No hay punto de restauración | `VolumeSnapshot` periódico |
| **PVC de 5Gi sin autoescalado** | Si se llena, hay que ampliarlo a mano | `allowVolumeExpansion: true` ya está activo: basta con subir `storage` en el PVC |
| **Cifrado con clave gestionada de AWS** | Correcto para la demo | Clave propia (KMS CMK) si se necesita control de rotación |

---

### 7.1 Riesgos de durabilidad

Los datos **no son permanentes**. El volumen sobrevive a reinicios de pods y nodos, pero puede perderse
o quedar inaccesible en estos casos:

| Riesgo | Efecto | Cubierto hoy |
|---|---|---|
| Borrado del PVC, de la Application o del namespace (`cleanup.sh`, `prune`, renombrar el PVC en Git) | Con `reclaimPolicy: Delete` se borra también el volumen EBS. **Es lo que ocurrió al ejecutar `cleanup.sh`** | ❌ |
| Fallo del volumen EBS | Pérdida de datos. Un gp3 tiene una durabilidad anual de alrededor del 99,8 %–99,9 %; la replicación es dentro de la zona | ❌ |
| Caída de la zona `eu-west-1a` | El volumen no está disponible mientras dure la caída; sus datos pueden seguir intactos | ❌ (una sola zona) |
| Corrupción por la aplicación o por una escritura errónea | La réplica del volumen copia también los bloques corruptos | ❌ |
| Reinicio brusco del pod o del nodo | `mongod` recupera la base desde su journal | ✅ |

Para reducir el riesgo, combinar estas medidas:

1. **`reclaimPolicy: Retain`** en la StorageClass de producción: un borrado del PVC no destruye el volumen.
2. **`mongodump` periódico** a un bucket S3 cifrado, con versionado activado.
3. **`VolumeSnapshot`** de EBS para copias puntuales del volumen completo.
4. **Varias zonas**, con un replica set de MongoDB (sección 7).

## 8. Verificación

```bash
# Estado del claim y del volumen
kubectl -n pacman get pvc mongo-storage
kubectl get pv -o custom-columns=NAME:.metadata.name,CAP:.spec.capacity.storage,RECLAIM:.spec.persistentVolumeReclaimPolicy,CLAIM:.spec.claimRef.name

# Ruta montada y espacio usado dentro del pod
kubectl -n pacman exec deploy/mongo -- df -h /data/db

# Volumen EBS real (ID en el spec del PV)
VOL=$(kubectl get pv -o jsonpath='{.items[0].spec.csi.volumeHandle}')
aws ec2 describe-volumes --volume-ids "$VOL" \
  --query 'Volumes[0].[VolumeId,Size,VolumeType,Encrypted,AvailabilityZone,State,Attachments[0].InstanceId]' --output table

# Prueba de persistencia: borrar el pod y comprobar que las puntuaciones siguen
kubectl -n pacman delete pod -l app=mongo
kubectl -n pacman wait --for=condition=Ready pod -l app=mongo --timeout=300s
curl -s -o /dev/null -w '%{http_code}\n' http://<nlb>/pacman/highscores/list
```

---

## 9. Resumen de lo observado

| Elemento | Valor |
|---|---|
| PVC | `pacman/mongo-storage` · `Bound` · 5Gi · `RWO` · `gp3` |
| PV | `pvc-7a57c0a0-56cf-40a2-bb63-75f368368995` · `Delete` |
| StorageClass | `gp3 (default)` · `ebs.csi.aws.com` · `Delete` · `WaitForFirstConsumer` · expansión permitida |
| Volumen EBS | `vol-0f40b34bf6b5a60e5` · 5 GiB · gp3 · cifrado · `eu-west-1a` · adjunto a `worker` (`/dev/xvdaa`) |
| Montaje en el pod | `/data/db` · `ext4` · 302 MiB usados |
