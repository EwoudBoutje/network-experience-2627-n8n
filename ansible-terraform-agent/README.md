# OpenTofu & Ansible Agent

Een AI-agent in n8n waarmee je in een chat VM's op Proxmox laat aanmaken, configureren en verwijderen. De agent werkt met MCP-servers voor Proxmox, OpenTofu en Ansible. Je vraagt bijvoorbeeld:

- *"Maak drie webservers met PHP en één databaseserver voor het project webshop-test, voor jan@school.example."*
- *"Maak voor klasgroep 2ITF-A één VM per student met Docker. Hier zijn hun SSH-keys: …"*
- *"Maak een Linux Mint-VM met 4 GB geheugen voor sara@school.example."*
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

**Wat is een deployment?** Een set VM's met een naam, een aanvrager en optioneel een einddatum. De VM's zijn verdeeld in groepen, bijvoorbeeld `web` ×3 en `db` ×1. Elke groep heeft een eigen besturingssysteem, een eigen profiel (vCPU, RAM, disk) en eigen Ansible-rollen. De VM's heten `<deployment_id>-web01`, `-web02`, enzovoort.

Gebruikers zijn optioneel. Ze hebben altijd een publieke SSH-key en worden op één van drie manieren verdeeld:

- `per_vm`: elke gebruiker krijgt een eigen VM, bijvoorbeeld voor een klasgroep;
- `all`: alle gebruikers op alle VM's;
- `none`: geen gebruikers, alleen beheerderstoegang.

### Van ISO tot werkende VM

Je kiest een besturingssysteem; een template is niet nodig. Na de goedkeuring gebeurt dit vanzelf:

```mermaid
flowchart LR
  code["Code van<br/>een mens"] --> iso["infra-tf: officiële ISO<br/>downloaden en SHA256<br/>controleren"]
  iso --> antw["Antwoorden voor de<br/>installer toevoegen"]
  antw --> px["ISO naar de opslag<br/>infra-iso op Proxmox"]
  px --> vm["OpenTofu maakt de VM;<br/>die installeert zichzelf"]
  vm --> ans["Ansible: hostnaam,<br/>gebruikers, software"]
```

| Image | Systeem | Minimum | Download |
|---|---|---|---|
| `debian-13` | Debian 13, server zonder desktop | 1 GB RAM, 8 GB schijf | 0,8 GB |
| `linuxmint-22.3` | Linux Mint 22.3 Cinnamon, desktop | 2 GB RAM (liefst 4), 20 GB schijf | 3,1 GB |

**Andere versies zoekt infra-tf zelf op de officiële site.** Vraag je een versie die niet in de tabel staat, dan geeft de agent een naam zoals hieronder. infra-tf zoekt bij het plan het juiste bestand en de SHA256 in het officiële controlebestand van die site.

| Familie | Voorbeelden | Officiële site | Minimum |
|---|---|---|---|
| Debian, server | `debian-12`, `debian-13` | cdimage.debian.org | 1 GB RAM, 8 GB schijf |
| Ubuntu Server | `ubuntu-24.04`, `ubuntu-26.04` | releases.ubuntu.com | 2 GB RAM, 10 GB schijf |
| Linux Mint, desktop | `linuxmint-22.3-xfce`, `linuxmint-22-mate` (cinnamon, xfce, mate) | mirrors.edge.kernel.org/linuxmint | 2 GB RAM, 20 GB schijf |

- Downloaden en aanpassen gebeurt **één keer** per systeem. Daarna gebruikt elke nieuwe VM dezelfde ISO.
- De agent geeft alleen een naam, nooit een adres. Adressen komen uit `opentofu-vm/iso/images.json` (vaste versies) en `opentofu-vm/iso/bronnen.json` (families), die alleen de beheerder aanpast. Een ISO met een verkeerde controlesom wordt geweigerd.
- De samenvatting van het plan toont het adres en de SHA256 van een ISO die nog gedownload moet worden. Wie de code geeft, keurt dus precies dat bestand goed. Een nieuwe versie op de site geeft pas bij een nieuw plan een andere ISO; een bestaande deployment houdt de versie die al goedgekeurd is.
- Een systeem zonder bron (Windows, Arch, Rocky …) weigert de agent: alleen de beheerder kan dat toevoegen. Rocky, Alma en Fedora zitten er bewust niet in, want de Ansible-rollen werken alleen met `apt`.
- Op de ISO staat alleen de publieke SSH-sleutel van Ansible, geen wachtwoord.
- Infra-tf wacht tot de guest agent van de nieuwe VM antwoordt: hoogstens 1 uur bij Debian en Ubuntu, en 2 uur bij Mint. Stopt de installatie, dan wordt de status `apply_failed`.
- **Desktop:** SSH werkt alleen met een sleutel. Voor het aanmeldscherm maakt Ansible een wachtwoord op de VM zelf. Elke gebruiker vindt het zijne in `~/WACHTWOORD.txt`; het komt niet in de chat.
- Klonen van een template kan nog steeds en duurt maar enkele minuten. Zet het dan in `TEMPLATES`.

