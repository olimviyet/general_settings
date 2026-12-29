#!/usr/bin/env bash
set -euo pipefail

# Installs HashiCorp Vault, configures systemd, initializes, and unseals Vault on Ubuntu WSL.

if [ "$(ps -p 1 -o comm=)" != "systemd" ]; then
  echo "Enabling systemd in /etc/wsl.conf..."
  sudo tee /etc/wsl.conf >/dev/null <<EOF
[boot]
systemd=true
EOF
  echo "⚠️  systemd was just enabled. Run 'wsl --shutdown' in Windows PowerShell, reopen this WSL distro, and re-run this script."
  exit 0
fi

echo "1/4 Installing HashiCorp Vault APT repository and package..."
sudo apt-get update -qq
sudo apt-get install -y -qq wget gpg lsb-release curl jq

if [ ! -f /usr/share/keyrings/hashicorp-archive-keyring.gpg ]; then
  wget -qO- https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
fi

CODENAME=$(grep -oP '(?<=UBUNTU_CODENAME=).*' /etc/os-release || lsb_release -cs)
echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com ${CODENAME} main" | sudo tee /etc/apt/sources.list.d/hashicorp.list >/dev/null

sudo apt-get update -qq
sudo apt-get install -y -qq vault

echo "2/4 Configuring /etc/vault.d/vault.hcl..."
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

api_addr = "http://127.0.0.1:8200"
EOF

echo "3/4 Enabling and starting vault.service..."
sudo systemctl daemon-reload
sudo systemctl enable --now vault

export VAULT_ADDR="http://127.0.0.1:8200"
if ! grep -q "VAULT_ADDR=" "${HOME}/.bashrc"; then
  echo 'export VAULT_ADDR="http://127.0.0.1:8200"' >> "${HOME}/.bashrc"
fi

for _ in {1..15}; do
  if curl -s "${VAULT_ADDR}/v1/sys/health" >/dev/null; then
    break
  fi
  sleep 1
done

echo "4/4 Initializing and unsealing Vault..."
KEYS_FILE="${HOME}/vault-init-keys.json"
STATUS_JSON=$(vault status -format=json 2>/dev/null || true)
INITIALIZED=$(echo "${STATUS_JSON}" | jq -r '.initialized // false')

if [ "${INITIALIZED}" != "true" ]; then
  vault operator init -key-shares=1 -key-threshold=1 -format=json > "${KEYS_FILE}"
  chmod 600 "${KEYS_FILE}"
  echo "Saved Unseal Key and Root Token to ${KEYS_FILE}"
fi

UNSEAL_KEY=$(jq -r '.unseal_keys_b64[0]' "${KEYS_FILE}")
ROOT_TOKEN=$(jq -r '.root_token' "${KEYS_FILE}")

SEALED=$((vault status -format=json 2>/dev/null || true) | jq -r '.sealed // true')
if [ "${SEALED}" == "true" ]; then
  vault operator unseal "${UNSEAL_KEY}" >/dev/null
fi

echo ""
echo "✅ Vault is running and unsealed at http://localhost:8200"
echo "🔑 Unseal Key : ${UNSEAL_KEY}"
echo "🎫 Root Token : ${ROOT_TOKEN}"

