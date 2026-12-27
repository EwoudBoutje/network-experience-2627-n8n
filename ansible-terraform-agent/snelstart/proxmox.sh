#!/bin/bash
# Bereidt een Proxmox-node voor op de OpenTofu- en Ansible-agent. Uitvoeren als root op de node:
#
#   bash proxmox.sh            alles: template, rechten en een test-VM
#   bash proxmox.sh template   alleen het template (Debian 13 met qemu-guest-agent); niet nodig voor VM's vanaf een ISO
#   bash proxmox.sh rechten    alleen pool, ISO-opslag, rollen, gebruikers en tokens (minimale rechten)
#   bash proxmox.sh testvm     alleen de VM waar vm.sh op draait
#   bash proxmox.sh controle   wijzigt niets: toont of nummers, pool en netwerk vrij zijn
#   bash proxmox.sh bewijs <vmid>   wijzigt niets: toont dat de tokens niet aan deze bestaande VM kunnen
#
# Is deze Proxmox al in gebruik? Volg dan workshop-bestaande-proxmox.md en voer dit nooit zonder keuze uit.
# Instellen kan met variabelen, bv.:  STORAGE=local-zfs BRIDGE=vmbr1 VLAN=120 bash proxmox.sh
# Herhaalbaar: wat al bestaat, blijft staan. Tokens en waarden komen in /root/infra-test.env.
set -euo pipefail

[ "$(id -u)" -eq 0 ] && command -v pveum >/dev/null || { echo "Voer dit als root uit op een Proxmox-node." >&2; exit 1; }
stop() { echo "FOUT: $*" >&2; exit 1; }

NODE="$(hostname -s)"
STORAGE="${STORAGE:-$(pvesm status --content images --enabled 1 | awk 'NR > 1 && $3 == "active" { print $1; exit }')}"
BRIDGE="${BRIDGE:-vmbr0}"
VLAN="${VLAN:-}"
TEMPLATE_ID="${TEMPLATE_ID:-9000}"
POOL="${POOL:-infra-agent}"
TESTVM_ID="${TESTVM_ID:-200}"
ISO_STORAGE="${ISO_STORAGE:-infra-iso}"
ISO_MAP="${ISO_MAP:-/var/lib/infra-iso}"
SSH_KEY="${SSH_KEY:-/root/laptop.pub}"
UIT=/root/infra-test.env

[ -n "$STORAGE" ] || stop "geen actieve storage voor VM-schijven gevonden. Geef ze mee: STORAGE=<naam> bash proxmox.sh"
pvesm status --storage "$STORAGE" >/dev/null || stop "storage '$STORAGE' bestaat niet."
ip link show "$BRIDGE" >/dev/null 2>&1 || stop "bridge '$BRIDGE' bestaat niet. Geef ze mee: BRIDGE=<naam> bash proxmox.sh"

# Adres voor de API. Het moet in het certificaat staan, anders weigeren OpenTofu en proxmox-mcp.
PVE_IP="${PVE_IP:-$(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')}"
CERT=/etc/pve/local/pve-ssl.pem
openssl x509 -in "$CERT" -noout -checkip "$PVE_IP" | grep 'does match' >/dev/null \
  || stop "$PVE_IP staat niet in het certificaat van deze node. Voer uit: pvecm updatecerts --force && systemctl restart pveproxy"

# Met een VLAN krijgt het token alleen rechten op dat VLAN, niet op de rest van de bridge.
NETPAD="/sdn/zones/localnetwork/$BRIDGE"
[ -z "$VLAN" ] || NETPAD="$NETPAD/$VLAN"

# vreemde_leden: VM's in de pool die niet van de agent zijn (buiten 5000-5999)
vreemde_leden() {
  pvesh get "/pools/$POOL" --output-format json 2>/dev/null | grep -oE '"vmid":"?[0-9]+' | grep -oE '[0-9]+$' \
    | awk '$1 < 5000 || $1 > 5999' | xargs || true
}

