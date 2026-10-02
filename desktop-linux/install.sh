#!/usr/bin/env bash
#
# Perfiles para la app de escritorio de Claude en Linux.
#
#   ./install.sh <perfil> ["Nombre en el menu"]   agrega un perfil (y el repartidor)
#   ./install.sh --router                         solo el repartidor de enlaces
#   ./install.sh --uninstall <perfil>             quita la entrada de un perfil
#   ./install.sh --uninstall-router               quita repartidor y guardian
#
# Ejemplo:  ./install.sh work "Claude (Trabajo)"
#
# Instala en ~/.local/bin, ~/.local/share/applications y ~/.config/systemd/user.
# No toca la app ni sus datos; la carpeta del perfil se crea al abrirla.
set -euo pipefail

SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BIN="$HOME/.local/bin"
APPS="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
UNITS="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

say() { echo "==> $*"; }
die() { echo "error: $*" >&2; exit 1; }

install_router() {
  command -v claude-desktop >/dev/null || die "no encuentro claude-desktop en el PATH"
  command -v xdg-mime >/dev/null || die "falta xdg-mime (paquete xdg-utils)"
  mkdir -p "$BIN" "$APPS" "$UNITS"
  install -m 755 "$SRC/bin/claude-desktop-profile" "$SRC/bin/claude-url-router" \
                 "$SRC/bin/claude-url-router-guard" "$BIN/"
  cat > "$APPS/claude-router.desktop" <<'EOF'
[Desktop Entry]
Name=Claude (repartidor de enlaces)
Comment=Envia los enlaces claude:// a la app de Claude que corresponda
Exec=claude-url-router %u
Type=Application
NoDisplay=true
MimeType=x-scheme-handler/claude;
EOF
  cat > "$UNITS/claude-url-router.path" <<'EOF'
[Unit]
Description=Vigila que los enlaces claude:// pasen por claude-url-router

[Path]
PathChanged=%h/.config/mimeapps.list

[Install]
WantedBy=default.target
EOF
  cat > "$UNITS/claude-url-router.service" <<'EOF'
[Unit]
Description=Deja claude-url-router como destino de los enlaces claude://
# La app puede tocar mimeapps.list varias veces seguidas: sin limite de reinicios.
StartLimitIntervalSec=0

[Service]
Type=oneshot
ExecStart=%h/.local/bin/claude-url-router-guard

[Install]
WantedBy=default.target
EOF
  update-desktop-database "$APPS" 2>/dev/null || true
  systemctl --user daemon-reload
  systemctl --user enable --now claude-url-router.path claude-url-router.service >/dev/null 2>&1
  "$BIN/claude-url-router-guard"
  say "repartidor instalado; destino de claude:// = $(xdg-mime query default x-scheme-handler/claude 2>/dev/null)"
  case ":$PATH:" in *":$BIN:"*) ;; *) echo "   aviso: $BIN no esta en el PATH; las entradas del menu lo necesitan" ;; esac
}

install_profile() {
  local name="$1" label="${2:-Claude ($1)}" f
  [[ "$name" =~ ^[A-Za-z0-9_-]+$ ]] || die "nombre de perfil invalido: '$name'"
  install_router
  f="$APPS/claude-$name.desktop"
  # Sin MimeType: los enlaces claude:// los reparte claude-url-router.
  cat > "$f" <<EOF
[Desktop Entry]
Name=$label
Comment=Claude con el perfil '$name' (~/.claude-$name)
GenericName=AI Assistant
Keywords=AI;Chat;Assistant;Claude;Code;LLM;
Exec=claude-desktop-profile $name %U
Icon=claude-desktop
Type=Application
StartupNotify=true
Categories=Utility;
Actions=NewChat;NewCode;

[Desktop Action NewChat]
Name=Nuevo chat
Exec=claude-desktop-profile $name "claude://claude.ai/new?surface=chat&source=desktop_action"

[Desktop Action NewCode]
Name=Nueva sesion de Claude Code
Exec=claude-desktop-profile $name "claude://code/new?source=desktop_action"
EOF
  update-desktop-database "$APPS" 2>/dev/null || true
  say "'$label' agregado al menu ($f)"
  [[ -d "$HOME/.claude-$name" ]] \
    || echo "   aviso: no existe ~/.claude-$name; la pestana Code lo crea, o hace /login con: CLAUDE_CONFIG_DIR=~/.claude-$name claude"
}

case "${1:-}" in
  ""|-h|--help) sed -n '3,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  --router) install_router ;;
  --uninstall)
    [[ -n "${2:-}" ]] || die "falta el perfil"
    rm -f "$APPS/claude-$2.desktop"; update-desktop-database "$APPS" 2>/dev/null || true
    say "entrada de '$2' quitada (los datos en ~/.config/Claude-$2 quedan)" ;;
  --uninstall-router)
    systemctl --user disable --now claude-url-router.path claude-url-router.service >/dev/null 2>&1 || true
    rm -f "$UNITS/claude-url-router.path" "$UNITS/claude-url-router.service" "$APPS/claude-router.desktop" \
          "$BIN/claude-url-router" "$BIN/claude-url-router-guard"
    systemctl --user daemon-reload
    xdg-mime default com.anthropic.Claude.desktop x-scheme-handler/claude 2>/dev/null || true
    say "repartidor quitado; claude:// vuelve a la app predeterminada" ;;
  -*) die "opcion desconocida: $1" ;;
  *) install_profile "$1" "${2:-}" ;;
esac
