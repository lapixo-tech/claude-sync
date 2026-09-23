#!/usr/bin/env bash
#
# SOLO PARA WSL2 — PASO 1 (correr dentro de WSL, una sola vez, pide sudo)
#
# Levanta un sshd dentro de WSL en el puerto 2222 para que el otro equipo pueda
# iniciar la sincronizacion. Se usa 2222 y no 22 para no chocar con el
# OpenSSH Server que Windows pueda tener escuchando en el 22.
#
set -euo pipefail

PORT=2222

echo "==> Instalando openssh-server"
sudo apt-get update -qq
sudo apt-get install -y openssh-server

echo "==> Configurando sshd en el puerto $PORT (solo clave publica)"
sudo tee /etc/ssh/sshd_config.d/99-claude-sync.conf >/dev/null <<EOF
# Generado por claude-sync/setup-wsl-ssh.sh
Port $PORT
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitRootLogin no
AllowUsers $(id -un)
EOF

echo "==> Habilitando el servicio"
sudo systemctl enable ssh
sudo systemctl restart ssh
sleep 1

echo "==> Estado"
systemctl is-active ssh && ss -tlnp 2>/dev/null | grep ":$PORT" || {
  echo "sshd no quedo escuchando en $PORT" >&2
  sudo systemctl status ssh --no-pager -l | tail -20
  exit 1
}

echo
echo "Listo. sshd escuchando en el puerto $PORT dentro de WSL."
echo "IP interna de WSL: $(ip -4 -o addr show eth0 | awk '{print $4}' | cut -d/ -f1)"
echo
echo "Siguiente paso: correr setup-windows-portproxy.ps1 en PowerShell COMO ADMINISTRADOR."