## Inhoud van deze map

```text
ansible-terraform-agent/
├── README.md                     # dit bestand
├── plan.md                       # ontwerp en afwegingen
├── workshop-bestaande-proxmox.md # veilig installeren naast bestaande VM's
├── workflow.json                 # n8n: Infra Agent (chat + dagelijkse melding verlopen deployments)
├── error-workflow.json           # n8n: centrale foutafhandeling
├── deployment_spec.schema.json   # spec die de agent aan plan_deployment geeft
├── snelstart/                    # alles op één VM testen: proxmox.sh, vm.sh, n8n-compose
├── opentofu/                     # module: VM's in een vaste pool (bpg/proxmox), per VM eigen profiel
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
    ├── infra_iso.py              # ISO downloaden, aanpassen en op Proxmox zetten
    ├── iso/                      # images.json (vaste versies), bronnen.json (families) en antwoorden voor de installers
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
| **Proxmox-node** | `snelstart/proxmox.sh`: pool, ISO-opslag en API-tokens | [stap 1](#1-proxmox) |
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
~/Projects/proxmox-agent/                # bestaat al (proxmox-mcp); alleen de tokenrechten in Proxmox nakijken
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
  - beide VM's → internet, voor de OpenTofu Registry, de OpenTofu-provider, ISO's, apt en het bouwen van de images;
  - nieuwe VM's → internet (80, 443, DNS): de installer haalt pakketten op.
- **Schijfruimte voor ISO's**: tijdelijk 7 GB op de OpenTofu-VM, en ongeveer 8 GB op de rootschijf van de Proxmox-node (4 GB blijft in gebruik).
- **Een SMTP-server** voor de goedkeuringscodes en meldingen.
- **Op Proxmox**: een bridge of VLAN met DHCP voor de nieuwe VM's.

## Installatie

> **Snel testen op een eigen Proxmox?** Volg de [snelstart](snelstart/README.md): twee scripts, alles op één VM. De stappen hieronder zijn voor de echte omgeving, met een aparte OpenTofu-VM.
>
> **Draaien er al VM's op je Proxmox?** Volg dan de [workshop voor een bestaande Proxmox](workshop-bestaande-proxmox.md), met een controle na elke stap.

### 1. Proxmox

Alles op Proxmox gebeurt met [`snelstart/proxmox.sh`](snelstart/proxmox.sh), als root op een node. Heb je geen beheerdersrechten, geef dit stuk dan aan de Proxmox-beheerder.

```bash
scp ansible-terraform-agent/snelstart/proxmox.sh root@<proxmox>:/root/
ssh -t root@<proxmox>
STORAGE=local-lvm BRIDGE=vmbr1 VLAN=120 bash proxmox.sh rechten     # pool, ISO-opslag, rollen en tokens
```

Pas storage, bridge en VLAN aan je omgeving aan; ze moeten overeenkomen met `config.env` op de OpenTofu-VM. De tokens komen in `/root/infra-test.env`.

**ISO-opslag.** Het script maakt de opslag `infra-iso` aan (map `/var/lib/infra-iso`), alleen voor de ISO's van de agent. Het token kan daardoor niet aan andere ISO's of templates op de node.

**Template (optioneel).** Wil je ook snelle kopieën van een template, voer dan vóór `rechten` eerst `proxmox.sh template` uit. Dat maakt template 9000 met Debian 13 en `qemu-guest-agent`.

**Rechten.** De agent krijgt niets op `/` en geen beheerdersrol. Alle VM's komen in één vaste pool, en OpenTofu kan alleen daarbinnen iets maken, wijzigen of verwijderen.

| Token | Pad | Rechten | Waarvoor |
|---|---|---|---|
| `opentofu@pve!infra` | `/pool/infra-agent` | `VM.Allocate`, `VM.Audit`, `VM.PowerMgmt`, `VM.Config.CPU`, `.Memory`, `.Disk`, `.Network`, `.Options`, `.HWType`, `.Cloudinit`, `.CDROM`, `VM.GuestAgent.Audit`, `Pool.Audit` | VM's beheren en hun IP-adres lezen |
| | `/storage/<storage>` | `Datastore.AllocateSpace` | schijven maken |
| | `/storage/infra-iso` | `Datastore.AllocateTemplate`, `Datastore.Audit` | ISO's plaatsen en gebruiken, alleen op deze opslag |
| | `/vms/9000` (alleen met een template) | `VM.Clone` | het template klonen |
| | `/sdn/zones/localnetwork/<bridge>/<vlan>` (zonder VLAN: de bridge) | `SDN.Use` | VM's op dat netwerk aansluiten, en op geen ander |
| `proxmox-mcp@pve!n8n` | `/pool/infra-agent` | `VM.Audit`, `VM.GuestAgent.Audit`, `VM.Snapshot` | VM's lezen, snapshot `baseline` nemen |
| | `/nodes/<node>` | `Sys.Audit` | vrije capaciteit tonen |
| | `/storage/<storage>` | `Datastore.Audit` | vrije ruimte tonen |
| | `/sdn/zones/localnetwork/<bridge>` | `SDN.Audit` | bridges tonen |

- Elk recht wordt aan de gebruiker én aan het token gegeven. Een token met gescheiden rechten (`privsep`) krijgt alleen wat ook de gebruiker erachter heeft.
- Op **PVE 8** bestaat `VM.GuestAgent.Audit` niet; het script gebruikt daar `VM.Monitor`.
- Heb je al een token voor proxmox-mcp, dan mag je dat houden. Geef het dan de vier regels uit de tabel.
- Meerdere nodes? Voer `rechten` uit op één node en geef `InfraMcpNode` ook op de andere `/nodes/<node>`.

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
| `/etc/infra-agent/config.env` | `MCP_TOKEN_AGENT` (nieuw, `openssl rand -hex 32`, gaat naar n8n), `MCP_TOKEN_ANSIBLE` (= `secrets/infra_tf_token`), toegestane nodes, storages, images, ISO-opslag, templates, bridge en VLAN, grenzen, `APPROVERS` en SMTP |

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
| "Welke besturingssystemen en rollen zijn er?" | `get_limits`, `list_roles` |
| "Maak 2 webservers met PHP voor 'demo-site', voor jan@school.example, tot eind juni." | capaciteit controleren, `plan_deployment`, samenvatting tonen, om de code vragen |
| "Maak een Linux Mint-VM voor sara@school.example." | hetzelfde; na de code worden de ISO en de installatie automatisch geregeld |
| "De code is 3PQF84E6." | `apply_deployment`, meteen `configure_deployment` |
| "Status van demo-site?" | `get_deployment`, `get_configure_status`: IP's en het `ssh`-commando per gebruiker |
| "Voeg een derde webserver toe aan demo-site." | `plan_deployment` met dezelfde `deployment_id`; nieuwe goedkeuring nodig |
| "Verwijder demo-site." | `plan_destroy`, om de code vragen, `apply_destroy` |
| "Welke deployments lopen er?" | `list_deployments` |

**Goedkeuring** (`APPROVAL_MODE` in `config.env`):

- `email` (standaard): na elk plan krijgen de `APPROVERS` een mail met de samenvatting en een eenmalige code van 8 tekens. De code is 24 uur geldig, hoort bij exact dat plan, en wordt na 5 foute pogingen ingetrokken.
- `token`: een vast beheerderstoken (`APPROVAL_TOKEN`) dat de gebruiker in de chat geeft. Eenvoudiger, maar minder streng. De snelstart gebruikt dit.

Een gewone mailbox werkt ook als SMTP-server, bijvoorbeeld Gmail met een app-wachtwoord. Hoe je een snelstart-installatie van token naar e-mail omzet, staat in [Goedkeuren per e-mail](snelstart/README.md#goedkeuren-per-e-mail-in-plaats-van-met-het-token).

**Einddatum**: elke ochtend om 8 uur mailt de workflow de aanvrager van elke verlopen deployment met de vraag ze via de agent te laten verwijderen. Verwijderen gebeurt nooit automatisch.

**Een rol toevoegen**:

1. Maak `ansible/roles/<naam>/`.
2. Registreer de rol in `ansible/catalog.yml`, met de toegestane variabelen en hun type.
3. Voeg de rol toe aan `ROLES_JSON` in `config.env` op de OpenTofu-VM.
4. Herstart `infra-tf-mcp`. ansible-mcp leest `catalog.yml` bij elke run, dus die hoeft niet herstart te worden.

**Een besturingssysteem toevoegen.** Een nieuwe versie van Debian, Ubuntu Server of Mint is niet nodig: die zoekt infra-tf zelf (zie `BRONNEN` in `config.env`). Een vaste versie toevoegen, zodat ze in de keuzelijst staat:

1. Voeg een blok toe aan `opentofu-vm/iso/images.json`, met het https-adres en de SHA256 van de officiële site.
2. Voer `setup.sh` opnieuw uit en zet de naam in `IMAGES` in `config.env`. Herstart `infra-tf-mcp`.

Een familie uit `bronnen.json` uitschakelen: haal ze uit `BRONNEN` en herstart `infra-tf-mcp`. Een plan dat nog op goedkeuring wacht, wordt dan bij `apply` geweigerd.

Een nieuwe familie heeft een eigen antwoordbestand in `iso/` en een installer in `INSTALLERS` van `infra_iso.py` nodig. Voor Rocky, Alma of Fedora moeten ook de Ansible-rollen `dnf` leren.

## Testen

1. **OpenTofu-VM**: `sudo systemctl status infra-tf-mcp` toont *active (running)*.
2. **ansible-mcp → proxmox-mcp** (ansible.mcp):

   ```bash
   sudo docker compose exec ansible-mcp sh -c 'cd /opt/infra-agent/ansible && ansible-playbook playbooks/ping.yml'
   ```

3. **Chat, alleen lezen**: *"Welke besturingssystemen, rollen en nodes kan ik gebruiken?"* Controleer in de uitvoering dat `get_limits` en `list_roles` aangeroepen worden.
4. **Ongeldige aanvraag**: *"Maak 100 VM's met 64 vCPU."* De agent krijgt een foutmelding van infra-tf en stelt een aanpassing voor. Er wordt niets aangemaakt.
5. **Eerste deployment**: één VM met je eigen gebruiker en SSH-key. Controleer:
   - de goedkeuringsmail;
   - dat een foute code geweigerd wordt;
   - dat met de juiste code de VM in pool `infra-agent` verschijnt, met tags `infra-agent` en `<id>`;
   - dat `ssh <gebruiker>@<IP>` werkt;
   - de snapshot `baseline`.
6. **Weigeren**: maak een plan en zeg "niet doorgaan". De agent roept `discard_plan` aan.
7. **Verwijderen**: *"Verwijder <id>."* Na de code zijn de VM's weg; de pool `infra-agent` blijft.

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

Zolang de status `applying` is, toont het veld `fase` wat er gebeurt: ISO downloaden, VM's aanmaken of besturingssysteem installeren.

De configuratie door Ansible heeft een eigen status (`get_configure_status`): `running`, `ok` of `failed`, met per VM het IP-adres en de eventuele fouten.

## Beveiliging

- **Menselijke goedkeuring is technisch afgedwongen.** infra-tf voert `apply` of `destroy` alleen uit met een geldige code voor exact dat plan (sha256 van het planbestand). De code gaat per mail naar de goedkeurders en komt nooit in een antwoord aan de agent.
- **Grenzen** worden in infra-tf afgedwongen: toegestane nodes, storages, images, templates en rollen, maximum vCPU, RAM, disk en aantal VM's, totaal geheugen en einddatum. OpenTofu (`variables.tf`) en ansible-mcp controleren opnieuw.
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

**Een installatie blijft hangen of stopt**: open in Proxmox de console van de VM. Daar staat de vraag of fout van de installer. Veelvoorkomende oorzaken: geen DHCP of geen internet in het VLAN. Herstel dat en kies:

- *"verwijder <id>"* en opnieuw beginnen;
- of hetzelfde opnieuw aanvragen. Staat de VM uit, dan start OpenTofu ze na goedkeuring weer en begint de installer opnieuw.

**ISO's opruimen**: na een nieuwe SSH-sleutel of nieuwe antwoorden maakt infra-tf een nieuwe ISO. De oude blijft op `infra-iso` staan, want bestaande VM's verwijzen ernaar. Verwijder ze in Proxmox als geen enkele VM ze nog gebruikt.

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

**infra-tf herstart tijdens een installatie**: de VM's installeren zichzelf gewoon verder en infra-tf volgt ze na de start weer op.

**infra-tf herstart tijdens een apply** (bij het downloaden of aanmaken): de status wordt `apply_failed` of `destroy_failed`. Maak een nieuw plan (aanmaken of verwijderen). OpenTofu leest de state en gaat verder waar het gebleven was.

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
- `plan_deployment` voor 2 VM's geeft +2 resources. Een ongeldige spec, een foute code en een ongeldig Bearer-token worden geweigerd.
- Zonder bereikbare Proxmox wordt de status `apply_failed`, met een duidelijke fout.
- `plan_destroy` en `discard_plan` werken, en de goedkeuring per e-mail ook (met een nagebootste mailserver).

**Overstap van Terraform**

Deployments zijn met echte Terraform aangemaakt tegen een nagebootste Proxmox-API. Na de upgrade met `setup.sh`:

- zijn de configuratiebestanden ongewijzigd;
- werken plannen, toepassen, uitbreiden van 2 naar 3 VM's en verwijderen op de bestaande state;
- wordt een open Terraform-plan geweigerd, zonder dat de status van de deployment verandert.

**De hele keten op een echte Proxmox VE 9.3**

Met de [snelstart](snelstart/README.md), Proxmox in een container en alleen de minimale rechten uit [stap 1](#1-proxmox). Het taalmodel was nagebootst; de rest was echt. Via de n8n-chat:

- las de agent capaciteit, templates, rollen en bridges via alle vier de MCP-servers;
- werd een foute goedkeuringscode geweigerd, en maakte de juiste code de VM aan in de pool `infra-agent`;
- configureerde Ansible de VM (`base`, gebruiker met SSH-key en sudo, `webserver` met PHP) en nam het de snapshot `baseline`;
- verwijderde een tweede goedkeuring de VM weer.

**VM's vanaf een ISO**, op dezelfde Proxmox en met het beperkte token

- Een ISO met een verkeerde controlesom wordt geweigerd.
- **Debian 13, van begin tot einde** (27 december 2026, via de tools van infra-tf en ansible-mcp, zonder taalmodel): ISO downloaden en controleren, aanpassen, naar Proxmox kopiëren, installatie zonder vragen in ongeveer 5 minuten, opstarten van de schijf, Ansible `ok`, hostnaam juist, aanmelden met de SSH-sleutel van de gebruiker, snapshot `baseline`. Een tweede plan gebruikt dezelfde ISO zonder nieuwe download.
- **Ubuntu Server 26.04, van begin tot einde** (27 december 2026, via de tools, zonder taalmodel): infra-tf vond het bestand en de SHA256 zelf op releases.ubuntu.com. Daarna: download, aanpassen, kopiëren, installatie zonder vragen in ongeveer 10 minuten, Ansible `ok`, aanmelden met de SSH-sleutel van de gebruiker, geen sudo, snapshot `baseline`. De hostnaam blijft juist na een herstart van de VM.
- Opzoeken op de officiële site werkt voor Debian, Ubuntu en Mint. Een systeem zonder bron, een te oude versie, een onbekende editie en te weinig geheugen worden geweigerd met een duidelijke melding.
- Het token kan ISO's plaatsen op `infra-iso` en krijgt op de gewone opslag een 403.
- Aanmaken en verwijderen werkt. Een installatie die stopt, geeft `apply_failed` met een duidelijke melding.
- Een bestaande VM die van een template komt, verandert niet door de nieuwe versie.

**Nog niet getest**

- **Linux Mint vanaf een ISO**, en het wachtwoord voor de desktop op een echte VM. De antwoorden voor Mint zijn alleen gecontroleerd met de broncode van de installer op de ISO.
- Een herstart van infra-tf tijdens een installatie.
- **Een echt taalmodel:** of het de tools in de juiste volgorde gebruikt.
- **Proxmox VE 8**, een cluster met meerdere nodes, en andere storages dan `dir`.
- **Een echte mailserver** en de rol `docker`.
