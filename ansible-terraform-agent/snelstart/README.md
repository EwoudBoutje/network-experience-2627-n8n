# Snelstart: alles testen op een eigen Proxmox

Met twee scripts zet je de hele OpenTofu- en Ansible-agent op vanaf een lege Proxmox-node. n8n en alle MCP-servers komen samen op één VM.

| Script | Waar | Wat |
|---|---|---|
| `proxmox.sh` | Proxmox-node, als root | Template 9000 (voor de test-VM), pool, ISO-opslag, tokens met minimale rechten, en een VM `infra-test` (2 vCPU, 4 GB, 40 GB) |
| `vm.sh` | VM `infra-test` | Docker, n8n, proxmox-mcp, opentofu-mcp, ansible-mcp, infra-tf; importeert de workflow met credentials |

> Dit is een **testopstelling**. Het Proxmox-token staat hier op dezelfde VM als n8n, n8n loopt via HTTP, en goedkeuren gebeurt met een vast token in plaats van een code per e-mail (zie [Goedkeuren per e-mail](#goedkeuren-per-e-mail-in-plaats-van-met-het-token)). Gebruik voor de echte omgeving de [gewone installatie](../README.md#installatie).

## Nodig

- Proxmox VE 8 of 9 met internet, DHCP op de bridge, ongeveer 8 GB vrij geheugen en 80 GB schijfruimte. Voor Linux Mint 4 GB geheugen extra.
- Een SSH-sleutel op je laptop. Heb je er geen: `ssh-keygen -t ed25519`.
- Het adres, de sleutel en de modelnaam van een taalmodel met OpenAI-compatibele API.

## Stappen

Voer alles uit op je laptop (PowerShell of bash), vanuit de hoofdmap van de repository. Vervang `<PVE>` door het IP-adres van Proxmox.

**1. Proxmox voorbereiden**

```bash
scp $HOME/.ssh/id_ed25519.pub root@<PVE>:/root/laptop.pub
scp ansible-terraform-agent/snelstart/proxmox.sh root@<PVE>:/root/
ssh -t root@<PVE> bash /root/proxmox.sh
```

Het script kiest zelf de eerste storage voor VM-schijven en gebruikt `vmbr0`. Anders nodig? Zet de waarden ervoor:

```bash
ssh -t root@<PVE> STORAGE=local-zfs BRIDGE=vmbr1 VLAN=120 bash /root/proxmox.sh
```

Op het einde zie je het adres van de nieuwe VM. Vul dat hieronder in als `<VM>`.

**2. Bestanden naar de VM**

```bash
scp -3 root@<PVE>:/root/infra-test.env debian@<VM>:
ssh debian@<VM> mkdir -p infra/Proxmox_agent_dashboard
scp -r ansible-terraform-agent debian@<VM>:infra/
scp -r Proxmox_agent_dashboard/proxmox-agent debian@<VM>:infra/Proxmox_agent_dashboard/
```

`infra-test.env` bevat de Proxmox-tokens. Met `scp -3` gaat het bestand rechtstreeks door naar de VM en blijft er niets op je laptop staan. Werkt dat niet, kopieer het dan in twee keer en verwijder het daarna van je laptop.

**3. Alles installeren**

```bash
ssh -t debian@<VM> sudo LLM_URL=https://<server>/v1 LLM_KEY=<sleutel> LLM_MODEL=<model> bash infra/ansible-terraform-agent/snelstart/vm.sh
```

Je mag de drie `LLM_`-waarden weglaten en het model later in n8n kiezen, in de node **Chat Model**. Op het einde staan zeven controles, het adres van n8n en het **goedkeuringstoken**.

**4. Testen in n8n**

Open `http://<VM>:5678`, maak een account en open de workflow **Infra Agent (OpenTofu + Ansible)**. Vraag in de chat, in deze volgorde:

1. *"Welke besturingssystemen, rollen en nodes kan ik gebruiken?"*
2. *"Maak 1 webserver voor demo-een, voor jan@school.example, zonder gebruikers."* De agent toont een plan en vraagt het goedkeuringstoken. Geef het token.
3. *"Status van demo-een?"* Herhaal tot de configuratie `ok` is en open dan het IP-adres van de VM in je browser.
4. *"Verwijder demo-een."* Geef opnieuw het token.
5. *"Maak een Linux Mint-VM met 4 GB geheugen voor demo-mint, voor jan@school.example."* Na het token downloadt het systeem de ISO (3,1 GB) en installeert de VM zichzelf. Kijk mee op de console in Proxmox.

## Goedkeuren per e-mail in plaats van met het token

`vm.sh` zet de goedkeuring op een vast token (`APPROVAL_MODE=token`). Dat token geldt voor elk plan en wie het kent, kan alles goedkeuren. Voor echt gebruik zet je de goedkeuring per e-mail aan. Na elk plan krijgen de goedkeurders dan een mail met de samenvatting en een eigen code. Die code is 24 uur geldig en geldt alleen voor dat ene plan.

Je hebt een SMTP-server nodig: die van de school, of een gewone mailbox. Bij Gmail maak je eerst een app-wachtwoord aan. Dat kan alleen als tweestapsverificatie aanstaat.

Pas op de VM `/etc/infra-agent/config.env` aan met `sudo nano /etc/infra-agent/config.env`:

```
APPROVAL_MODE=email
APPROVERS=beheerder@school.example
APPROVAL_TOKEN=
SMTP_HOST=smtp.gmail.com
SMTP_PORT=587
SMTP_STARTTLS=true
SMTP_USER=<mailadres>
SMTP_PASSWORD=<app-wachtwoord>
SMTP_FROM=<mailadres>
```

- `APPROVERS` mag meerdere adressen bevatten, gescheiden door komma's.
- Bij Gmail moet `SMTP_FROM` hetzelfde adres zijn als `SMTP_USER`.

Herstart daarna infra-tf:

```bash
sudo systemctl restart infra-tf-mcp
```

Vraag in de chat een nieuw plan aan. Een plan dat nog op het token wachtte, kun je niet meer goedkeuren. De agent hoort nu te melden dat er een code gemaild is.

Zie je `Goedkeuringsmail kon niet verstuurd worden`? Kijk dan de `SMTP_`-waarden na en controleer of de VM poort 587 naar buiten mag openen. Meer staat in `sudo journalctl -u infra-tf-mcp -n 50`.

`vm.sh` opnieuw uitvoeren zet de goedkeuring niet terug op het token.

De node **Aanvrager verwittigen** in n8n stuurt de dagelijkse mail over verlopen deployments. Die gebruikt een eigen SMTP-credential in n8n, los van `config.env`.

## Opnieuw uitvoeren

Beide scripts zijn herhaalbaar. Sleutels, tokens en bestaande workflows blijven staan. Na een wijziging in de code kopieer je de mappen opnieuw (stap 2) en voer je `vm.sh` opnieuw uit.

| Probleem | Oplossing |
|---|---|
| `token ... bestaat al, maar het geheim staat niet in ...` | `NIEUWE_TOKENS=1 bash proxmox.sh rechten`, daarna stap 2 en 3 opnieuw |
| `... staat niet in het certificaat van deze node` | Het IP van Proxmox is gewijzigd: `pvecm updatecerts --force && systemctl restart pveproxy` |
| De VM krijgt geen IP-adres | Er is geen DHCP op de bridge. Kies een andere met `BRIDGE=` en `VLAN=` |
| Een regel met `FOUT` op het einde van `vm.sh` | `sudo journalctl -u infra-tf-mcp -n 50` of `sudo docker ps -a` en `sudo docker logs <container>` |

## Alles weer weg

Laat de agent eerst zijn deployments verwijderen. Daarna op de Proxmox-node:

```bash
qm stop 200 && qm destroy 200 --purge
pveum user delete opentofu@pve; pveum user delete proxmox-mcp@pve
for r in InfraTofuPool InfraTofuTemplate InfraTofuStorage InfraTofuIso InfraTofuNetwerk InfraMcpPool InfraMcpNode InfraMcpStorage InfraMcpNetwerk; do pveum role delete $r; done
pveum pool delete infra-agent
qm destroy 9000 --purge
pvesm remove infra-iso && rm -r /var/lib/infra-iso
rm /root/infra-test.env
```