controle() {
  local bezet
  echo "Node $NODE ($(pveversion | cut -d/ -f1-2)), API-adres $PVE_IP"
  echo "Storage:        $(pvesm status --storage "$STORAGE" | awk 'NR == 2 { printf "%s (%s), %d GB vrij", $1, $2, $6 / 1048576 }')"
  echo "ISO-opslag:     $ISO_STORAGE $(pvesm status --storage "$ISO_STORAGE" >/dev/null 2>&1 && echo 'bestaat al' || echo "wordt de map $ISO_MAP"); $(df -BG --output=avail /var/lib | awk 'NR == 2 { print $1 }') vrij"
  echo "Netwerk:        $BRIDGE${VLAN:+, VLAN $VLAN}"
  echo "Geheugen vrij:  $(free -g | awk '/^Mem/ { print $7 }') GB"
  bezet="$(pvesh get /cluster/resources --type vm --output-format json | grep -oE '"vmid":[0-9]+' | cut -d: -f2 | sort -n)"
  if grep -x "$TEMPLATE_ID" <<<"$bezet" >/dev/null; then
    echo "Template-ID:    $TEMPLATE_ID is BEZET; dat telt alleen als je ook een template wilt maken"
  else
    echo "Template-ID:    $TEMPLATE_ID is vrij"
  fi
  bezet="$(awk '$1 >= 5000 && $1 <= 5999' <<<"$bezet" | xargs)"
  echo "VMID 5000-5999: ${bezet:-vrij}${bezet:+ is BEZET; de agent gebruikt deze nummers}"
  if pveum pool list --output-format json | grep "\"poolid\":\"$POOL\"" >/dev/null; then
    bezet="$(vreemde_leden)"
    echo "Pool $POOL: bestaat al${bezet:+, maar bevat andere VM-nummers: $bezet}"
  else
    echo "Pool $POOL: nog niet aangemaakt"
  fi
}

bewijs() {
  local vm="${1:-}" naam geheim api="https://$PVE_IP:8006/api2/json" fout=0
  [[ "$vm" =~ ^[0-9]+$ ]] || stop "geef het nummer van een bestaande VM mee die niet van de agent is: bash proxmox.sh bewijs 101"
  [ -r "$UIT" ] || stop "$UIT ontbreekt. Voer eerst uit: bash proxmox.sh rechten"
  # shellcheck disable=SC1090
  . "$UIT"
  code() { curl -s -o /dev/null -w '%{http_code}' --cacert /etc/pve/pve-root-ca.pem -H "Authorization: PVEAPIToken=$naam=$geheim" "$api$1"; }
  for naam in 'opentofu@pve!infra' 'proxmox-mcp@pve!n8n'; do
    geheim="$PROXMOX_VE_API_TOKEN_GEHEIM"; [[ "$naam" == opentofu* ]] || geheim="$PROXMOX_TOKEN_VALUE"
    # Eerst bewijzen dat het token zelf werkt; anders zegt een weigering niets.
    [ "$(code /version)" = 200 ] || stop "token $naam werkt niet, dus deze test bewijst niets."
    for pad in status/current config; do
      if [ "$(code "/nodes/$NODE/qemu/$vm/$pad")" = 403 ]; then echo "   OK    $naam: geen toegang tot VM $vm ($pad)"
      else echo "   FOUT  $naam: geen weigering voor VM $vm ($pad)"; fout=1; fi
    done
    echo "         $naam ziet deze VM's: $(curl -s --cacert /etc/pve/pve-root-ca.pem -H "Authorization: PVEAPIToken=$naam=$geheim" "$api/cluster/resources?type=vm" | grep -oE '"vmid":[0-9]+' | cut -d: -f2 | sort -n | xargs)"
  done
  [ "$fout" = 0 ] || stop "een token kan te veel, of VM $vm staat niet op deze node. Ga niet verder."
}

