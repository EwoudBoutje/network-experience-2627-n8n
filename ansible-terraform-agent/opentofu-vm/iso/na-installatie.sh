#!/bin/sh
# Laatste stap van de automatische installatie: maakt de nieuwe VM bereikbaar voor Ansible.
# Draait in de installer; het nieuwe systeem staat in /target. Ingevuld door infra_iso.py.
#   na-installatie.sh debian    vanuit de Debian-installer
#   na-installatie.sh mint      vanuit de installer van Linux Mint
#   na-installatie.sh mislukt   de installatie van Mint is mislukt
set -eu
SOORT="$1"
DOEL=/target
BEHEER='@@ADMIN@@'

# Meldingen zijn te lezen op de seriële console (qm terminal <vmid>).
meld() { echo "infra-installatie: $*" | tee /dev/ttyS0 2>/dev/null || true; }

# De VM uitzetten maakt de fout meteen zichtbaar voor infra-tf.
mislukt() {
  meld "MISLUKT: $*"
  tail -n 40 /var/log/syslog > /dev/ttyS0 2>/dev/null || true
  sync
  poweroff
  exit 1
}

[ "$SOORT" != mislukt ] || mislukt "de installer van Mint gaf een fout"

if [ "$SOORT" = mint ]; then
  # SSH en de guest agent staan niet op de ISO van Mint.
  for m in dev proc sys run; do
    mountpoint -q "$DOEL/$m" || mount --bind "/$m" "$DOEL/$m" || mislukt "kon $m niet koppelen"
  done
  # Geen diensten starten zolang het systeem nog niet opgestart is.
  printf '#!/bin/sh\nexit 101\n' > "$DOEL/usr/sbin/policy-rc.d"
  chmod 755 "$DOEL/usr/sbin/policy-rc.d"
  in_doel() { env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive chroot "$DOEL" "$@" </dev/null; }
  ok=
  for poging in 1 2 3; do
    if in_doel apt-get update && in_doel apt-get install -y openssh-server qemu-guest-agent; then ok=1; break; fi
    meld "pakketten ophalen mislukt (poging $poging)"
    sleep 20
  done
  rm -f "$DOEL/usr/sbin/policy-rc.d"
  [ -n "$ok" ] || mislukt "kon openssh-server en qemu-guest-agent niet installeren; heeft de VM internet?"
  # Een VM mag niet in slaapstand gaan.
  in_doel systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target || true
fi

mkdir -p "$DOEL/home/$BEHEER/.ssh"
echo '@@SLEUTEL@@' > "$DOEL/home/$BEHEER/.ssh/authorized_keys"
chroot "$DOEL" chown -R "$BEHEER:$BEHEER" "/home/$BEHEER/.ssh"
chmod 700 "$DOEL/home/$BEHEER/.ssh"
chmod 600 "$DOEL/home/$BEHEER/.ssh/authorized_keys"
echo "$BEHEER ALL=(ALL) NOPASSWD:ALL" > "$DOEL/etc/sudoers.d/90-infra-beheer"
chmod 440 "$DOEL/etc/sudoers.d/90-infra-beheer"
meld "klaar"

if [ "$SOORT" = mint ]; then
  sync
  # Even wachten zodat de installer zelf netjes kan afsluiten.
  (sleep 10; reboot) >/dev/null 2>&1 &
fi
