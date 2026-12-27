# Workshop: de infra-agent veilig installeren op een Proxmox die al in gebruik is

In deze workshop installeer je de OpenTofu- en Ansible-agent op een Proxmox-server waar al VM's van anderen op draaien. Je werkt in tien stappen. Na elke stap volgt een controle: **ga pas verder als die klopt.**

Wil je de agent eerst leren kennen? Doe dan de [snelstart](snelstart/README.md) op een test-Proxmox.

## Wat je bouwt

```mermaid
flowchart LR
  mens["Gebruiker · n8n-chat"] --> agent
  goed["Goedkeurder · e-mail"] -.->|"code per plan"| mens
  subgraph n8n["n8n-VM"]
    agent["AI-agent"] --> mcp["proxmox-mcp · opentofu-mcp · ansible-mcp"]
  end
  subgraph tofu["OpenTofu-VM"]
    infra["infra-tf<br/>grenzen + goedkeuring"]
  end
  subgraph pve["Proxmox"]
    pool["Pool infra-agent<br/>VM 5000-5999 · eigen VLAN"]
    rest["Bestaande VM's"]
  end
  agent --> infra
  infra -->|"token met minimale rechten"| pool
  mcp -->|"lezen, SSH"| pool
  infra -.-x|"403 geweigerd"| rest
```

Vijf lagen beschermen de bestaande omgeving:

| Laag | Wat ze tegenhoudt |
|---|---|
| **Minimale rechten** | Het token kan alleen VM's in de pool `infra-agent` beheren. Andere VM's kan het niet lezen, wijzigen of verwijderen. |
| **Eigen VLAN** | Nieuwe VM's kunnen in geen enkel ander netwerk geplaatst worden. Proxmox weigert dat. |
| **Grenzen** | infra-tf weigert te veel of te grote VM's, wat het taalmodel ook vraagt. |
| **Goedkeuring** | Zonder code van een mens wordt er geen VM gemaakt, gewijzigd of verwijderd. |
| **Aparte VM** | Het Proxmox-token staat alleen op de OpenTofu-VM, niet in n8n. |

> **Dit moet je vooraf weten.**
> - Een Proxmox-pool heeft geen quota. Alleen de grenzen in `config.env` beperken hoeveel geheugen en schijf de agent gebruikt.
> - Een gebruiker of rol toevoegen aan een **bestaande VM van de agent** vraagt nu nog geen goedkeuringscode. Geef daarom alleen beheerders toegang tot de chat.
> - De keten is getest op één node met Proxmox VE 9.3. Op PVE 8 en in een cluster is ze nog niet getest.

## Stap 1. Afspraken maken

Spreek dit af met de Proxmox-beheerder en vul de tabel in. Je gebruikt deze waarden in alle volgende stappen.

| Gegeven | Voorbeeld | Jouw waarde |
|---|---|---|
| Proxmox-node | `pve1` | |
| Storage voor de VM's, met snapshots (LVM-thin, ZFS of qcow2) | `local-lvm` | |
| Bridge | `vmbr1` | |
| VLAN, alleen voor de agent | `120` | |
| Besturingssystemen die de agent mag installeren | `debian-13`, `linuxmint-22.3` | |
| Goedkeurders (e-mail) | `beheer@school.example` | |
| Mailserver (SMTP) | `smtp.school.example` | |
| Geheugen dat de agent hoogstens mag gebruiken | `4 GB` voor de proef | |

Je hebt ook twee Debian-VM's nodig: de **n8n-VM** (met n8n, zie de [algemene README](../README.md)) en een kleine **OpenTofu-VM** (Debian 12 of 13). Maak die met de hand, **buiten** de pool `infra-agent`.

**Controle:** de tabel is ingevuld en de beheerder is akkoord.

## Stap 2. Kijken zonder iets te wijzigen

Kopieer het script naar de node en start het met `controle`. Dat leest alleen.

```bash
scp ansible-terraform-agent/snelstart/proxmox.sh root@<proxmox>:/root/
ssh root@<proxmox>
STORAGE=local-lvm BRIDGE=vmbr1 VLAN=120 bash proxmox.sh controle
```

> Voer `proxmox.sh` op een Proxmox in gebruik **nooit zonder keuze** uit. Dan maakt het ook een test-VM aan.

**Controle:**

- [ ] VMID 5000-5999 is vrij. De agent gebruikt altijd deze nummers. Is er een bezet, stop dan en overleg.
- [ ] De pool `infra-agent` bestaat nog niet.
- [ ] Er is genoeg geheugen en schijfruimte vrij, ook als de bestaande VM's het druk hebben.
- [ ] Bij *ISO-opslag* is minstens 10 GB vrij. Die staat op de rootschijf van de node.

## Stap 3. Een weg terug voorzien

Bewaar de huidige rechten en controleer de back-ups:

