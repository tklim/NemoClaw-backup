#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Repair missing OpenShell TLS secrets inside the local gateway's k3s cluster.
# This works around an OpenShell bootstrap bug where the openshell namespace and
# StatefulSet are created, but the required TLS secrets are not.

set -euo pipefail

info() { echo ">>> $1"; }
warn() { echo ">>> $1" >&2; }

ACTIVE_GATEWAY_FILE="${HOME:-/tmp}/.config/openshell/active_gateway"
GATEWAY_NAME="${1:-}"

if [ -z "$GATEWAY_NAME" ] && [ -f "$ACTIVE_GATEWAY_FILE" ]; then
  GATEWAY_NAME="$(tr -d '\r\n' < "$ACTIVE_GATEWAY_FILE" 2>/dev/null || true)"
fi

GATEWAY_NAME="${GATEWAY_NAME:-nemoclaw}"
CONTAINER_NAME="openshell-cluster-${GATEWAY_NAME}"

if ! docker inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
  warn "Gateway container '$CONTAINER_NAME' not found; skipping TLS repair."
  exit 0
fi

if [ "$(docker inspect --format '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || echo false)" != "true" ]; then
  warn "Gateway container '$CONTAINER_NAME' is not running; skipping TLS repair."
  exit 0
fi

# Wait briefly for the openshell namespace to appear. If it never does, this is
# not the TLS-secret failure mode and the caller should continue normal checks.
for _ in $(seq 1 45); do
  if docker exec "$CONTAINER_NAME" kubectl get namespace openshell >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

if ! docker exec "$CONTAINER_NAME" kubectl get namespace openshell >/dev/null 2>&1; then
  warn "OpenShell namespace is not ready yet; skipping TLS repair."
  exit 0
fi

server_tls_exists=false
server_ca_exists=false
client_tls_exists=false
client_tls_has_ca=false

docker exec "$CONTAINER_NAME" kubectl -n openshell get secret openshell-server-tls >/dev/null 2>&1 && server_tls_exists=true
docker exec "$CONTAINER_NAME" kubectl -n openshell get secret openshell-server-client-ca >/dev/null 2>&1 && server_ca_exists=true
docker exec "$CONTAINER_NAME" kubectl -n openshell get secret openshell-client-tls >/dev/null 2>&1 && client_tls_exists=true
if $client_tls_exists && docker exec "$CONTAINER_NAME" kubectl -n openshell get secret openshell-client-tls -o jsonpath='{.data.ca\.crt}' | grep -q .; then
  client_tls_has_ca=true
fi

if $server_tls_exists && $server_ca_exists && $client_tls_exists && $client_tls_has_ca; then
  info "OpenShell TLS secrets already exist; no repair needed."
  exit 0
fi

info "Repairing missing OpenShell TLS secrets in '$CONTAINER_NAME'..."

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

cat > "$WORK_DIR/ca.cnf" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no
[dn]
CN = OpenShell Client CA
[v3_ca]
basicConstraints = critical,CA:true,pathlen:0
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always,issuer
EOF

cat > "$WORK_DIR/server.cnf" <<'EOF'
[req]
distinguished_name = dn
req_extensions = v3_req
prompt = no
[dn]
CN = openshell.openshell.svc.cluster.local
[v3_req]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = @alt_names
[alt_names]
DNS.1 = openshell
DNS.2 = openshell.openshell
DNS.3 = openshell.openshell.svc
DNS.4 = openshell.openshell.svc.cluster.local
DNS.5 = localhost
IP.1 = 127.0.0.1
EOF

cat > "$WORK_DIR/client.cnf" <<'EOF'
[req]
distinguished_name = dn
req_extensions = v3_req
prompt = no
[dn]
CN = openshell-client
[v3_req]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = clientAuth
EOF

openssl genrsa -out "$WORK_DIR/ca.key" 2048 >/dev/null 2>&1
openssl req -x509 -new -nodes -key "$WORK_DIR/ca.key" -sha256 -days 3650 -out "$WORK_DIR/ca.crt" -config "$WORK_DIR/ca.cnf" >/dev/null 2>&1
openssl genrsa -out "$WORK_DIR/server.key" 2048 >/dev/null 2>&1
openssl req -new -key "$WORK_DIR/server.key" -out "$WORK_DIR/server.csr" -config "$WORK_DIR/server.cnf" >/dev/null 2>&1
openssl x509 -req -in "$WORK_DIR/server.csr" -CA "$WORK_DIR/ca.crt" -CAkey "$WORK_DIR/ca.key" -CAcreateserial -out "$WORK_DIR/server.crt" -days 3650 -sha256 -extfile "$WORK_DIR/server.cnf" -extensions v3_req >/dev/null 2>&1
openssl genrsa -out "$WORK_DIR/client.key" 2048 >/dev/null 2>&1
openssl req -new -key "$WORK_DIR/client.key" -out "$WORK_DIR/client.csr" -config "$WORK_DIR/client.cnf" >/dev/null 2>&1
openssl x509 -req -in "$WORK_DIR/client.csr" -CA "$WORK_DIR/ca.crt" -CAkey "$WORK_DIR/ca.key" -CAcreateserial -out "$WORK_DIR/client.crt" -days 3650 -sha256 -extfile "$WORK_DIR/client.cnf" -extensions v3_req >/dev/null 2>&1

docker cp "$WORK_DIR/ca.crt" "$CONTAINER_NAME:/tmp/ca.crt"
docker cp "$WORK_DIR/server.crt" "$CONTAINER_NAME:/tmp/server.crt"
docker cp "$WORK_DIR/server.key" "$CONTAINER_NAME:/tmp/server.key"
docker cp "$WORK_DIR/client.crt" "$CONTAINER_NAME:/tmp/client.crt"
docker cp "$WORK_DIR/client.key" "$CONTAINER_NAME:/tmp/client.key"

docker exec "$CONTAINER_NAME" sh -lc '
set -e
kubectl -n openshell delete secret openshell-server-client-ca --ignore-not-found
kubectl -n openshell delete secret openshell-server-tls --ignore-not-found
kubectl -n openshell delete secret openshell-client-tls --ignore-not-found
kubectl -n openshell create secret generic openshell-server-client-ca --from-file=ca.crt=/tmp/ca.crt
kubectl -n openshell create secret tls openshell-server-tls --cert=/tmp/server.crt --key=/tmp/server.key
kubectl -n openshell create secret generic openshell-client-tls \
  --from-file=tls.crt=/tmp/client.crt \
  --from-file=tls.key=/tmp/client.key \
  --from-file=ca.crt=/tmp/ca.crt
kubectl -n openshell delete pod openshell-0 --ignore-not-found --wait=false
rm -f /tmp/ca.crt /tmp/server.crt /tmp/server.key /tmp/client.crt /tmp/client.key
'

info "OpenShell TLS repair complete."
