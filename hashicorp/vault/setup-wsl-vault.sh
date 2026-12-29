#!/usr/bin/env bash
set -euo pipefail

# Installs HashiCorp Vault on Ubuntu WSL, configures a Transit unsealer on port 8201,
# auto-unseals the primary Vault service on port 8200, and enables the KV v2 secrets engine.

if [ "$(ps -p 1 -o comm=)" != "systemd" ]; then
  echo "Enabling systemd in /etc/wsl.conf..."
  sudo tee /etc/wsl.conf >/dev/null <<EOF
[boot]
systemd=true
EOF
  echo "⚠️  systemd enabled. Run 'wsl --shutdown' in Windows PowerShell, reopen WSL, and re-run this script."
  exit 0
fi

echo "1/5 Installing HashiCorp Vault..."
sudo apt-get update -qq
sudo apt-get install -y -qq wget gpg lsb-release curl jq

if [ ! -f /usr/share/keyrings/hashicorp-archive-keyring.gpg ]; then  
  wget -qO- https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
fi

CODENAME=$(grep -oP '(?<=UBUNTU_CODENAME=).*' /etc/os-release || lsb_release -cs)
echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com ${CODENAME} main" | sudo tee /etc/apt/sources.list.d/hashicorp.list >/dev/null

sudo apt-get update -qq
sudo apt-get install -y -qq vault

echo "2/5 Configuring vault-unsealer service (port 8201)..."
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

echo "3/5 Initializing, unsealing, and configuring Transit on port 8201..."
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

echo "4/5 Configuring primary Vault service (port 8200) with Transit auto-unseal..."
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

# Ensure primary vault waits for vault-unsealer on WSL boot
sudo mkdir -p /etc/systemd/system/vault.service.d
sudo tee /etc/systemd/system/vault.service.d/override.conf >/dev/null <<EOF
[Unit]
After=vault-unsealer.service
Requires=vault-unsealer.service

[Service]
Restart=on-failure
RestartSec=3
EOF

sudo systemctl daemon-reload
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

echo "5/5 Initializing primary Vault on port 8200 and enabling KV v2..."
MAIN_KEYS="${HOME}/vault-main-keys.json"
MAIN_INIT=$((VAULT_ADDR="${MAIN_ADDR}" vault status -format=json 2>/dev/null || true) | jq -r '.initialized // false')

if [ "${MAIN_INIT}" != "true" ]; then
  VAULT_ADDR="${MAIN_ADDR}" vault operator init -recovery-shares=1 -recovery-threshold=1 -format=json > "${MAIN_KEYS}"
  chmod 600 "${MAIN_KEYS}"
fi

RECOVERY_KEY=$(jq -r '.recovery_keys_b64[0]' "${MAIN_KEYS}")
ROOT_TOKEN=$(jq -r '.root_token' "${MAIN_KEYS}")

# Enable KV v2 secrets engine at secret/ (idempotent)
VAULT_ADDR="${MAIN_ADDR}" VAULT_TOKEN="${ROOT_TOKEN}" vault secrets enable -path=secret kv-v2 2>/dev/null || true

echo ""
echo "✅ Both Vault services are up, auto-unsealed, and KV v2 is enabled at secret/!"
echo "🌐 Vault UI / API : http://localhost:8200"
echo "🔑 Recovery Key   : ${RECOVERY_KEY}"
echo "🎫 Root Token     : ${ROOT_TOKEN}"
