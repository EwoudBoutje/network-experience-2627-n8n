"""Maakt ISO's waarmee een VM zichzelf installeert, en zet ze op Proxmox.

Alleen besturingssystemen uit iso/images.json zijn mogelijk: elk met een vast adres en een vaste SHA256.
Per besturingssysteem: de officiële ISO downloaden en controleren, de antwoorden voor de installer
toevoegen (xorriso), uploaden naar ISO_STORAGE. Dat gebeurt één keer; daarna wordt dezelfde ISO hergebruikt.

In de ISO staat alleen de publieke SSH-sleutel van de beheerder, geen wachtwoord of token.
"""

from __future__ import annotations

import hashlib
import json
import logging
import re
import shutil
import ssl
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ADMIN_USER = "infraadmin"
BLOK = 1024 * 1024
log = logging.getLogger("infra-iso")
_bouwslot = threading.Lock()

# Opstartregels per installer: bestand met antwoorden, kernel, initrd en parameters.
INSTALLERS = {
    "debian": {
        "antwoorden": "debian.cfg", "kernel": "/install.amd/vmlinuz", "initrd": "/install.amd/initrd.gz",
        "parameters": "auto=true priority=critical locale=en_US.UTF-8 keymap=be preseed/file=/cdrom/preseed.cfg vga=788 --- quiet",
    },
    "mint": {
        "antwoorden": "mint.cfg", "kernel": "/casper/vmlinuz", "initrd": "/casper/initrd.lz",
        "parameters": "boot=casper automatic-ubiquity noprompt file=/cdrom/preseed.cfg debian-installer/locale=en_US.UTF-8 "
                      "keyboard-configuration/layoutcode=be username=mint hostname=mint quiet splash --",
    },
}


class IsoError(Exception):
    """Fout die als leesbare melding naar de agent mag."""


def load_catalog(path: Path) -> dict:
    catalog = json.loads(path.read_text(encoding="utf-8"))
    for key, image in catalog.items():
        if not re.fullmatch(r"[a-z0-9][a-z0-9.-]{1,38}[a-z0-9]", key):
            raise ValueError(f"images.json: ongeldige naam '{key}'")
        if image.get("installer") not in INSTALLERS:
            raise ValueError(f"images.json: {key} heeft een onbekende installer")
        if not re.fullmatch(r"[0-9a-f]{64}", image.get("sha256", "")):
            raise ValueError(f"images.json: {key} heeft geen geldige sha256")
        if not image.get("urls") or any(not u.startswith("https://") for u in image["urls"]):
            raise ValueError(f"images.json: {key} heeft minstens één https-adres nodig")
    return catalog


def _sleutel(admin_key: str) -> str:
    """Alleen type en sleutel: de vrije tekst erachter hoort niet in een script."""
    delen = admin_key.split()
    if len(delen) < 2 or not re.fullmatch(r"[a-z0-9-]+ [A-Za-z0-9+/=]+", " ".join(delen[:2])):
        raise IsoError("De publieke sleutel van de beheerder ontbreekt of is ongeldig (/etc/infra-agent/admin_ssh_public_key).")
    return " ".join(delen[:2])


def iso_files(image: dict, recipes: Path, admin_key: str) -> dict[str, str]:
    """Bestanden die op de ISO komen: pad -> inhoud."""
    inst = INSTALLERS[image["installer"]]
    waarden = {"@@ADMIN@@": ADMIN_USER, "@@SLEUTEL@@": _sleutel(admin_key)}

    def vul(naam: str) -> str:
        tekst = (recipes / naam).read_text(encoding="utf-8")
        for k, v in waarden.items():
            tekst = tekst.replace(k, v)
        return tekst

    regel = f"{inst['kernel']} {inst['parameters']}"
    return {
        "/preseed.cfg": vul(inst["antwoorden"]),
        "/infra/na-installatie.sh": vul("na-installatie.sh"),
        # BIOS (isolinux) en UEFI (grub): meteen starten, zonder menu.
        "/isolinux/isolinux.cfg": f"default auto\nprompt 0\nlabel auto\n  kernel {inst['kernel']}\n"
                                  f"  append initrd={inst['initrd']} {inst['parameters']}\n",
        "/boot/grub/grub.cfg": f"set timeout=0\nmenuentry 'auto' {{\n  linux {regel}\n  initrd {inst['initrd']}\n}}\n",
    }


def iso_name(key: str, image: dict, recipes: Path, admin_key: str) -> str:
    """De naam hangt af van de inhoud: andere antwoorden of een andere ISO geven een nieuw bestand."""
    h = hashlib.sha256(image["sha256"].encode())
    for pad, tekst in sorted(iso_files(image, recipes, admin_key).items()):
        h.update(f"\0{pad}\0{tekst}".encode())
    return f"infra-{key}-{h.hexdigest()[:10]}.iso"


