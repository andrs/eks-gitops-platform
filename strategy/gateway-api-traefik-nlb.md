# Gateway API, Traefik y AWS Load Balancer Controller: relación y decisión NLB vs ALB

> **Ámbito:** rama `eks-gitops-app`, clúster Kubernetes (kubeadm) sobre instancias EC2 en
> `vpc-0b3ae8c11f347fef6` (`eu-west-1`). Complementa [`arquitectura.md`](arquitectura.md) §6 y
> [`despliegue.md`](despliegue.md) §6.

---

## 1. Resumen

| Pieza | Qué es | Qué hace aquí | Capa |
|---|---|---|---|
| **Gateway API (CRDs v1.7.0)** | Una **especificación** de Kubernetes: solo tipos de objeto (CRDs), sin código | Define `GatewayClass`, `Gateway` y `HTTPRoute`, el lenguaje con el que se declara el enrutado | Contrato / API |
| **Traefik v3.8.1** | Un **controlador + proxy** que implementa Gateway API | Lee esos objetos y enruta cada petición HTTP a la aplicación correcta | L7 (HTTP), dentro del clúster |
| **AWS Load Balancer Controller** | Un **controlador** que crea balanceadores en AWS | Crea y mantiene el **NLB** delante de Traefik (target groups, nodos destino, security groups) | L4 (TCP), en AWS |

En una frase: **Gateway API dice *qué* enrutar, Traefik *hace* el enrutado y el AWS Load Balancer
Controller *trae* el tráfico de Internet hasta Traefik.**

---

## 2. Cómo se relacionan

### 2.1 Cadena de una petición

```mermaid
flowchart LR
    C([Cliente]) -->|"TCP :80"| NLB
    subgraph AWS["AWS (lo gestiona el AWS Load Balancer Controller)"]
        NLB{{"NLB k8s-traefik-traefik-…<br/>internet-facing · 1 subred"}}
    end
    subgraph K8S["Clúster (EC2)"]
        NP["NodePort 31571<br/>(nodo worker)"] --> KP[kube-proxy]
        KP --> TR["Pod Traefik :8000<br/>(implementación de Gateway API)"]
        TR -->|"Gateway public-gateway<br/>listener web"| RT{"HTTPRoute<br/>¿qué prefijo?"}
        RT -->|"/httpd-demo/*"| A1[Service httpd-demo:8080]
        RT -->|"/pacman/*"| A2[Service pacman:8080]
        RT -->|"/guestbook/*"| A3[Service guestbook:8080]
    end
    NLB -->|"target-type instance"| NP
```

1. El **NLB** recibe la conexión TCP en el puerto 80. No inspecciona HTTP: reenvía bytes a un nodo
   registrado, en el NodePort `31571` del `Service traefik/traefik`.
2. `kube-proxy` entrega la conexión a un pod de **Traefik** (puerto `8000`, entrypoint `web`).
3. Traefik lee la petición HTTP y la compara con los **`HTTPRoute`** adjuntos al `Gateway
   public-gateway`: redirige `/pacman` → `/pacman/` y reescribe `/pacman/x` → `/x`.
4. Traefik envía la petición al `Service` de la aplicación y este a sus pods.

### 2.2 Quién crea qué

```mermaid
flowchart TD
    GIT[(Git: eks-gitops-app)] --> ARGO[Argo CD]
    ARGO -->|"wave -15 · Application gateway-api-crds"| CRDS["CRDs Gateway API v1.7.0<br/>GatewayClass · Gateway · HTTPRoute …"]
    ARGO -->|"wave -10 · Application aws-load-balancer-controller"| LBC[AWS Load Balancer Controller]
    ARGO -->|"wave -8 · Application traefik (Helm)"| TRF["Traefik + GatewayClass traefik<br/>+ Gateway public-gateway<br/>+ Service traefik (LoadBalancer)"]
    ARGO -->|"wave 10 · ApplicationSet"| RT["HTTPRoute httpd-demo · pacman · guestbook"]
    CRDS -.->|"tipos que usan"| TRF & RT
    TRF -->|"Service type LoadBalancer<br/>loadBalancerClass service.k8s.aws/nlb"| LBC
    LBC -->|"API ELBv2/EC2<br/>(instance profile)"| NLB{{NLB en AWS}}
    RT -->|"parentRefs"| TRF
```