maak_template() {
  echo "== Template $TEMPLATE_ID"
  if qm status "$TEMPLATE_ID" >/dev/null 2>&1; then
    qm config "$TEMPLATE_ID" | grep '^template: 1' >/dev/null || stop "VM $TEMPLATE_ID bestaat al en is geen template. Kies een ander nummer met TEMPLATE_ID=..."
    echo "   bestaat al"
    return
  fi
  local img=/var/lib/vz/template/infra-debian13.qcow2
  if [ ! -f "$img" ]; then
    command -v virt-customize >/dev/null && command -v dhcpcd >/dev/null || {
      apt-get update -qq || echo "   let op: apt-get update gaf een fout (enterprise-repository zonder abonnement?); ik ga door"
      # dhcpcd-base: zonder DHCP-client heeft virt-customize op Debian 13 geen netwerk
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends libguestfs-tools dhcpcd-base >/dev/null
    }
    mkdir -p "${img%/*}"
    wget -q --show-progress -O "$img.deel" https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2
    echo "   qemu-guest-agent toevoegen (enkele minuten)"
    LIBGUESTFS_BACKEND=direct virt-customize -q -a "$img.deel" --install qemu-guest-agent --truncate /etc/machine-id
    mv "$img.deel" "$img"
  fi
  # Op mappen (dir, nfs) is qcow2 nodig voor snapshots; andere storages kiezen zelf.
  local fmt="" soort
  soort="$(pvesm status --storage "$STORAGE" | awk 'NR == 2 { print $2 }')"
  case "$soort" in dir|nfs|cifs|btrfs) fmt=",format=qcow2" ;; esac
  qm create "$TEMPLATE_ID" --name tpl-debian13 --memory 1024 --cores 1 --ostype l26 \
    --net0 "virtio,bridge=$BRIDGE${VLAN:+,tag=$VLAN}" --scsihw virtio-scsi-pci --agent enabled=1 --serial0 socket --vga serial0
  qm set "$TEMPLATE_ID" --scsi0 "$STORAGE:0,import-from=$img$fmt" >/dev/null
  qm set "$TEMPLATE_ID" --ide2 "$STORAGE:cloudinit" --boot order=scsi0 >/dev/null
  qm template "$TEMPLATE_ID" >/dev/null
  rm -f "$img"
  echo "   klaar"
}

# rol <naam> <rechten>: maakt de rol of zet de rechten terug op precies deze lijst
rol() {
  if pveum role list --output-format json | grep "\"roleid\":\"$1\"" >/dev/null; then
    pveum role modify "$1" -privs "$2"
  else
    pveum role add "$1" -privs "$2"
  fi
}

# geef <pad> <rol> <gebruiker> <token>: gebruiker EN token, want het token krijgt enkel wat beide hebben
geef() {
  pveum acl modify "$1" -user "$3" -role "$2"
  pveum acl modify "$1" -token "$3!$4" -role "$2"
}