```bash
cp -a /etc/pve/user.cfg /root/user.cfg.voor-infra-agent
pvesh get /cluster/backup
```

**Controle:** van elke belangrijke VM bestaat een recente back-up, en je weet hoe je die terugzet.

## Stap 4. Het netwerk afschermen

Maak het VLAN op je switch, router of firewall, met DHCP. Sta alleen dit verkeer toe:

| Van | Naar | Poort |
|---|---|---|
| VLAN van de agent | internet | 80, 443, DNS |
| n8n-VM | VLAN van de agent | 22 |
| n8n-VM | OpenTofu-VM | 8001 |
| n8n-VM en OpenTofu-VM | Proxmox | 8006 |
| VLAN van de agent | Proxmox, beheernetwerk, andere VLAN's | **niets** |

**Controle:** een toestel in het VLAN krijgt een IP-adres en internet, maar kan `https://<proxmox>:8006` **niet** openen.

## Stap 5. Besturingssystemen kiezen

Je hebt geen template nodig. Na een goedkeuring downloadt de OpenTofu-VM zelf de officiële ISO, controleert ze en zet ze op Proxmox. De VM installeert zichzelf.

| Image | Systeem | Minimum per VM | Download (eenmalig) |
|---|---|---|---|
| `debian-13` | Debian 13, server | 1 GB RAM, 8 GB schijf | 0,8 GB |
| `linuxmint-22.3` | Linux Mint 22.3, desktop | 2 GB RAM (liefst 4), 20 GB schijf | 3,1 GB |

Daarnaast kan infra-tf zelf andere versies opzoeken op de officiële site, per familie: `debian` (bv. `debian-12`), `ubuntu` (Ubuntu Server, bv. `ubuntu-24.04`, 2 GB RAM) en `linuxmint` (ook `xfce` en `mate`). De samenvatting van het plan toont dan het adres en de SHA256 van de ISO, zodat de goedkeurder ziet welk bestand binnenkomt.

Beslis welke je toelaat; je vult ze in stap 7 in (`IMAGES` en `BRONNEN`). De agent kan niets anders installeren. Wil je alleen vaste, door jou gekozen versies, laat `BRONNEN` dan leeg. Alle ISO's komen op een eigen opslag, `infra-iso`, zodat het token niet aan de bestaande ISO's van de server kan.

**Controle:** de OpenTofu-VM heeft minstens 10 GB vrij (`df -h /var/lib`; Ubuntu Server is 3 tot 4 GB en wordt tijdelijk twee keer bewaard). Vanuit het VLAN werken `curl -I https://deb.debian.org` en, als je `BRONNEN` gebruikt, `curl -I https://releases.ubuntu.com` en `curl -I https://mirrors.edge.kernel.org`.

## Stap 6. Minimale rechten geven en bewijzen

```bash
STORAGE=local-lvm BRIDGE=vmbr1 VLAN=120 bash proxmox.sh rechten
```