| Objeto | Lo declara | Lo consume | Archivo |
|---|---|---|---|
| CRDs `gateway.networking.k8s.io` v1.7.0 | Argo CD (`gateway-api-crds`) | API server, Traefik | `platform/gateway-api/standard-install-v1.7.0.yaml` |
| `GatewayClass traefik` | Chart Traefik | Traefik (`controllerName: traefik.io/gateway-controller`) | `platform/helm-values/ec2-kubeadm/traefik.yaml` (`gatewayClass`) |
| `Gateway public-gateway` | Chart Traefik | Traefik | mismo archivo (`gateway`) |
| `HTTPRoute <app>` | Cada aplicación | Traefik | `apps/<app>/overlays/ec2-kubeadm/httproute.yaml` |
| `Service traefik/traefik` (`LoadBalancer`) | Chart Traefik | **AWS Load Balancer Controller** | mismo archivo de values (`service`) |
| NLB, target group, listeners, security groups | AWS Load Balancer Controller | AWS | — (generados) |

### 2.3 El punto de unión: el `Service` de Traefik

Traefik y el AWS Load Balancer Controller **no se hablan directamente**. Se conectan a través de un
objeto estándar, el `Service traefik/traefik`:

```yaml
spec:
  type: LoadBalancer
  loadBalancerClass: service.k8s.aws/nlb          # "este Service lo gestiona el AWS LB Controller"
metadata:
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-type: external
    service.beta.kubernetes.io/aws-load-balancer-scheme: internet-facing
    service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: instance
    service.beta.kubernetes.io/aws-load-balancer-subnets: subnet-02317cc49500f6b41
```

El AWS LB Controller ve `loadBalancerClass: service.k8s.aws/nlb`, crea el NLB en la subred indicada
y registra como destino el NodePort de los nodos (identificados por `spec.providerID`). Escribe el
hostname del NLB en `status.loadBalancer` del Service. Traefik lo copia a `status.addresses` del
`Gateway public-gateway`, y así `kubectl get gateway` muestra la dirección pública.

### 2.4 Por qué Gateway API y no `Ingress`

| Aspecto | `Ingress` | Gateway API |
|---|---|---|
| Separación de roles | Un solo objeto mezcla infraestructura y rutas | `GatewayClass`/`Gateway` (plataforma) separados de `HTTPRoute` (cada app) |
| Rutas entre namespaces | No estándar | `parentRefs` a un Gateway de otro namespace, con permiso explícito (`allowedRoutes`) |
| Reescrituras y redirecciones | Anotaciones propias de cada controlador | Filtros estándar `URLRewrite` y `RequestRedirect` |
| Portabilidad | Depende de anotaciones del proveedor | Los `HTTPRoute` funcionan igual con otra implementación (Envoy Gateway, Cilium, AWS LB Controller…) |
| Estado | Mínimo | Condiciones `Accepted`, `ResolvedRefs`, `Programmed` |

Con Gateway API, cada equipo de aplicación solo escribe su `HTTPRoute` en su namespace. La plataforma
controla el punto de entrada (`Gateway`) y quién puede usarlo (etiqueta `gateway-access: public`).

### 2.5 Por qué Gateway API v1.7.0 y Traefik v3.8.1

- Traefik v3.8.1 (chart `43.2.0`) está compilado contra `sigs.k8s.io/gateway-api v1.7.0`. Instalar
  exactamente esa versión de los CRDs evita incompatibilidades de esquema entre lo que Traefik espera
  y lo que acepta el API server.
- El chart de Traefik **no** incluye los CRDs de Gateway API, por eso se vendorizan en
  `platform/gateway-api/` y los instala una `Application` propia en una wave anterior (`-15`).
- Los CRDs llevan `prune: false`: borrarlos eliminaría todos los `Gateway` y `HTTPRoute` del clúster.

---

## 3. ¿Por qué un Network Load Balancer (NLB) y no un Application Load Balancer (ALB)?

### 3.1 Motivo principal: el ALB exige dos zonas de disponibilidad

| Requisito | ALB | NLB | Entorno actual |
|---|---|---|---|
| Subredes mínimas | **2, en AZ distintas** | **1** | Solo hay **una** subred pública utilizable: `subnet-02317cc49500f6b41` (`eu-west-1a`) |

- La VPC tiene otra subred llamada *"Public Subnet1b"*, pero no está asociada a la tabla de rutas con
  Internet Gateway, así que no es pública en la práctica.
- Se indicó usar **exclusivamente** la subred pública del bastion. No se crearon subredes nuevas ni se
  modificó el enrutamiento de la VPC.
- Con una sola AZ, AWS no permite crear un ALB. El NLB sí se puede crear en una única subred, y así
  está desplegado (`k8s-traefik-traefik-c6348a3ec5`, tipo `network`, subred
  `subnet-02317cc49500f6b41`).

### 3.2 Motivo de diseño: el L7 ya lo hace Traefik

Aunque hubiera dos AZ, poner un ALB delante de Traefik duplicaría la capa 7:

```text
ALB (L7: reglas por host/ruta)  →  Traefik (L7: HTTPRoute)  →  apps     ← dos motores de enrutado
NLB (L4: solo TCP)              →  Traefik (L7: HTTPRoute)  →  apps     ← un único motor de enrutado
```

- Con el NLB, **toda la lógica HTTP vive en Kubernetes** (`HTTPRoute` en Git, revisada por PR y
  aplicada por Argo CD). Añadir o cambiar una ruta no toca AWS: Traefik recarga en segundos y el NLB
  no cambia.
- Con un ALB habría que mantener las reglas en dos sitios o dejar el ALB como simple "tubo", y para
  eso el NLB es más simple y barato.

### 3.3 Motivos técnicos adicionales

| Aspecto | Detalle |
|---|---|
| **Red de pods no enrutable** | El CNI es Cilium en modo VXLAN: las IP de pod no existen en la VPC. Un balanceador no puede usar `target-type: ip`; hay que usar `instance` (NodePort). El NLB con `instance` es el patrón más directo |
| **Un solo balanceador** | Antes había 3 NLB (uno por app). Ahora hay **1** para todas, con el ahorro de coste correspondiente y un único hostname |
| **Gateway API del propio AWS LB Controller** | El controlador (chart `3.7.1`) tiene modo Gateway API (`featureGates` `ALBGatewayAPI` / `NLBGatewayAPI`, desactivados aquí). Su modo HTTP (`HTTPRoute`) crea un **ALB**, con la misma restricción de 2 AZ. Su modo NLB solo admite rutas L4 (`TCPRoute`/`UDPRoute`/`TLSRoute`), sin enrutado por ruta HTTP. Por eso el L7 lo implementa Traefik y el AWS LB Controller se usa solo para el NLB |
| **Latencia y escalado** | El NLB trabaja en L4, sin pre-calentamiento y con IP estática por AZ |

### 3.4 Lo que se pierde al no usar ALB (y cómo se compensa)

| Capacidad del ALB | Situación con NLB + Traefik |
|---|---|
| Enrutado por host/ruta en AWS | Lo hace Traefik con `HTTPRoute` |
| Redirecciones / reescrituras | Filtros `RequestRedirect` y `URLRewrite` de Gateway API |
| AWS WAF | No disponible en NLB. Habría que añadir un middleware de Traefik o pasar a ALB en un entorno multi-AZ |
| TLS con ACM en el balanceador | El NLB también puede terminar TLS con ACM (listener `TLS`). Alternativa: listener `HTTPS` en el `Gateway` con `certificateRefs`. Hoy el entorno no tiene dominio ni certificado, por eso solo hay HTTP |
| Health checks HTTP por app | El NLB comprueba Traefik (TCP en el NodePort). La salud de cada app la gestionan las *readiness probes* y Traefik solo envía tráfico a endpoints `Ready` |
| IP real del cliente | Con `externalTrafficPolicy: Cluster` (valor actual), `kube-proxy` hace SNAT y Traefik ve la IP del nodo. Si se necesita la IP del cliente: `externalTrafficPolicy: Local` o *proxy protocol v2* en el NLB y en Traefik |

### 3.5 Cuándo pasar a ALB

- En **Amazon EKS** o en una VPC con **subredes públicas en dos o más AZ**. El repositorio ya contiene
  ese diseño: `apps/*/overlays/eks` con `Ingress` `ingressClassName: alb`, HTTPS con ACM e
  `IngressGroup` compartido.
- Cuando se necesite **AWS WAF**, autenticación OIDC/Cognito en el balanceador u otras funciones
  exclusivas del ALB.
- Opción intermedia: activar `ALBGatewayAPI` en el AWS LB Controller y mantener los mismos `HTTPRoute`.
  Gateway API permite cambiar la implementación sin reescribir las rutas.

---

## 4. Comprobaciones rápidas

```bash
# Gateway API: tipos instalados y objetos
kubectl get crd | grep gateway.networking.k8s.io
kubectl get gatewayclass traefik                     # ACCEPTED=True
kubectl -n traefik get gateway public-gateway        # PROGRAMMED=True + ADDRESS (hostname NLB)
kubectl get httproute -A

# Traefik: proxy y Service que da origen al NLB
kubectl -n traefik get deploy,svc traefik

# AWS LB Controller: el NLB creado
kubectl -n kube-system logs deploy/aws-load-balancer-controller | grep -i traefik | tail -5
aws elbv2 describe-load-balancers --names k8s-traefik-traefik-c6348a3ec5 \
  --query 'LoadBalancers[0].[Type,Scheme,AvailabilityZones[].SubnetId]'
```
