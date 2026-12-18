Voor de OpenTofu-VM volg je deze stappen. Vervang overal de plaatshouders:

| Plaatshouder | Betekenis |
|---|---|
| `<IP-TF>` | IP-adres van je OpenTofu-VM (Debian 12 of 13) |
| `<IP-N8N>` | IP-adres van je n8n-VM |
| `<gebruiker>` | jouw Linux-gebruiker met sudo-rechten op die VM's |

Draait de Terraform-versie van dit project al op de VM? Ga dan naar [Overstappen van Terraform](#overstappen-van-terraform).

## 1. Bestanden kopiëren (vanaf je laptop, in de hoofdmap van de repo)

```bash
ssh <gebruiker>@<IP-TF> "mkdir -p ~/infra-agent"
scp -r ansible-terraform-agent/opentofu ansible-terraform-agent/opentofu-vm <gebruiker>@<IP-TF>:~/infra-agent/
scp <gebruiker>@<IP-N8N>:~/Projects/proxmox-agent/certs/proxmox-ca.pem .
scp proxmox-ca.pem <gebruiker>@<IP-TF>:~/infra-agent/
```

Die laatste twee regels halen het Proxmox-CA-certificaat van je n8n-VM en zetten het op de OpenTofu-VM.

## 2. Installeren (op de OpenTofu-VM)

```bash
ssh <gebruiker>@<IP-TF>
sudo bash ~/infra-agent/opentofu-vm/setup.sh
sudo cp ~/infra-agent/proxmox-ca.pem /usr/local/share/ca-certificates/proxmox-ca.crt
sudo update-ca-certificates
```

`setup.sh` installeert OpenTofu (uit de officiële apt-repository), Python en fastmcp, maakt de gebruiker `tfrunner` aan, zet alles in `/opt/infra-agent` en registreert de dienst `infra-tf-mcp`.

## 3. De drie configuratiebestanden invullen

```bash
sudo nano /etc/infra-agent/proxmox.env
```

```dotenv
PROXMOX_VE_ENDPOINT=https://<proxmox-host>:8006/
PROXMOX_VE_API_TOKEN=opentofu@pve!infra=<PROXMOX_VE_API_TOKEN_GEHEIM uit /root/infra-test.env op de Proxmox-node>
```

Gebruik dezelfde Proxmox-hostnaam als in `~/Projects/proxmox-agent/.env`, want die moet overeenkomen met het certificaat.

```bash
sudo nano /etc/infra-agent/admin_ssh_public_key
```

Plak hier de uitvoer van `cat secrets/vm_ssh_key.pub` op de n8n-VM, als één regel.

```bash
openssl rand -hex 32          # dit wordt MCP_TOKEN_AGENT; bewaar het voor de n8n-credential
sudo nano /etc/infra-agent/config.env
```

Pas minstens dit aan. Zet geen commentaar achter een waarde: systemd neemt dat mee als deel van de waarde.

```dotenv
MCP_TOKEN_AGENT=<uitvoer van openssl hierboven>
MCP_TOKEN_ANSIBLE=<inhoud van secrets/infra_tf_token op de n8n-VM>
ALLOWED_NODES=<jouw node, bv. pve1>
ALLOWED_STORAGES=<bv. local-lvm>
IMAGES=debian-13,linuxmint-22.3
ISO_STORAGE=infra-iso
POOL=infra-agent
BRIDGE=<bv. vmbr0>
# Leeg = geen VLAN-tag
VLAN=
APPROVERS=<jouw e-mailadres>
SMTP_HOST=...
SMTP_PORT=587
SMTP_USER=...
SMTP_PASSWORD=...
SMTP_FROM=...
```

Heb je (nog) geen SMTP, zet dan tijdelijk deze twee waarden. In de chat geef je dat token dan als goedkeuringscode.

```dotenv
APPROVAL_MODE=token
APPROVAL_TOKEN=<zelf gekozen geheim>
```

## 4. Starten en controleren

```bash
sudo systemctl restart infra-tf-mcp
sudo systemctl status infra-tf-mcp        # active (running)
sudo journalctl -u infra-tf-mcp -n 20     # "Uvicorn running on http://0.0.0.0:8001"
```

## 5. Poort 8001 alleen openzetten voor de n8n-VM

```bash
sudo apt install -y ufw
sudo ufw allow OpenSSH
sudo ufw allow from <IP-N8N> to any port 8001 proto tcp
sudo ufw enable
```

## 6. Testen vanaf de n8n-VM

```bash
curl -s -o /dev/null -w "%{http_code}\n" http://<IP-TF>:8001/mcp
```

Je verwacht `401`: de server draait en weigert verzoeken zonder token. Krijg je een time-out, kijk dan naar de firewall of het IP-adres.

## Daarna, terug op de n8n-VM

1. Zet `INFRA_TF_URL=http://<IP-TF>:8001/mcp` in `n8n-vm/.env`.
2. Voer `sudo chown 10001:10001 secrets/* && sudo chmod 400 secrets/*` uit, en dan `sudo docker compose up -d --build`.
3. Voeg in n8n de credential **infra-tf** toe als Header Auth: naam `Authorization`, waarde `Bearer <MCP_TOKEN_AGENT>`.

## Overstappen van Terraform

Alleen nodig als je op deze VM al eerder de Terraform-versie van `setup.sh` hebt uitgevoerd. Je configuratie, tokens, Proxmox-token en bestaande VM's blijven behouden; de credential in n8n blijft dezelfde.

1. Controleer dat er niets bezig is, want `setup.sh` herstart de dienst. Deze opdracht mag niets tonen:

   ```bash
   sudo grep -rlE --include=meta.json '"status": "(applying|destroying)"' /var/lib/infra-agent/deployments
   ```

2. Maak een kopie van de state:

   ```bash
   sudo cp -a /var/lib/infra-agent/deployments /root/infra-agent-deployments-terraform
   ```

3. Kopieer de nieuwe mappen met de `scp -r`-regel uit stap 1 hierboven en voer op de VM uit:

   ```bash
   sudo bash ~/infra-agent/opentofu-vm/setup.sh
   ```

4. Maak openstaande plannen opnieuw. Een plan dat nog met Terraform gemaakt is, wordt geweigerd met "Dit plan is nog met Terraform gemaakt ..."; vraag de agent dan om een nieuw plan.

Het eerste plan van een bestaande deployment toont één wijziging per VM: de omschrijving ("Beheerd door OpenTofu") en de pool, want alle VM's komen nu in de vaste pool uit `POOL`. De oude pool `deploy-<id>` staat er als één `delete` bij; daarvoor heeft het token tijdelijk nog `Pool.Allocate` op `/pool` nodig. VM's worden niet vervangen of herstart. Staat er iets anders in het plan (zeker de `delete` van een VM), keur het dan niet goed en kijk eerst in het planlog in `/var/log/infra-agent`.

Werkt alles, dan mag Terraform weg (optioneel):

```bash
sudo apt remove terraform
sudo rm -rf /var/lib/infra-agent/plugin-cache/registry.terraform.io ~/infra-agent/terraform ~/infra-agent/terraform-vm
```
