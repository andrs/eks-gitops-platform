# Componentes AWS de la solución

> **Ámbito:** despliegue actual de la rama `eks-gitops-app`: clúster Kubernetes (kubeadm) sobre
> instancias EC2 en `eu-west-1`, VPC `vpc-0b3ae8c11f347fef6`. Inventario verificado contra la cuenta
> AWS. Por seguridad, los ARN se muestran sin el ID de cuenta (`<account>`).

---

## 1. Resumen

```mermaid
flowchart LR
    U([Internet]) --> IGW[Internet Gateway]
    IGW --> NLB{{"Elastic Load Balancing<br/>NLB k8s-traefik-traefik-1fa30eb72b"}}
    subgraph VPC["Amazon VPC vpc-0b3ae8c11f347fef6"]
        subgraph PUB["Subred pública subnet-02317cc49500f6b41 (eu-west-1a)"]
            NLB
            BAS[EC2 bastion<br/>i-067cf6c86164721af]
            NAT[NAT Gateway<br/>nat-0ac30c5d534d5ec26]
        end
        subgraph PRIV["Subred privada subnet-0ff80fd89aa8ae9cd (eu-west-1a)"]
            CP[EC2 control-plane<br/>i-0d12eb1b7c6bcc2f6]
            WK[EC2 worker<br/>i-07003087f1d840ef9]
        end
        S3E[VPC endpoint S3 · Gateway]
    end
    NLB -->|TCP 31320| WK
    WK --> EBS[(EBS gp3 5 GiB<br/>vol-0f40b34bf6b5a60e5)]
    CP & WK -->|salida| NAT --> IGW
    CP & WK -.->|IMDS · instance profile| IAM[IAM ec2-kubeadm-node-role]
    IAM -.-> STS[AWS STS]
    WK -.->|GetSecretValue| SM[(Secrets Manager<br/>eks-gitops-app/pacman/mongodb)]
    EBS -.-> KMS[KMS alias/aws/ebs]
    SM -.-> KMS2[KMS alias/aws/secretsmanager]
```

| # | Servicio AWS | Componentes | Origen |
|---|---|---|---|
| 1 | Amazon EC2 (cómputo) | 3 instancias: control-plane, worker y bastion | Existente |
| 2 | Amazon VPC (red) | VPC, 2 subredes, Internet Gateway, NAT Gateway, tablas de rutas, endpoint S3 | Existente |
| 3 | Security Groups | SG de nodos (+ regla nodo-a-nodo) y 2 SG del NLB | Existente / `installation.sh` / AWS LB Controller |
| 4 | Elastic Load Balancing | 1 Network Load Balancer, 1 listener, 1 target group | AWS Load Balancer Controller |
| 5 | Amazon EBS | Volumen gp3 de MongoDB + volúmenes raíz de los nodos | EBS CSI Driver / existente |
| 6 | AWS IAM | Rol, instance profile y 3 políticas | `installation.sh` |
| 7 | AWS Secrets Manager | Secreto de credenciales de MongoDB | `installation.sh` |
| 8 | AWS KMS | Claves gestionadas por AWS para EBS y Secrets Manager | Gestionadas por AWS |
| 9 | AWS STS | Credenciales temporales del instance profile | Servicio implícito |
| 10 | EC2 Instance Metadata Service (IMDSv2) | Región, VPC, identidad de instancia y credenciales para los pods | Servicio de la instancia (hop limit ajustado) |
| 11 | Amazon Route 53 Resolver (Amazon DNS) | DNS de la VPC (`169.254.169.253`) usado por CoreDNS | Servicio de la VPC |

---

## 2. Cómputo: Amazon EC2

| Instancia | ID | Tipo | IP privada | Subred | Rol en la solución | Instance profile |
|---|---|---|---|---|---|---|
| `Master k8s-instance` | `i-0d12eb1b7c6bcc2f6` | `t2.xlarge` | `10.0.110.18` | privada | Control-plane kubeadm (API server `:6443`, etcd, CoreDNS) | `ec2-kubeadm-node-role` |
| `Worker k8s-instanceWorker` | `i-07003087f1d840ef9` | `t2.xlarge` | `10.0.110.108` | privada | Ejecuta Argo CD, controladores, Traefik y las aplicaciones. Único destino del NLB | `ec2-kubeadm-node-role` |
| `Datashare Bastion Instance` | `i-067cf6c86164721af` | `t2.xlarge` | `10.0.10.69` | pública | Administración (`kubectl`, `aws`), ejecuta `installation.sh` y el runner self-hosted de GitHub Actions | — (credenciales IAM de usuario) |

