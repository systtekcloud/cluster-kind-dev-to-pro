#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$(dirname "$(dirname "$SCRIPT_DIR")")")"

TARGET="${1:-}"

if [[ -z "$TARGET" ]]; then
  echo "Uso: $0 <dev|pro>"
  exit 1
fi

case "$TARGET" in
  dev) CLUSTER_NAME="dev-cluster" ;;
  pro) CLUSTER_NAME="pro-cluster" ;;
  *)
    echo "ERROR: Target debe ser 'dev' o 'pro', recibido: '$TARGET'"
    exit 1
    ;;
esac

CONTEXT="kind-${CLUSTER_NAME}"
VAULT_NAMESPACE="vault"
VAULT_POD="vault-0"
VAULT_ADDR="http://127.0.0.1:8200"
POLICY_FILE="$ROOT_DIR/components/vault/setup/policy-keycloak.hcl"

if ! kind get clusters 2>/dev/null | grep -q "^${CLUSTER_NAME}$"; then
  echo "ERROR: El cluster '$CLUSTER_NAME' no existe."
  exit 1
fi

echo ">>> Usando contexto: $CONTEXT"
kubectl config use-context "$CONTEXT" >/dev/null

echo ">>> Comprobando que Vault esta activo y desellado..."
VAULT_STATUS="$(kubectl exec -n "$VAULT_NAMESPACE" "$VAULT_POD" -- \
  env VAULT_ADDR="$VAULT_ADDR" vault status 2>/dev/null || true)"

if ! echo "$VAULT_STATUS" | grep -q "^Sealed.*false"; then
  echo "ERROR: Vault esta sellado o no responde. Haz el unseal primero:"
  echo "  kubectl exec -n vault vault-0 -- vault operator unseal <unseal-key>"
  exit 1
fi

# Root token: via env var o prompt interactivo
if [[ -z "${VAULT_ROOT_TOKEN:-}" ]]; then
  read -r -s -p "Vault Root Token: " VAULT_ROOT_TOKEN
  echo
fi

if [[ -z "$VAULT_ROOT_TOKEN" ]]; then
  echo "ERROR: Root token no puede estar vacio."
  exit 1
fi

vault_cmd() {
  kubectl exec -n "$VAULT_NAMESPACE" "$VAULT_POD" -- \
    env VAULT_ADDR="$VAULT_ADDR" VAULT_TOKEN="$VAULT_ROOT_TOKEN" "$@"
}

# ─── Configurar Vault (idempotente) ───────────────────────────────────────────

echo ">>> Habilitando KV v2 en secret/..."
vault_cmd sh -c 'vault secrets list | grep -q "^secret/" || vault secrets enable -path=secret kv-v2 >/dev/null'

echo ">>> Configurando Kubernetes auth..."
vault_cmd sh -c '
  vault auth list | grep -q "^kubernetes/" || vault auth enable kubernetes >/dev/null
  vault write auth/kubernetes/config \
    kubernetes_host="https://${KUBERNETES_SERVICE_HOST}:${KUBERNETES_SERVICE_PORT_HTTPS}" >/dev/null
'

echo ">>> Aplicando policy keycloak..."
kubectl exec -i -n "$VAULT_NAMESPACE" "$VAULT_POD" -- \
  env VAULT_ADDR="$VAULT_ADDR" VAULT_TOKEN="$VAULT_ROOT_TOKEN" \
  vault policy write keycloak - <"$POLICY_FILE" >/dev/null

echo ">>> Creando role keycloak..."
vault_cmd vault write auth/kubernetes/role/keycloak \
  bound_service_account_names=default \
  bound_service_account_namespaces=keycloak \
  policies=keycloak \
  ttl=24h >/dev/null

# ─── Keycloak ─────────────────────────────────────────────────────────────────

echo ""
echo "=== Secretos de Keycloak ==="
read -r -s -p "Keycloak DB password: " KEYCLOAK_DB_PASSWORD
echo
read -r -s -p "Keycloak admin password: " KEYCLOAK_ADMIN_PASSWORD
echo

if [[ -z "$KEYCLOAK_DB_PASSWORD" || -z "$KEYCLOAK_ADMIN_PASSWORD" ]]; then
  echo "ERROR: Los passwords de Keycloak no pueden estar vacios."
  exit 1
fi

kubectl exec -n "$VAULT_NAMESPACE" "$VAULT_POD" -- \
  env VAULT_ADDR="$VAULT_ADDR" VAULT_TOKEN="$VAULT_ROOT_TOKEN" \
  TARGET="$TARGET" \
  KEYCLOAK_DB_PASSWORD="$KEYCLOAK_DB_PASSWORD" \
  KEYCLOAK_ADMIN_PASSWORD="$KEYCLOAK_ADMIN_PASSWORD" \
  sh -c 'vault kv put secret/${TARGET}/keycloak \
    db_password="${KEYCLOAK_DB_PASSWORD}" \
    admin_password="${KEYCLOAK_ADMIN_PASSWORD}"' >/dev/null

