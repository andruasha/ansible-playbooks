#! /bin/bash

GREEN='\033[0;32m'
BLUE='\033[0;34m'
RED='\033[0;31m'
NC='\033[0m'

info() { echo -e "${BLUE}[INFO]${NC} $1"; }
success() { echo -e "${GREEN}[✓]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; }

######CONSTANTS######
MASTER_IP=192.168.122.10
POD_NETWORK_CIDR=10.0.0.0/16
BASE_DIRECTORY=/home/tuz/k8s
CILIUM_VERSION=1.18.8
ENVOY_GATEWAY_VERSION=1.10.1
ISTIO_VERSION=1.31.1
VAULT_INJECTOR_VERSION=0.34.1
#####################


info "Добавление Helm репозиториев cilium, istio"
#=====
helm repo add cilium https://helm.cilium.io
helm repo add istio https://blob.istio.io/istio-release/charts
helm repo add hashicorp https://helm.releases.hashicorp.com
helm repo update
#=====

info "Создание директорий для конфигураций"
#=====
mkdir -p $BASE_DIRECTORY/helm
mkdir -p $BASE_DIRECTORY/manifests
#=====

info "Генерация конфигурации для helm чарта cilium"
#=====
cat <<EOF > $BASE_DIRECTORY/helm/cilium.yaml
k8sServiceHost: "$MASTER_IP"
k8sServicePort: "6443"
routingMode: tunnel
ipam:
  mode: "cluster-pool"
  operator:
    clusterPoolIPv4PodCIDRList:
      - "$POD_NETWORK_CIDR"
cluster:
  name: "my-cluster"
hubble:
  enabled: false
kubeProxyReplacement: "true"
enableL7Proxy: false
nodePort:
  enabled: true
externalIPs:
  enabled: true
mtu: 1450
bpf:
  masquerade: true
enableHostReachableServices: true
hostFirewall:
    enabled: true
policyEnforcementMode: "default"
EOF
#=====

info "Установка Helm чарта cilium"
#=====
helm install cilium cilium/cilium \
  --version $CILIUM_VERSION \
  --namespace kube-system \
  --create-namespace \
  -f $BASE_DIRECTORY/helm/cilium.yaml
#=====

info "Ожидание пока все поды в неймспейсе kube-system не будут в состоянии ready..."
#=====
kubectl wait --for=condition=ready pod \
  --namespace kube-system \
  --all \
  --timeout=300s
#=====

info "Генерирация манифеста CiliumClusterwideNetworkPolicy"
#=====
cat <<EOF > $BASE_DIRECTORY/manifests/ccnp.yaml
apiVersion: cilium.io/v2
kind: CiliumClusterwideNetworkPolicy
metadata:
  name: host-firewall
  namespace: kube-system
spec:
  nodeSelector: {}
  ingress:
    - fromEntities:
        - cluster

    - fromEntities:
        - world
      toPorts:
        - ports:
            - port: "80"
              protocol: TCP
            - port: "443"
              protocol: TCP
            - port: "6443"
              protocol: TCP
            - port: "8308"
              protocol: TCP
            - port: "8443"
              protocol: TCP
            - port: "8200"
              protocol: TCP
EOF
#=====

info "Применение манифеста $BASE_DIRECTORY/manifests/ccnp.yaml"
#=====
kubectl apply -f $BASE_DIRECTORY/manifests/ccnp.yaml
info "Ожидание применения правил host-firewall..."
sleep 10
#=====

info "Установка Helm чарта envoy-gateway"
#=====
helm install eg \
  oci://docker.io/envoyproxy/gateway-helm \
  --version $ENVOY_GATEWAY_VERSION \
  -n envoy-gateway-system \
  --create-namespace
#=====

info "Ожидание пока все поды в неймспейсе envoy-gateway-system не будут в состоянии ready..."
#=====
kubectl wait --for=condition=ready pod \
  --namespace envoy-gateway-system \
  --all \
  --timeout=300s
#=====

info "Генерирация манифестов GatewayClass и EnvoyProxy"
#=====
cat <<EOF > $BASE_DIRECTORY/manifests/envoy-gateway.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: eg
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef:
    group: gateway.envoyproxy.io
    kind: EnvoyProxy
    name: eg-nodeport
    namespace: envoy-gateway-system
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: eg-nodeport
  namespace: envoy-gateway-system
spec:
  mergeGateways: true
  provider:
    type: Kubernetes
    kubernetes:
      envoyService:
        type: NodePort
        patch:
          type: StrategicMerge
          value:
            spec:
              ports:
                - port: 443
                  nodePort: 30443
EOF
#=====

info "Применение манифеста $BASE_DIRECTORY/manifests/envoy-gateway.yaml"
#=====
kubectl apply -f $BASE_DIRECTORY/manifests/envoy-gateway.yaml
info "Ожидание применения правил envoy-gateway"
sleep 10
#=====

info "Установка nginx"
#=====
sudo apt install -y nginx-extras
#=====

info "Применение конфигурации nginx"
#=====
sudo tee /etc/nginx/nginx.conf > /dev/null <<'EOF'
user www-data;
worker_processes auto;
pid /run/nginx.pid;
error_log /var/log/nginx/error.log;
include /etc/nginx/modules-enabled/*.conf;

events {
  worker_connections 768;
}

http {
  server {
    listen 80;

    location / {
      proxy_pass http://127.0.0.1:30080;
      proxy_set_header Host $host;
      proxy_set_header X-Real-IP $remote_addr;
      proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    }
  }
}

stream {
    server {
        listen 443;
        proxy_pass 127.0.0.1:30443;
    }
}
EOF
#=====

info "Проверка конфигурации nginx"
#=====
if nginx -t; then
    success "Конфигурация корректна"
else
    error "Ошибка в конфигурации"
    exit 1
fi
#=====

info "Перезапуск nginx"
#=====
sudo systemctl restart nginx
#=====

info "Установка helm чарта istio-base (istio CRDs)"
#=====
helm install istio-base istio/base \
  --version $ISTIO_VERSION \
  --namespace istio-system \
  --create-namespace \
  --set defaultRevision=default
#=====

info "Установка helm чарта istio-base (istio control plane)"
#=====
helm install istiod istio/istiod \
  --version $ISTIO_VERSION \
  --namespace istio-system \
  --set meshConfig.outboundTrafficPolicy.mode=REGISTRY_ONLY \
  --set pilot.autoscaleEnabled=false \
  --set pilot.replicaCount=1 \
  --set pilot.resources.requests.cpu=10m \
  --set pilot.resources.requests.memory=10Mi \
  --set pilot.resources.limits.cpu=500m \
  --set pilot.resources.limits.memory=512Mi \
  --wait
#=====

info "Установка helm чарта vault-injector"
#=====
helm install vault-injector hashicorp/vault \
  --version $VAULT_INJECTOR_VERSION \
  --namespace vault-injector \
  --create-namespace \
  --set "global.externalVaultAddr=https://vault.k8s.ru:8200" \
  --set "injector.enabled=true" \
  --set "injector.resources.requests.cpu=10m" \
  --set "injector.resources.requests.memory=10Mi" \
  --set "injector.resources.limits.cpu=500m" \
  --set "injector.resources.limits.memory=512Mi" \
  --set "server.enabled=false" \
  --set "csi.enabled=false" \
  --set-file "injector.extraEnvironmentVars.AGENT_INJECT_VAULT_CACERT_BYTES=/usr/local/share/ca-certificates/BigPenisLLC.crt"
#=====

vault auth enable kubernetes

cat <<EOF > $BASE_DIRECTORY/manifests/vault-auth.yaml
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: vault-auth
  namespace: vault-injector
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: role-tokenreview-binding
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:auth-delegator
subjects:
- kind: ServiceAccount
  name: vault-auth
  namespace: vault-injector
---
apiVersion: v1
kind: Secret
metadata:
  name: vault-auth-token
  namespace: vault-injector
  annotations:
    kubernetes.io/service-account.name: vault-auth
type: kubernetes.io/service-account-token
EOF

vault write auth/kubernetes/config \
    token_reviewer_jwt="$(kubectl get secret vault-auth-token -n vault-injector -o jsonpath='{.data.token}' | base64 -d)" \
    kubernetes_host="$(kubectl config view --raw --minify --flatten -o jsonpath='{.clusters[].cluster.server}')" \
    kubernetes_ca_cert="$(kubectl config view --raw --minify --flatten -o jsonpath='{.clusters[].cluster.certificate-authority-data}' | base64 -d)"

vault secrets enable -path=TEST/K8S/KV kv-v1

vault kv put TEST/K8S/KV/DATABASE password=penis

vault policy write k8s - <<EOF
path "TEST/K8S/KV/*" {
  capabilities = ["read"]
}
path "int_ca/issue/server" {
  capabilities = ["update"]
}
EOF

vault write auth/kubernetes/role/app \
  bound_service_account_names="*" \
  bound_service_account_namespaces="app" \
  policies="k8s" \
  ttl="1h"

info "Генерирация манифестов для Continious Delivery"
#=====
cat <<EOF > $BASE_DIRECTORY/manifests/ContiniousDeliveryCredentials.yaml
kind: ServiceAccount
apiVersion: v1
metadata:
  name: continious-delivery-sa
  namespace: app
---
kind: Secret
apiVersion: v1
type: kubernetes.io/service-account-token
metadata:
  name: continious-delivery-token
  namespace: app
  annotations:
    kubernetes.io/service-account.name: "continious-delivery-sa"
---
kind: ClusterRoleBinding
apiVersion: rbac.authorization.k8s.io/v1
metadata:
  name: continious-delivery-rb
subjects:
  - kind: ServiceAccount
    name: continious-delivery-sa
    namespace: app
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
EOF
#=====

vault auth enable approle

vault write auth/approle/role/continious-delivery-approle \
    token_policies="k8s" \
    token_ttl=1h \
    token_max_ttl=4h \
    secret_id_ttl=0 \
    secret_id_num_uses=0

vault read auth/approle/role/myapp-role/role-id
vault write -f auth/approle/role/myapp-role/secret-id