# ---------------------------------------------------------------- Proxmox ---
class _Upload:
    """Formulier met een groot bestand, dat in stukken verstuurd wordt."""

    def __init__(self, velden: dict[str, str], bestand: Path, naam: str):
        self.grens = "infra" + hashlib.sha256(naam.encode()).hexdigest()[:24]
        kop = "".join(f'--{self.grens}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n' for k, v in velden.items())
        kop += (f'--{self.grens}\r\nContent-Disposition: form-data; name="filename"; filename="{naam}"\r\n'
                "Content-Type: application/octet-stream\r\n\r\n")
        self._kop, self._staart = kop.encode(), f"\r\n--{self.grens}--\r\n".encode()
        self.lengte = len(self._kop) + bestand.stat().st_size + len(self._staart)
        self._bestand = bestand

    def __iter__(self):
        yield self._kop
        with self._bestand.open("rb") as f:
            while blok := f.read(BLOK):
                yield blok
        yield self._staart


class Proxmox:
    """De paar API-vragen die OpenTofu niet voor ons doet."""

    def __init__(self, env: dict):
        self._basis = env["PROXMOX_VE_ENDPOINT"].rstrip("/") + "/api2/json"
        self._auth = "PVEAPIToken=" + env["PROXMOX_VE_API_TOKEN"]
        ctx = ssl.create_default_context()
        if env.get("PROXMOX_VE_INSECURE", "").lower() in ("1", "true", "yes"):
            ctx.check_hostname, ctx.verify_mode = False, ssl.CERT_NONE
        self._open = urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPSHandler(context=ctx)).open

    def call(self, method: str, pad: str, body=None, headers: dict | None = None, timeout: int = 30):
        req = urllib.request.Request(self._basis + pad, data=body, method=method,
                                     headers={"Authorization": self._auth, **(headers or {})})
        try:
            with self._open(req, timeout=timeout) as r:
                return json.loads(r.read() or b"{}").get("data")
        except urllib.error.HTTPError as e:
            raise IsoError(f"Proxmox weigert {method} {pad.split('?')[0]}: {e.code} {str(e.reason)[:200]}") from None
        except (urllib.error.URLError, OSError, ValueError) as e:
            if isinstance(getattr(e, "reason", e), (BrokenPipeError, ConnectionResetError)) and method == "POST":
                raise IsoError("Proxmox brak het kopiëren van de ISO af. Controleer de rechten op ISO_STORAGE en de vrije ruimte op de node.") from None
            raise IsoError(f"Proxmox niet bereikbaar ({method} {pad.split('?')[0]}): {getattr(e, 'reason', e)}") from None

    def isos(self, node: str, storage: str) -> set[str]:
        return {v["volid"] for v in self.call("GET", f"/nodes/{node}/storage/{storage}/content?content=iso") or []}

    def upload(self, node: str, storage: str, bestand: Path, naam: str, sha256: str) -> None:
        form = _Upload({"content": "iso", "checksum-algorithm": "sha256", "checksum": sha256}, bestand, naam)
        upid = self.call("POST", f"/nodes/{node}/storage/{storage}/upload", body=form, timeout=1800,
                         headers={"Content-Type": f"multipart/form-data; boundary={form.grens}", "Content-Length": str(form.lengte)})
        einde = time.time() + 1800
        while time.time() < einde:
            taak = self.call("GET", f"/nodes/{node}/tasks/{urllib.parse.quote(str(upid), safe='')}/status") or {}
            if taak.get("status") == "stopped":
                if taak.get("exitstatus") != "OK":
                    raise IsoError(f"Proxmox kon de ISO niet opslaan: {str(taak.get('exitstatus'))[:200]}")
                return
            time.sleep(3)
        raise IsoError("Proxmox kreeg de ISO niet op tijd opgeslagen.")

    def disk_format(self, node: str, storage: str) -> str | None:
        """qcow2 op opslag met gewone bestanden; andere opslag kiest zelf."""
        soort = (self.call("GET", f"/nodes/{node}/storage/{storage}/status") or {}).get("type")
        return "qcow2" if soort in ("dir", "nfs", "cifs", "btrfs") else None

    def set_tags(self, node: str, vmid: int, tags: list[str]) -> None:
        self.call("PUT", f"/nodes/{node}/qemu/{vmid}/config", body=urllib.parse.urlencode({"tags": ";".join(sorted(tags))}).encode())

    def running(self, node: str, vmid: int) -> bool:
        return (self.call("GET", f"/nodes/{node}/qemu/{vmid}/status/current") or {}).get("status") == "running"

    def guest_ip(self, node: str, vmid: int) -> str | None:
        """IPv4-adres via de guest agent. De agent zit niet in de installer: een antwoord betekent dat de VM klaar is."""
        try:
            data = self.call("GET", f"/nodes/{node}/qemu/{vmid}/agent/network-get-interfaces") or {}
        except IsoError:
            return None
        for kaart in data.get("result") or []:
            if re.match(r"lo$|docker|br-|veth|virbr", kaart.get("name", "")):
                continue
            for adres in kaart.get("ip-addresses") or []:
                ip = adres.get("ip-address", "")
                if adres.get("ip-address-type") == "ipv4" and not ip.startswith(("127.", "169.254.")):
                    return ip
        return None