echo "OK: Keycloak -> secret/$TARGET/keycloak"

# ─── MongoDB ──────────────────────────────────────────────────────────────────

echo ""
echo "=== Secretos de MongoDB ==="
read -r -p "MongoDB admin username [root]: " MONGO_ADMIN_USER
MONGO_ADMIN_USER="${MONGO_ADMIN_USER:-root}"
read -r -s -p "MongoDB admin password: " MONGO_ADMIN_PASSWORD
echo
read -r -p "MongoDB app username: " MONGO_APP_USER
read -r -s -p "MongoDB app password: " MONGO_APP_PASSWORD
echo

if [[ -z "$MONGO_ADMIN_PASSWORD" || -z "$MONGO_APP_USER" || -z "$MONGO_APP_PASSWORD" ]]; then
  echo "ERROR: Los campos de MongoDB no pueden estar vacios."
  exit 1
fi

kubectl exec -n "$VAULT_NAMESPACE" "$VAULT_POD" -- \
  env VAULT_ADDR="$VAULT_ADDR" VAULT_TOKEN="$VAULT_ROOT_TOKEN" \
  TARGET="$TARGET" \
  MONGO_ADMIN_USER="$MONGO_ADMIN_USER" \
  MONGO_ADMIN_PASSWORD="$MONGO_ADMIN_PASSWORD" \
  MONGO_APP_USER="$MONGO_APP_USER" \
  MONGO_APP_PASSWORD="$MONGO_APP_PASSWORD" \
  sh -c '
    vault kv put secret/${TARGET}/mongodb/users/admin \
      username="${MONGO_ADMIN_USER}" \
      password="${MONGO_ADMIN_PASSWORD}"
    vault kv put secret/${TARGET}/mongodb/users/${MONGO_APP_USER} \
      username="${MONGO_APP_USER}" \
      password="${MONGO_APP_PASSWORD}"
  ' >/dev/null

echo "OK: MongoDB  -> secret/$TARGET/mongodb/users/admin"
echo "OK: MongoDB  -> secret/$TARGET/mongodb/users/$MONGO_APP_USER"

# ─── APISIX ───────────────────────────────────────────────────────────────────

echo ""
echo "=== Secretos de APISIX ==="
read -r -s -p "APISIX admin key (deja en blanco para generar uno): " APISIX_ADMIN_KEY
echo
if [[ -z "$APISIX_ADMIN_KEY" ]]; then
  APISIX_ADMIN_KEY=$(openssl rand -hex 16)
  echo "  Admin key generado: $APISIX_ADMIN_KEY"
fi

vault_cmd vault kv put secret/platform/apisix/dev \
  admin_key="$APISIX_ADMIN_KEY" >/dev/null

echo "OK: APISIX   -> secret/platform/apisix/dev"

# ─── Roles VSO para APISIX ────────────────────────────────────────────────────

vault_cmd sh -c '
vault policy write apisix-vso - <<EOF
path "secret/data/platform/apisix/*" { capabilities = ["read"] }
EOF
vault write auth/kubernetes/role/apisix-vso \
  bound_service_account_names=default \
  bound_service_account_namespaces=ingress-apisix \
  policies=apisix-vso \
  ttl=24h
' >/dev/null

echo "OK: APISIX   -> role apisix-vso + policy"

# ─── n8n ──────────────────────────────────────────────────────────────────────

echo ""
echo "=== Secretos de n8n ==="
# Idempotente: conserva los valores si ya existen en Vault; si no, los genera.
N8N_DB_PASSWORD=$(vault_cmd vault kv get -field=db_password secret/platform/n8n/dev 2>/dev/null || true)
N8N_ENCRYPTION_KEY=$(vault_cmd vault kv get -field=encryption_key secret/platform/n8n/dev 2>/dev/null || true)
[[ -z "$N8N_DB_PASSWORD" ]] && N8N_DB_PASSWORD=$(openssl rand -hex 16)
[[ -z "$N8N_ENCRYPTION_KEY" ]] && N8N_ENCRYPTION_KEY=$(openssl rand -hex 24)

vault_cmd vault kv put secret/platform/n8n/dev \
  db_password="$N8N_DB_PASSWORD" \
  encryption_key="$N8N_ENCRYPTION_KEY" >/dev/null

echo "OK: n8n      -> secret/platform/n8n/dev"

vault_cmd sh -c '
vault policy write n8n-vso - <<EOF
path "secret/data/platform/n8n/*" { capabilities = ["read"] }
EOF
vault write auth/kubernetes/role/n8n-vso \
  bound_service_account_names=default \
  bound_service_account_namespaces=n8n \
  policies=n8n-vso \
  ttl=24h