Ajustes aplicados por `installation.sh` a los nodos del clúster:

| Ajuste | Valor | Motivo |
|---|---|---|
| Instance profile | `ec2-kubeadm-node-role` | Credenciales AWS para los controladores (no hay IRSA en kubeadm) |
| `HttpPutResponseHopLimit` (IMDSv2) | `2` → `3` | Los pods (detrás de Cilium) deben poder obtener el token IMDSv2 |
| `spec.providerID` (Kubernetes) | `aws:///eu-west-1a/<instance-id>` | El AWS LB Controller identifica así las instancias destino |

---

## 3. Red: Amazon VPC

| Componente | ID | Detalle | Uso |
|---|---|---|---|
| VPC | `vpc-0b3ae8c11f347fef6` | `10.0.0.0/16` | Red de toda la solución |
| Subred pública | `subnet-02317cc49500f6b41` | `10.0.10.0/24`, `eu-west-1a` | NLB, bastion y NAT Gateway |
| Subred privada | `subnet-0ff80fd89aa8ae9cd` | `10.0.110.0/24`, `eu-west-1a` | Nodos del clúster |
| Internet Gateway | `igw-069bbed6532cea524` | Ruta `0.0.0.0/0` de la subred pública | Entrada pública al NLB y salida del bastion |
| NAT Gateway | `nat-0ac30c5d534d5ec26` | En la subred pública | Salida a Internet de los nodos (imágenes, charts Helm, GitHub, APIs AWS) |
| Tabla de rutas pública | `rtb-0d4bbf39917268a3a` | `0.0.0.0/0` → IGW | Subred pública |
| Tabla de rutas privada | `rtb-0e6aa71a334df87e2` | `0.0.0.0/0` → NAT, endpoint S3 | Subred privada |
| VPC endpoint (Gateway) | `vpce-0da5439103252fa24` | `com.amazonaws.eu-west-1.s3` | Tráfico S3 privado desde la subred privada |
| Amazon DNS | `169.254.169.253` | Resolver de la VPC (dirección link-local) | *Upstream* de CoreDNS. El `10.0.0.2` se solapa con el CIDR de pods de Cilium |

> No se crearon ni modificaron subredes, tablas de rutas ni gateways: la solución usa la red
> existente.

---

## 4. Seguridad de red: Security Groups

| Security Group | ID | Creado por | Función |
|---|---|---|---|
| `k8s-instance-sg` | `sg-05cd02b12c3b34c7d` | Existente | SG de los nodos. Permite `6443` y `22` desde la VPC |
| └ Regla nodo-a-nodo | `sgr-004ac599251bcb007` | `installation.sh` | Todo el tráfico **entre miembros del mismo SG**: kubelet `10250`, Cilium VXLAN `8472/udp`, DNS, webhooks |
| `k8s-traefik-traefik-91cfbde1f7` | `sg-0cbad62e03b0b983b` | AWS LB Controller | SG *frontend* del NLB: admite TCP `80` desde Internet |
| `k8s-traffic-ec2kubeadm-78cedfbb5c` | `sg-01b37b7480ad3ff5d` | AWS LB Controller | SG *backend* compartido: el controlador añade reglas en el SG de nodos para que el NLB alcance el NodePort |

---

## 5. Balanceo: Elastic Load Balancing

