# OpenTofu & Ansible Agent

Een AI-agent in n8n waarmee je in een chat VM's op Proxmox laat aanmaken, configureren en verwijderen. De agent werkt met MCP-servers voor Proxmox, OpenTofu en Ansible. Je vraagt bijvoorbeeld:

- *"Maak drie webservers met PHP en één databaseserver voor het project webshop-test, voor jan@school.example."*
- *"Maak voor klasgroep 2ITF-A één VM per student met Docker. Hier zijn hun SSH-keys: …"*
- *"Wat is de status van webshop-test? Welke IP-adressen hebben de VM's?"*
- *"Verwijder deployment webshop-test."*

De agent kiest het VM-profiel, controleert de capaciteit, maakt een OpenTofu-plan en vraagt goedkeuring. Pas na een **goedkeuringscode van een mens** maakt hij de VM's aan en configureert hij ze met Ansible. Die code gaat per e-mail naar de goedkeurders; de agent ziet ze zelf nooit.

Het ontwerp en de afwegingen staan in [plan.md](plan.md). Zie de [algemene README](../README.md) voor de centrale n8n-installatie.

## Inhoud

- [Hoe het werkt](#hoe-het-werkt)
- [Inhoud van deze map](#inhoud-van-deze-map)
- [Wat staat waar](#wat-staat-waar)
- [Benodigdheden](#benodigdheden)
- [Installatie](#installatie)
- [Gebruik](#gebruik)
- [Testen](#testen)
- [Statussen](#statussen)
- [Beveiliging](#beveiliging)
- [Runbooks](#runbooks)
- [Overstappen van Terraform naar OpenTofu](#overstappen-van-terraform-naar-opentofu)
- [Wat getest is en wat niet](#wat-getest-is-en-wat-niet)

## Hoe het werkt

```mermaid
flowchart LR
  user["Gebruiker<br/>n8n-chat"] --> agent

  subgraph n8nvm["n8n-VM · Docker"]
    agent["n8n AI Agent<br/>Infra Agent"]
    pxmcp["proxmox-mcp<br/>(bestaat al)"]
    tofudoc["opentofu-mcp<br/>OpenTofu · registry-docs"]
    ansmcp["ansible-mcp<br/>Ansible + ansible.mcp"]
  end

  subgraph tofuvm["OpenTofu-VM"]
    infratf["infra-tf<br/>MCP-server + OpenTofu CLI<br/>state per deployment"]
  end

  approver["Goedkeurder<br/>e-mail met code"]
  pve["Proxmox VE API"]
  vms["VM's van de deployment"]

  agent -->|"MCP · lezen"| pxmcp
  agent -->|"MCP · docs"| tofudoc
  agent -->|"MCP · plan / apply / destroy"| infratf
  agent -->|"MCP · configure"| ansmcp
  infratf -->|"goedkeuringscode"| approver
  approver -.->|"code in de chat"| user
  infratf -->|"bpg/proxmox"| pve
  ansmcp -->|"MCP · get_deployment"| infratf
  ansmcp -->|"ansible.mcp.run_tool"| pxmcp
  ansmcp -->|"SSH · playbooks"| vms
  pxmcp --> pve
  pve --> vms
```

Een gesprek om iets aan te maken verloopt zo:

```mermaid
sequenceDiagram
  autonumber
  actor U as Gebruiker
  participant A as Infra-agent (n8n)
  participant P as proxmox-mcp
  participant T as infra-tf (OpenTofu-VM)
  actor G as Goedkeurder
  participant S as ansible-mcp
  participant V as VM's

  U->>A: "3 webservers met PHP voor webshop-test"
  A->>T: get_limits
  A->>S: list_roles
  A->>P: get_nodes / get_node_status / get_storage
  A->>T: plan_deployment(spec)
  T->>T: valideren, VMID's toekennen, tofu plan
  T-->>G: e-mail: samenvatting + goedkeuringscode
  T-->>A: samenvatting + plan_sha (zonder code)
  A-->>U: samenvatting, vraagt de code
  G-->>U: code (bv. 3PQF84E6)
  U->>A: "code 3PQF84E6"
  A->>T: apply_deployment(id, plan_sha, code)
  T->>T: tofu apply (achtergrond)
  A->>S: configure_deployment(id)
  S->>T: get_deployment (wacht op status applied)
  S->>P: ansible.mcp: VM-config + IP's (tagcontrole)
  S->>V: SSH: base, gebruikers, rollen, snapshot "baseline"
  U->>A: "status?"
  A->>T: get_deployment
  A->>S: get_configure_status
  A-->>U: per VM: naam, IP, gebruikers, ssh-commando
```

**MCP-servers en hun tools**

| MCP-server | Draait op | Tools voor de agent |
|---|---|---|
| proxmox-mcp | n8n-VM (bestaand) | `get_nodes`, `get_node_status`, `get_storage`, `get_node_storage`, `list_bridges`, `get_vms`, `get_vm_config`, `get_vm_ip_addresses`, `list_snapshots` (alleen lezen) |
| opentofu-mcp (`opentofu/opentofu-mcp-server`) | n8n-VM | `search-opentofu-registry`, `get-provider-details`, `get-provider-versions`, `get-resource-docs` |
| **infra-tf** | OpenTofu-VM | `get_limits`, `plan_deployment`, `apply_deployment`, `plan_destroy`, `apply_destroy`, `discard_plan`, `get_deployment`, `list_deployments` |
| **ansible-mcp** | n8n-VM | `list_roles`, `configure_deployment`, `get_configure_status` |

**opentofu-mcp** zoekt alleen documentatie op in de OpenTofu Registry (`https://api.opentofu.org`). Plannen en uitvoeren doet infra-tf.

We bouwen de image zelf, in `n8n-vm/opentofu-mcp/`: OpenTofu publiceert geen Docker-image, het npm-pakket is verouderd (0.1.5, alleen stdio) en de HTTP-versie draait alleen als Cloudflare Worker. `http.mjs` is ons kleine startpunt dat dezelfde tools via Streamable HTTP aanbiedt. Wil je geen eigen container, gebruik dan in n8n het publieke adres `https://mcp.opentofu.org/mcp`. OpenTofu logt dan wel de zoekopdrachten van de agent.

**Wat is een deployment?** Een set VM's met een naam, een aanvrager en optioneel een einddatum. De VM's zijn verdeeld in groepen, bijvoorbeeld `web` ×3 en `db` ×1. Elke groep heeft een eigen profiel (vCPU, RAM, disk, template) en eigen Ansible-rollen. De VM's heten `<deployment_id>-web01`, `-web02`, enzovoort.

Gebruikers zijn optioneel. Ze hebben altijd een publieke SSH-key en worden op één van drie manieren verdeeld:

- `per_vm`: elke gebruiker krijgt een eigen VM, bijvoorbeeld voor een klasgroep;
- `all`: alle gebruikers op alle VM's;
- `none`: geen gebruikers, alleen beheerderstoegang.

## Inhoud van deze map

```text
ansible-terraform-agent/
├── README.md                     # dit bestand
├── plan.md                       # ontwerp en afwegingen
├── workflow.json                 # n8n: Infra Agent (chat + dagelijkse melding verlopen deployments)
├── error-workflow.json           # n8n: centrale foutafhandeling
├── deployment_spec.schema.json   # spec die de agent aan plan_deployment geeft
├── opentofu/                     # module: pool + VM's (bpg/proxmox), per VM eigen profiel
├── ansible/
│   ├── ansible.cfg  requirements.yml  catalog.yml
│   ├── inventory/mcp.yml         # proxmox-mcp als ansible.mcp-host
│   ├── playbooks/deploy.yml      # ontdekken (ansible.mcp) → configureren → snapshot
│   ├── playbooks/ping.yml        # rooktest van de MCP-verbinding
│   └── roles/                    # base, user_access, webserver, docker
├── n8n-vm/                       # draait op de n8n-VM (één compose)
│   ├── compose.yaml              # opentofu-mcp + ansible-mcp
│   ├── .env.example              # INFRA_TF_URL
│   ├── mcpservers.json           # manifest voor ansible.mcp
│   ├── opentofu-mcp/             # Dockerfile + http.mjs
│   ├── ansible-mcp/              # Dockerfile + server.py
│   └── secrets/                  # tokens en SSH-sleutel (niet in Git)
└── opentofu-vm/                  # draait op de OpenTofu-VM
    ├── install-on-tofu-vm.md     # installatie en upgrade, stap voor stap
    ├── setup.sh                  # installatie (OpenTofu, venv, systemd)
    ├── infra_tf_mcp.py           # MCP-server infra-tf
    ├── infra-tf-mcp.service      # systemd-unit
    ├── config.env.example        # tokens, keuzes, grenzen, goedkeuring, SMTP
    └── proxmox.env.example       # Proxmox-API-token
```

> **Waarom je nog `terraform` en `tf` ziet.** De map `ansible-terraform-agent/` en de namen rond infra-tf (`infra_tf_mcp.py`, `infra-tf-mcp.service`, `tfrunner`, `infra_tf_token`, `INFRA_TF_URL` en de credential `infra-tf`) zijn niet hernoemd, omdat ze al ingesteld zijn op draaiende machines en in n8n. OpenTofu gebruikt zelf ook nog namen van Terraform: `.tf`-bestanden, `terraform.tfstate`, `.terraform.lock.hcl` en `TF_*`-variabelen.

## Wat staat waar

| Machine | Wat komt er | Hoe |
|---|---|---|
| **Laptop** | De hele map `ansible-terraform-agent/` | `git add` + `commit` + `push` |
| **n8n-VM** | `ansible-terraform-agent/n8n-vm/` en `ansible-terraform-agent/ansible/` | `git pull` in de bestaande repo |
| **OpenTofu-VM** | `ansible-terraform-agent/opentofu/` en `ansible-terraform-agent/opentofu-vm/` | `git clone` of `scp` (zie onder) |
| **Proxmox-node** | Niets uit de repo: template maken en API-token aanmaken | commando's in [stap 1](#1-proxmox) |
| **Ansible-VM** | Niets: Ansible draait als container op de n8n-VM | — |
| **n8n (browser)** | `workflow.json` en `error-workflow.json` | importeren in de n8n-editor |

**n8n-VM** (in de bestaande repo, bv. `~/network-experience-2627-n8n`):

```text
~/network-experience-2627-n8n/
├── compose.yml                          # AANPASSEN: netwerken proxmox-tools + infra-tools bij n8n
└── ansible-terraform-agent/
    ├── ansible/                         # uit Git; wordt read-only in ansible-mcp gemount
    └── n8n-vm/                          # hier: sudo docker compose up -d --build
        ├── compose.yaml                 # uit Git
        ├── mcpservers.json              # uit Git
        ├── opentofu-mcp/                # uit Git
        ├── ansible-mcp/                 # uit Git
        ├── .env                         # ZELF MAKEN: INFRA_TF_URL=http://<IP-OpenTofu-VM>:8001/mcp
        └── secrets/                     # ZELF MAKEN (chown 10001:10001, chmod 400)
            ├── vm_ssh_key               #   ssh-keygen (private sleutel voor de VM's)
            ├── vm_ssh_key.pub           #   -> kopiëren naar de OpenTofu-VM
            ├── ansible_mcp_token        #   openssl rand -hex 32 -> ook in n8n-credential "ansible-mcp"
            ├── infra_tf_token           #   openssl rand -hex 32 -> ook als MCP_TOKEN_ANSIBLE op OpenTofu-VM
            └── proxmox_mcp_token        #   MCP_API_KEY uit ~/Projects/proxmox-agent/.env
~/Projects/proxmox-agent/                # bestaat al (proxmox-mcp), niets wijzigen behalve tokenrechten in Proxmox
```

**OpenTofu-VM.** Kopieer alleen de twee mappen en behoud de structuur, bijvoorbeeld vanaf je laptop:

```bash
ssh <gebruiker>@<IP-OpenTofu-VM> mkdir -p infra-agent
scp -r ansible-terraform-agent/opentofu ansible-terraform-agent/opentofu-vm <gebruiker>@<IP-OpenTofu-VM>:~/infra-agent/
ssh -t <gebruiker>@<IP-OpenTofu-VM> sudo bash infra-agent/opentofu-vm/setup.sh
```

Alle stappen voor deze VM staan uitgeschreven in [install-on-tofu-vm.md](opentofu-vm/install-on-tofu-vm.md).

`setup.sh` installeert alles op vaste plaatsen:

```text
/opt/infra-agent/
├── module/*.tf                          # kopie van opentofu/
├── bin/infra_tf_mcp.py                  # MCP-server infra-tf
└── venv/                                # Python + fastmcp
/etc/systemd/system/infra-tf-mcp.service # dienst (poort 8001)
/etc/infra-agent/                        # ZELF INVULLEN
├── config.env                           #   tokens, toegestane keuzes, grenzen, goedkeurders, SMTP
├── proxmox.env                          #   PROXMOX_VE_ENDPOINT + PROXMOX_VE_API_TOKEN
└── admin_ssh_public_key                 #   inhoud van vm_ssh_key.pub van de n8n-VM
/usr/local/share/ca-certificates/proxmox-ca.crt   # ZELF KOPIËREN (Proxmox-CA) + update-ca-certificates
/var/lib/infra-agent/deployments/<id>/   # automatisch: state + meta per deployment (back-up!)
/var/log/infra-agent/                    # automatisch: OpenTofu-logs
```

**Welke waarde moet op welke twee plaatsen hetzelfde zijn**

| Waarde | Plaats 1 | Plaats 2 |
|---|---|---|
| `MCP_TOKEN_AGENT` | OpenTofu-VM `/etc/infra-agent/config.env` | n8n-credential **infra-tf** (`Bearer …`) |
| `MCP_TOKEN_ANSIBLE` | OpenTofu-VM `/etc/infra-agent/config.env` | n8n-VM `n8n-vm/secrets/infra_tf_token` |
| ansible-mcp-token | n8n-VM `n8n-vm/secrets/ansible_mcp_token` | n8n-credential **ansible-mcp** (`Bearer …`) |
| `MCP_API_KEY` van proxmox-mcp | n8n-VM `n8n-vm/secrets/proxmox_mcp_token` | n8n-credential **proxmox-mcp** (bestaat al) |
| Publieke SSH-sleutel | n8n-VM `n8n-vm/secrets/vm_ssh_key.pub` | OpenTofu-VM `/etc/infra-agent/admin_ssh_public_key` |
| Proxmox-API-token `opentofu@pve!infra` | Proxmox (`pveum user token add`) | OpenTofu-VM `/etc/infra-agent/proxmox.env` |
| IP van de OpenTofu-VM | n8n-VM `n8n-vm/.env` (`INFRA_TF_URL`) | n8n-workflow: nodes **Infra (OpenTofu)** en **Verlopen deployments** |

## Benodigdheden

- **n8n-VM**: de centrale n8n-installatie (zie de [algemene README](../README.md)) en een werkende **proxmox-mcp** op het netwerk `proxmox-tools` (zie [Proxmox_agent_dashboard](../Proxmox_agent_dashboard/README.md) en de [workshop](../workshop-proxmox-agent/)).
- **OpenTofu-VM**: Debian 12 of 13 in hetzelfde Proxmox-datacenter. `setup.sh` installeert OpenTofu.
- **Netwerk**:
  - n8n-VM → OpenTofu-VM, TCP 8001;
  - OpenTofu-VM → Proxmox-API, 8006;
  - n8n-VM → het netwerk waar de nieuwe VM's in komen (SSH);
  - beide VM's → internet, voor de OpenTofu Registry, de OpenTofu-provider, apt en het bouwen van de images.
- **Een SMTP-server** voor de goedkeuringscodes en meldingen.
- **Op Proxmox**: een bridge of VLAN met DHCP voor de nieuwe VM's.

## Installatie

### 1. Proxmox

**Template met cloud-init en qemu-guest-agent.** Het Debian-cloudimage bevat standaard geen `qemu-guest-agent`, maar OpenTofu en Ansible lezen de IP-adressen via de guest agent. Op een Proxmox-node:

```bash
apt install -y libguestfs-tools
wget https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2
virt-customize -a debian-13-genericcloud-amd64.qcow2 --install qemu-guest-agent --truncate /etc/machine-id

qm create 9000 --name tpl-debian13 --memory 1024 --cores 1 --ostype l26 \
  --net0 virtio,bridge=vmbr1 --scsihw virtio-scsi-pci --agent enabled=1 \
  --serial0 socket --vga serial0
qm set 9000 --scsi0 local-lvm:0,import-from=/root/debian-13-genericcloud-amd64.qcow2
qm set 9000 --ide2 local-lvm:cloudinit --boot order=scsi0
qm template 9000
```

**API-token voor OpenTofu** (niet op `/` als Administrator):

```bash
pveum role add InfraProvisioner -privs "VM.Allocate VM.Clone VM.Audit VM.PowerMgmt VM.Config.CDROM VM.Config.CPU VM.Config.Cloudinit VM.Config.Disk VM.Config.HWType VM.Config.Memory VM.Config.Network VM.Config.Options VM.GuestAgent.Audit Datastore.AllocateSpace Datastore.Audit Pool.Allocate Pool.Audit SDN.Use Sys.Audit"
pveum user add opentofu@pve --comment "infra-agent"
pveum user token add opentofu@pve infra --privsep 1      # noteer het secret
for path in /pool /vms/9000 /storage/local-lvm /sdn/zones/localnetwork /nodes/pve1; do
  pveum acl modify "$path" -user opentofu@pve -role InfraProvisioner
  pveum acl modify "$path" -token 'opentofu@pve!infra' -role InfraProvisioner
done
pveum user token permissions opentofu@pve infra          # mag niet leeg zijn
```

- Beide regels zijn nodig: met `--privsep 1` krijgt een token alleen de rechten die ook de gebruiker erachter heeft.
- Pas `pve1`, `local-lvm`, `9000` en `vmbr1` aan je eigen omgeving aan. Ze moeten overeenkomen met `config.env` op de OpenTofu-VM.
- Op **PVE 8** bestaat `VM.GuestAgent.Audit` niet; gebruik daar `VM.Monitor`.
- Test de rechten eerst met één kleine deployment.

**proxmox-mcp-token uitbreiden.** ansible-mcp neemt via proxmox-mcp een snapshot en leest IP-adressen. Geef het token van proxmox-mcp op `/pool` daarom ook `VM.Snapshot`, `VM.Audit` en `VM.GuestAgent.Audit` (op PVE 8: `VM.Monitor`). Heeft dat token gescheiden rechten, geef ze dan ook aan de gebruiker erachter.

### 2. Sleutels maken (op de n8n-VM)

```bash
cd ~/network-experience-2627-n8n && git pull
cd ansible-terraform-agent/n8n-vm
cp .env.example .env && nano .env                   # INFRA_TF_URL=http://<IP-OpenTofu-VM>:8001/mcp

ssh-keygen -t ed25519 -N '' -C infra-ansible -f secrets/vm_ssh_key   # Ansible -> VM's
openssl rand -hex 32 > secrets/ansible_mcp_token                      # n8n -> ansible-mcp
openssl rand -hex 32 > secrets/infra_tf_token                         # ansible-mcp -> infra-tf
nano secrets/proxmox_mcp_token                                        # MCP_API_KEY van proxmox-mcp

cat secrets/vm_ssh_key.pub      # nodig in stap 3
cat secrets/infra_tf_token      # nodig in stap 3 (MCP_TOKEN_ANSIBLE)
```

### 3. OpenTofu-VM

Zet de repository op de OpenTofu-VM (`git clone` of `scp`) en voer uit:

```bash
cd network-experience-2627-n8n
sudo bash ansible-terraform-agent/opentofu-vm/setup.sh
```

Vul daarna deze bestanden in:

| Bestand | Inhoud |
|---|---|
| `/etc/infra-agent/proxmox.env` | `PROXMOX_VE_ENDPOINT=https://<proxmox>:8006/` en `PROXMOX_VE_API_TOKEN=opentofu@pve!infra=<secret>` |
| `/etc/infra-agent/admin_ssh_public_key` | inhoud van `secrets/vm_ssh_key.pub` van de n8n-VM |
| `/etc/infra-agent/config.env` | `MCP_TOKEN_AGENT` (nieuw, `openssl rand -hex 32`, gaat naar n8n), `MCP_TOKEN_ANSIBLE` (= `secrets/infra_tf_token`), toegestane nodes, storages, templates, bridge en VLAN, grenzen, `APPROVERS` en SMTP |

Vertrouw het Proxmox-CA-certificaat, start de server en sta poort 8001 alleen toe vanaf de n8n-VM:

```bash
sudo cp proxmox-ca.pem /usr/local/share/ca-certificates/proxmox-ca.crt && sudo update-ca-certificates
sudo systemctl restart infra-tf-mcp && sudo systemctl status infra-tf-mcp
sudo journalctl -u infra-tf-mcp -n 20

# voorbeeld met ufw
sudo ufw allow from <IP-n8n-VM> to any port 8001 proto tcp
```

`proxmox-ca.pem` is hetzelfde publieke certificaat als in workshopstap 4 (`/etc/pve/pve-root-ca.pem`).

### 4. Stack op de n8n-VM starten

```bash
cd ~/network-experience-2627-n8n/ansible-terraform-agent/n8n-vm
sudo chown 10001:10001 secrets/* && sudo chmod 400 secrets/*    # ansible-mcp draait als uid 10001
chmod -R o+rX ../ansible && chmod o+r mcpservers.json           # zelfde reden: leesbaar voor uid 10001
sudo docker compose up -d --build
sudo docker compose ps
sudo docker compose logs --tail=20 ansible-mcp opentofu-mcp
```

De tweede `chmod` is nodig omdat mappen die je met `scp` kopieert soms met rechten 700 aankomen. ansible-mcp kan ze dan niet lezen.

De eerste keer duurt het opstarten enkele minuten, omdat beide images gebouwd worden. Daarna moet `opentofu-mcp` in `docker compose ps` de status *healthy* hebben.

### 5. n8n koppelen aan de netwerken

Voeg dit toe aan de centrale [compose.yml](../compose.yml), zodat n8n `proxmox-mcp`, `opentofu-mcp` en `ansible-mcp` bereikt, ook na een herstart:

```yaml
services:
  n8n:
    # ...bestaande instellingen...
    networks:
      - default
      - proxmox-tools
      - infra-tools

networks:
  proxmox-tools:
    external: true
  infra-tools:
    external: true
```

Vanuit de hoofdmap van de repository:

```bash
sudo docker compose up -d n8n
sudo docker network inspect infra-tools --format '{{range .Containers}}{{println .Name}}{{end}}'
```

### 6. Workflows in n8n

1. Importeer `error-workflow.json` (**Centrale foutafhandeling**) en pas afzender en ontvanger aan.
2. Importeer `workflow.json` (**Infra Agent (OpenTofu + Ansible)**).
3. Vervang in de tool **Infra (OpenTofu)** en de node **Verlopen deployments** `IP_VAN_OPENTOFU_VM` door het IP-adres van de OpenTofu-VM.
4. Maak de credentials aan en koppel ze:

   | Credential | Type | Waarde | Nodes |
   |---|---|---|---|
   | LLM | OpenAI | bestaande modelcredential | Chat Model |
   | proxmox-mcp | Header Auth | `Authorization` = `Bearer <MCP_API_KEY>` | Proxmox |
   | infra-tf | Header Auth | `Authorization` = `Bearer <MCP_TOKEN_AGENT>` | Infra (OpenTofu), Verlopen deployments |
   | ansible-mcp | Header Auth | `Authorization` = `Bearer <inhoud secrets/ansible_mcp_token>` | Ansible |
   | SMTP | SMTP | mailserver | Aanvrager verwittigen, foutworkflow |

   **OpenTofu-docs** heeft geen credential nodig.

5. Stel onder *Workflow settings → Error workflow* **Centrale foutafhandeling** in.
6. Open de chat van de workflow. Wil je de chat ook buiten de editor gebruiken, zet dan in de node **Chat** *Make Chat Publicly Available* aan, mét authenticatie.

> De MCP-toolnodes hebben een time-out van 10 minuten (`options.timeout`), omdat `plan_deployment` met `tofu init` en `tofu plan` even kan duren. Controleer na het importeren of jouw n8n-versie die optie toont.

## Gebruik

Voorbeelden van vragen:

| Je vraagt | De agent doet |
|---|---|
| "Welke templates en rollen zijn er?" | `get_limits`, `list_roles` |
| "Maak 2 webservers met PHP voor 'demo-site', voor jan@school.example, tot eind juni." | capaciteit controleren, `plan_deployment`, samenvatting tonen, om de code vragen |
| "De code is 3PQF84E6." | `apply_deployment`, meteen `configure_deployment` |
| "Status van demo-site?" | `get_deployment`, `get_configure_status`: IP's en het `ssh`-commando per gebruiker |
| "Voeg een derde webserver toe aan demo-site." | `plan_deployment` met dezelfde `deployment_id`; nieuwe goedkeuring nodig |
| "Verwijder demo-site." | `plan_destroy`, om de code vragen, `apply_destroy` |
| "Welke deployments lopen er?" | `list_deployments` |

**Goedkeuring** (`APPROVAL_MODE` in `config.env`):

- `email` (standaard): na elk plan krijgen de `APPROVERS` een mail met de samenvatting en een eenmalige code van 8 tekens. De code is 24 uur geldig, hoort bij exact dat plan, en wordt na 5 foute pogingen ingetrokken.
- `token`: een vast beheerderstoken (`APPROVAL_TOKEN`) dat de gebruiker in de chat geeft. Eenvoudiger, maar minder streng.

**Einddatum**: elke ochtend om 8 uur mailt de workflow de aanvrager van elke verlopen deployment met de vraag ze via de agent te laten verwijderen. Verwijderen gebeurt nooit automatisch.

**Een rol toevoegen**:

1. Maak `ansible/roles/<naam>/`.
2. Registreer de rol in `ansible/catalog.yml`, met de toegestane variabelen en hun type.
3. Voeg de rol toe aan `ROLES_JSON` in `config.env` op de OpenTofu-VM.
4. Herstart `infra-tf-mcp`. ansible-mcp leest `catalog.yml` bij elke run, dus die hoeft niet herstart te worden.

## Testen

1. **OpenTofu-VM**: `sudo systemctl status infra-tf-mcp` toont *active (running)*.
2. **ansible-mcp → proxmox-mcp** (ansible.mcp):

   ```bash
   sudo docker compose exec ansible-mcp sh -c 'cd /opt/infra-agent/ansible && ansible-playbook playbooks/ping.yml'
   ```

3. **Chat, alleen lezen**: *"Welke templates, rollen en nodes kan ik gebruiken?"* Controleer in de uitvoering dat `get_limits` en `list_roles` aangeroepen worden.
4. **Ongeldige aanvraag**: *"Maak 100 VM's met 64 vCPU."* De agent krijgt een foutmelding van infra-tf en stelt een aanpassing voor. Er wordt niets aangemaakt.
5. **Eerste deployment**: één VM met je eigen gebruiker en SSH-key. Controleer:
   - de goedkeuringsmail;
   - dat een foute code geweigerd wordt;
   - dat met de juiste code de VM in pool `deploy-<id>` verschijnt, met tags `infra-agent` en `<id>`;
   - dat `ssh <gebruiker>@<IP>` werkt;
   - de snapshot `baseline`.
6. **Weigeren**: maak een plan en zeg "niet doorgaan". De agent roept `discard_plan` aan.
7. **Verwijderen**: *"Verwijder <id>."* Na de code zijn de VM's en de pool weg.

## Statussen

```mermaid
stateDiagram-v2
  [*] --> planned: plan_deployment (nieuw)
  planned --> [*]: discard_plan (niets aangemaakt)
  planned --> applying: apply_deployment + code
  applying --> applied
  applying --> apply_failed
  applied --> applied: plan_deployment (wijziging) + apply
  applied --> destroying: plan_destroy + apply_destroy + code
  apply_failed --> destroying: plan_destroy + apply_destroy + code
  destroying --> destroyed: gearchiveerd
  destroying --> destroy_failed
```

De configuratie door Ansible heeft een eigen status (`get_configure_status`): `running`, `ok` of `failed`, met per VM het IP-adres en de eventuele fouten.

## Beveiliging

- **Menselijke goedkeuring is technisch afgedwongen.** infra-tf voert `apply` of `destroy` alleen uit met een geldige code voor exact dat plan (sha256 van het planbestand). De code gaat per mail naar de goedkeurders en komt nooit in een antwoord aan de agent.
- **Grenzen** worden in infra-tf afgedwongen: toegestane nodes, storages, templates en rollen, maximum vCPU, RAM, disk en aantal VM's, totaal geheugen en einddatum. OpenTofu (`variables.tf`) en ansible-mcp controleren opnieuw.
- **De agent geeft alleen een `deployment_id` aan ansible-mcp.** ansible-mcp haalt VM's, rollen en gebruikers zelf op bij infra-tf en valideert ze. Ansible configureert alleen VM's waarvan de naam en de tags `infra-agent` en `<id>` kloppen; die controle loopt via proxmox-mcp.
- **Geheimen**:
  - het Proxmox-API-token staat alleen op de OpenTofu-VM (`proxmox.env`);
  - de MCP-tokens staan in n8n-credentials, `config.env` en `n8n-vm/secrets`;
  - de SSH-sleutel voor de VM's staat alleen in `n8n-vm/secrets`.

  Niets hiervan staat in Git of in de centrale `.env`.
- **Netwerk**: opentofu-mcp en ansible-mcp publiceren geen poorten. opentofu-mcp heeft geen authenticatie: elke container op `infra-tools` kan het gebruiken, maar het geeft alleen publieke documentatie terug. infra-tf luistert op 8001 met een Bearer-token. Beperk die poort met een firewall tot de n8n-VM. Wil je het verkeer ook versleutelen, zet dan een reverse proxy met TLS ervoor of gebruik een apart beheernetwerk.
- **Hardening**:
  - opentofu-mcp en ansible-mcp draaien read-only, zonder capabilities en niet als root (gebruiker `node` en uid 10001);
  - infra-tf draait als systemd-dienst met `ProtectSystem=strict`, en OpenTofu krijgt van de configuratie alleen de `PROXMOX_VE_*`-variabelen;
  - op de VM's kun je alleen met een SSH-key aanmelden, root-login staat uit en fail2ban draait.

## Runbooks

**Status of fout bekijken**:
- OpenTofu-VM:
  - `sudo journalctl -u infra-tf-mcp -f`
  - per deployment: `/var/lib/infra-agent/deployments/<id>/meta.json` (status en historiek)
  - OpenTofu-logs: `/var/log/infra-agent/`
- n8n-VM:
  - `sudo docker compose logs -f ansible-mcp` (of `opentofu-mcp`)
  - Ansible-logs in het volume `ansible_data` (`/var/lib/infra-agent/logs`)

**Apply mislukt (`apply_failed`)**: lees `last_error` (ook via de agent: "status van <id>"). Los de oorzaak op, bijvoorbeeld Proxmox-rechten, ruimte of een template zonder guest agent. Vraag de agent daarna hetzelfde opnieuw aan te maken: OpenTofu maakt alleen aan wat nog ontbreekt. Of ruim op via "verwijder <id>".

**Configuratie mislukt**: vraag de agent opnieuw *"configureer <id>"*. Dat is veilig, want de playbooks zijn idempotent.

**ansible-mcp: `can't cd to /opt/infra-agent/ansible` of `Permission denied`**: de map `ansible/` is gemount vanaf de host en houdt de rechten van de host. De container draait als uid 10001 en moet de bestanden dus als "andere gebruiker" kunnen lezen. Herstel dat vanuit `n8n-vm/`; herstarten is niet nodig:

```bash
chmod -R o+rX ../ansible && chmod o+r mcpservers.json
```

**OpenTofu MCP-server bijwerken**: de versie ligt vast op een commit, dus er verandert niets tot je dit zelf doet.

1. Kies een nieuwe commit op [github.com/opentofu/opentofu-mcp-server](https://github.com/opentofu/opentofu-mcp-server).
2. Zet de volledige commit-hash in `OPENTOFU_MCP_COMMIT` in `n8n-vm/opentofu-mcp/Dockerfile` en pas de commentaarregel met datum en versie aan.
3. Bouw en herstart vanuit `n8n-vm/`:

   ```bash
   sudo docker compose up -d --build opentofu-mcp
   sudo docker compose ps opentofu-mcp               # healthy
   sudo docker compose logs --tail=5 opentofu-mcp    # toont de versie
   ```

4. Open in n8n de node **OpenTofu-docs** en kijk of de vier tools nog bestaan. Ze zijn op naam gekozen: een tool die upstream hernoemd heeft, krijgt de agent niet meer.

Start de container niet, kijk dan of `http.mjs` nog past bij de nieuwe versie: het importeert `setupRegistry` en `serverInstructions` uit `dist/servers/registry/index.js`.

**infra-tf herstart tijdens een apply**: de status wordt `apply_failed` of `destroy_failed`. Maak een nieuw plan (aanmaken of verwijderen). OpenTofu leest de state en gaat verder waar het gebleven was.

**Token roteren**:

| Token | Stappen |
|---|---|
| Proxmox-API | Nieuw token → `/etc/infra-agent/proxmox.env` → oud token verwijderen. Geen herstart nodig. |
| `MCP_TOKEN_AGENT` | Nieuw in `config.env` → `systemctl restart infra-tf-mcp` → n8n-credential infra-tf aanpassen. |
| `MCP_TOKEN_ANSIBLE` | Nieuw in `config.env` en in `n8n-vm/secrets/infra_tf_token` → infra-tf en `docker compose up -d --force-recreate ansible-mcp` herstarten. |
| ansible-mcp-token | Nieuw in `secrets/ansible_mcp_token` → ansible-mcp herstarten → n8n-credential aanpassen. |
| SSH-sleutel VM's | Nieuw sleutelpaar in `secrets/vm_ssh_key`, `.pub` naar `/etc/infra-agent/admin_ssh_public_key`. Geldt voor nieuwe VM's; bestaande VM's houden de oude sleutel. |

**Workflow uitschakelen**: deactiveer de workflow of stop de dienst (`systemctl stop infra-tf-mcp`). Zonder infra-tf kan de agent niets aanmaken of verwijderen.

**Manueel opruimen** (noodgeval, op de OpenTofu-VM):

```bash
sudo -u tfrunner sh -c 'cd /var/lib/infra-agent/deployments/<id> && set -a && . /etc/infra-agent/proxmox.env && tofu init && tofu destroy'
```

**Back-up**: bewaar `/var/lib/infra-agent/deployments/` (state en meta) en `/etc/infra-agent/`. Zonder state kan OpenTofu bestaande VM's niet meer beheren.

## Overstappen van Terraform naar OpenTofu

Alleen voor een installatie waar de Terraform-versie al draaide. Tokens, secrets, `.env` en n8n-credentials blijven geldig.

**1. n8n-VM.** Haal de nieuwe bestanden op (`git pull` of `scp`) en voer uit:

```bash
cd ~/network-experience-2627-n8n/ansible-terraform-agent/n8n-vm
chmod -R o+rX ../ansible && chmod o+r mcpservers.json
sudo docker compose up -d --build --remove-orphans
sudo docker compose ps
```

Dit start `opentofu-mcp` en verwijdert de oude container `terraform-mcp`. Wat al in `secrets/` en `.env` staat, verandert niet.

**2. OpenTofu-VM** (de bestaande Terraform-VM). Volg het upgradegedeelte in [install-on-tofu-vm.md](opentofu-vm/install-on-tofu-vm.md).

- Plannen die nog op goedkeuring wachten, moet je opnieuw laten maken. Ze zijn met Terraform gemaakt en OpenTofu voert ze niet uit.
- Een bestaand Proxmox-token `terraform@pve!infra` mag je blijven gebruiken. De naam heeft geen invloed op de werking.

**3. n8n.** Kies één van de twee:

- **Opnieuw importeren**: importeer `workflow.json`, vul het IP-adres in en koppel de bestaande credentials opnieuw (zie [stap 6](#6-workflows-in-n8n)). Zet de oude workflow uit, anders krijgen aanvragers de melding over verlopen deployments dubbel.
- **Bestaande workflow aanpassen**:
  1. Hernoem de node **Terraform-docs** naar **OpenTofu-docs** en zet de URL op `http://opentofu-mcp:8080/mcp`.
  2. Kies onder *Tools to Include* de vier nieuwe tools: `search-opentofu-registry`, `get-provider-details`, `get-provider-versions` en `get-resource-docs`.
  3. Hernoem **Infra (Terraform)** naar **Infra (OpenTofu)**.
  4. Vervang de system message van **Infra-agent** door die uit `workflow.json`. De oude tekst noemt nog de oude nodes.

Controleer daarna met een vraag als *"Welke versies van de provider bpg/proxmox zijn er?"* of de agent **OpenTofu-docs** gebruikt, en met *"Welke deployments lopen er?"* of infra-tf de bestaande deployments nog kent.

## Wat getest is en wat niet

Getest op 18 december 2026, in Docker, met OpenTofu 1.13.12, bpg/proxmox 0.126.0 en n8n 2.43.6.

**opentofu-mcp en n8n**

- De echte `compose.yaml` bouwt en start; `opentofu-mcp` wordt *healthy*.
- `workflow.json` importeert in n8n. Een AI Agent met de node **OpenTofu-docs** kreeg precies de vier gekozen tools en haalde de documentatie van `virtual_environment_vm` op. Het taalmodel was daarbij nagebootst.

**infra-tf en de OpenTofu-VM**

- `setup.sh` draait twee keer na elkaar zonder fouten op Debian 12 en 13 en laat de eigen configuratie ongemoeid (`systemctl` was nagebootst).
- `tofu fmt`, `init` en `validate` slagen met de provider uit de OpenTofu Registry.
- `plan_deployment` voor 2 VM's geeft +3 resources. Een ongeldige spec, een foute code en een ongeldig Bearer-token worden geweigerd.
- Zonder bereikbare Proxmox wordt de status `apply_failed`, met een duidelijke fout.
- `plan_destroy` en `discard_plan` werken, en de goedkeuring per e-mail ook (met een nagebootste mailserver).

**Overstap van Terraform**

Deployments zijn met echte Terraform aangemaakt tegen een nagebootste Proxmox-API. Na de upgrade met `setup.sh`:

- zijn de configuratiebestanden ongewijzigd;
- werken plannen, toepassen, uitbreiden van 2 naar 3 VM's en verwijderen op de bestaande state;
- wordt een open Terraform-plan geweigerd, zonder dat de status van de deployment verandert.

**Eerder getest, met de Terraform-versie**

De keten van ansible-mcp: deployment ophalen bij infra-tf, `ansible.mcp` naar een nagebootste proxmox-mcp, en daarna via SSH naar een Debian-test-VM. Die code is bij de overstap niet veranderd; alleen de syntax van de playbooks is opnieuw gecontroleerd.

**Nog niet getest**

- **Een echte Proxmox:** klonen, de guest agent, het CA-certificaat en de exacte rechten van `InfraProvisioner` in jouw PVE-versie.
- **De hele chat met een echt taalmodel:** of het de tools in de juiste volgorde gebruikt.
- **De systemd-dienst zelf** en een echte mailserver.
- **De Ansible-rollen tot het einde:** de testcontainer had geen systemd, dus `timedatectl` en de diensten zijn niet getest.