' >/dev/null

echo "OK: n8n      -> role n8n-vso + policy"

# ─── Keycloak Postgres CNPG (instancia EN PARALELO, sin cutover) ──────────────

echo ""
echo "=== Secretos de keycloak-postgres-cnpg ==="
# Idempotente. Password propio de la instancia CNPG (no reutiliza el de
# keycloak-db-secret): son bases de datos distintas hasta que se ejecute la
# migración de datos planificada aparte.
KEYCLOAK_CNPG_DB_PASSWORD=$(vault_cmd vault kv get -field=db_password secret/platform/keycloak-cnpg/dev 2>/dev/null || true)
[[ -z "$KEYCLOAK_CNPG_DB_PASSWORD" ]] && KEYCLOAK_CNPG_DB_PASSWORD=$(openssl rand -hex 16)

vault_cmd vault kv put secret/platform/keycloak-cnpg/dev \
  db_password="$KEYCLOAK_CNPG_DB_PASSWORD" >/dev/null

echo "OK: keycloak-postgres-cnpg -> secret/platform/keycloak-cnpg/dev"

vault_cmd sh -c '
vault policy write keycloak-cnpg-vso - <<EOF
path "secret/data/platform/keycloak-cnpg/*" { capabilities = ["read"] }
EOF
vault write auth/kubernetes/role/keycloak-cnpg-vso \
  bound_service_account_names=default \
  bound_service_account_namespaces=keycloak \
  policies=keycloak-cnpg-vso \
  ttl=24h
' >/dev/null

echo "OK: keycloak-postgres-cnpg -> role keycloak-cnpg-vso + policy"

# ─── LiteLLM (toma de contacto, lab03 — pendiente mover a vcluster-ai-lab) ────

echo ""
echo "=== Secretos de LiteLLM ==="
# Idempotente. anthropic_api_key / openai_api_key se dejan vacías a propósito
# (skeleton: model_list está vacío todavía) — rellenar con
# `vault kv patch secret/platform/litellm/dev anthropic_api_key=... openai_api_key=...`
# cuando haya claves reales, sin tocar los manifiestos.
LITELLM_DB_PASSWORD=$(vault_cmd vault kv get -field=db_password secret/platform/litellm/dev 2>/dev/null || true)
LITELLM_MASTER_KEY=$(vault_cmd vault kv get -field=master_key secret/platform/litellm/dev 2>/dev/null || true)
LITELLM_SALT_KEY=$(vault_cmd vault kv get -field=salt_key secret/platform/litellm/dev 2>/dev/null || true)
[[ -z "$LITELLM_DB_PASSWORD" ]] && LITELLM_DB_PASSWORD=$(openssl rand -hex 16)
[[ -z "$LITELLM_MASTER_KEY" ]] && LITELLM_MASTER_KEY="sk-$(openssl rand -hex 24)"
# NUNCA regenerar si ya existe: cifra credenciales de modelos ya guardadas en
# la BD (STORE_MODEL_IN_DB) — rotarla a ciegas las dejaría ilegibles.
[[ -z "$LITELLM_SALT_KEY" ]] && LITELLM_SALT_KEY=$(openssl rand -hex 24)

vault_cmd vault kv put secret/platform/litellm/dev \
  db_password="$LITELLM_DB_PASSWORD" \
  master_key="$LITELLM_MASTER_KEY" \
  salt_key="$LITELLM_SALT_KEY" \
  anthropic_api_key="" \
  openai_api_key="" >/dev/null

echo "OK: LiteLLM    -> secret/platform/litellm/dev"

vault_cmd sh -c '
vault policy write litellm-vso - <<EOF
path "secret/data/platform/litellm/*" { capabilities = ["read"] }
EOF
vault write auth/kubernetes/role/litellm-vso \
  bound_service_account_names=default \
  bound_service_account_namespaces=litellm \
  policies=litellm-vso \
  ttl=24h
' >/dev/null

echo "OK: LiteLLM    -> role litellm-vso + policy"

# ─── Resumen ──────────────────────────────────────────────────────────────────

echo ""
echo "OK: Vault configurado y secretos sembrados en $CLUSTER_NAME"
echo ""
echo "  secret/$TARGET/keycloak          (db_password, admin_password)"
echo "  secret/$TARGET/mongodb/users/admin"
echo "  secret/$TARGET/mongodb/users/$MONGO_APP_USER"
echo "  secret/platform/apisix/dev       (admin_key)"
echo "  secret/platform/n8n/dev          (db_password, encryption_key)"
echo "  secret/platform/keycloak-cnpg/dev (db_password) — instancia CNPG paralela"
echo "  secret/platform/litellm/dev      (db_password, master_key, salt_key, *_api_key vacías)"