| Componente | Valor |
|---|---|
| Tipo | **Network Load Balancer** (`network`) |
| Nombre | `k8s-traefik-traefik-1fa30eb72b` |
| DNS | `k8s-traefik-traefik-1fa30eb72b-1371d21b6cfe83e2.elb.eu-west-1.amazonaws.com` |
| Esquema | `internet-facing` |
| Subred | `subnet-02317cc49500f6b41` (única AZ: `eu-west-1a`) |
| Listener | `TCP :80` |
| Target group | `k8s-traefik-traefik-b2b78d24bd`, `TCP :31320`, `target-type: instance`, health check `TCP` |
| Destino registrado | `i-07003087f1d840ef9:31320` (worker), `healthy` |
| Gestionado por | AWS Load Balancer Controller (chart `3.7.1`) a partir del `Service traefik/traefik` |
| Etiquetas | `app=traefik-gateway`, `project=eks-gitops-app`, `managed-by=argocd`, `gitops-repo=eks-gitops-platform`, `elbv2.k8s.aws/cluster=ec2-kubeadm` |

Es el **único** balanceador de la solución: las tres aplicaciones entran por él y Traefik las separa
por ruta (Gateway API `HTTPRoute`). Ver [`gateway-api-traefik-nlb.md`](gateway-api-traefik-nlb.md)
para la decisión NLB vs ALB.

---

## 6. Almacenamiento: Amazon EBS

| Volumen | ID | Tipo | Tamaño | Cifrado | Adjunto a | Origen |
|---|---|---|---|---|---|---|
| Datos de MongoDB (PVC `pacman/mongo-storage`) | `vol-0f40b34bf6b5a60e5` | `gp3` | 5 GiB | Sí (`alias/aws/ebs`) | worker, `/dev/xvdaa` | EBS CSI Driver (`StorageClass gp3`, `WaitForFirstConsumer`) |
| Raíz control-plane | `vol-0bcbaf62afb979e49` | `gp3` | 100 GiB | — | control-plane, `/dev/sda1` | Existente |
| Raíz worker | `vol-01ef10e9627751de0` | `gp3` | 100 GiB | — | worker, `/dev/sda1` | Existente |

- El volumen de MongoDB se crea y adjunta dinámicamente (EBS CSI Driver `2.70.0`, `ebs.csi.aws.com`).
- `reclaimPolicy: Delete`: se elimina en AWS al borrar el PVC (por ejemplo, con
  `./installation.sh uninstall`).
- Etiquetas: `project=eks-gitops-app`, `kubernetes.io/created-for/pvc/name=mongo-storage` y el
  identificador de clúster `ec2-kubeadm`.

---

## 7. Identidad y permisos: AWS IAM

| Recurso IAM | Nombre | Contenido |
|---|---|---|
| Rol | `ec2-kubeadm-node-role` | *Trust policy*: `ec2.amazonaws.com` |
| Instance profile | `ec2-kubeadm-node-role` | Asociado a control-plane y worker |
| Política gestionada por el cliente | `ec2-kubeadm-AWSLoadBalancerControllerIAMPolicy` | Política oficial del AWS Load Balancer Controller v3.7.1 (`infra/iam/aws-load-balancer-controller-policy.json`): ELBv2, EC2 (SG, subredes, ENI), etc. |
| Política gestionada por el cliente | `ec2-kubeadm-ExternalSecretsIAMPolicy` | `secretsmanager:GetSecretValue`, `DescribeSecret`, `ListSecretVersionIds` sobre `arn:aws:secretsmanager:eu-west-1:<account>:secret:eks-gitops-app/*` (`infra/iam/external-secrets-policy.json`) |
| Política gestionada por AWS | `AmazonEBSCSIDriverPolicy` | Crear, adjuntar, etiquetar y borrar volúmenes EBS y snapshots |

Quién la usa (vía IMDS → STS):

| Consumidor | Namespace | APIs AWS |
|---|---|---|
| AWS Load Balancer Controller | `kube-system` | Elastic Load Balancing v2, EC2 |
| Amazon EBS CSI Driver | `kube-system` | EC2 (volúmenes, attach/detach) |
| External Secrets Operator | `external-secrets` | Secrets Manager |

> 🔒 Sin IRSA (no hay emisor OIDC de EKS), el instance profile es accesible para cualquier pod de
> los nodos. Las aplicaciones de demo no lo usan, pero no hay aislamiento por pod.

---

## 8. Secretos: AWS Secrets Manager