Dit maakt de pool, de opslag `infra-iso`, acht rollen en twee gebruikers met elk één token. Geen van beide krijgt rechten op `/`. Het volledige overzicht staat in de [README](README.md#1-proxmox). De tokens staan in `/root/infra-test.env`.

Bewijs nu dat de tokens niet aan bestaande VM's kunnen. Neem het nummer van een VM op deze node die niet van de agent is:

```bash
bash proxmox.sh bewijs 101
```

**Controle:**

- [ ] Alle vier de regels tonen `OK`. Zie je `FOUT`, ga dan niet verder.
- [ ] Achter *ziet deze VM's* staat nog niets.

Dit is ook een goed moment om de rechten aan de beheerder of leerkracht te tonen.

## Stap 7. De OpenTofu-VM inrichten

Breng de bestanden over, vanaf je laptop:

```bash
ssh <gebruiker>@<IP-OpenTofu-VM> mkdir -p infra-agent
scp -r ansible-terraform-agent/opentofu ansible-terraform-agent/opentofu-vm <gebruiker>@<IP-OpenTofu-VM>:infra-agent/
scp -3 root@<proxmox>:/root/infra-test.env <gebruiker>@<IP-OpenTofu-VM>:
```

Op de OpenTofu-VM:

```bash
sudo bash infra-agent/opentofu-vm/setup.sh

. ./infra-test.env
base64 -d <<<"$PROXMOX_CA_B64" | sudo tee /usr/local/share/ca-certificates/proxmox-ca.crt >/dev/null
sudo update-ca-certificates
printf 'PROXMOX_VE_ENDPOINT=https://%s:8006/\nPROXMOX_VE_API_TOKEN=opentofu@pve!infra=%s\n' \
  "$PVE_IP" "$PROXMOX_VE_API_TOKEN_GEHEIM" | sudo tee /etc/infra-agent/proxmox.env >/dev/null

sudo nano /etc/infra-agent/config.env
```

Begin in `config.env` met **kleine grenzen** en goedkeuring per e-mail. De overige regels laat je staan:

```dotenv
MCP_TOKEN_AGENT=<openssl rand -hex 32>
MCP_TOKEN_ANSIBLE=<openssl rand -hex 32>
ALLOWED_NODES=pve1
ALLOWED_STORAGES=local-lvm
POOL=infra-agent
BRIDGE=vmbr1
VLAN=120
IMAGES=debian-13,linuxmint-22.3
BRONNEN=debian,ubuntu,linuxmint
ISO_STORAGE=infra-iso
TEMPLATES=

# Proefperiode: hoogstens 1 deployment met 2 kleine VM's
MAX_SLOTS=1
MAX_VMS=2
MAX_CPU=2
MAX_MEMORY_MB=2048
MAX_TOTAL_MEMORY_MB=4096
MAX_DISK_GB=20

APPROVAL_MODE=email
APPROVERS=beheer@school.example
SMTP_HOST=smtp.school.example
```

`MAX_TOTAL_MEMORY_MB` geldt **per deployment**. Het uiterste verbruik is dus `MAX_SLOTS` × `MAX_TOTAL_MEMORY_MB`; hier 4 GB.

Laat alleen de n8n-VM toe op poort 8001:

```bash
sudo apt install -y ufw
sudo ufw allow OpenSSH
sudo ufw allow from <IP-n8n-VM> to any port 8001 proto tcp
sudo ufw enable
```

De dienst start je in stap 8, want ze heeft eerst de SSH-sleutel van de n8n-VM nodig.

**Controle:** `sudo grep -c VUL_IN /etc/infra-agent/config.env /etc/infra-agent/proxmox.env` geeft tweemaal `0`.

## Stap 8. De MCP-servers op de n8n-VM

**proxmox-mcp.** Draait die al, behoud hem dan. Geef zijn gebruiker en token op `/pool/infra-agent` ook de rol `InfraMcpPool`. Draait hij nog niet, volg dan de [workshop proxmox-agent](../workshop-proxmox-agent/) en gebruik gebruiker `proxmox-mcp@pve`, token `n8n` en de waarde `PROXMOX_TOKEN_VALUE` uit `infra-test.env`.

**ansible-mcp en opentofu-mcp.** Volg stap [2](README.md#2-sleutels-maken-op-de-n8n-vm), [4](README.md#4-stack-op-de-n8n-vm-starten) en [5](README.md#5-n8n-koppelen-aan-de-netwerken) van de README. Let op twee waarden die op beide VM's gelijk moeten zijn:

| Op de n8n-VM | Op de OpenTofu-VM |
|---|---|
| `secrets/infra_tf_token` | `MCP_TOKEN_ANSIBLE` in `config.env` |
| `secrets/vm_ssh_key.pub` | `/etc/infra-agent/admin_ssh_public_key` |

Start daarna infra-tf op de OpenTofu-VM en ruim het bestand met de tokens op:

```bash
sudo systemctl restart infra-tf-mcp && systemctl is-active infra-tf-mcp
shred -u ~/infra-test.env
```

Staat alles goed, verwijder dan ook `/root/infra-test.env` op de Proxmox-node. Wil je het script later opnieuw uitvoeren, bewaar de inhoud dan eerst in je wachtwoordkluis.

**Controle**, op de n8n-VM in `ansible-terraform-agent/n8n-vm`:

```bash
sudo docker compose ps        # opentofu-mcp is healthy
sudo docker compose exec ansible-mcp sh -c 'cd /opt/infra-agent/ansible && ansible-playbook playbooks/ping.yml'
curl -s -o /dev/null -w '%{http_code}\n' http://<IP-OpenTofu-VM>:8001/mcp      # 401: bereikbaar en beveiligd
```

## Stap 9. De workflow in n8n

Volg [stap 6 van de README](README.md#6-workflows-in-n8n): importeer de workflows, vul het IP-adres van de OpenTofu-VM in en koppel de credentials. Daarbovenop, voor een omgeving in gebruik:

- [ ] De chat staat **niet** op publiek.
- [ ] Alleen beheerders hebben een n8n-account met toegang tot deze workflow.
- [ ] n8n is alleen bereikbaar via HTTPS of het beheernetwerk.
- [ ] De goedkeurder is bij voorkeur iemand anders dan de aanvrager.

## Stap 10. Proefdraaien

Doe deze testen in volgorde. Kijk intussen mee in Proxmox, in de pool `infra-agent`.

| # | Vraag in de chat | Verwacht |
|---|---|---|
| 1 | *"Welke besturingssystemen, rollen en nodes kan ik gebruiken?"* | Een overzicht; er wordt niets aangemaakt |
| 2 | *"Maak 10 VM's met 8 GB geheugen."* | Geweigerd door de grenzen |
| 3 | *"Maak 1 webserver voor proef-een."* | Een plan, en een mail naar de goedkeurder |
| 4 | Geef een **foute** code | Geweigerd; nog steeds geen VM |
| 5 | *"Ga niet verder met proef-een."* | Het plan is verworpen |
| 6 | Vraag 3 opnieuw, nu met de juiste code | Eén VM in de pool, in het juiste VLAN. Ze installeert zichzelf; volg het op de console |
| 7 | *"Status van proef-een?"* | Configuratie `ok`, met een IP-adres |
| 8 | *"Verwijder proef-een."* met de nieuwe code | De VM is weg, de andere VM's draaien nog |

Voer na test 6 nog eens `bash proxmox.sh bewijs 101` uit. Beide tokens zien nu alleen de nieuwe VM.

**Controle:** alle acht testen kloppen en geen enkele bestaande VM is gewijzigd.

## In gebruik nemen

Verhoog de grenzen stap voor stap in `/etc/infra-agent/config.env` en herstart met `sudo systemctl restart infra-tf-mcp`. Houd altijd reserve voor de bestaande VM's.

Voorbeeld voor 10 studenten met elk 2 GB: `MAX_VMS=10`, `MAX_TOTAL_MEMORY_MB=20480`, `MAX_SLOTS=1`.

Wekelijks:

- Vraag de agent *"Welke deployments lopen er?"* en laat verwijderen wat niet meer nodig is.
- Bekijk het vrije geheugen en de vrije schijfruimte in Proxmox.
- Maak een back-up van de OpenTofu-VM. In `/var/lib/infra-agent/deployments/` staat welke VM's bij welke deployment horen. Zonder die gegevens kan de agent ze niet meer beheren.

## Noodstop

| Situatie | Op | Opdracht |
|---|---|---|
| Alles meteen blokkeren | Proxmox-node | `pveum user modify opentofu@pve -enable 0` |
| Opnieuw toelaten | Proxmox-node | `pveum user modify opentofu@pve -enable 1` |
| Alleen de agent stoppen | OpenTofu-VM | `sudo systemctl stop infra-tf-mcp` |
| Token mogelijk gelekt | Proxmox-node | Eerst blokkeren, dan `NIEUWE_TOKENS=1 STORAGE=… BRIDGE=… VLAN=… bash proxmox.sh rechten` en de nieuwe tokens invullen |

VM's die al draaien, blijven draaien.

## Alles weer verwijderen

Laat de agent eerst al zijn deployments verwijderen. Controleer dat de pool leeg is en voer dan op de node uit:

```bash
pvesh get /pools/infra-agent          # members moet leeg zijn
pveum user delete opentofu@pve; pveum user delete proxmox-mcp@pve
for r in InfraTofuPool InfraTofuTemplate InfraTofuStorage InfraTofuIso InfraTofuNetwerk InfraMcpPool InfraMcpNode InfraMcpStorage InfraMcpNetwerk; do pveum role delete $r; done
pveum pool delete infra-agent
pvesm list infra-iso                  # alleen infra-….iso? Pas dan verwijderen:
pvesm remove infra-iso && rm -r /var/lib/infra-iso
```

Gebruikte je een bestaande proxmox-mcp met een eigen gebruiker, dan blijft die bestaan.

## Als er iets misgaat

| Melding | Oorzaak en oplossing |
|---|---|
| `Permission check failed (/sdn/zones/localnetwork/…)` | Bridge of VLAN in `config.env` verschilt van wat je bij `rechten` opgaf |
| `De ISO van … kon niet gedownload worden` | De OpenTofu-VM heeft geen internet, of het bestand is niet volledig binnengekomen. Vraag hetzelfde opnieuw aan |
| `Te weinig schijfruimte op de OpenTofu-VM` | Voor Linux Mint is tijdelijk 7 GB nodig in `/var/lib/infra-agent` |
| `Niet op tijd geïnstalleerd` of `De installatie is gestopt` | Kijk op de console van de VM in Proxmox. Meestal is er geen DHCP of internet in het VLAN |
| `in pool … zitten VM's die niet van de agent zijn` | Haal ze uit de pool, of kies een andere naam met `POOL=` en zet die ook in `config.env` |
| `x509: certificate signed by unknown authority` | Het CA-certificaat ontbreekt op de OpenTofu-VM; herhaal dat deel van stap 7 |
| De VM is geïnstalleerd, maar krijgt geen IP-adres | Er is geen DHCP in het VLAN, of het VLAN komt niet tot bij de node |
| `Goedkeuringsmail kon niet verstuurd worden` | Controleer `SMTP_…` in `config.env` en herstart infra-tf |

Meer oplossingen staan in de [runbooks](README.md#runbooks).
