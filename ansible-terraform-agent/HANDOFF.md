# Handoff: VM's automatisch installeren vanaf een ISO

Stand op 27 december 2026. Lees dit als je verder werkt aan de OpenTofu- en Ansible-agent, zelf of met een AI-agent.

## Waar we staan

De agent kan nu een VM maken zonder template. Je kiest een besturingssysteem in de chat en geeft de goedkeuringscode. Daarna downloadt infra-tf de officiële ISO, voegt de antwoorden voor de installer toe en zet ze op Proxmox. De VM installeert zichzelf, waarna Ansible ze instelt.

**Debian 13 werkt van begin tot einde** (getest op 27 december 2026, zonder taalmodel). **Linux Mint is nog niet getest.**

**Nieuw: andere versies zoekt infra-tf zelf op de officiële site** (Debian, Ubuntu Server, edities van Mint; zie de README). **Ubuntu Server 26.04 werkt van begin tot einde** (getest op 27 december 2026, zonder taalmodel), ook de hostnaam na een herstart.

| Onderdeel | Stand |
|---|---|
| ISO controleren, aanpassen en op Proxmox zetten | Getest op de lokale Proxmox, met een kleine Debian-installer als bron |
| VM maken en verwijderen met het beperkte token | Getest |
| Installer start vanzelf, zonder menu | Getest met de kleine Debian-installer (netboot) |
| Melding als een installatie stopt | Getest |
| Bestaande VM's blijven ongewijzigd | Getest met een OpenTofu-plan op `teststudent`: geen wijzigingen |
| Volledige installatie van Debian 13, met Ansible en SSH | Getest: ongeveer 5 minuten installatie, Ansible `ok`, snapshot `baseline` |
| **Volledige installatie van Linux Mint 22.3** | **Nog niet getest**; alleen nagekeken in de broncode van de installer |
| Wachtwoord voor de desktop | Apart getest, nog niet op een echte desktop-VM |
| Versie zoeken op de officiële site, weigeren, plan met adres en SHA256 | Getest via de tools, tegen de echte sites |
| Volledige installatie van Ubuntu Server 26.04, met Ansible en SSH | Getest: ongeveer 10 minuten installatie, Ansible `ok`, hostnaam blijft na herstart |
| Systemprompt | Staat in de lokale n8n, behalve de laatste aanpassing over `downloadbaar` (stap 2 hieronder) |

Er is niets gecommit.

## Verder werken

Voer de commando's uit in PowerShell, vanuit de hoofdmap van de repository.

### 1. De lokale omgeving starten

Docker Desktop bewaart zijn schijf op **F:** (de externe SSD). Kijk eerst of daar genoeg plaats is; een ISO-test vraagt tot 10 GB:

```powershell
Get-PSDrive F
```

```powershell
docker start tofutest-pve tofutest-vm tofutest-web
```

- n8n: http://localhost:15678
- Proxmox: https://localhost:8006

Een VM vanaf een ISO heeft KVM nodig. Dat is weg na elke herstart van de laptop of van Docker Desktop. Zet het dan weer aan:

```powershell
docker run --rm --privileged --pid=host --entrypoint nsenter tofutest-vm:latest -t 1 -m -- modprobe kvm_intel
docker exec tofutest-pve mknod -m 660 /dev/kvm c 10 232
docker exec tofutest-pve chgrp kvm /dev/kvm
```

Meldt het tweede commando `File exists`, dan stond het al klaar.

**Opnieuw opbouwen** (gebeurd op 27 december 2026, na het wissen van de Docker-schijven; ongeveer een uur):

1. Image `tofutest-pve`: Debian 13 met systemd en de pakketten `pve-manager qemu-server pve-qemu-kvm pve-cluster pve-firewall` uit de repository `pve-no-subscription`. Image `tofutest-vm`: Debian 13 met systemd, `sudo`, `curl`, `iptables`, `python3`, `openssh-client` en `kmod`.
2. Een eigen Docker-netwerk `tofutest-net`, met een vast adres voor beide containers. `tofutest-pve`: privileged, `--memory 3900m`, poort 8006 alleen op 127.0.0.1. `tofutest-vm`: privileged, `--memory 2600m`, poort 15678 naar 5678.
3. In `tofutest-pve`: bridge `vmbr0` met NAT en DHCP (dnsmasq) voor de VM's, `pve-guests` en de gewone `dnsmasq` uitgeschakeld, `pvesm set local --content images,iso,…`, KVM zoals hierboven. Daarna `STORAGE=local bash proxmox.sh rechten` (geen template en geen test-VM nodig).
4. In `tofutest-vm`: een route naar het VM-netwerk via `tofutest-pve`, `/var/lib/containerd` als bind mount in `/var/lib/docker` (anders werkt Docker in Docker niet), de repository naar `/root/infra/`, `infra-test.env` van de Proxmox, en dan `vm.sh`.
5. Testhulp: `/root/proef/roep.py` (MCP-tool aanroepen) en `/root/proef/volg.sh <deployment>`.