| Campo | Valor |
|---|---|
| Nombre | `eks-gitops-app/pacman/mongodb` |
| Región | `eu-west-1` |
| Formato | JSON: `root-username`, `root-password`, `username`, `password` |
| Creado por | `installation.sh` (contraseñas aleatorias con `openssl rand -hex 16`) |
| Cifrado | `alias/aws/secretsmanager` (clave KMS gestionada por AWS) |
| Consumido por | External Secrets Operator → `ClusterSecretStore aws-secrets-manager` → `ExternalSecret pacman/pacman-mongodb` → `Secret pacman-mongodb` (refresco cada 1 h) |
| Borrado | `./installation.sh uninstall` lo programa para borrado con 7 días de recuperación |

---

## 9. Servicios de soporte

| Servicio | Uso en la solución |
|---|---|
| **AWS KMS** | `alias/aws/ebs` cifra el volumen de MongoDB (`encrypted: "true"` en el `StorageClass`). `alias/aws/secretsmanager` cifra el secreto. Ambas son claves gestionadas por AWS, sin coste ni rotación manual |
| **AWS STS** | Emite las credenciales temporales del rol `ec2-kubeadm-node-role` que IMDS entrega a los pods |
| **IMDSv2** | El AWS LB Controller y el EBS CSI Driver obtienen de aquí región, VPC, ID de instancia y AZ. Requiere hop limit `3` |
| **Amazon DNS** | Resolución externa del clúster (GitHub, registros de imágenes, endpoints AWS) vía `169.254.169.253` |
| **Amazon S3** (endpoint Gateway) | Ya existía en la VPC y da acceso privado a S3 desde la subred privada. La solución no lo usa directamente |

---

## 10. Componentes referenciados pero NO desplegados

El repositorio incluye un diseño alternativo para Amazon EKS (`apps/*/overlays/eks`, `argocd/`,
`platform/helm-values/*.yaml`) que usaría estos servicios. **No están desplegados** en el entorno
actual:

| Componente | Dónde aparece | Motivo de no usarlo |
|---|---|---|
| Amazon EKS | Diseño de referencia (`bootstrap/root-application.yaml`) | El clúster actual es kubeadm sobre EC2 |
| Application Load Balancer | `Ingress` `ingressClassName: alb` en `overlays/eks` | Requiere 2 AZ, y solo hay una subred pública |
| AWS Certificate Manager (ACM) | Anotación `certificate-arn` (placeholder) | No hay dominio ni certificado |
| IAM OIDC provider / IRSA | `eks.amazonaws.com/role-arn` en los values EKS | No hay emisor OIDC en kubeadm |
| Add-on gestionado `aws-ebs-csi-driver` | Prerrequisito del diseño EKS | En EC2 se instala por Helm desde Argo CD |
| Route 53 | Registros DNS de los hosts (diseño EKS) | Se accede por el hostname del NLB |

---

## 11. Comandos de inventario

```bash
# EC2 del clúster y su instance profile
aws ec2 describe-instances --instance-ids i-0d12eb1b7c6bcc2f6 i-07003087f1d840ef9 \
  --query 'Reservations[].Instances[].[InstanceId,InstanceType,PrivateIpAddress,IamInstanceProfile.Arn,MetadataOptions.HttpPutResponseHopLimit]' --output table

# NLB, listener, target group y salud de destinos
aws elbv2 describe-load-balancers --names k8s-traefik-traefik-1fa30eb72b --output table
TG=$(aws elbv2 describe-target-groups --names k8s-traefik-traefik-b2b78d24bd --query 'TargetGroups[0].TargetGroupArn' --output text)
aws elbv2 describe-target-health --target-group-arn "$TG" --output table

# Volumen EBS de MongoDB
aws ec2 describe-volumes --filters Name=tag:kubernetes.io/created-for/pvc/name,Values=mongo-storage --output table

# IAM
aws iam list-attached-role-policies --role-name ec2-kubeadm-node-role --output table

# Secreto
aws secretsmanager describe-secret --secret-id eks-gitops-app/pacman/mongodb --output table

# Todo lo etiquetado por la solución
aws resourcegroupstaggingapi get-resources --tag-filters Key=project,Values=eks-gitops-app \
  --query 'ResourceTagMappingList[].ResourceARN' --output table
```
