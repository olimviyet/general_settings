#!/usr/bin/env bash
set -euo pipefail

# Installs HashiCorp Vault on Ubuntu WSL, configures Transit auto-unseal (port 8201 -> 8200),
# enables KV v2, and configures admin (userpass) + read-only Ansible (approle) access.

# Optional overrides before running: ADMIN_USER="sara" ADMIN_PASS="ChangeMe123!"
ADMIN_USER="${ADMIN_USER:-sara}"
ADMIN_PASS="${ADMIN_PASS:-ChangeMe123!}"

if [ "$(ps -p 1 -o comm=)" != "systemd" ]; then
  echo "Enabling systemd in /etc/wsl.conf..."
  sudo tee /etc/wsl.conf >/dev/null <<EOF
[boot]
systemd=true
EOF
  echo "⚠️  systemd enabled. Run 'wsl --shutdown' in Windows PowerShell, reopen WSL, and re-run this script."
  exit 0
fi

echo "1/6 Installing HashiCorp Vault..."
sudo apt-get update -qq
sudo apt-get install -y -qq wget gpg lsb-release curl jq

if [ ! -f /usr/share/keyrings/hashicorp-archive-keyring.gpg ]; then
  wget -qO- https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
fi

CODENAME=$(grep -oP '(?<=UBUNTU_CODENAME=).*' /etc/os-release || lsb_release -cs)
echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com ${CODENAME} main" | sudo tee /etc/apt/sources.list.d/hashicorp.list >/dev/null

sudo apt-get update -qq
sudo apt-get install -y -qq vault

echo "2/6 Configuring vault-unsealer service (port 8201)..."
sudo mkdir -p /opt/vault-unsealer/data /etc/vault-unsealer.d
sudo chown -R vault:vault /opt/vault-unsealer

sudo tee /etc/vault-unsealer.d/vault.hcl >/dev/null <<EOF
disable_mlock = true

storage "file" {
  path = "/opt/vault-unsealer/data"
}

listener "tcp" {
  address     = "127.0.0.1:8201"
  tls_disable = 1
}

api_addr = "http://127.0.0.1:8201"
EOF

sudo tee /etc/systemd/system/vault-unsealer.service >/dev/null <<EOF
[Unit]
Description=HashiCorp Vault Transit Unsealer
After=network-online.target
Wants=network-online.target

[Service]
User=vault
Group=vault
ExecStart=/usr/bin/vault server -config=/etc/vault-unsealer.d/vault.hcl
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now vault-unsealer

UNSEALER_ADDR="http://127.0.0.1:8201"
for _ in {1..15}; do
  if curl -s "${UNSEALER_ADDR}/v1/sys/health" >/dev/null; then
    break
  fi
  sleep 1
done

echo "3/6 Initializing, unsealing, and configuring Transit on port 8201..."
UNSEALER_KEYS="${HOME}/vault-unsealer-keys.json"
UNSEALER_INIT=$((VAULT_ADDR="${UNSEALER_ADDR}" vault status -format=json 2>/dev/null || true) | jq -r '.initialized // false')

if [ "${UNSEALER_INIT}" != "true" ]; then
  VAULT_ADDR="${UNSEALER_ADDR}" vault operator init -key-shares=1 -key-threshold=1 -format=json > "${UNSEALER_KEYS}"
  chmod 600 "${UNSEALER_KEYS}"
fi

UNSEALER_KEY=$(jq -r '.unseal_keys_b64[0]' "${UNSEALER_KEYS}")
UNSEALER_ROOT=$(jq -r '.root_token' "${UNSEALER_KEYS}")

UNSEALER_SEALED=$((VAULT_ADDR="${UNSEALER_ADDR}" vault status -format=json 2>/dev/null || true) | jq -r '.sealed // true')
if [ "${UNSEALER_SEALED}" == "true" ]; then
  VAULT_ADDR="${UNSEALER_ADDR}" vault operator unseal "${UNSEALER_KEY}" >/dev/null
fi

VAULT_ADDR="${UNSEALER_ADDR}" VAULT_TOKEN="${UNSEALER_ROOT}" vault secrets enable transit 2>/dev/null || true
VAULT_ADDR="${UNSEALER_ADDR}" VAULT_TOKEN="${UNSEALER_ROOT}" vault write -f transit/keys/autounseal >/dev/null

VAULT_ADDR="${UNSEALER_ADDR}" VAULT_TOKEN="${UNSEALER_ROOT}" vault policy write autounseal - >/dev/null <<EOF
path "transit/encrypt/autounseal" {
  capabilities = ["update"]
}
path "transit/decrypt/autounseal" {
  capabilities = ["update"]
}
EOF

AUTOUNSEAL_TOKEN=$(VAULT_ADDR="${UNSEALER_ADDR}" VAULT_TOKEN="${UNSEALER_ROOT}" vault token create -orphan -policy="autounseal" -period=24h -format=json | jq -r '.auth.client_token')

echo "4/6 Configuring primary Vault service (port 8200) with Transit auto-unseal..."
sudo mkdir -p /opt/vault/data
sudo chown -R vault:vault /opt/vault/data

sudo tee /etc/vault.d/vault.hcl >/dev/null <<EOF
ui = true
disable_mlock = true

storage "file" {
  path = "/opt/vault/data"
}

listener "tcp" {
  address     = "127.0.0.1:8200"
  tls_disable = 1
}

seal "transit" {
  address         = "http://127.0.0.1:8201"
  token           = "${AUTOUNSEAL_TOKEN}"
  disable_renewal = "false"
  key_name        = "autounseal"
  mount_path      = "transit/"
}