Gaf `ansible-galaxy` een 503 (Galaxy was op 27 december onbereikbaar), dan haal je de collections tijdelijk van GitHub met `type: git` en `--no-deps`. Doe dat alleen in de kopie op de test-VM, niet in de repository.

Nu draait de deployment `os-proef` (Ubuntu, 2 GB). Laat ze verwijderen als je het geheugen nodig hebt.

### 2. De nieuwe systemprompt in n8n zetten

Dit kopieert de tekst naar je klembord:

```powershell
$w = Get-Content ansible-terraform-agent\workflow.json -Raw -Encoding UTF8 | ConvertFrom-Json
($w.nodes | Where-Object { $_.type -like '*.agent' }).parameters.options.systemMessage.Substring(1) | Set-Clipboard
```

Open in n8n de node **Infra-agent**, vervang de volledige *System Message* en sla op. Het veld moet op **Expression** staan, anders wordt de datum niet ingevuld.

In de lokale omgeving draait nog de proef-VM `iso-proef-deb01` (deployment `iso-proef`). Laat de agent ze verwijderen als je het geheugen nodig hebt.

### 3. Debian testen via de chat

Debian werkt al via de tools; deze test controleert of het taalmodel ze goed gebruikt.

Vooraf:

- [ ] Verwijder eerst `iso-proef`: er is maar plaats voor één VM. De ISO staat al op Proxmox, dus er is geen nieuwe download.

Vraag in de chat:

> Maak 1 Debian 13-VM met 1024 MB geheugen en 10 GB schijf, deployment iso-proef, voor \<je e-mailadres\>, zonder gebruikers.

Het goedkeuringstoken vind je zo:

```powershell
docker exec tofutest-vm grep ^APPROVAL_TOKEN= /etc/infra-agent/config.env
```

Volg de installatie op de console van de nieuwe VM in Proxmox. Kijk na:

- [ ] De installer stelt geen enkele vraag.
- [ ] De VM herstart van de schijf en niet opnieuw van de ISO.
- [ ] De status wordt `applied`, met een IP-adres, en daarna de configuratie `ok`.
- [ ] De hostnaam is `iso-proef-…` en niet `infra-vm`.
- [ ] De snapshot `baseline` bestaat.
- [ ] Een tweede VM gebruikt dezelfde ISO, zonder nieuwe download.
- [ ] Verwijderen via de chat werkt.

### 4. Ubuntu Server en Linux Mint testen

Ubuntu is lokaal getest. Mint test je op een echte Proxmox met de [snelstart](snelstart/README.md): voer stap 1 tot 3 opnieuw uit, ook als alles er al staat. Bestond de workflow al, zet dan de systemprompt opnieuw zoals in stap 2 hierboven.

Mint heeft minstens 2 GB geheugen nodig, liefst 4. Dat lukt niet op de laptop, dus doe dit op een echte Proxmox. Volg de [snelstart](snelstart/README.md) (testserver) of de [workshop](workshop-bestaande-proxmox.md) (server die al in gebruik is). Zet in `config.env` `MAX_MEMORY_MB=4096` en `MAX_DISK_GB=30` of hoger.

Doe dezelfde controles als bij Debian. Voeg een gebruiker met SSH-sleutel toe en kijk ook na:

- [ ] `~/WACHTWOORD.txt` bestaat bij die gebruiker, en met dat wachtwoord kun je je aanmelden op het scherm.

### 5. Daarna

