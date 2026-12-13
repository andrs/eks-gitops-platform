```
ubuntu@ip-10-0-10-69:~/eks-gitops-app$ k get all -A
NAMESPACE          NAME                                                    READY   STATUS    RESTARTS   AGE
argocd             pod/argocd-application-controller-0                     1/1     Running   0          50m
argocd             pod/argocd-applicationset-controller-6d4958bc8b-77k2k   1/1     Running   0          50m
argocd             pod/argocd-dex-server-7c67c9bc85-9smw4                  1/1     Running   0          50m
argocd             pod/argocd-notifications-controller-7974495dd6-2q8vm    1/1     Running   0          50m
argocd             pod/argocd-redis-8676f44c85-d8sz2                       1/1     Running   0          50m
argocd             pod/argocd-repo-server-7ff6748f5c-7zh8t                 1/1     Running   0          50m
argocd             pod/argocd-server-544d56c8c6-4fcfj                      1/1     Running   0          50m
external-secrets   pod/external-secrets-5f6689996b-hfbtn                   1/1     Running   0          34m
external-secrets   pod/external-secrets-cert-controller-5f886f87ff-b22gq   1/1     Running   0          34m
external-secrets   pod/external-secrets-webhook-8988678c5-qctp2            1/1     Running   0          34m
guestbook          pod/guestbook-795496cdb6-86wc5                          1/1     Running   0          33m
guestbook          pod/guestbook-795496cdb6-q7v9d                          1/1     Running   0          33m
guestbook          pod/redis-follower-59589f8d9b-7fzk9                     1/1     Running   0          33m
guestbook          pod/redis-follower-59589f8d9b-mkt2z                     1/1     Running   0          33m
guestbook          pod/redis-leader-67bfc8f446-xmn47                       1/1     Running   0          33m
httpd-demo         pod/httpd-demo-5976d8946d-284rz                         1/1     Running   0          33m
httpd-demo         pod/httpd-demo-5976d8946d-qhb9n                         1/1     Running   0          33m
kube-system        pod/aws-load-balancer-controller-7f4dc4864-wsf7x        1/1     Running   0          31m
kube-system        pod/cilium-6cdkl                                        1/1     Running   0          76m
kube-system        pod/cilium-dzmt7                                        1/1     Running   0          77m
kube-system        pod/cilium-envoy-76nzs                                  1/1     Running   0          76m
kube-system        pod/cilium-envoy-xd7dm                                  1/1     Running   0          77m
kube-system        pod/cilium-operator-75c7755fb7-tqkmb                    1/1     Running   0          77m
kube-system        pod/coredns-5849dfd799-v6qzd                            1/1     Running   0          34m
kube-system        pod/coredns-5849dfd799-x2mwn                            1/1     Running   0          34m
kube-system        pod/ebs-csi-controller-7f95bd57fd-ms4jf                 5/5     Running   0          31m
kube-system        pod/ebs-csi-node-tgcfx                                  3/3     Running   0          31m
kube-system        pod/ebs-csi-node-vlhnm                                  3/3     Running   0          31m
kube-system        pod/etcd-cp                                             1/1     Running   0          77m
kube-system        pod/kube-apiserver-cp                                   1/1     Running   0          77m
kube-system        pod/kube-controller-manager-cp                          1/1     Running   0          77m
kube-system        pod/kube-proxy-jfmm7                                    1/1     Running   0          76m
kube-system        pod/kube-proxy-xnm97                                    1/1     Running   0          77m
kube-system        pod/kube-scheduler-cp                                   1/1     Running   0          77m
pacman             pod/mongo-6598ff47b8-sfd8x                              1/1     Running   0          28m
pacman             pod/pacman-67f5dfd6f8-l6pn4                             1/1     Running   0          28m
pacman             pod/pacman-67f5dfd6f8-wzw4j                             1/1     Running   0          28m
traefik            pod/traefik-68cc9dbf78-9l2vc                            1/1     Running   0          21m
traefik            pod/traefik-68cc9dbf78-dfqlf                            1/1     Running   0          21m

NAMESPACE          NAME                                              TYPE           CLUSTER-IP       EXTERNAL-IP                                                                   PORT(S)                      AGE
argocd             service/argocd-application-controller             ClusterIP      None             <none>                                                                        <none>                       50m
argocd             service/argocd-applicationset-controller          ClusterIP      10.97.65.16      <none>                                                                        7000/TCP,8080/TCP            50m
argocd             service/argocd-dex-server                         ClusterIP      10.110.244.103   <none>                                                                        5556/TCP,5557/TCP,5558/TCP   50m
argocd             service/argocd-metrics                            ClusterIP      10.110.222.186   <none>                                                                        8082/TCP                     50m
argocd             service/argocd-notifications-controller-metrics   ClusterIP      10.105.178.144   <none>                                                                        9001/TCP                     50m
argocd             service/argocd-redis                              ClusterIP      10.108.82.253    <none>                                                                        6379/TCP                     50m
argocd             service/argocd-repo-server                        ClusterIP      10.101.230.163   <none>                                                                        8081/TCP,8084/TCP            50m
argocd             service/argocd-server                             ClusterIP      10.100.198.59    <none>                                                                        80/TCP,443/TCP               50m
argocd             service/argocd-server-metrics                     ClusterIP      10.106.7.174     <none>                                                                        8083/TCP                     50m
default            service/kubernetes                                ClusterIP      10.96.0.1        <none>                                                                        443/TCP                      77m
external-secrets   service/external-secrets-webhook                  ClusterIP      10.104.196.105   <none>                                                                        443/TCP                      31m
guestbook          service/guestbook                                 ClusterIP      10.104.96.140    <none>                                                                        8080/TCP                     31m
guestbook          service/redis-follower                            ClusterIP      10.103.79.178    <none>                                                                        6379/TCP                     31m
guestbook          service/redis-leader                              ClusterIP      10.104.183.169   <none>                                                                        6379/TCP                     31m
httpd-demo         service/httpd-demo                                ClusterIP      10.100.81.253    <none>                                                                        8080/TCP                     31m
kube-system        service/aws-load-balancer-webhook-service         ClusterIP      10.110.140.71    <none>                                                                        443/TCP                      34m
kube-system        service/cilium-envoy                              ClusterIP      None             <none>                                                                        9964/TCP                     77m
kube-system        service/hubble-peer                               ClusterIP      10.99.41.86      <none>                                                                        443/TCP                      77m
kube-system        service/kube-dns                                  ClusterIP      10.96.0.10       <none>                                                                        53/UDP,53/TCP,9153/TCP       77m
pacman             service/mongo                                     ClusterIP      10.106.90.64     <none>                                                                        27017/TCP                    28m
pacman             service/pacman                                    ClusterIP      10.99.28.212     <none>                                                                        8080/TCP                     28m
traefik            service/traefik                                   LoadBalancer   10.111.226.99    k8s-traefik-traefik-c6348a3ec5-1b402790d206de86.elb.eu-west-1.amazonaws.com   80:31571/TCP                 21m

NAMESPACE     NAME                                  DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE   NODE SELECTOR              AGE
kube-system   daemonset.apps/cilium                 2         2         2       2            2           kubernetes.io/os=linux     77m
kube-system   daemonset.apps/cilium-envoy           2         2         2       2            2           kubernetes.io/os=linux     77m
kube-system   daemonset.apps/ebs-csi-node           2         2         2       2            2           kubernetes.io/os=linux     34m
kube-system   daemonset.apps/ebs-csi-node-windows   0         0         0       0            0           kubernetes.io/os=windows   34m
kube-system   daemonset.apps/kube-proxy             2         2         2       2            2           kubernetes.io/os=linux     77m

NAMESPACE          NAME                                               READY   UP-TO-DATE   AVAILABLE   AGE
argocd             deployment.apps/argocd-applicationset-controller   1/1     1            1           50m
argocd             deployment.apps/argocd-dex-server                  1/1     1            1           50m
argocd             deployment.apps/argocd-notifications-controller    1/1     1            1           50m
argocd             deployment.apps/argocd-redis                       1/1     1            1           50m
argocd             deployment.apps/argocd-repo-server                 1/1     1            1           50m
argocd             deployment.apps/argocd-server                      1/1     1            1           50m
external-secrets   deployment.apps/external-secrets                   1/1     1            1           34m
external-secrets   deployment.apps/external-secrets-cert-controller   1/1     1            1           34m
external-secrets   deployment.apps/external-secrets-webhook           1/1     1            1           34m
guestbook          deployment.apps/guestbook                          2/2     2            2           34m
guestbook          deployment.apps/redis-follower                     2/2     2            2           34m
guestbook          deployment.apps/redis-leader                       1/1     1            1           34m
httpd-demo         deployment.apps/httpd-demo                         2/2     2            2           34m
kube-system        deployment.apps/aws-load-balancer-controller       1/1     1            1           34m
kube-system        deployment.apps/cilium-operator                    1/1     1            1           77m
kube-system        deployment.apps/coredns                            2/2     2            2           77m
kube-system        deployment.apps/ebs-csi-controller                 1/1     1            1           34m
pacman             deployment.apps/mongo                              1/1     1            1           28m
pacman             deployment.apps/pacman                             2/2     2            2           28m
traefik            deployment.apps/traefik                            2/2     2            2           21m

NAMESPACE          NAME                                                          DESIRED   CURRENT   READY   AGE
argocd             replicaset.apps/argocd-applicationset-controller-6d4958bc8b   1         1         1       50m
argocd             replicaset.apps/argocd-dex-server-7c67c9bc85                  1         1         1       50m
argocd             replicaset.apps/argocd-notifications-controller-7974495dd6    1         1         1       50m
argocd             replicaset.apps/argocd-redis-8676f44c85                       1         1         1       50m
argocd             replicaset.apps/argocd-repo-server-7ff6748f5c                 1         1         1       50m
argocd             replicaset.apps/argocd-server-544d56c8c6                      1         1         1       50m
external-secrets   replicaset.apps/external-secrets-5f6689996b                   1         1         1       34m
external-secrets   replicaset.apps/external-secrets-cert-controller-5f886f87ff   1         1         1       34m
external-secrets   replicaset.apps/external-secrets-webhook-8988678c5            1         1         1       34m
guestbook          replicaset.apps/guestbook-795496cdb6                          2         2         2       34m
guestbook          replicaset.apps/redis-follower-59589f8d9b                     2         2         2       34m
guestbook          replicaset.apps/redis-leader-67bfc8f446                       1         1         1       34m
httpd-demo         replicaset.apps/httpd-demo-5976d8946d                         2         2         2       34m
kube-system        replicaset.apps/aws-load-balancer-controller-7f4dc4864        1         1         1       34m
kube-system        replicaset.apps/cilium-operator-75c7755fb7                    1         1         1       77m
kube-system        replicaset.apps/coredns-5849dfd799                            2         2         2       34m
kube-system        replicaset.apps/coredns-7d764666f9                            0         0         0       77m
kube-system        replicaset.apps/ebs-csi-controller-7f95bd57fd                 1         1         1       34m
pacman             replicaset.apps/mongo-6598ff47b8                              1         1         1       28m
pacman             replicaset.apps/pacman-67f5dfd6f8                             2         2         2       28m
traefik            replicaset.apps/traefik-68cc9dbf78                            2         2         2       21m

NAMESPACE   NAME                                             READY   AGE
argocd      statefulset.apps/argocd-application-controller   1/1     50m
ubuntu@ip-10-0-10-69:~/eks-gitops-app$
```