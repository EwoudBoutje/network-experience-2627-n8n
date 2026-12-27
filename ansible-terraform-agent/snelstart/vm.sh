#!/bin/bash
# Zet de hele testopstelling op één Debian-VM: n8n, proxmox-mcp, opentofu-mcp, ansible-mcp en infra-tf.
#
#   sudo bash ansible-terraform-agent/snelstart/vm.sh
#
# Verwacht infra-test.env (gemaakt door proxmox.sh) in de map van de gebruiker, of als eerste argument.
# Taalmodel meegeven (mag ook later in n8n):
#   sudo LLM_URL=https://<server>/v1 LLM_KEY=<sleutel> LLM_MODEL=<model> bash .../vm.sh
# Herhaalbaar: bestaande sleutels, configuratie en workflows blijven staan.
set -euo pipefail

stop() { echo "FOUT: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || stop "voer dit uit met sudo."

HIER="$(cd "$(dirname "$0")" && pwd)"
AGENT="$(cd "$HIER/.." && pwd)"
PXMCP="$(cd "$AGENT/../Proxmox_agent_dashboard/proxmox-agent" 2>/dev/null && pwd)" \
  || stop "Proxmox_agent_dashboard/proxmox-agent ontbreekt naast ansible-terraform-agent. Kopieer beide mappen."
WAARDEN="${1:-$(getent passwd "${SUDO_USER:-root}" | cut -d: -f6)/infra-test.env}"
[ -r "$WAARDEN" ] || stop "$WAARDEN niet gevonden. Maak het met proxmox.sh op de Proxmox-node en kopieer het naar hier."
# shellcheck disable=SC1090
. "$WAARDEN"
SECRETS="$AGENT/n8n-vm/secrets"
CONF=/etc/infra-agent
export DEBIAN_FRONTEND=noninteractive

echo "== 1/6 Docker"
if ! docker compose version >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl openssl python3 >/dev/null
  install -d -m 0755 /etc/apt/keyrings
  . /etc/os-release
  curl -fsSL "https://download.docker.com/linux/$ID/gpg" -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$ID $VERSION_CODENAME stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
fi
systemctl enable --now docker >/dev/null 2>&1 || stop "Docker start niet. Kijk met: sudo journalctl -u docker -n 30"
docker network inspect proxmox-tools >/dev/null 2>&1 || docker network create proxmox-tools >/dev/null

VM_IP="$(ip -4 route get "$PVE_IP" | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
# infra-tf luistert alleen op dit interne Docker-adres: containers bereiken het, het netwerk niet.
INFRA_IP="$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}')"
[ -n "$INFRA_IP" ] || stop "kon het interne Docker-adres niet bepalen."

echo "== 2/6 Sleutels"
# geheim <bestand>: maakt een token als het bestand nog leeg is
geheim() { [ -s "$1" ] || (umask 077; openssl rand -hex 32 > "$1"); }
install -d -m 0755 "$SECRETS"
geheim "$SECRETS/ansible_mcp_token"
geheim "$SECRETS/infra_tf_token"
geheim "$SECRETS/proxmox_mcp_token"
[ -s "$SECRETS/vm_ssh_key" ] || ssh-keygen -q -t ed25519 -N '' -C infra-ansible -f "$SECRETS/vm_ssh_key"
chown 10001:10001 "$SECRETS"/*_token "$SECRETS/vm_ssh_key"
chmod 400 "$SECRETS"/*_token "$SECRETS/vm_ssh_key"
chmod -R o+rX "$AGENT/ansible" && chmod o+r "$AGENT/n8n-vm/mcpservers.json"

echo "== 3/6 infra-tf (OpenTofu)"
base64 -d <<<"$PROXMOX_CA_B64" > /usr/local/share/ca-certificates/proxmox-ca.crt
update-ca-certificates >/dev/null 2>&1
bash "$AGENT/opentofu-vm/setup.sh" > /var/log/infra-setup.log 2>&1 || { tail -20 /var/log/infra-setup.log >&2; stop "setup.sh mislukt, zie /var/log/infra-setup.log"; }

# zet <sleutel> <waarde> <bestand>: vervangt één regel of voegt ze toe, met behoud van eigenaar en rechten
zet() {
  K="$1" V="$2" python3 - "$3" <<'PY'
import os, re, sys
k, v, f = os.environ["K"], os.environ["V"], sys.argv[1]
t = open(f, encoding="utf-8").read()
t, n = re.subn(rf"(?m)^{re.escape(k)}=.*$", lambda _: f"{k}={v}", t)
if not n:    # configuratie van een oudere versie
    t = t.rstrip("\n") + f"\n{k}={v}\n"
open(f, "w", encoding="utf-8").write(t)
PY
}
if grep -q VUL_IN "$CONF/config.env"; then
  zet MCP_TOKEN_AGENT "$(openssl rand -hex 32)" "$CONF/config.env"
  zet APPROVAL_MODE token "$CONF/config.env"
  zet APPROVAL_TOKEN "$(openssl rand -hex 4)" "$CONF/config.env"
  # Klein houden: dit is een testopstelling
  zet MAX_VMS 5 "$CONF/config.env"
  zet MAX_TOTAL_MEMORY_MB 16384 "$CONF/config.env"
fi
zet MCP_HOST "$INFRA_IP" "$CONF/config.env"
zet MCP_TOKEN_ANSIBLE "$(cat "$SECRETS/infra_tf_token")" "$CONF/config.env"
zet ALLOWED_NODES "$NODE" "$CONF/config.env"
zet ALLOWED_STORAGES "$STORAGE" "$CONF/config.env"
zet TEMPLATES "${TEMPLATE_ID:+'$TEMPLATE_ID=Debian 13 genericcloud met qemu-guest-agent'}" "$CONF/config.env"
zet ISO_STORAGE "${ISO_STORAGE:-}" "$CONF/config.env"
grep -q '^IMAGES=' "$CONF/config.env" || zet IMAGES "debian-13,linuxmint-22.3" "$CONF/config.env"
grep -q '^BRONNEN=' "$CONF/config.env" || zet BRONNEN "debian,ubuntu,linuxmint" "$CONF/config.env"
zet POOL "$POOL" "$CONF/config.env"
zet BRIDGE "$BRIDGE" "$CONF/config.env"
zet VLAN "$VLAN" "$CONF/config.env"
zet PROXMOX_VE_ENDPOINT "https://$PVE_IP:8006/" "$CONF/proxmox.env"
zet PROXMOX_VE_API_TOKEN "opentofu@pve!infra=$PROXMOX_VE_API_TOKEN_GEHEIM" "$CONF/proxmox.env"
cat "$SECRETS/vm_ssh_key.pub" > "$CONF/admin_ssh_public_key"
# Het Docker-adres bestaat pas als Docker draait
install -d /etc/systemd/system/infra-tf-mcp.service.d
printf '[Unit]\nAfter=docker.service\nWants=docker.service\n' > /etc/systemd/system/infra-tf-mcp.service.d/docker.conf
systemctl daemon-reload
systemctl restart infra-tf-mcp

echo "== 4/6 MCP-servers bouwen en starten (eerste keer enkele minuten)"
install -d -m 0755 "$PXMCP/certs"
base64 -d <<<"$PROXMOX_CA_B64" > "$PXMCP/certs/proxmox-ca.pem"
chmod 644 "$PXMCP/certs/proxmox-ca.pem"
(umask 077; cat > "$PXMCP/.env" <<EOT
PROXMOX_HOST=$PVE_IP
PROXMOX_PORT=8006
PROXMOX_USER=proxmox-mcp@pve
PROXMOX_TOKEN_NAME=n8n
PROXMOX_TOKEN_VALUE=$PROXMOX_TOKEN_VALUE
PROXMOX_VERIFY_SSL=true
PROXMOX_SERVICE=PVE
MCP_API_KEY=$(cat "$SECRETS/proxmox_mcp_token")
EOT
)
echo "INFRA_TF_URL=http://$INFRA_IP:8001/mcp" > "$AGENT/n8n-vm/.env"
docker compose --progress quiet -f "$PXMCP/compose.yaml" up -d --build
docker compose --progress quiet -f "$AGENT/n8n-vm/compose.yaml" up -d --build

echo "== 5/6 n8n"
n8n() { docker compose --progress quiet -f "$HIER/compose.yaml" "$@"; }
# Ook in een bestaande .env (bv. met alleen N8N_URL) moet de sleutel staan.
grep '^N8N_ENCRYPTION_KEY=.' "$HIER/.env" >/dev/null 2>&1 || (umask 077; echo "N8N_ENCRYPTION_KEY=$(openssl rand -hex 32)" >> "$HIER/.env")
sed -i '/^VM_IP=/d' "$HIER/.env"
echo "VM_IP=$VM_IP" >> "$HIER/.env"
n8n up -d
for _ in $(seq 90); do curl -fs -o /dev/null http://127.0.0.1:5678/healthz/readiness && break; sleep 2; done
curl -fs -o /dev/null http://127.0.0.1:5678/healthz/readiness || stop "n8n start niet. Kijk met: sudo docker compose -f $HIER/compose.yaml logs n8n"

if n8n exec -T n8n n8n list:workflow 2>/dev/null | grep '^infraAgentTest1|' >/dev/null; then
  echo "   workflow staat er al; ik wijzig niets in n8n"
else
  # Credentials en workflow met de juiste adressen; via stdin, zodat er geen geheimen op schijf blijven
  importeer() { n8n exec -T n8n sh -c "umask 077; cat > /tmp/i.json; n8n import:$1 --input=/tmp/i.json; r=\$?; rm -f /tmp/i.json; exit \$r" >/dev/null; }
  export INFRA_IP LLM_URL="${LLM_URL:-}" LLM_KEY="${LLM_KEY:-}" LLM_MODEL="${LLM_MODEL:-}"
  T_PX="$(cat "$SECRETS/proxmox_mcp_token")" T_ANS="$(cat "$SECRETS/ansible_mcp_token")" \
  T_TF="$(sed -n 's/^MCP_TOKEN_AGENT=//p' "$CONF/config.env")" python3 - <<'PY' | importeer credentials
import json, os
E = os.environ
uit = [{"id": f"infra{i}", "name": n, "type": "httpHeaderAuth", "data": {"name": "Authorization", "value": "Bearer " + E[v]}}
       for i, n, v in (("CredProxmox", "proxmox-mcp", "T_PX"), ("CredTofu", "infra-tf", "T_TF"), ("CredAnsible", "ansible-mcp", "T_ANS"))]
if E["LLM_KEY"]:
    data = {"apiKey": E["LLM_KEY"], **({"url": E["LLM_URL"]} if E["LLM_URL"] else {})}
    uit.append({"id": "infraCredLLM", "name": "LLM", "type": "openAiApi", "data": data})
print(json.dumps(uit))
PY
  python3 - "$AGENT/workflow.json" <<'PY' | importeer workflow
import json, os, sys
E = os.environ
w = json.load(open(sys.argv[1], encoding="utf-8"))
w["id"], w["active"] = "infraAgentTest1", False
cred = {"Proxmox": ("infraCredProxmox", "proxmox-mcp"), "Ansible": ("infraCredAnsible", "ansible-mcp"),
        "Infra (OpenTofu)": ("infraCredTofu", "infra-tf"), "Verlopen deployments": ("infraCredTofu", "infra-tf")}
for n in w["nodes"]:
    if n["name"] in cred:
        n["credentials"] = {"httpHeaderAuth": dict(zip(("id", "name"), cred[n["name"]]))}
    if "endpointUrl" in n["parameters"]:
        n["parameters"]["endpointUrl"] = n["parameters"]["endpointUrl"].replace("IP_VAN_OPENTOFU_VM", E["INFRA_IP"])
    if n["name"] == "Chat Model":
        if E["LLM_KEY"]:
            n["credentials"] = {"openAiApi": {"id": "infraCredLLM", "name": "LLM"}}
        if E["LLM_MODEL"]:
            n["parameters"]["model"] = {"__rl": True, "value": E["LLM_MODEL"], "mode": "id"}
print(json.dumps(w))
PY
fi

echo "== 6/6 Controle"
FOUT=0
meld() { if [ "$2" = 0 ]; then echo "   OK    $1"; else echo "   FOUT  $1"; FOUT=1; fi; }
# mcp <adres> <token>: 200 als de server de aanmelding aanvaardt; getest vanuit de n8n-container
mcp() {
  n8n exec -T -e U="$1" -e T="$2" n8n node -e '
    fetch(process.env.U, {method: "POST", headers: {"content-type": "application/json", accept: "application/json, text/event-stream",
      ...(process.env.T ? {authorization: "Bearer " + process.env.T} : {})},
      body: JSON.stringify({jsonrpc: "2.0", id: 1, method: "initialize", params: {protocolVersion: "2025-03-26", capabilities: {}, clientInfo: {name: "test", version: "1"}}})})
    .then(r => process.exit(r.status === 200 ? 0 : 1), () => process.exit(1))' </dev/null >/dev/null 2>&1
}
# probeer <omschrijving> <commando...>: tot 1 minuut opnieuw, want servers starten nog op
probeer() { local o="$1"; shift; for _ in $(seq 12); do "$@" && { meld "$o" 0; return; }; sleep 5; done; meld "$o" 1; }
probeer "n8n -> infra-tf" mcp "http://$INFRA_IP:8001/mcp" "$(sed -n 's/^MCP_TOKEN_AGENT=//p' "$CONF/config.env")"
probeer "n8n -> ansible-mcp" mcp http://ansible-mcp:8000/mcp "$(cat "$SECRETS/ansible_mcp_token")"
probeer "n8n -> opentofu-mcp" mcp http://opentofu-mcp:8080/mcp ""
probeer "n8n -> proxmox-mcp" mcp http://proxmox-mcp:8000/mcp "$(cat "$SECRETS/proxmox_mcp_token")"
pve_token() { curl -fs -o /dev/null -H "Authorization: PVEAPIToken=$1" "https://$PVE_IP:8006/api2/json/version"; }
probeer "OpenTofu-token op Proxmox" pve_token "opentofu@pve!infra=$PROXMOX_VE_API_TOKEN_GEHEIM"
probeer "proxmox-mcp-token op Proxmox" pve_token "proxmox-mcp@pve!n8n=$PROXMOX_TOKEN_VALUE"
ping_mcp() { docker compose -f "$AGENT/n8n-vm/compose.yaml" exec -T ansible-mcp sh -c 'cd /opt/infra-agent/ansible && ansible-playbook playbooks/ping.yml' </dev/null >/dev/null 2>&1; }
probeer "ansible-mcp -> proxmox-mcp" ping_mcp

echo
echo "n8n:                http://$VM_IP:5678   (maak bij het eerste bezoek een account)"
if grep -q '^APPROVAL_MODE=email' "$CONF/config.env"; then
  echo "Goedkeuring:        per e-mail naar $(sed -n 's/^APPROVERS=//p' "$CONF/config.env")"
else
  echo "Goedkeuringstoken:  $(sed -n 's/^APPROVAL_TOKEN=//p' "$CONF/config.env")   (vraagt de agent in de chat)"
fi
[ -n "${LLM_KEY:-}" ] || echo "Taalmodel:          kies in de node 'Chat Model' een credential en een model"
[ "$FOUT" = 0 ] || stop "niet alles werkt; zie de regels met FOUT hierboven."
