#!/usr/bin/env bash
#
# claude-sync — Sincronizacion bidireccional de /home/lapi/Projects y la
# configuracion de Claude Code entre KTULU (WSL2) y tux-alatini (notebook).
#
# Estrategia: "union merge, gana el mas nuevo".
#   - Se corre rsync --update en las dos direcciones.
#   - En cada direccion rsync saltea los archivos que en el destino son mas
#     nuevos, asi que al terminar ambos equipos quedan con la version de
#     mtime mas reciente de cada archivo, sin importar donde se edito.
#   - NO se propagan borrados (sin --delete): nunca se pierde informacion.
#   - Todo archivo que se sobrescribe queda respaldado en
#     ~/.claude-sync/conflicts/<fecha>/ del equipo que lo recibio.
#
# Se puede ejecutar desde cualquiera de los dos equipos: detecta el hostname
# y resuelve solo cual es el peer y por que puerto llegarle.
#
# La IP del peer se puede pasar en la linea de comando; se recuerda en
# ~/.claude-sync/peer junto con el hostname que respondio, y las corridas
# siguientes la reutilizan y verifican que del otro lado siga el mismo equipo.
#
set -uo pipefail

VERSION="1.1.0"

# Los archivos de exclusion viven al lado del script REAL. Como se invoca por
# el symlink ~/.local/bin/claude-sync, hay que resolverlo antes de sacar el
# dirname: si no, se buscarian en ~/.local/bin y rsync aborta con rc=11.
SELF="${BASH_SOURCE[0]}"
while [[ -L "$SELF" ]]; do
  _link="$(readlink -- "$SELF")"
  [[ "$_link" == /* ]] && SELF="$_link" || SELF="$(dirname -- "$SELF")/$_link"
done
SCRIPT_DIR="$(cd -- "$(dirname -- "$SELF")" && pwd)"
STATE_DIR="$HOME/.claude-sync"
LOG_DIR="$STATE_DIR/logs"
LOCK_FILE="$STATE_DIR/lock"
REMOTE_LOCK="\$HOME/.claude-sync/lock.remote"
CONFIG_FILE="$STATE_DIR/config"
PEER_STATE="$STATE_DIR/peer"
TS="$(date +%Y%m%d-%H%M%S)"

# ---------------------------------------------------------------- opciones --
DRY_RUN=0
VERBOSE=0
DO_PROJECTS=1
DO_CLAUDE=1
DO_PUSH=1
DO_PULL=1
ASSUME_YES=0
CLI_TARGET=""
CLI_PORT=""
FORGET=0

usage() {
  cat <<'EOF'
claude-sync — sincroniza Projects y la config de Claude Code entre los dos equipos.

USO
  claude-sync [opciones] [IP[:PUERTO]]

DESTINO
  Si se indica IP, se usa esa y queda recordada para las proximas corridas.
  Si no, se usa la ultima IP que funciono; si nunca se indico ninguna, la
  predeterminada segun el hostname de este equipo.
  Cada corrida verifica que el equipo que responde sea el mismo de la vez
  anterior (por hostname): si cambio, aborta antes de tocar nada.

  -t, --to IP[:PUERTO] Igual que pasar la IP como argumento.
  -p, --port PUERTO    Puerto SSH del peer (tambien queda recordado).
      --forget         Olvida la IP recordada y vuelve a la predeterminada.
      --show           Muestra el destino recordado y sale.

OPCIONES
  -n, --dry-run        Simula: muestra que se transferiria sin tocar nada.
  -v, --verbose        Detalle archivo por archivo.
      --projects       Sincroniza solo /home/lapi/Projects.
      --claude         Sincroniza solo la config/sesiones de Claude (~/.claude).
      --push           Solo subir (este equipo -> peer).
      --pull           Solo bajar (peer -> este equipo).
  -y, --yes            No preguntar nada (para cron / scripts).
  -h, --help           Esta ayuda.

EJEMPLOS
  claude-sync -n            # ver que pasaria, sin cambiar nada  (recomendado la 1ra vez)
  claude-sync               # sincronizacion completa en ambos sentidos
  claude-sync --projects -v # solo archivos de trabajo, con detalle
  claude-sync 10.65.20.57   # sincronizar con el peer en otra IP (queda recordada)
  claude-sync 10.65.20.10:2222 -n
EOF
}

SHOW=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -t|--to)       [[ $# -ge 2 ]] || { echo "$1 requiere una IP" >&2; exit 2; }
                   CLI_TARGET="$2"; shift ;;
    --to=*)        CLI_TARGET="${1#*=}" ;;
    -p|--port)     [[ $# -ge 2 ]] || { echo "$1 requiere un puerto" >&2; exit 2; }
                   CLI_PORT="$2"; shift ;;
    --port=*)      CLI_PORT="${1#*=}" ;;
    --forget)      FORGET=1 ;;
    --show)        SHOW=1 ;;
    -n|--dry-run)  DRY_RUN=1 ;;
    -v|--verbose)  VERBOSE=1 ;;
    --projects)    DO_CLAUDE=0 ;;
    --claude)      DO_PROJECTS=0 ;;
    --push)        DO_PULL=0 ;;
    --pull)        DO_PUSH=0 ;;
    -y|--yes)      ASSUME_YES=1 ;;
    -h|--help)     usage; exit 0 ;;
    -*) echo "Opcion desconocida: $1" >&2; usage >&2; exit 2 ;;
    *)  [[ -z "$CLI_TARGET" ]] || { echo "Se indico mas de un destino: '$CLI_TARGET' y '$1'" >&2; exit 2; }
        CLI_TARGET="$1" ;;
  esac
  shift
done

# ------------------------------------------------------------------ colores --
if [[ -t 1 ]]; then
  C_R=$'\e[31m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_B=$'\e[36m'; C_D=$'\e[2m'; C_0=$'\e[0m'
else
  C_R=""; C_G=""; C_Y=""; C_B=""; C_D=""; C_0=""
fi
say()  { echo "${C_B}==>${C_0} $*"; }
ok()   { echo "  ${C_G}ok${C_0}   $*"; }
warn() { echo "  ${C_Y}warn${C_0} $*"; }
die()  { echo "${C_R}error:${C_0} $*" >&2; exit 1; }

# ------------------------------------------------------- resolucion del peer --
# Clave = hostname de ESTE equipo. Valor = como llegar al OTRO.
ME="$(hostname -s | tr '[:upper:]' '[:lower:]')"

case "$ME" in
  ktulu)        PEER_LABEL="tux-alatini"; PEER_SSH_HOST="10.65.20.101"; PEER_SSH_PORT="22"   ;;
  tux-alatini)  PEER_LABEL="KTULU";       PEER_SSH_HOST="10.65.20.10";  PEER_SSH_PORT="2222" ;;
  *)            PEER_LABEL=""; PEER_SSH_HOST=""; PEER_SSH_PORT="" ;;
esac

# ~/.claude-sync/config puede pisar cualquiera de esos valores.
# shellcheck source=/dev/null
[[ -f "$CONFIG_FILE" ]] && source "$CONFIG_FILE"

mkdir -p "$STATE_DIR" "$LOG_DIR"

# ---------------------------------------------------- destino recordado --
# ~/.claude-sync/peer guarda el ultimo destino que funciono y el hostname que
# respondio. Se lee con un parser propio (no con source) para que un valor
# raro nunca se ejecute. Es estado de cada equipo: no se sincroniza.
LAST_HOST=""; LAST_PORT=""; LAST_NAME=""; LAST_OK=""
if [[ -f "$PEER_STATE" ]]; then
  while IFS='=' read -r k v; do
    case "$k" in
      host) LAST_HOST="$v" ;;
      port) LAST_PORT="$v" ;;
      name) LAST_NAME="$v" ;;
      ok)   LAST_OK="$v" ;;
    esac
  done < "$PEER_STATE"
fi

if [[ $FORGET -eq 1 ]]; then
  rm -f "$PEER_STATE"
  LAST_HOST=""; LAST_PORT=""; LAST_NAME=""; LAST_OK=""
  echo "destino recordado borrado; se vuelve a ${PEER_SSH_HOST:-<ninguno>}:${PEER_SSH_PORT:-22}"
fi

if [[ $SHOW -eq 1 ]]; then
  if [[ -n "$LAST_HOST" ]]; then
    echo "destino recordado: $LAST_HOST:$LAST_PORT  (${LAST_NAME:-?}, ultima vez ${LAST_OK:-?})"
  else
    echo "sin destino recordado; se usaria ${PEER_SSH_HOST:-<ninguno>}:${PEER_SSH_PORT:-22} (segun hostname)"
  fi
  exit 0
fi

valid_host() {
  local h="$1" o
  if [[ "$h" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    IFS=. read -r -a o <<< "$h"
    for x in "${o[@]}"; do (( 10#$x <= 255 )) || return 1; done
    return 0
  fi
  # tambien se acepta un nombre DNS / de ~/.ssh/config
  [[ "$h" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}
valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }

# Prioridad: linea de comando > ultimo destino que funciono > config/hostname.
EXPLICIT=0
if [[ -n "$CLI_TARGET" ]]; then
  EXPLICIT=1
  if [[ "$CLI_TARGET" == *:* ]]; then
    [[ -z "$CLI_PORT" ]] || die "el puerto se indico dos veces ('$CLI_TARGET' y --port $CLI_PORT)"
    CLI_PORT="${CLI_TARGET##*:}"
    CLI_TARGET="${CLI_TARGET%:*}"
  fi
  valid_host "$CLI_TARGET" || die "'$CLI_TARGET' no es una IP ni un nombre de host valido"
  # Misma IP que la recordada sin puerto explicito: se conserva el puerto recordado.
  if [[ -z "$CLI_PORT" && "$CLI_TARGET" == "$LAST_HOST" && -n "$LAST_PORT" ]]; then
    CLI_PORT="$LAST_PORT"
  fi
  PEER_SSH_HOST="$CLI_TARGET"
  PEER_SSH_PORT="${CLI_PORT:-${PEER_SSH_PORT:-22}}"
elif [[ -n "$LAST_HOST" ]]; then
  PEER_SSH_HOST="$LAST_HOST"
  PEER_SSH_PORT="${CLI_PORT:-${LAST_PORT:-22}}"
else
  PEER_SSH_PORT="${CLI_PORT:-${PEER_SSH_PORT:-22}}"
fi
[[ -n "$CLI_PORT" ]] && EXPLICIT=1
valid_port "$PEER_SSH_PORT" || die "puerto invalido: '$PEER_SSH_PORT'"

PEER_USER="${PEER_USER:-lapi}"
[[ -n "$PEER_SSH_HOST" ]] || die "hostname '$ME' desconocido. Indica la IP del peer: claude-sync <IP>"
[[ -n "$PEER_LABEL" ]] || PEER_LABEL="${LAST_NAME:-$PEER_SSH_HOST}"

PEER="${PEER_USER}@${PEER_SSH_HOST}"
SSH_OPTS=(-p "$PEER_SSH_PORT" -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15)
rsh() { ssh "${SSH_OPTS[@]}" "$PEER" "$@"; }

LOG_FILE="$LOG_DIR/sync-$TS.log"

# ------------------------------------------------------------------- preflight --
say "claude-sync v$VERSION  ${C_D}${ME} <-> ${PEER_LABEL} (${PEER_SSH_HOST}:${PEER_SSH_PORT})${C_0}"
[[ $DRY_RUN -eq 1 ]] && warn "modo simulacion (--dry-run): no se modifica ningun archivo"

command -v rsync >/dev/null || die "rsync no esta instalado en este equipo"

for f in "$SCRIPT_DIR/exclude-projects.txt" "$SCRIPT_DIR/exclude-claude.txt"; do
  [[ -r "$f" ]] || die "no encuentro '$f'. El script se resolvio a $SCRIPT_DIR, que no parece ser ~/Projects/.sync"
done

REMOTE_PROBE="$(rsh 'echo "HOST=$(hostname -s)"; command -v rsync >/dev/null && echo RSYNC=ok || echo RSYNC=no; echo NOW=$(date +%s); pgrep -x claude >/dev/null 2>&1 && echo CLAUDE=run || echo CLAUDE=idle; [ -f "$HOME/.claude-sync/lock.remote" ] && echo LOCK=yes || echo LOCK=no' 2>&1)" || {
  echo "$REMOTE_PROBE" >&2
  die "no se pudo conectar a $PEER (puerto $PEER_SSH_PORT). Verifica que el equipo este encendido y el sshd escuchando."
}
eval "$(echo "$REMOTE_PROBE" | grep -E '^(HOST|RSYNC|NOW|CLAUDE|LOCK)=')"

[[ "${RSYNC:-no}" == "ok" ]] || die "rsync no esta instalado en el peer ($PEER_LABEL)"

# ------------------------------------------ validacion de identidad del peer --
# Con IPs por DHCP, la IP recordada puede terminar asignada a OTRO equipo que
# tambien acepte la clave SSH. Sincronizar contra el equivocado mezclaria
# arboles de trabajo, asi que se compara el hostname que responde con el
# que respondio la ultima vez.
REMOTE_NAME="$(printf '%s' "${HOST:-}" | tr '[:upper:]' '[:lower:]')"
[[ -n "$REMOTE_NAME" ]] || die "el peer no informo su hostname"
[[ "$REMOTE_NAME" != "$ME" ]] || die "$PEER_SSH_HOST:$PEER_SSH_PORT es este mismo equipo ($ME). Indica la IP del otro."

if [[ -n "$LAST_NAME" && "$REMOTE_NAME" != "$LAST_NAME" ]]; then
  if [[ $EXPLICIT -eq 0 ]]; then
    die "en $PEER_SSH_HOST:$PEER_SSH_PORT ahora responde '$REMOTE_NAME', pero la ultima vez era '$LAST_NAME'.
       Probablemente cambio la IP. Indica la correcta: claude-sync <IP>"
  fi
  warn "el destino '$REMOTE_NAME' no es el peer de la ultima vez ('$LAST_NAME')"
  if [[ $ASSUME_YES -eq 0 && -t 0 ]]; then
    read -r -p "  sincronizar con '$REMOTE_NAME' y recordarlo como nuevo peer? [s/N] " r
    [[ "$r" =~ ^[sSyY]$ ]] || die "cancelado"
  fi
fi
PEER_LABEL="${HOST}"
ok "conectado a $PEER_LABEL ($PEER_SSH_HOST:$PEER_SSH_PORT)"

# Se recuerda apenas se valido la conexion (tambien en --dry-run): lo que
# importa es que ese destino responde y es el equipo esperado.
if [[ "$PEER_SSH_HOST" != "$LAST_HOST" || "$PEER_SSH_PORT" != "$LAST_PORT" || "$REMOTE_NAME" != "$LAST_NAME" ]]; then
  [[ -n "$LAST_HOST" ]] && ok "nuevo destino recordado (antes: $LAST_HOST:$LAST_PORT)" \
                        || ok "destino recordado para las proximas corridas"
fi
printf 'host=%s\nport=%s\nname=%s\nok=%s\n' \
  "$PEER_SSH_HOST" "$PEER_SSH_PORT" "$REMOTE_NAME" "$(date '+%Y-%m-%d %H:%M')" > "$PEER_STATE.tmp" \
  && mv -f "$PEER_STATE.tmp" "$PEER_STATE"

# Desfase de reloj: es LA condicion critica, porque "gana el mas nuevo" se
# decide por mtime. Con relojes corridos se pisan versiones buenas.
SKEW=$(( $(date +%s) - ${NOW:-0} ))
SKEW_ABS=${SKEW#-}
if   (( SKEW_ABS > 120 )); then die "los relojes difieren en ${SKEW}s. Sincroniza la hora (timedatectl/NTP) antes de continuar."
elif (( SKEW_ABS > 5 ));   then warn "desfase de reloj: ${SKEW}s (tolerable, pero conviene corregirlo)"
else ok "relojes sincronizados (${SKEW}s de diferencia)"
fi

[[ "${LOCK:-no}" == "no" ]] || die "hay otra sincronizacion corriendo en $PEER_LABEL. Si quedo colgada, borra ~/.claude-sync/lock.remote alla."

# ----------------------------------------------------------------- locking --
exec 9>"$LOCK_FILE"
flock -n 9 || die "ya hay un claude-sync corriendo en este equipo"

if [[ $DRY_RUN -eq 0 ]]; then
  rsh 'mkdir -p "$HOME/.claude-sync" && touch "$HOME/.claude-sync/lock.remote"' || true
  cleanup() { rsh 'rm -f "$HOME/.claude-sync/lock.remote"' >/dev/null 2>&1 || true; }
  trap cleanup EXIT INT TERM
fi

# -------------------------------------------------- aviso de sesiones vivas --
if [[ "${CLAUDE:-idle}" == "run" && $DO_CLAUDE -eq 1 && $DRY_RUN -eq 0 ]]; then
  warn "hay un Claude Code activo en $PEER_LABEL"
  warn "una sesion viva reescribe sus transcripts; podrian pisarse entre si"
  if [[ $ASSUME_YES -eq 0 && -t 0 ]]; then
    read -r -p "  continuar igual? [s/N] " r
    [[ "$r" =~ ^[sSyY]$ ]] || die "cancelado"
  fi
fi

# ------------------------------------------------------------------ rsync --
TOTAL_UP=0; TOTAL_DOWN=0; FAILED=0

# run_rsync <etiqueta> <origen> <destino> <archivo-de-exclusiones>
# Deja la cantidad de archivos transferidos en RSYNC_COUNT (no la imprime,
# para poder escribir mensajes en stdout sin ensuciar el valor de retorno).
RSYNC_COUNT=0
run_rsync() {
  local label="$1" src="$2" dst="$3" excludes="$4"
  local out rc n
  RSYNC_COUNT=0
  local args=(
    -a                      # preserva mtime: imprescindible para --update
    -s                      # nombres con espacios ("atl - networking")
    -h
    --update                # <- nunca pisa un archivo mas nuevo en destino
    --partial
    --human-readable
    --out-format='%n'
    --exclude-from="$excludes"
    --backup                # lo que se sobrescribe no se pierde
    --backup-dir="$HOME/.claude-sync/conflicts/$TS"
    -e "ssh ${SSH_OPTS[*]}"
  )
  [[ $DRY_RUN -eq 1 ]] && args+=(--dry-run)
  [[ $VERBOSE -eq 1 ]] && args+=(-i)

  out="$(rsync "${args[@]}" "$src" "$dst" 2>&1)"; rc=$?

  # 24 = "algunos archivos desaparecieron durante la transferencia": normal
  # cuando Claude esta escribiendo caches. No es un fallo real.
  if [[ $rc -ne 0 && $rc -ne 24 ]]; then
    local hint=""
    case $rc in
      11)  hint=" — no pudo leer/escribir un archivo (ver la ruta de abajo)" ;;
      20)  hint=" — transferencia interrumpida (Ctrl-C o corte de sesion)" ;;
      23)  hint=" — algunos archivos no se pudieron transferir (permisos?)" ;;
      255) hint=" — se cayo la conexion SSH a mitad de camino; reintenta" ;;
    esac
    echo "${C_R}  fallo${C_0} $label (rsync rc=$rc)$hint"
    echo "$out" | sed 's/^/    /' | tail -20
    FAILED=1
    echo "[$label] rc=$rc"$'\n'"$out" >> "$LOG_FILE"
    return 1
  fi

  # Cuenta solo archivos: descarta lineas vacias y entradas de directorio.
  n="$(printf '%s\n' "$out" | grep -v -e '^[[:space:]]*$' -e '/$' -c || true)"
  RSYNC_COUNT="$n"
  echo "[$label] rc=$rc archivos=$n"$'\n'"$out" >> "$LOG_FILE"

  if [[ "$n" -gt 0 ]]; then
    ok "$label: $n archivo(s)"
    if [[ $VERBOSE -eq 1 ]]; then
      printf '%s\n' "$out" | grep -v -e '^[[:space:]]*$' | sed "s/^/       ${C_D}/;s/\$/${C_0}/"
    fi
  else
    echo "  ${C_D}--   $label: sin cambios${C_0}"
  fi
  return 0
}

sync_pair() {
  local title="$1" local_path="$2" remote_path="$3" excludes="$4"
  say "$title"
  if [[ $DO_PUSH -eq 1 ]]; then
    run_rsync "subida  ->$PEER_LABEL" "$local_path" "$PEER:$remote_path" "$excludes" \
      && TOTAL_UP=$((TOTAL_UP + RSYNC_COUNT))
  fi
  if [[ $DO_PULL -eq 1 ]]; then
    run_rsync "bajada  <-$PEER_LABEL" "$PEER:$remote_path" "$local_path" "$excludes" \
      && TOTAL_DOWN=$((TOTAL_DOWN + RSYNC_COUNT))
  fi
}

if [[ $DO_PROJECTS -eq 1 ]]; then
  [[ -d "$HOME/Projects" ]] || die "no existe $HOME/Projects"
  sync_pair "Projects" "$HOME/Projects/" "Projects/" "$SCRIPT_DIR/exclude-projects.txt"
fi

if [[ $DO_CLAUDE -eq 1 ]]; then
  [[ -d "$HOME/.claude" ]] || die "no existe $HOME/.claude"
  sync_pair "Claude Code (config + sesiones)" "$HOME/.claude/" ".claude/" "$SCRIPT_DIR/exclude-claude.txt"
fi

# --------------------------------------------------------- servidores MCP --
# ~/.claude.json NO se sincroniza entero: mezcla config con estado propio de
# cada maquina (machineID, onboarding, caches) y Claude lo reescribe todo el
# tiempo. Solo se compara la clave mcpServers y se reporta la diferencia.
if [[ $DO_CLAUDE -eq 1 ]]; then
  say "Servidores MCP"
  LOCAL_MCP="$(python3 -c '
import json,sys
try:
    d=json.load(open(sys.argv[1]))
except Exception:
    print("{}"); sys.exit()
print(json.dumps(d.get("mcpServers",{}),sort_keys=True))' "$HOME/.claude.json" 2>/dev/null || echo '{}')"
  REMOTE_MCP="$(rsh 'python3 -c "
import json,os,sys
p=os.path.expanduser(\"~/.claude.json\")
try:
    d=json.load(open(p))
except Exception:
    print(\"{}\"); sys.exit()
print(json.dumps(d.get(\"mcpServers\",{}),sort_keys=True))"' 2>/dev/null || echo '{}')"

  if [[ "$LOCAL_MCP" == "$REMOTE_MCP" ]]; then
    ok "identicos en ambos equipos"
  else
    python3 - "$LOCAL_MCP" "$REMOTE_MCP" "$ME" "$PEER_LABEL" <<'PYEOF'
import json, sys
loc  = json.loads(sys.argv[1]); rem = json.loads(sys.argv[2])
me, peer = sys.argv[3], sys.argv[4]
def report(missing, src, dst, srcdata):
    for name in sorted(missing):
        print(f"  \033[33mdif\033[0m  '{name}' esta en {src} pero no en {dst}")
        print(f"       para copiarlo, corre EN {dst}:")
        print(f"       claude mcp add-json {name} '{json.dumps(srcdata[name])}' --scope user")
report(set(loc) - set(rem), me,   peer, loc)
report(set(rem) - set(loc), peer, me,   rem)
for name in sorted(set(loc) & set(rem)):
    if loc[name] != rem[name]:
        print(f"  \033[33mdif\033[0m  '{name}' esta configurado distinto en cada equipo")
        print(f"       {me}:   {json.dumps(loc[name])}")
        print(f"       {peer}: {json.dumps(rem[name])}")
PYEOF
    warn "los MCP no se aplican solos a proposito: editarlos mientras Claude corre se pierde"
  fi
fi

# ------------------------------------------------------------------ cierre --
# Conserva los ultimos 30 logs.
ls -1t "$LOG_DIR"/sync-*.log 2>/dev/null | tail -n +31 | xargs -r rm -f

echo
if [[ $DRY_RUN -eq 1 ]]; then
  say "Simulacion: ${TOTAL_UP} subiria(n), ${TOTAL_DOWN} bajaria(n)"
else
  say "Listo: ${C_G}${TOTAL_UP}${C_0} subido(s), ${C_G}${TOTAL_DOWN}${C_0} bajado(s)"
fi
CONFLICT_DIR="$HOME/.claude-sync/conflicts/$TS"
if [[ -d "$CONFLICT_DIR" ]]; then
  warn "se sobrescribieron archivos; las versiones previas quedaron en $CONFLICT_DIR"
fi
echo "  ${C_D}log: $LOG_FILE${C_0}"
exit $FAILED