api_addr = "http://127.0.0.1:8200"
EOF

# Keep retrying primary vault cleanly on WSL boot until vault-unsealer is unlocked
sudo mkdir -p /etc/systemd/system/vault.service.d
sudo tee /etc/systemd/system/vault.service.d/override.conf >/dev/null <<EOF
[Unit]
After=vault-unsealer.service
Requires=vault-unsealer.service
StartLimitIntervalSec=0

[Service]
Restart=on-failure
RestartSec=3
EOF

sudo systemctl daemon-reload
sudo systemctl reset-failed vault 2>/dev/null || true
sudo systemctl enable --now vault

MAIN_ADDR="http://127.0.0.1:8200"
if ! grep -q "VAULT_ADDR=" "${HOME}/.bashrc"; then
  echo 'export VAULT_ADDR="http://127.0.0.1:8200"' >> "${HOME}/.bashrc"
fi

for _ in {1..15}; do
  if curl -s "${MAIN_ADDR}/v1/sys/health" >/dev/null; then
    break
  fi
  sleep 1
done

echo "5/6 Initializing primary Vault on port 8200 and enabling KV v2..."
MAIN_KEYS="${HOME}/vault-main-keys.json"
MAIN_INIT=$((VAULT_ADDR="${MAIN_ADDR}" vault status -format=json 2>/dev/null || true) | jq -r '.initialized // false')

if [ "${MAIN_INIT}" != "true" ]; then
  VAULT_ADDR="${MAIN_ADDR}" vault operator init -recovery-shares=1 -recovery-threshold=1 -format=json > "${MAIN_KEYS}"
  chmod 600 "${MAIN_KEYS}"
fi

RECOVERY_KEY=$(jq -r '.recovery_keys_b64[0]' "${MAIN_KEYS}")
ROOT_TOKEN=$(jq -r '.root_token' "${MAIN_KEYS}")

VAULT_ADDR="${MAIN_ADDR}" VAULT_TOKEN="${ROOT_TOKEN}" vault secrets enable -path=secret kv-v2 2>/dev/null || true

echo "6/6 Configuring admin & ansible-read policies, userpass, and AppRole..."
# Admin policy (full management without using root token)
VAULT_ADDR="${MAIN_ADDR}" VAULT_TOKEN="${ROOT_TOKEN}" vault policy write admin - >/dev/null <<EOF
path "secret/*" {
  capabilities = ["create", "read", "update", "delete", "list", "patch"]
}
path "sys/mounts/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}
path "sys/policies/acl/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}
path "auth/*" {
  capabilities = ["create", "read", "update", "delete", "list", "sudo"]
}
path "sys/auth/*" {
  capabilities = ["create", "read", "update", "delete", "list", "sudo"]
}
path "sys/health" {
  capabilities = ["read"]
}
EOF

# Read-only policy for Ansible
VAULT_ADDR="${MAIN_ADDR}" VAULT_TOKEN="${ROOT_TOKEN}" vault policy write ansible-read - >/dev/null <<EOF
path "secret/data/ansible/*" {
  capabilities = ["read"]
}
path "secret/metadata/ansible/*" {
  capabilities = ["list", "read"]
}
EOF

# Human admin login via userpass
VAULT_ADDR="${MAIN_ADDR}" VAULT_TOKEN="${ROOT_TOKEN}" vault auth enable userpass 2>/dev/null || true
VAULT_ADDR="${MAIN_ADDR}" VAULT_TOKEN="${ROOT_TOKEN}" vault write "auth/userpass/users/${ADMIN_USER}" \
  password="${ADMIN_PASS}" \
  policies="admin" >/dev/null

# Machine/app login for Ansible via AppRole
VAULT_ADDR="${MAIN_ADDR}" VAULT_TOKEN="${ROOT_TOKEN}" vault auth enable approle 2>/dev/null || true
VAULT_ADDR="${MAIN_ADDR}" VAULT_TOKEN="${ROOT_TOKEN}" vault write auth/approle/role/ansible-role \
  token_policies="ansible-read" \
  token_ttl=1h \
  token_max_ttl=4h >/dev/null

ANSIBLE_CREDS="${HOME}/vault-ansible-approle.json"
ROLE_ID=$(VAULT_ADDR="${MAIN_ADDR}" VAULT_TOKEN="${ROOT_TOKEN}" vault read -field=role_id auth/approle/role/ansible-role/role-id)
SECRET_ID=$(VAULT_ADDR="${MAIN_ADDR}" VAULT_TOKEN="${ROOT_TOKEN}" vault write -f -field=secret_id auth/approle/role/ansible-role/secret-id)

jq -n --arg role_id "${ROLE_ID}" --arg secret_id "${SECRET_ID}" \
  '{role_id: $role_id, secret_id: $secret_id}' > "${ANSIBLE_CREDS}"
chmod 600 "${ANSIBLE_CREDS}"

echo ""
echo "✅ Vault setup complete!"
echo "🌐 Vault UI / API     : http://localhost:8200"
echo "👤 Admin Userpass     : ${ADMIN_USER} (pass: ${ADMIN_PASS})"
echo "🤖 Ansible Role ID    : ${ROLE_ID}"
echo "🔐 Ansible Secret ID  : ${SECRET_ID} (saved to ${ANSIBLE_CREDS})"
echo "🔑 Recovery Key       : ${RECOVERY_KEY}"
echo "🎫 Root Token         : ${ROOT_TOKEN}"
