#!/bin/bash
# Richt de OpenTofu-VM in als MCP-server "infra-tf" voor de n8n-agent.
# Uitvoeren als root, vanuit een kopie van de repository op de OpenTofu-VM:
#
#   sudo bash ./ansible-terraform-agent/opentofu-vm/setup.sh
#
# Herhaalbaar: bestaande configuratie in /etc/infra-agent wordt niet overschreven.
# Na een git pull: opnieuw uitvoeren om module en server bij te werken. Dat werkt ook als
# deze VM nog met de Terraform-versie van dit project is ingericht.
set -euo pipefail

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
MODULE_SRC="$(cd "$SRC_DIR/../opentofu" && pwd)"
[ "$(id -u)" -eq 0 ] || { echo "Voer uit als root (sudo)." >&2; exit 1; }

echo "== Pakketten"
apt-get update -qq
apt-get install -y -qq python3 python3-venv ca-certificates curl gnupg xorriso >/dev/null
# Officiële OpenTofu-repository: https://opentofu.org/docs/intro/install/deb/
# Een bestaand terraform-pakket blijft staan; infra-tf gebruikt het niet.
if ! command -v tofu >/dev/null; then
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://get.opentofu.org/opentofu.gpg -o /etc/apt/keyrings/opentofu.gpg
  curl -fsSL https://packages.opentofu.org/opentofu/tofu/gpgkey \
    | gpg --no-tty --batch --yes --dearmor -o /etc/apt/keyrings/opentofu-repo.gpg
  signed_by="signed-by=/etc/apt/keyrings/opentofu.gpg,/etc/apt/keyrings/opentofu-repo.gpg"
  printf '%s [%s] https://packages.opentofu.org/opentofu/tofu/any/ any main\n' deb "$signed_by" deb-src "$signed_by" \
    > /etc/apt/sources.list.d/opentofu.list
  chmod a+r /etc/apt/keyrings/opentofu.gpg /etc/apt/keyrings/opentofu-repo.gpg /etc/apt/sources.list.d/opentofu.list
  apt-get update -qq
  apt-get install -y -qq tofu >/dev/null
fi
tofu version | sed -n 1p

echo "== Gebruiker tfrunner en mappen"
id tfrunner >/dev/null 2>&1 || useradd --system --home-dir /var/lib/infra-agent --create-home --shell /usr/sbin/nologin tfrunner
install -d -o tfrunner -g tfrunner -m 0750 /var/lib/infra-agent /var/lib/infra-agent/deployments \
  /var/lib/infra-agent/archive /var/lib/infra-agent/plugin-cache /var/log/infra-agent
install -d -o root -g tfrunner -m 0750 /etc/infra-agent

echo "== Python-omgeving"
[ -x /opt/infra-agent/venv/bin/python ] || python3 -m venv /opt/infra-agent/venv
/opt/infra-agent/venv/bin/pip install -q --upgrade pip
/opt/infra-agent/venv/bin/pip install -q "fastmcp>=2.12,<3"

echo "== Code (module + server)"
install -d -o root -g root -m 0755 /opt/infra-agent/bin
rm -rf /opt/infra-agent/module.new
install -d -o root -g root -m 0755 /opt/infra-agent/module.new
install -o root -g root -m 0644 "$MODULE_SRC"/*.tf /opt/infra-agent/module.new/
if [ -f "$MODULE_SRC/.terraform.lock.hcl" ]; then
  install -m 0644 "$MODULE_SRC/.terraform.lock.hcl" /opt/infra-agent/module.new/
fi
rm -rf /opt/infra-agent/module && mv /opt/infra-agent/module.new /opt/infra-agent/module
install -m 0644 "$SRC_DIR/infra_tf_mcp.py" "$SRC_DIR/infra_iso.py" /opt/infra-agent/bin/
install -d -o root -g root -m 0755 /opt/infra-agent/iso
install -o root -g root -m 0644 "$SRC_DIR"/iso/* /opt/infra-agent/iso/
install -m 0644 "$SRC_DIR/infra-tf-mcp.service" /etc/systemd/system/infra-tf-mcp.service

echo "== Configuratie"
if [ ! -f /etc/infra-agent/config.env ]; then
  install -o root -g tfrunner -m 0640 "$SRC_DIR/config.env.example" /etc/infra-agent/config.env
  echo "   -> vul /etc/infra-agent/config.env in"
fi
if [ ! -f /etc/infra-agent/proxmox.env ]; then
  install -o root -g tfrunner -m 0640 "$SRC_DIR/proxmox.env.example" /etc/infra-agent/proxmox.env
  echo "   -> vul /etc/infra-agent/proxmox.env in"
fi
if [ ! -s /etc/infra-agent/admin_ssh_public_key ]; then
  install -o root -g tfrunner -m 0640 /dev/null /etc/infra-agent/admin_ssh_public_key
  echo "   -> zet de publieke sleutel van ansible-mcp (vm_ssh_key.pub) in /etc/infra-agent/admin_ssh_public_key"
fi

if ! grep -q '^ISO_STORAGE=' /etc/infra-agent/config.env; then
  echo "   -> nieuw: zet IMAGES en ISO_STORAGE in /etc/infra-agent/config.env om VM's vanaf een ISO te installeren (zie config.env.example)"
elif ! grep -q '^BRONNEN=' /etc/infra-agent/config.env; then
  echo "   -> nieuw: zet BRONNEN in /etc/infra-agent/config.env om ook andere versies van de officiële site te laten zoeken (zie config.env.example)"
fi

systemctl daemon-reload
systemctl enable infra-tf-mcp.service >/dev/null
if grep -q VUL_IN /etc/infra-agent/config.env /etc/infra-agent/proxmox.env || [ ! -s /etc/infra-agent/admin_ssh_public_key ]; then
  echo
  echo "Configuratie nog niet volledig: vul de bestanden in /etc/infra-agent in en start dan:"
  echo "  sudo systemctl restart infra-tf-mcp && sudo systemctl status infra-tf-mcp"
else
  systemctl restart infra-tf-mcp.service
  systemctl --no-pager --lines=5 status infra-tf-mcp.service || true
fi

echo
echo "Nog te doen (eenmalig):"
echo "  - Proxmox-CA vertrouwen: cp proxmox-ca.pem /usr/local/share/ca-certificates/proxmox-ca.crt && update-ca-certificates"
echo "  - Firewall: poort \${MCP_PORT:-8001}/tcp alleen toelaten vanaf het IP van de n8n-VM"