# ------------------------------------------------------------------ bouwen ---
def _sha256(bestand: Path) -> str:
    h = hashlib.sha256()
    with bestand.open("rb") as f:
        while blok := f.read(BLOK):
            h.update(blok)
    return h.hexdigest()


def _download(image: dict, doel: Path, melden) -> None:
    fouten = []
    for url in image["urls"]:
        host = urllib.parse.urlsplit(url).hostname
        try:
            h, klaar, laatst = hashlib.sha256(), 0, -10
            with urllib.request.urlopen(url, timeout=60) as r, doel.open("wb") as f:
                totaal = int(r.headers.get("Content-Length") or 0)
                if totaal > image["grootte_mb"] * 1_200_000:
                    raise IsoError("onverwacht groot bestand")
                while blok := r.read(BLOK):
                    f.write(blok)
                    h.update(blok)
                    klaar += len(blok)
                    if klaar > image["grootte_mb"] * 1_200_000:
                        raise IsoError("onverwacht groot bestand")
                    procent = klaar * 100 // totaal if totaal else 0
                    if procent >= laatst + 10:
                        laatst = procent
                        melden(f"ISO van {image['naam']} downloaden ({procent} %)")
            if h.hexdigest() != image["sha256"]:
                raise IsoError("de controlesom klopt niet")
            return
        except (IsoError, urllib.error.URLError, OSError, ValueError) as e:
            log.warning("download %s mislukt: %s", url, e)
            fouten.append(f"{host}: {getattr(e, 'reason', e)}")
    raise IsoError(f"De ISO van {image['naam']} kon niet gedownload worden ({'; '.join(fouten)}).")


def _remaster(bron: Path, doel: Path, files: dict[str, str], werk: Path) -> None:
    cmd = ["xorriso", "-indev", str(bron), "-outdev", str(doel), "-boot_image", "any", "replay", "-overwrite", "on"]
    for i, (pad, tekst) in enumerate(files.items()):
        lokaal = werk / f"bestand{i}"
        lokaal.write_text(tekst, encoding="utf-8", newline="\n")
        cmd += ["-map", str(lokaal), pad]
    proc = subprocess.run([*cmd, "-chmod", "0444", *files, "--"], capture_output=True, text=True, timeout=1800)
    if proc.returncode != 0 or not doel.exists():
        log.error("xorriso: %s", proc.stderr[-2000:])
        raise IsoError("De ISO kon niet aangepast worden: " + (proc.stderr.strip().splitlines() or ["onbekende fout"])[-1][:200])


def ensure_iso(px: Proxmox, node: str, volid: str, key: str, image: dict, recipes: Path, admin_key: str,
               werkmap: Path, melden) -> None:
    """Zorgt dat `volid` op Proxmox staat. Doet niets als de ISO er al is."""
    storage, naam = volid.split(":iso/", 1)
    if naam != iso_name(key, image, recipes, admin_key):
        raise IsoError("De instellingen van deze ISO zijn gewijzigd sinds het plan. Maak een nieuw plan.")
    if volid in px.isos(node, storage):
        return
    melden(f"wachten om de ISO van {image['naam']} klaar te maken")
    with _bouwslot:
        if volid in px.isos(node, storage):    # ondertussen gemaakt door een andere deployment
            return
        shutil.rmtree(werkmap, ignore_errors=True)
        werkmap.mkdir(mode=0o700, parents=True)
        try:
            nodig, vrij = image["grootte_mb"] * 2_100_000, shutil.disk_usage(werkmap).free
            if vrij < nodig:
                raise IsoError(f"Te weinig schijfruimte op de OpenTofu-VM: {nodig // 10**9 + 1} GB nodig, {vrij // 10**9} GB vrij.")
            _download(image, werkmap / "bron.iso", melden)
            melden(f"ISO van {image['naam']} aanpassen")
            _remaster(werkmap / "bron.iso", werkmap / naam, iso_files(image, recipes, admin_key), werkmap)
            (werkmap / "bron.iso").unlink()
            melden(f"ISO van {image['naam']} naar Proxmox kopiëren")
            px.upload(node, storage, werkmap / naam, naam, _sha256(werkmap / naam))
            if volid not in px.isos(node, storage):
                raise IsoError(f"De ISO staat na het kopiëren niet op {storage}.")
        finally:
            shutil.rmtree(werkmap, ignore_errors=True)