- [ ] Werk *Wat getest is en wat niet* in de [README](README.md#wat-getest-is-en-wat-niet) bij.
- [ ] Commit. Neem `stappenplan infra-agent.md` **niet** zo mee: er staan interne IP-adressen in.

## Test-Proxmox van de school (27 december 2026)

Een Proxmox VE 9 (Debian 13) die zelf als VM op een KVM-host van de school draait. We hebben geen toegang tot die host.

**Wat er gedaan is.** `snelstart/proxmox.sh` is uitgevoerd als root, vanaf de laptop met `ssh -t root@<IP-test-Proxmox> bash /root/proxmox.sh`, met de standaardwaarden voor storage en bridge.

| Stap van het script | Resultaat |
|---|---|
| `apt-get update` | Fout 401 van `enterprise.proxmox.com`: geen abonnement. Onschuldig; de pakketten komen uit de gewone Debian-repository |
| Template 9000 `tpl-debian13` | Gemaakt: cloud-image van Debian 13 met `qemu-guest-agent` |
| Pool en rechten | Gemaakt: pool `infra-agent`, opslag `infra-iso` (`/var/lib/infra-iso`), de rollen `InfraTofu*` en `InfraMcp*`, de gebruikers `opentofu@pve` en `proxmox-mcp@pve` met elk één token. Tokens en waarden staan in `/root/infra-test.env` op de node |
| Test-VM 200 `infra-test` | Gemaakt, maar **start niet**: "KVM virtualisation configured, but not available" |

**Waarom VM 200 niet start.** `systemd-detect-virt` geeft `kvm` en `/proc/cpuinfo` heeft geen `vmx` of `svm`. De host geeft de virtualisatie van de processor dus niet door aan deze VM. Zonder KVM draait een VM ongeveer tien keer trager; een installatie vanaf een ISO haalt dan de tijdslimiet niet. Daarom zijn de tests verder lokaal gedaan.

**Verder gaan op deze server**

1. Vraag de beheerder van de host: "Kun je voor mijn VM \<naam of VMID\> geneste virtualisatie aanzetten (processortype `host`, en `nested` aan in de KVM-module van de host)?"
2. Controle: `ssh root@<IP-test-Proxmox> "grep -cE 'vmx|svm' /proc/cpuinfo; ls -l /dev/kvm"` geeft een getal groter dan 0 en een `/dev/kvm`.
3. Voer `proxmox.sh` opnieuw uit. Het slaat over wat al bestaat en start VM 200. Ga daarna verder met stap 2 van de [snelstart](snelstart/README.md).

Het root-wachtwoord van deze server is in een chat gedeeld: verander het (`passwd`) en meld je liever aan met een SSH-sleutel. Alles weer weghalen kan met "Alles weer weg" in de snelstart.

## Als een installatie vastloopt

| Wat je ziet | Waar je zoekt |
|---|---|
| De installer toont een vraag | Het antwoord ontbreekt in `opentofu-vm/iso/debian.cfg` of `mint.cfg` |
| De VM gaat uit tijdens de installatie van Mint | Meldingen van `na-installatie.sh` op de seriële console: `qm terminal <vmid>`. Meestal is er geen internet |
| De VM start telkens opnieuw van de ISO | De schijf is niet opstartbaar: kijk naar `grub-installer` in het antwoordbestand |
| `Niet op tijd geïnstalleerd` | De guest agent antwoordt niet. Kijk op de console of het systeem wel gestart is |
| Iets anders | `docker exec tofutest-vm journalctl -u infra-tf-mcp -n 50` |

Na een wijziging in `opentofu-vm/` kopieer je de map naar `tofutest-vm` en voer je daar `setup.sh` opnieuw uit. De ISO krijgt dan vanzelf een nieuwe naam en wordt opnieuw gemaakt:

```powershell
docker cp ansible-terraform-agent/opentofu-vm/. tofutest-vm:/root/infra/ansible-terraform-agent/opentofu-vm/
docker exec tofutest-vm bash /root/infra/ansible-terraform-agent/opentofu-vm/setup.sh
```

## Wat waar zit

| Bestand | Rol |
|---|---|
| `opentofu-vm/iso/images.json` | Vaste versies, met adres en SHA256 |
| `opentofu-vm/iso/bronnen.json` | Families waarvan infra-tf zelf een versie opzoekt op de officiële site |
| `opentofu-vm/iso/debian.cfg`, `mint.cfg`, `ubuntu.yaml` | Antwoorden voor de installers |
| `opentofu-vm/iso/na-installatie.sh` | Laatste stap: SSH-sleutel, sudo, en bij Mint ook SSH-server en guest agent |
| `opentofu-vm/infra_iso.py` | Downloaden, controleren, aanpassen, uploaden |
| `opentofu-vm/infra_tf_mcp.py` | Plan, goedkeuring en het opvolgen van de installatie |
| `opentofu/main.tf` | VM van een template of van een ISO |
| `ansible/playbooks/deploy.yml`, `roles/user_access` | Hostnaam, gebruikers, wachtwoord voor de desktop |
| `snelstart/proxmox.sh` | Maakt ook de opslag `infra-iso`, met het enige extra recht |

## Nog te beslissen

1. **Goedkeuring bij gebruikers en rollen.** Een gebruiker (ook met sudo) of rol toevoegen aan een bestaande VM vraagt nu geen code, alleen een "ja" in de chat. Voorstel: infra-tf ook hiervoor een code laten vragen.
2. **Oude plannen.** `test-student` en `docker-student` wachten nog op goedkeuring en lijken niet meer nodig. Vraag de agent om ze te verwerpen.

## Bekende beperkingen

- Een gebruiker uit de aanvraag halen, verwijdert zijn account op de VM niet.
- `MAX_VMS` en `MAX_TOTAL_MEMORY_MB` gelden per deployment, niet in totaal.
- Windows, Rocky, Alma en Fedora kunnen niet. De laatste drie zouden met kickstart lukken, maar de Ansible-rollen werken alleen met `apt`.
- Alles is getest op één node met Proxmox VE 9.3, niet op PVE 8 of in een cluster.

## Afspraken

- Alleen jij commit. Een AI-agent zet zichzelf nooit als auteur of co-auteur in Git.
- Geen impactvolle actie zonder goedkeuringscode van een mens; de agent krijgt die code nooit te zien.
- Zo weinig mogelijk rechten op Proxmox. Los een 403 niet op met rechten op `/` of `/vms`.
- Verwijder de `tofutest-*`-containers niet zonder te overleggen: daar zit de hele testomgeving in.
- Een AI-agent leest eerst `AGENTS.md` en `MEMORY.md` in de hoofdmap. Die bestanden staan alleen lokaal.
