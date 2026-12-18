Je merge is afgerond en gepusht, dus Git is klaar. Werk deze stappen in volgorde af. Ik ga ervan uit dat je OpenTofu-VM `10.20.236.226` is (uit Jasons export); pas dat aan als het niet klopt.

## Stap 1: Proxmox (op een node, als root)

Doe beide onderdelen van [stap 1 in de README](ansible-terraform-agent/README.md#1-proxmox):
1. Maak het **template 9000** (Debian 13 met `qemu-guest-agent`).
2. Maak het **token `opentofu@pve!infra`** en geef het rechten. Noteer het secret, want je ziet het maar één keer.
3. Geef het bestaande token van proxmox-mcp de extra rechten die onderaan die stap staan.

Pas `pve1`, `local-lvm` en `vmbr1` aan je omgeving aan.

## Stap 2: waarden ophalen (op de n8n-VM)

```bash
cd ~/Projects/n8n-automation/network-experience-2627-n8n/ansible-terraform-agent/n8n-vm
sudo cat secrets/vm_ssh_key.pub     # A
sudo cat secrets/infra_tf_token     # B
openssl rand -hex 32                # C: nieuw, of de token die je eerder voor "infra-tf" maakte
openssl rand -hex 16                # D: goedkeuringscode voor de eerste test
```

## Stap 3: OpenTofu-VM

**Vanaf je laptop**, in de hoofdmap van de repo:

```bash
ssh <gebruiker>@10.20.236.226 "mkdir -p ~/infra-agent"
scp -r ansible-terraform-agent/opentofu ansible-terraform-agent/opentofu-vm <gebruiker>@10.20.236.226:~/infra-agent/
scp ewoud@10.20.236.220:~/Projects/proxmox-agent/certs/proxmox-ca.pem .
scp proxmox-ca.pem <gebruiker>@10.20.236.226:~/infra-agent/
```

**Op de OpenTofu-VM:**

```bash
sudo bash ~/infra-agent/opentofu-vm/setup.sh
sudo cp ~/infra-agent/proxmox-ca.pem /usr/local/share/ca-certificates/proxmox-ca.crt
sudo update-ca-certificates

sudo nano /etc/infra-agent/admin_ssh_public_key   # plak A
sudo nano /etc/infra-agent/proxmox.env            # Proxmox-adres en token uit stap 1
sudo nano /etc/infra-agent/config.env
```

Pas in `config.env` deze regels aan. Zet geen commentaar achter een waarde.

```dotenv
MCP_TOKEN_AGENT=<C>
MCP_TOKEN_ANSIBLE=<B>
ALLOWED_NODES=<jouw node>
ALLOWED_STORAGES=<jouw storage>
BRIDGE=<jouw bridge>
VLAN=
APPROVAL_MODE=token
APPROVAL_TOKEN=<D>
```

Laat `VLAN` alleen leeg als je geen VLAN gebruikt. Met `APPROVAL_MODE=token` heb je nog geen mailserver nodig; zet dit later op `email`, dat is veiliger.

**Starten en de poort afschermen:**

```bash
sudo systemctl restart infra-tf-mcp
sudo systemctl status infra-tf-mcp      # active (running)

sudo apt install -y ufw
sudo ufw allow OpenSSH
sudo ufw allow from 10.20.236.220 to any port 8001 proto tcp
sudo ufw enable
```

## Stap 4: n8n-VM

**Vanaf je laptop.** Gebruik `scp` en geen `git pull`: je `compose.yml` op de VM heeft eigen wijzigingen en dat kan botsen.

```bash
scp -r ansible-terraform-agent/ansible ansible-terraform-agent/n8n-vm ewoud@10.20.236.220:~/Projects/n8n-automation/network-experience-2627-n8n/ansible-terraform-agent/
```

**Op de n8n-VM:**

```bash
cd ~/Projects/n8n-automation/network-experience-2627-n8n/ansible-terraform-agent/n8n-vm
cat .env                                # INFRA_TF_URL=http://10.20.236.226:8001/mcp
chmod -R o+rX ../ansible && chmod o+r mcpservers.json
sudo docker compose up -d --build --remove-orphans
sudo docker compose ps                  # opentofu-mcp: healthy, ansible-mcp: Up
curl -s -o /dev/null -w "%{http_code}\n" http://10.20.236.226:8001/mcp    # 401 is goed
```

De centrale `compose.yml` hoef je niet meer aan te passen: de netwerken staan er al in.

## Stap 5: n8n (in de browser)

1. Zet de oude Infra Agent-workflow uit.
2. Importeer [workflow.json](ansible-terraform-agent/workflow.json) vanaf je laptop.
3. Vul deze nodes in:

| Node | Wat invullen |
|---|---|
| Chat Model | je OpenAI-credential |
| Proxmox | credential `proxmox-mcp` |
| OpenTofu-docs | niets |
| Ansible | credential `ansible-mcp` |
| Infra (OpenTofu) | URL `http://10.20.236.226:8001/mcp`, credential `infra-tf` |
| Verlopen deployments | dezelfde URL en credential |
| Aanvrager verwittigen | SMTP-credential en afzender (mag later) |

De credential `infra-tf` is van het type **Header Auth**, met Name `Authorization` en Value `Bearer <C>`.

## Stap 6: testen in de chat

1. *"Welke templates en rollen zijn er?"* Dit test infra-tf en Ansible.
2. *"Welke VM's staan er op Proxmox?"*
3. *"Maak 1 VM met de naam test-een, voor `<jouw e-mail>`, zonder gebruikers."* Je krijgt eerst een samenvatting. Geef daarna D als goedkeuringscode.
4. *"Status van test-een?"* en daarna *"Verwijder test-een."*

Activeer de workflow pas als dit werkt en de SMTP-credential ingesteld is, want hij stuurt elke ochtend om 8 uur meldingen.

Begin met stap 1. Loopt er iets vast, plak dan de uitvoer en zeg bij welke stap je zit. Deel daarbij geen tokens.