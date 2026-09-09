#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"

TARGET="${1:-}"

if [[ -z "$TARGET" ]]; then
  echo "Uso: $0 <dev|pro>"
  exit 1
fi

case "$TARGET" in
  dev)
    CLUSTER_NAME="dev-cluster"
    ;;
  pro)
    CLUSTER_NAME="pro-cluster"
    ;;
  *)
    echo "ERROR: Target debe ser 'dev' o 'pro', recibido: '$TARGET'"
    exit 1
    ;;
esac

CONTEXT="kind-${CLUSTER_NAME}"
VALUES_FILE="$ROOT_DIR/components/apisix/apisix-values/values-apisix.yaml"
NAMESPACE="ingress-apisix"

# Verificar que el cluster existe
if ! kind get clusters 2>/dev/null | grep -q "^${CLUSTER_NAME}$"; then
  echo "ERROR: El cluster '$CLUSTER_NAME' no existe. Ejecútalo primero con: ./scripts/create-clusters.sh $TARGET"
  exit 1
fi

# Verificar que el values file existe
if [[ ! -f "$VALUES_FILE" ]]; then
  echo "ERROR: No se encuentra el fichero de valores: $VALUES_FILE"
  exit 1
fi

echo ">>> Usando contexto: $CONTEXT"
kubectl config use-context "$CONTEXT"

# ─── Admin key desde Vault ────────────────────────────────────────────────────

echo ">>> Leyendo APISIX admin key desde Vault..."

if [[ -z "${VAULT_ROOT_TOKEN:-}" ]]; then
  read -r -s -p "Vault Root Token: " VAULT_ROOT_TOKEN
  echo
fi

if ! kubectl get pod vault-0 -n vault &>/dev/null; then
  echo "ERROR: vault-0 no está corriendo. Ejecuta primero: ./scripts/03-install-vault.sh $TARGET"
  echo "       y después: ./scripts/04-seed-vault.sh $TARGET"
  exit 1
fi

ADMIN_KEY=$(kubectl exec -n vault vault-0 -- \
  env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="$VAULT_ROOT_TOKEN" \
  vault kv get -field=admin_key secret/platform/apisix/dev 2>/dev/null || true)

if [[ -z "$ADMIN_KEY" ]]; then
  echo "ERROR: No se encontró admin_key en secret/platform/apisix/dev."
  echo "       Asegúrate de haber ejecutado: ./scripts/04-seed-vault.sh $TARGET"
  exit 1
fi

echo ">>> Admin key obtenido de Vault."

# ─── Namespace ────────────────────────────────────────────────────────────────

echo ">>> Creando namespace $NAMESPACE (istio-injection: disabled)..."
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml \
  | kubectl apply -f -

# Deshabilitar sidecar injection de Istio en este namespace (cuando Istio se instale)
kubectl label namespace "$NAMESPACE" istio-injection=disabled --overwrite

# Convención de plataforma: agrupar componentes de infraestructura por label
# (no por namespace único, ver docs/02-architecture.md).
kubectl label namespace "$NAMESPACE" app.kubernetes.io/part-of=infra --overwrite

# ─── Helm repo ────────────────────────────────────────────────────────────────

echo ">>> Configurando repositorio Helm de APISIX..."
helm repo add apisix https://charts.apiseven.com 2>/dev/null || true
helm repo update apisix

# ─── APISIX ───────────────────────────────────────────────────────────────────

echo ">>> Instalando APISIX en namespace $NAMESPACE..."
helm upgrade --install apisix apisix/apisix \
  --namespace "$NAMESPACE" \
  --create-namespace \
  --values "$VALUES_FILE" \
  --set "apisix.admin.credentials.admin=$ADMIN_KEY" \
  --set "ingress-controller.gatewayProxy.controlPlane.auth.adminKey.value=$ADMIN_KEY" \
  --wait \
  --timeout 5m

# ─── Verificación MetalLB ─────────────────────────────────────────────────────

echo ">>> Esperando a que MetalLB asigne EXTERNAL-IP al LoadBalancer de APISIX..."
TIMEOUT=120
ELAPSED=0
EXTERNAL_IP=""

while [[ -z "$EXTERNAL_IP" && $ELAPSED -lt $TIMEOUT ]]; do
  EXTERNAL_IP=$(kubectl get svc apisix-gateway \
    -n "$NAMESPACE" \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  if [[ -z "$EXTERNAL_IP" ]]; then
    sleep 5
    ELAPSED=$((ELAPSED + 5))
    echo "  ... esperando IP ($ELAPSED/${TIMEOUT}s)"
  fi
done

if [[ -z "$EXTERNAL_IP" ]]; then
  echo "ERROR: No se asignó EXTERNAL-IP en ${TIMEOUT}s. Verifica MetalLB con: kubectl get svc -n $NAMESPACE --context $CONTEXT"
  exit 1
fi

echo ""
echo "OK: APISIX instalado en $CLUSTER_NAME"
echo ""
echo "  EXTERNAL-IP asignada: $EXTERNAL_IP"
echo ""
echo "  Prueba de conectividad:"
echo "    curl -i http://${EXTERNAL_IP}/"
echo ""
echo "  Para desplegar httpbin de demo:"
echo "    kubectl apply -f components/ingress/apisix/crds/httpbin/"
echo "    curl -H 'Host: httpbin.local' http://${EXTERNAL_IP}/get"