# token <gebruiker> <naam> <variabele>: hergebruikt het token uit $UIT, anders een nieuw
token() {
  local oud
  pveum user list --output-format json | grep "\"userid\":\"$1\"" >/dev/null || pveum user add "$1" -comment "infra-agent"
  oud="$(sed -n "s/^$3='\(.*\)'$/\1/p" "$UIT" 2>/dev/null || true)"
  if pveum user token list "$1" --output-format json | grep "\"tokenid\":\"$2\"" >/dev/null; then
    [ -n "$oud" ] && { TOKEN="$oud"; return; }
    [ "${NIEUWE_TOKENS:-}" = 1 ] || stop "token $1!$2 bestaat al, maar het geheim staat niet in $UIT. Vervang het met: NIEUWE_TOKENS=1 bash proxmox.sh rechten (het oude werkt dan niet meer)"
    pveum user token remove "$1" "$2"
  fi
  TOKEN="$(pveum user token add "$1" "$2" -privsep 1 --output-format json | sed -n 's/.*"value":"\([^"]*\)".*/\1/p')"
  [ -n "$TOKEN" ] || stop "kon het token $1!$2 niet aanmaken."
}

# Aparte opslag voor de ISO's van de agent: het token mag daar bestanden plaatsen en wissen, en nergens anders.
maak_iso_opslag() {
  if ! pvesm status --storage "$ISO_STORAGE" >/dev/null 2>&1; then
    pvesm add dir "$ISO_STORAGE" --path "$ISO_MAP" --content iso --nodes "$NODE" >/dev/null
  fi
  local andere
  andere="$(pvesm list "$ISO_STORAGE" --content iso | awk 'NR > 1 { print $1 }' | grep -v ':iso/infra-' | xargs || true)"
  [ -z "$andere" ] || stop "op $ISO_STORAGE staan ISO's die niet van de agent zijn: $andere. Kies een aparte opslag met ISO_STORAGE=..."
}

maak_rechten() {
  echo "== Pool en rechten"
  local sjabloon=""
  # Alleen het template dat dit script zelf gemaakt heeft: nummer 9000 kan ook van iemand anders zijn.
  if qm config "$TEMPLATE_ID" 2>/dev/null | grep -x 'name: tpl-debian13' >/dev/null; then
    sjabloon="$TEMPLATE_ID"
    # Klonen mag alleen als het template in hetzelfde netwerk zit als waar het token rechten op heeft.
    local net; net="$(qm config "$TEMPLATE_ID" | sed -n 's/^net0: //p'),"
    [[ "$net" == *"bridge=$BRIDGE,"* ]] && { [ -z "$VLAN" ] || [[ "$net" == *"tag=$VLAN,"* ]]; } \
      || stop "template $TEMPLATE_ID zit niet in $BRIDGE${VLAN:+ VLAN $VLAN}. Pas het aan met: qm set $TEMPLATE_ID --net0 virtio,bridge=$BRIDGE${VLAN:+,tag=$VLAN}"
  fi
  maak_iso_opslag
  pveum pool list --output-format json | grep "\"poolid\":\"$POOL\"" >/dev/null || pveum pool add "$POOL" -comment "VM's van de infra-agent"
  # De tokens krijgen rechten op alles in de pool: er mag dus niets anders in zitten.
  local vreemd; vreemd="$(vreemde_leden)"
  [ -z "$vreemd" ] || stop "in pool $POOL zitten VM's die niet van de agent zijn: $vreemd. Kies een andere pool met POOL=..."

  local agent=VM.GuestAgent.Audit
  [ "$(pveversion | sed 's|pve-manager/\([0-9]*\).*|\1|')" -ge 9 ] || agent=VM.Monitor    # PVE 8

  # OpenTofu: VM's maken, wijzigen en verwijderen, alleen in de pool
  rol InfraTofuPool "VM.Allocate VM.Audit VM.PowerMgmt VM.Config.CPU VM.Config.Memory VM.Config.Disk VM.Config.Network VM.Config.Options VM.Config.HWType VM.Config.Cloudinit VM.Config.CDROM $agent Pool.Audit"
  [ -z "$sjabloon" ] || rol InfraTofuTemplate "VM.Clone"
  rol InfraTofuStorage "Datastore.AllocateSpace"
  rol InfraTofuIso "Datastore.AllocateTemplate Datastore.Audit"
  rol InfraTofuNetwerk "SDN.Use"
  token opentofu@pve infra PROXMOX_VE_API_TOKEN_GEHEIM; local tofu="$TOKEN"
  geef "/pool/$POOL" InfraTofuPool opentofu@pve infra
  [ -z "$sjabloon" ] || geef "/vms/$sjabloon" InfraTofuTemplate opentofu@pve infra
  geef "/storage/$STORAGE" InfraTofuStorage opentofu@pve infra
  geef "/storage/$ISO_STORAGE" InfraTofuIso opentofu@pve infra
  if [ -n "$VLAN" ]; then    # ruimere rechten van een vorige keer weghalen
    pveum acl delete "/sdn/zones/localnetwork/$BRIDGE" -user opentofu@pve -role InfraTofuNetwerk 2>/dev/null || true
    pveum acl delete "/sdn/zones/localnetwork/$BRIDGE" -token 'opentofu@pve!infra' -role InfraTofuNetwerk 2>/dev/null || true
  fi
  geef "$NETPAD" InfraTofuNetwerk opentofu@pve infra

  # proxmox-mcp: lezen, en een snapshot nemen van VM's in de pool
  rol InfraMcpPool "VM.Audit VM.Snapshot $agent"
  rol InfraMcpNode "Sys.Audit"
  rol InfraMcpStorage "Datastore.Audit"
  rol InfraMcpNetwerk "SDN.Audit"
  token proxmox-mcp@pve n8n PROXMOX_TOKEN_VALUE; local mcp="$TOKEN"
  geef "/pool/$POOL" InfraMcpPool proxmox-mcp@pve n8n
  geef "/nodes/$NODE" InfraMcpNode proxmox-mcp@pve n8n
  geef "/storage/$STORAGE" InfraMcpStorage proxmox-mcp@pve n8n
  geef "/sdn/zones/localnetwork/$BRIDGE" InfraMcpNetwerk proxmox-mcp@pve n8n

  (umask 077; cat > "$UIT" <<EOT
# Gemaakt door proxmox.sh. Bevat geheimen: niet in Git zetten.
PVE_IP='$PVE_IP'
NODE='$NODE'
STORAGE='$STORAGE'
BRIDGE='$BRIDGE'
VLAN='$VLAN'
TEMPLATE_ID='$sjabloon'
ISO_STORAGE='$ISO_STORAGE'
POOL='$POOL'
PROXMOX_VE_API_TOKEN_GEHEIM='$tofu'
PROXMOX_TOKEN_VALUE='$mcp'
PROXMOX_CA_B64='$(base64 -w0 /etc/pve/pve-root-ca.pem)'
EOT
  )
  echo "   klaar; tokens en waarden staan in $UIT"
}

maak_testvm() {
  echo "== Test-VM $TESTVM_ID"
  if ! qm status "$TESTVM_ID" >/dev/null 2>&1; then
    [ -s "$SSH_KEY" ] || stop "zet eerst de publieke SSH-sleutel van je laptop in $SSH_KEY"
    qm clone "$TEMPLATE_ID" "$TESTVM_ID" --name infra-test --full 1 >/dev/null
    qm set "$TESTVM_ID" --cores 2 --cpu host --memory 4096 --ciuser debian --sshkeys "$SSH_KEY" --ipconfig0 ip=dhcp \
      --net0 "virtio,bridge=$BRIDGE${VLAN:+,tag=$VLAN}" --onboot 1 >/dev/null
    qm disk resize "$TESTVM_ID" scsi0 40G >/dev/null
  elif [ "$(qm config "$TESTVM_ID" | sed -n 's/^name: //p')" != infra-test ]; then
    stop "VM $TESTVM_ID bestaat al en is geen infra-test. Kies een ander nummer met TESTVM_ID=..."
  fi
  qm status "$TESTVM_ID" | grep running >/dev/null || qm start "$TESTVM_ID"
  echo "   wachten op een IP-adres"
  local ip=""
  for _ in $(seq 120); do
    ip="$(qm guest cmd "$TESTVM_ID" network-get-interfaces 2>/dev/null \
      | grep -oE '"ip-address" : "[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+"' | grep -oE '[0-9]+(\.[0-9]+){3}' | grep -v '^127\.' | head -1 || true)"
    [ -n "$ip" ] && break
    sleep 5
  done
  [ -n "$ip" ] || stop "de VM kreeg geen IP-adres. Is er DHCP op $BRIDGE${VLAN:+ (VLAN $VLAN)}? Kijk mee met: qm terminal $TESTVM_ID"
  echo "   klaar: ssh debian@$ip"
}

case "${1:-alles}" in
  alles) maak_template; maak_rechten; maak_testvm ;;
  template) maak_template ;;
  rechten) maak_rechten ;;
  testvm) maak_testvm ;;
  controle) controle ;;
  bewijs) bewijs "${2:-}" ;;
  *) stop "onbekende keuze '$1'. Gebruik: controle, template, rechten, bewijs, testvm of niets." ;;
esac
