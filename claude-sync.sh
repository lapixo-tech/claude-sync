#!/usr/bin/env bash
#
# claude-sync — Sincronizacion bidireccional de un directorio de trabajo y de
# la configuracion de Claude Code entre dos equipos Linux, via rsync sobre SSH.
#
# Estrategia: "union merge, gana el mas nuevo".
#   - Se corre rsync --update en las dos direcciones.
#   - En cada direccion rsync saltea los archivos que en el destino son mas
#     nuevos, asi que al terminar ambos equipos quedan con la version de
#     mtime mas reciente de cada archivo, sin importar donde se edito.
#   - NO se propagan borrados (sin --delete): nunca se pierde informacion.
#   - Todo archivo que se sobrescribe queda respaldado en
#     ~/.claude-sync/conflicts/<fecha>/ del equipo que lo recibio. Esos
#     respaldos se borran pasados conflicts_days dias (configurable).
#
# Claude Code puede tener varios perfiles (uno por cuenta, via CLAUDE_CONFIG_DIR):
# cada uno se sincroniza SOLO con la misma carpeta en el otro equipo, nunca
# entre si.
#
# Lo propio de cada instalacion (directorio, IP del otro equipo, usuario) vive
# en ~/.claude-sync/config: se genera con `claude-sync --init`, se consulta con
# `claude-sync --config` y los cambios por linea de comando quedan recordados.
# En cada corrida se verifica, por hostname, que del otro lado siga el mismo
# equipo que la vez anterior.
#
set -uo pipefail

VERSION="1.4.1"

# Los archivos de exclusion viven al lado del script REAL. Como se invoca por
# el symlink ~/.local/bin/claude-sync, hay que resolverlo antes de sacar el
# dirname: si no, se buscarian en ~/.local/bin y rsync aborta con rc=11.
SELF="${BASH_SOURCE[0]}"
while [[ -L "$SELF" ]]; do
  _link="$(readlink -- "$SELF")"
  [[ "$_link" == /* ]] && SELF="$_link" || SELF="$(dirname -- "$SELF")/$_link"
done
SCRIPT_DIR="$(cd -- "$(dirname -- "$SELF")" && pwd)"
STATE_DIR="${CLAUDE_SYNC_HOME:-$HOME/.claude-sync}"
LOG_DIR="$STATE_DIR/logs"
LOCK_FILE="$STATE_DIR/lock"
CONFIG_FILE="$STATE_DIR/config"
TS="$(date +%Y%m%d-%H%M%S)"
ME_USER="${USER:-$(id -un)}"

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
CLI_DIR=""
CLI_USER=""
CLI_DAYS=""
CLI_PROFILES=""
FORGET=0
SHOW=0
INIT=0

usage() {
  cat <<'EOF'
claude-sync — sincroniza un directorio de trabajo y la config de Claude Code
entre dos equipos Linux (rsync sobre SSH, gana el archivo mas nuevo).

USO
  claude-sync [opciones] [IP[:PUERTO]]

CONFIGURACION  (queda guardada en ~/.claude-sync/config)
      --init           Asistente de configuracion inicial; termina con una
                       simulacion de la primera sincronizacion.
      --config         Muestra la configuracion vigente y sale (alias: --show).
  -d, --dir DIR        Directorio a sincronizar (queda recordado).
  -t, --to IP[:PUERTO] Otro equipo; igual que pasar la IP como argumento.
  -p, --port PUERTO    Puerto SSH del otro equipo.
  -u, --user USUARIO   Usuario SSH en el otro equipo (por defecto, el actual).
      --profiles LISTA Perfiles de Claude Code a sincronizar, separados por ':'
                       (ej. ~/.claude:~/.claude-tux). Por defecto, ~/.claude.
      --keep-days DIAS Dias que se conservan los respaldos de archivos
                       sobrescritos, en ambos equipos (0 = para siempre).
      --forget         Olvida el equipo recordado.

  El destino indicado por comando se usa y queda recordado; sin indicarlo se
  usa el ultimo que funciono. Cada corrida verifica que el equipo que responde
  sea el mismo de la vez anterior (por hostname): si cambio, aborta antes de
  tocar nada.

OPCIONES DE CORRIDA
  -n, --dry-run        Simula: muestra la configuracion y que se transferiria.
  -v, --verbose        Detalle archivo por archivo.
      --projects       Sincroniza solo el directorio configurado.
      --claude         Sincroniza solo los perfiles de Claude Code.
      --push           Solo subir (este equipo -> otro).
      --pull           Solo bajar (otro equipo -> este).
  -y, --yes            No preguntar nada (para cron / scripts).
  -h, --help           Esta ayuda.

EJEMPLOS
  claude-sync --init                           # primera vez
  claude-sync --dir ~/Projects 192.168.1.20 -n # idem, sin asistente
  claude-sync -n                               # ver config y que pasaria
  claude-sync                                  # sincronizacion completa
  claude-sync 192.168.1.35                     # el otro equipo cambio de IP
EOF
}

need_arg() { [[ $2 -ge 2 ]] || { echo "$1 requiere $3" >&2; exit 2; }; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --init)        INIT=1 ;;
    --config|--show) SHOW=1 ;;
    -d|--dir)      need_arg "$1" $# "un directorio"; CLI_DIR="$2"; shift ;;
    --dir=*)       CLI_DIR="${1#*=}" ;;
    -t|--to)       need_arg "$1" $# "una IP"; CLI_TARGET="$2"; shift ;;
    --to=*)        CLI_TARGET="${1#*=}" ;;
    -p|--port)     need_arg "$1" $# "un puerto"; CLI_PORT="$2"; shift ;;
    --port=*)      CLI_PORT="${1#*=}" ;;
    -u|--user)     need_arg "$1" $# "un usuario"; CLI_USER="$2"; shift ;;
    --user=*)      CLI_USER="${1#*=}" ;;
    --keep-days)   need_arg "$1" $# "una cantidad de dias"; CLI_DAYS="$2"; shift ;;
    --keep-days=*) CLI_DAYS="${1#*=}" ;;
    --profiles)    need_arg "$1" $# "una lista de carpetas"; CLI_PROFILES="$2"; shift ;;
    --profiles=*)  CLI_PROFILES="${1#*=}" ;;
    --forget)      FORGET=1 ;;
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

# -------------------------------------------------------------- validacion --
valid_host() {
  local h="$1" o x
  if [[ "$h" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    IFS=. read -r -a o <<< "$h"
    for x in "${o[@]}"; do (( 10#$x <= 255 )) || return 1; done
    return 0
  fi
  # tambien se acepta un nombre DNS / de ~/.ssh/config
  [[ "$h" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}
valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
valid_days() { [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 <= 36500 )); }
valid_user() { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*\$?$ ]]; }

# parse_target IP[:PUERTO] -> T_HOST, T_PORT (vacio si no se indico)
parse_target() {
  T_HOST="$1"; T_PORT=""
  if [[ "$1" == *:* ]]; then
    T_HOST="${1%:*}"; T_PORT="${1##*:}"
    valid_port "$T_PORT" || die "puerto invalido: '$T_PORT'"
  fi
  valid_host "$T_HOST" || die "'$T_HOST' no es una IP ni un nombre de host valido"
}

# Ruta absoluta y normalizada, aceptando ~ (no hace falta que exista).
abs_path() {
  local p="$1"
  [[ "$p" == "~" ]] && p="$HOME"
  [[ "$p" == "~/"* ]] && p="$HOME/${p#\~/}"
  realpath -m -- "$p"
}
tilde() { local p="$1"; [[ "$p" == "$HOME" || "$p" == "$HOME/"* ]] && p="~${p#"$HOME"}"; echo "$p"; }

# Ruta en el otro equipo: lo que esta bajo $HOME se expresa relativo a su home
# (rsync lo resuelve asi), de modo que funciona aunque el usuario se llame
# distinto en cada equipo. Lo demas va con la misma ruta absoluta.
remote_path() { [[ "$1" == "$HOME/"* ]] && echo "${1#"$HOME"/}" || echo "$1"; }
show_remote() { [[ "$1" == /* ]] && echo "$1" || echo "~/$1"; }
# ... y la misma ruta, citada para usarla dentro de un comando remoto.
q_remote() { [[ "$1" == /* ]] && printf '%q' "$1" || printf '"$HOME"/%q' "$1"; }

check_sync_dir() {
  local d="$1" other
  [[ "$d" != *$'\n'* ]] || die "el directorio no puede contener saltos de linea"
  [[ "$d" != "/" && "$d" != "$HOME" ]] \
    || die "no se puede sincronizar '$d' entero: elegi un subdirectorio (ej. ~/Projects)"
  [[ -d "$d" ]] || die "no existe el directorio '$d'"
  for other in "${CLAUDE_DIRS[@]}" "$STATE_DIR"; do
    if [[ "$d" == "$other" || "$d/" == "$other/"* || "$other/" == "$d/"* ]]; then
      die "'$(tilde "$d")' se superpone con $(tilde "$other"), que se maneja aparte"
    fi
  done
}

# parse_profiles "a:b:c" -> PROFILES_OUT (rutas absolutas, sin repetir)
parse_profiles() {
  local list="$1" p a seen=":" _parts
  PROFILES_OUT=()
  IFS=: read -r -a _parts <<< "$list"
  for p in "${_parts[@]}"; do
    [[ -n "${p// /}" ]] || continue
    a="$(abs_path "$p")"
    [[ "$seen" == *":$a:"* ]] && continue
    seen+="$a:"; PROFILES_OUT+=("$a")
  done
}

check_profile() {
  local d="$1" other
  [[ "$d" != *$'\n'* && "$d" != *:* ]] || die "perfil invalido: '$d'"
  [[ "$d" != "/" && "$d" != "$HOME" && "$d" != "$STATE_DIR" ]] || die "'$d' no puede ser un perfil de Claude Code"
  [[ -d "$d" ]] || die "no existe el perfil '$(tilde "$d")'"
  for other in "${CLAUDE_DIRS[@]}"; do
    [[ "$other" == "$d" ]] && continue
    if [[ "$d/" == "$other/"* || "$other/" == "$d/"* ]]; then
      die "los perfiles $(tilde "$d") y $(tilde "$other") se superponen"
    fi
  done
}

# Candidatos para --init: ~/.claude, ~/.claude-* y $CLAUDE_CONFIG_DIR que
# tengan algo propio de Claude Code. ~/.claude-sync es de esta herramienta.
detect_profiles() {
  local d out=()
  for d in "$HOME/.claude" "$HOME"/.claude-* ${CLAUDE_CONFIG_DIR:+"$CLAUDE_CONFIG_DIR"}; do
    [[ -d "$d" && "$(abs_path "$d")" != "$STATE_DIR" ]] || continue
    [[ -e "$d/settings.json" || -e "$d/.credentials.json" || -d "$d/projects" ]] || continue
    out+=("$(tilde "$(abs_path "$d")")")
  done
  (IFS=:; echo "${out[*]}")
}

# El perfil por defecto (~/.claude) guarda su estado en ~/.claude.json; con
# CLAUDE_CONFIG_DIR, Claude Code lo guarda DENTRO de la carpeta del perfil.
# Recibe una ruta local absoluta o una remota relativa al HOME.
mcp_json_for() {
  case "$1" in
    "$HOME/.claude") echo "$HOME/.claude.json" ;;
    .claude)         echo ".claude.json" ;;
    *)               echo "$1/.claude.json" ;;
  esac
}
# Como se invoca claude para ese perfil (para los comandos sugeridos).
claude_cmd_for() {
  [[ "$1" == "$HOME/.claude" ]] && echo "claude" || echo "CLAUDE_CONFIG_DIR=$(tilde "$1") claude"
}

# Cuenta logueada en cada perfil: una linea por .claude.json recibido, con el
# email o "-" si no hay login. Corre igual local y remoto (python3).
ACCOUNT_PY='
import json, sys
for p in sys.argv[1:]:
    try:
        a = json.load(open(p)).get("oauthAccount") or {}
    except Exception:
        a = {}
    print(a.get("emailAddress") or "-")'
account_of() {  # account_of <perfil-local>
  local a=""
  command -v python3 >/dev/null && a="$(python3 -c "$ACCOUNT_PY" "$(mcp_json_for "$1")" 2>/dev/null)"
  [[ -n "$a" && "$a" != "-" ]] && echo "$a" || echo "sin login"
}

# ------------------------------------------------------------ configuracion --
# ~/.claude-sync/config es clave=valor. Se lee con un parser propio (no con
# source) para que un valor raro nunca se ejecute. Es estado de cada equipo:
# no se sincroniza.
CFG_KEYS=(sync_dir peer_dir claude_dirs sync_claude conflicts_days peer_user peer_host peer_port peer_name peer_ok)
declare -A CFG=()

mkdir -p "$STATE_DIR" "$LOG_DIR"

load_config() {
  local k v
  [[ -f "$CONFIG_FILE" ]] || return 0
  while IFS='=' read -r k v; do
    [[ "$k" =~ ^[a-z_]+$ ]] && CFG[$k]="$v"
  done < "$CONFIG_FILE"
}

save_config() {
  local k
  {
    echo "# claude-sync — configuracion de este equipo (clave=valor)."
    echo "# Se genera con 'claude-sync --init' y se puede editar a mano."
    echo "# Configuracion vigente: claude-sync --config"
    for k in "${CFG_KEYS[@]}"; do
      [[ -n "${CFG[$k]:-}" ]] && printf '%s=%s\n' "$k" "${CFG[$k]}"
    done
  } > "$CONFIG_FILE.tmp" && mv -f "$CONFIG_FILE.tmp" "$CONFIG_FILE"
}

# Versiones anteriores: v1.0 tenia un config en sintaxis bash que se leia con
# source; v1.1 guardaba el ultimo destino en ~/.claude-sync/peer. Ambas usaban
# ~/Projects fijo. Se pasan al formato nuevo y los originales quedan como *.v1.
migrate_legacy() {
  local migrated=0 k v
  if [[ -f "$CONFIG_FILE" ]] && grep -qE '^[[:space:]]*(export[[:space:]]+)?[A-Z_]+=' "$CONFIG_FILE"; then
    while IFS='=' read -r k v; do
      k="${k#export }"; k="${k//[[:space:]]/}"
      v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
      case "$k" in
        PEER_SSH_HOST) CFG[peer_host]="$v" ;;
        PEER_SSH_PORT) CFG[peer_port]="$v" ;;
        PEER_USER)     CFG[peer_user]="$v" ;;
      esac
    done < "$CONFIG_FILE"
    mv -f "$CONFIG_FILE" "$CONFIG_FILE.v1"; migrated=1
  fi
  if [[ -f "$STATE_DIR/peer" ]]; then
    while IFS='=' read -r k v; do
      case "$k" in
        host) CFG[peer_host]="$v" ;;
        port) CFG[peer_port]="$v" ;;
        name) CFG[peer_name]="$v" ;;
        ok)   CFG[peer_ok]="$v" ;;
      esac
    done < "$STATE_DIR/peer"
    mv -f "$STATE_DIR/peer" "$STATE_DIR/peer.v1"; migrated=1
  fi
  if (( migrated )); then
    [[ -z "${CFG[sync_dir]:-}" && -d "$HOME/Projects" ]] && CFG[sync_dir]="$HOME/Projects"
    save_config
    echo "configuracion de una version anterior migrada a $(tilde "$CONFIG_FILE")" >&2
  fi
}

load_config
migrate_legacy
# v1.3 y anteriores: un solo perfil en claude_dir.
if [[ -z "${CFG[claude_dirs]:-}" && -n "${CFG[claude_dir]:-}" ]]; then
  CFG[claude_dirs]="${CFG[claude_dir]}"; save_config
fi
parse_profiles "${CFG[claude_dirs]:-$HOME/.claude}"
CLAUDE_DIRS=("${PROFILES_OUT[@]}")

# El destino por comando se valida una sola vez, antes de resolver.
CLI_HOST=""
if [[ -n "$CLI_TARGET" ]]; then
  parse_target "$CLI_TARGET"
  if [[ -n "$T_PORT" ]]; then
    [[ -z "$CLI_PORT" ]] || die "el puerto se indico dos veces ('$CLI_TARGET' y --port $CLI_PORT)"
    CLI_PORT="$T_PORT"
  fi
  CLI_HOST="$T_HOST"
fi
[[ -z "$CLI_PORT" ]] || valid_port "$CLI_PORT" || die "puerto invalido: '$CLI_PORT'"
[[ -z "$CLI_USER" ]] || valid_user "$CLI_USER" || die "usuario invalido: '$CLI_USER'"
[[ -z "$CLI_DAYS" ]] || valid_days "$CLI_DAYS" || die "--keep-days espera un numero de dias (0 = para siempre): '$CLI_DAYS'"

if [[ $FORGET -eq 1 ]]; then
  unset 'CFG[peer_host]' 'CFG[peer_port]' 'CFG[peer_name]' 'CFG[peer_ok]'
  save_config
  echo "equipo recordado borrado"
  [[ -n "$CLI_HOST" || $INIT -eq 1 ]] || exit 0
fi

DEFAULT_KEEP_DAYS=30

# ---------------------------------------------------- configuracion vigente --
# Combina config + linea de comando y anota de donde sale cada valor.
resolve() {
  SYNC_DIR="${CFG[sync_dir]:-}"; SRC_DIR="config"
  if [[ -n "$CLI_DIR" ]]; then SYNC_DIR="$(abs_path "$CLI_DIR")"; SRC_DIR="comando"; fi
  [[ -n "$SYNC_DIR" ]] || SRC_DIR=""

  case "${CFG[sync_claude]:-yes}" in no|n|false|0) SYNC_CLAUDE=0 ;; *) SYNC_CLAUDE=1 ;; esac
  SRC_PROFILES="config"; [[ -n "${CFG[claude_dirs]:-}" ]] || SRC_PROFILES="predeterminado"
  parse_profiles "${CFG[claude_dirs]:-$HOME/.claude}"
  if [[ -n "$CLI_PROFILES" ]]; then parse_profiles "$CLI_PROFILES"; SRC_PROFILES="comando"; SYNC_CLAUDE=1; fi
  CLAUDE_DIRS=("${PROFILES_OUT[@]}")
  [[ ${#CLAUDE_DIRS[@]} -gt 0 ]] || SYNC_CLAUDE=0

  KEEP_DAYS="${CFG[conflicts_days]:-$DEFAULT_KEEP_DAYS}"; SRC_DAYS="config"
  [[ -n "${CFG[conflicts_days]:-}" ]] || SRC_DAYS="predeterminado"
  if [[ -n "$CLI_DAYS" ]]; then KEEP_DAYS="$((10#$CLI_DAYS))"; SRC_DAYS="comando"; fi
  valid_days "$KEEP_DAYS" || die "conflicts_days invalido en $(tilde "$CONFIG_FILE"): '$KEEP_DAYS'"

  if [[ -n "${CFG[peer_dir]:-}" ]]; then
    REMOTE_DIR="${CFG[peer_dir]#\~/}"; SRC_RDIR="config"
  else
    REMOTE_DIR="$(remote_path "$SYNC_DIR")"; SRC_RDIR="misma ruta"
  fi
  REMOTE_CLAUDE=()
  local c; for c in "${CLAUDE_DIRS[@]}"; do REMOTE_CLAUDE+=("$(remote_path "$c")"); done

  PEER_USER="${CFG[peer_user]:-$ME_USER}"; SRC_USER="config"
  [[ -n "${CFG[peer_user]:-}" ]] || SRC_USER="usuario actual"
  if [[ -n "$CLI_USER" ]]; then PEER_USER="$CLI_USER"; SRC_USER="comando"; fi

  LAST_HOST="${CFG[peer_host]:-}"; LAST_PORT="${CFG[peer_port]:-}"
  LAST_NAME="${CFG[peer_name]:-}"; LAST_OK="${CFG[peer_ok]:-}"
  EXPLICIT=$INIT
  if [[ -n "$CLI_HOST" ]]; then
    PEER_SSH_HOST="$CLI_HOST"; SRC_PEER="comando"; EXPLICIT=1
    # Misma IP que la recordada sin puerto: se conserva el puerto recordado.
    if   [[ -n "$CLI_PORT" ]]; then PEER_SSH_PORT="$CLI_PORT"
    elif [[ "$CLI_HOST" == "$LAST_HOST" && -n "$LAST_PORT" ]]; then PEER_SSH_PORT="$LAST_PORT"
    else PEER_SSH_PORT=22
    fi
  else
    PEER_SSH_HOST="$LAST_HOST"; SRC_PEER="config"
    PEER_SSH_PORT="${CLI_PORT:-${LAST_PORT:-22}}"
    [[ -n "$CLI_PORT" ]] && { EXPLICIT=1; SRC_PEER="config, puerto por comando"; }
  fi
  if [[ -n "$LAST_NAME" && "$PEER_SSH_HOST" == "$LAST_HOST" ]]; then
    PEER_LABEL="$LAST_NAME"
  else
    PEER_LABEL="$PEER_SSH_HOST"
  fi

  EXCL_DIR="$STATE_DIR/exclude-projects.txt";  [[ -r "$EXCL_DIR" ]]    || EXCL_DIR="$SCRIPT_DIR/exclude-projects.txt"
  EXCL_CLAUDE="$STATE_DIR/exclude-claude.txt"; [[ -r "$EXCL_CLAUDE" ]] || EXCL_CLAUDE="$SCRIPT_DIR/exclude-claude.txt"
}

print_config() {
  local dir_txt peer_txt seen sentido
  row() { printf '  %-15s %-40s %s\n' "$1" "$2" "${3:+${C_D}$3${C_0}}"; }
  dir_txt="${SYNC_DIR:+$(tilde "$SYNC_DIR")}"
  peer_txt="${PEER_SSH_HOST:+$PEER_USER@$PEER_SSH_HOST:$PEER_SSH_PORT}"
  if   [[ $DO_PUSH -eq 1 && $DO_PULL -eq 1 ]]; then sentido="ambos"
  elif [[ $DO_PUSH -eq 1 ]]; then sentido="solo subir"
  else sentido="solo bajar"
  fi
  if   [[ -z "$LAST_NAME" ]];                 then seen="(se registra en la primera conexion)"
  elif [[ "$PEER_SSH_HOST" != "$LAST_HOST" ]]; then seen="$LAST_NAME  (en $LAST_HOST; se valida el nuevo)"
  else seen="$LAST_NAME"
  fi

  say "Configuracion vigente  ${C_D}$(tilde "$CONFIG_FILE")${C_0}"
  row "este equipo"   "$ME  (usuario $ME_USER)"
  row "directorio"    "${dir_txt:-(sin configurar)}" "$SRC_DIR"
  [[ -n "$SYNC_DIR" ]] && row "  en el otro"  "$(show_remote "$REMOTE_DIR")" "$SRC_RDIR"
  if [[ $SYNC_CLAUDE -eq 1 ]]; then
    local i lbl="perfiles Claude"
    for i in "${!CLAUDE_DIRS[@]}"; do
      row "$lbl" "$(printf '%-16s %s' "$(tilde "${CLAUDE_DIRS[$i]}")" "$(account_of "${CLAUDE_DIRS[$i]}")")" \
        "$([[ $i -eq 0 ]] && echo "$SRC_PROFILES")"
      lbl=""
    done
    row "  en el otro" "misma ruta por perfil; nunca entre perfiles"
  else
    row "Claude Code" "no se sincroniza" "config"
  fi
  row "otro equipo"   "${peer_txt:-(sin configurar)}" "${PEER_SSH_HOST:+$SRC_PEER}"
  row "  identidad"   "$seen" "${LAST_OK:+validado $LAST_OK}"
  row "exclusiones"   "$(tilde "$EXCL_DIR")"
  [[ $SYNC_CLAUDE -eq 1 ]] && row "" "$(tilde "$EXCL_CLAUDE")"
  if [[ "$KEEP_DAYS" -eq 0 ]]; then
    row "respaldos"   "se conservan para siempre" "$SRC_DAYS"
  else
    row "respaldos"   "se borran a los $KEEP_DAYS dias" "$SRC_DAYS"
  fi
  row "sentido"       "$sentido"
}

# ---------------------------------------------------------------- --init --
ask() {  # ask <variable> <pregunta> <valor propuesto>
  local __v
  read -r -e -p "  $2 " -i "$3" __v || die "cancelado"
  printf -v "$1" '%s' "$__v"
}

run_init() {
  [[ -t 0 ]] || die "--init es interactivo. Sin terminal: claude-sync --dir DIR --to IP[:PUERTO] [--user USUARIO] -n"
  local d t u c def_dir def_t def_c
  say "Configuracion de claude-sync  ${C_D}$(tilde "$CONFIG_FILE")${C_0}"
  echo "  ${C_D}Enter acepta lo propuesto. En el otro equipo se configura lo mismo, apuntando a este.${C_0}"

  def_dir="${CLI_DIR:-${CFG[sync_dir]:-}}"
  [[ -z "$def_dir" && -d "$HOME/Projects" ]] && def_dir="$HOME/Projects"
  while :; do
    ask d "Directorio a sincronizar:" "$(tilde "$def_dir")"
    d="$(abs_path "$d")"
    ( check_sync_dir "$d" ) && break
  done

  def_t="${CLI_TARGET:-${CFG[peer_host]:-}}"
  if [[ -z "$CLI_TARGET" && -n "$def_t" && -n "${CFG[peer_port]:-}" && "${CFG[peer_port]}" != 22 ]]; then
    def_t+=":${CFG[peer_port]}"
  fi
  while :; do
    ask t "IP del otro equipo (IP o IP:PUERTO):" "$def_t"
    ( parse_target "$t" ) && break
  done
  parse_target "$t"

  while :; do
    ask u "Usuario SSH en el otro equipo:" "${CLI_USER:-${CFG[peer_user]:-$ME_USER}}"
    valid_user "$u" && break
    echo "  ${C_R}usuario invalido${C_0}"
  done

  # Perfiles: lo configurado, o lo que se detecte. Vacio = no sincronizar Claude.
  local x
  if [[ -n "$CLI_PROFILES" ]]; then def_c="$CLI_PROFILES"
  elif [[ "${CFG[sync_claude]:-yes}" =~ ^(no|n|false|0)$ ]]; then def_c=""
  elif [[ -n "${CFG[claude_dirs]:-}" ]]; then
    def_c=""; for x in "${CLAUDE_DIRS[@]}"; do def_c+="${def_c:+:}$(tilde "$x")"; done
  else def_c="$(detect_profiles)"
  fi
  echo "  ${C_D}Perfiles de Claude Code (uno por cuenta): cada uno se sincroniza solo con la misma carpeta del otro equipo.${C_0}"
  while :; do
    ask c "Perfiles a sincronizar, separados por ':' (vacio = ninguno):" "$def_c"
    parse_profiles "$c"
    CLAUDE_DIRS=("${PROFILES_OUT[@]}")
    ( for x in "${CLAUDE_DIRS[@]}"; do
        check_profile "$x"
        [[ "$d" == "$x" || "$d/" == "$x/"* || "$x/" == "$d/"* ]] \
          && die "'$(tilde "$x")' se superpone con el directorio a sincronizar"
      done; true ) && break
  done

  local k
  while :; do
    ask k "Dias que se conservan los respaldos de archivos sobrescritos (0 = siempre):" \
      "${CLI_DAYS:-${CFG[conflicts_days]:-$DEFAULT_KEEP_DAYS}}"
    valid_days "$k" && break
    echo "  ${C_R}tiene que ser un numero de dias${C_0}"
  done

  CFG[sync_dir]="$d"
  CFG[peer_user]="$u"
  [[ "$T_HOST" == "${CFG[peer_host]:-}" && -z "$T_PORT" ]] || CFG[peer_port]="${T_PORT:-22}"
  CFG[peer_host]="$T_HOST"
  if [[ ${#CLAUDE_DIRS[@]} -gt 0 ]]; then
    CFG[sync_claude]="yes"; CFG[claude_dirs]=""
    for x in "${CLAUDE_DIRS[@]}"; do CFG[claude_dirs]+="${CFG[claude_dirs]:+:}$x"; done
  else
    CFG[sync_claude]="no"
  fi
  CFG[conflicts_days]="$((10#$k))"
  save_config
  ok "guardado en $(tilde "$CONFIG_FILE")"
  echo
  # Lo que vino por comando ya quedo incorporado.
  CLI_DIR=""; CLI_HOST=""; CLI_PORT=""; CLI_USER=""; CLI_DAYS=""; CLI_PROFILES=""
  DRY_RUN=1
}

# ------------------------------------------------------------ resolucion --
ME="$( (hostname -s 2>/dev/null || uname -n) | cut -d. -f1 | tr '[:upper:]' '[:lower:]')"

[[ $INIT -eq 1 ]] && run_init
resolve

if [[ $SHOW -eq 1 ]]; then
  print_config
  exit 0
fi

# Primera vez: sin directorio o sin equipo destino no hay nada que hacer.
if [[ -z "$SYNC_DIR" || -z "$PEER_SSH_HOST" ]]; then
  if [[ -t 0 && $ASSUME_YES -eq 0 ]]; then
    echo "claude-sync todavia no esta configurado en este equipo."
    INIT=1; run_init; resolve
  else
    die "falta configurar $([[ -z "$SYNC_DIR" ]] && echo "el directorio (--dir)")$([[ -z "$SYNC_DIR" && -z "$PEER_SSH_HOST" ]] && echo " y ")$([[ -z "$PEER_SSH_HOST" ]] && echo "el otro equipo (IP)"). Corre: claude-sync --init"
  fi
fi

[[ $DO_CLAUDE -eq 1 && $SYNC_CLAUDE -eq 0 && $DO_PROJECTS -eq 0 ]] \
  && die "la sincronizacion de Claude Code esta desactivada (sync_claude=no en $(tilde "$CONFIG_FILE"))"
[[ $SYNC_CLAUDE -eq 1 ]] || DO_CLAUDE=0

check_sync_dir "$SYNC_DIR"
if [[ $DO_CLAUDE -eq 1 ]]; then
  for c in "${CLAUDE_DIRS[@]}"; do check_profile "$c"; done
fi

PEER="${PEER_USER}@${PEER_SSH_HOST}"
SSH_OPTS=(-p "$PEER_SSH_PORT" -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15)
rsh() { ssh "${SSH_OPTS[@]}" "$PEER" "$@"; }

LOG_FILE="$LOG_DIR/sync-$TS.log"

# ------------------------------------------------------------------- preflight --
say "claude-sync v$VERSION  ${C_D}${ME} <-> ${PEER_LABEL} (${PEER_SSH_HOST}:${PEER_SSH_PORT})${C_0}"
if [[ $DRY_RUN -eq 1 ]]; then
  warn "modo simulacion (--dry-run): no se modifica ningun archivo"
  print_config
  say "Verificaciones"
fi

command -v rsync >/dev/null || die "rsync no esta instalado en este equipo"

for f in "$EXCL_DIR" "$EXCL_CLAUDE"; do
  [[ -r "$f" ]] || die "no encuentro '$f'. Deberia estar al lado del script ($SCRIPT_DIR) o en $STATE_DIR"
done

REMOTE_PROBE="$(rsh 'h=$(hostname -s 2>/dev/null || uname -n); echo "HOST=${h%%.*}"; echo "RHOME=$HOME"
command -v rsync >/dev/null && echo RSYNC=ok || echo RSYNC=no
command -v python3 >/dev/null && echo PY=ok || echo PY=no
echo NOW=$(date +%s)
pgrep -x claude >/dev/null 2>&1 && echo CLAUDE=run || echo CLAUDE=idle
[ -f "$HOME/.claude-sync/lock.remote" ] && echo LOCK=yes || echo LOCK=no
[ -d '"$(q_remote "$REMOTE_DIR")"' ] && echo RDIR=yes || echo RDIR=no
'"$(for i in "${!REMOTE_CLAUDE[@]}"; do printf '[ -d %s ] && echo RCL_%s=yes || echo RCL_%s=no\n' "$(q_remote "${REMOTE_CLAUDE[$i]}")" "$i" "$i"; done)" 2>&1)" || {
  echo "$REMOTE_PROBE" >&2
  die "no se pudo conectar a $PEER (puerto $PEER_SSH_PORT). Verifica que el equipo este encendido, el sshd escuchando y tu clave SSH autorizada alla (ssh-copy-id -p $PEER_SSH_PORT $PEER)."
}
R_HOST=""; R_RHOME=""; R_RSYNC=no; R_PY=no; R_NOW=0; R_CLAUDE=idle; R_LOCK=no; R_RDIR=no
declare -A R_RCL=()
while IFS='=' read -r k v; do
  case "$k" in
    HOST|RHOME|RSYNC|PY|NOW|CLAUDE|LOCK|RDIR) printf -v "R_$k" '%s' "$v" ;;
    RCL_[0-9]*) R_RCL[${k#RCL_}]="$v" ;;
  esac
done <<< "$REMOTE_PROBE"

[[ "$R_RSYNC" == "ok" ]] || die "rsync no esta instalado en el otro equipo ($PEER_LABEL)"
[[ "$R_RHOME" == /* ]] || die "no se pudo determinar el HOME de $PEER_USER en el otro equipo"

# ------------------------------------------ validacion de identidad del peer --
# Con IPs por DHCP, la IP recordada puede terminar asignada a OTRO equipo que
# tambien acepte la clave SSH. Sincronizar contra el equivocado mezclaria
# arboles de trabajo, asi que se compara el hostname que responde con el
# que respondio la ultima vez.
REMOTE_NAME="$(printf '%s' "$R_HOST" | tr '[:upper:]' '[:lower:]')"
[[ "$REMOTE_NAME" =~ ^[a-z0-9._-]+$ ]] || die "el otro equipo no informo un hostname valido ('$R_HOST')"
[[ "$REMOTE_NAME" != "$ME" ]] || die "$PEER_SSH_HOST:$PEER_SSH_PORT es este mismo equipo ($ME). Indica la IP del otro."

if [[ -n "$LAST_NAME" && "$REMOTE_NAME" != "$LAST_NAME" ]]; then
  if [[ $EXPLICIT -eq 0 ]]; then
    die "en $PEER_SSH_HOST:$PEER_SSH_PORT ahora responde '$REMOTE_NAME', pero la ultima vez era '$LAST_NAME'.
       Probablemente cambio la IP. Indica la correcta: claude-sync <IP>"
  fi
  warn "el destino '$REMOTE_NAME' no es el equipo de la ultima vez ('$LAST_NAME')"
  if [[ $ASSUME_YES -eq 0 && -t 0 ]]; then
    read -r -p "  sincronizar con '$REMOTE_NAME' y recordarlo como el otro equipo? [s/N] " r
    [[ "$r" =~ ^[sSyY]$ ]] || die "cancelado"
  fi
fi
PEER_LABEL="$R_HOST"
ok "conectado a $PEER_LABEL ($PEER_SSH_HOST:$PEER_SSH_PORT)"

# Se recuerda apenas se valido la conexion (tambien en --dry-run): lo que
# importa es que ese destino responde y es el equipo esperado.
if [[ -n "$LAST_HOST" && ( "$PEER_SSH_HOST" != "$LAST_HOST" || "$PEER_SSH_PORT" != "$LAST_PORT" ) ]]; then
  ok "nuevo destino recordado (antes: $LAST_HOST:$LAST_PORT)"
elif [[ -z "$LAST_NAME" ]]; then
  ok "equipo '$REMOTE_NAME' registrado; las proximas corridas verifican que sea el mismo"
fi
[[ "$SYNC_DIR" != "${CFG[sync_dir]:-}" ]] && ok "directorio recordado: $(tilde "$SYNC_DIR")"
if [[ -n "$CLI_PROFILES" ]]; then
  _p=""; for c in "${CLAUDE_DIRS[@]}"; do _p+="${_p:+:}$c"; done
  [[ "$_p" != "${CFG[claude_dirs]:-}" ]] \
    && ok "perfiles recordados: $(for c in "${CLAUDE_DIRS[@]}"; do printf '%s ' "$(tilde "$c")"; done)"
  CFG[claude_dirs]="$_p"; CFG[sync_claude]="yes"
fi
CFG[sync_dir]="$SYNC_DIR"
CFG[peer_user]="$PEER_USER"
CFG[peer_host]="$PEER_SSH_HOST"
CFG[peer_port]="$PEER_SSH_PORT"
CFG[peer_name]="$REMOTE_NAME"
CFG[peer_ok]="$(date '+%Y-%m-%d %H:%M')"
if [[ -n "$CLI_DAYS" && "$KEEP_DAYS" != "${CFG[conflicts_days]:-}" ]]; then
  ok "retencion de respaldos recordada: $([[ "$KEEP_DAYS" -eq 0 ]] && echo "para siempre" || echo "$KEEP_DAYS dias")"
  CFG[conflicts_days]="$KEEP_DAYS"
fi
save_config

# Desfase de reloj: es LA condicion critica, porque "gana el mas nuevo" se
# decide por mtime. Con relojes corridos se pisan versiones buenas.
SKEW=$(( $(date +%s) - ${R_NOW:-0} ))
SKEW_ABS=${SKEW#-}
if   (( SKEW_ABS > 120 )); then die "los relojes difieren en ${SKEW}s. Sincroniza la hora (timedatectl/NTP) antes de continuar."
elif (( SKEW_ABS > 5 ));   then warn "desfase de reloj: ${SKEW}s (tolerable, pero conviene corregirlo)"
else ok "relojes sincronizados (${SKEW}s de diferencia)"
fi

[[ "$R_LOCK" == "no" ]] || die "hay otra sincronizacion corriendo en $PEER_LABEL. Si quedo colgada, borra ~/.claude-sync/lock.remote alla."

# ------------------------------------------------------- que se sincroniza --
# Resumen de lo que va a viajar, con la cuenta logueada en cada perfil de cada
# lado: permite ver de un vistazo que cada perfil es la misma cuenta en los dos
# equipos (y detectar un /login pendiente o hecho con la cuenta equivocada).
declare -a ACCT_LOCAL=() ACCT_REMOTE=()
if [[ $DO_CLAUDE -eq 1 ]]; then
  for i in "${!CLAUDE_DIRS[@]}"; do ACCT_LOCAL[$i]="$(account_of "${CLAUDE_DIRS[$i]}")"; done
  if [[ "$R_PY" == "ok" ]]; then
    _args=""; for i in "${!REMOTE_CLAUDE[@]}"; do _args+=" $(printf '%q' "$(mcp_json_for "${REMOTE_CLAUDE[$i]}")")"; done
    mapfile -t _r < <(printf '%s\n' "$ACCOUNT_PY" | rsh "python3 -$_args" 2>/dev/null)
    for i in "${!REMOTE_CLAUDE[@]}"; do
      if [[ "${R_RCL[$i]:-no}" != "yes" ]]; then ACCT_REMOTE[$i]="todavia no existe"
      elif [[ -n "${_r[$i]:-}" && "${_r[$i]}" != "-" ]]; then ACCT_REMOTE[$i]="${_r[$i]}"
      else ACCT_REMOTE[$i]="sin login"
      fi
    done
  fi
fi

say "Que se sincroniza"
qrow() { printf "  %-14s %-18s %-30s %s\n" "$1" "$2" "$3" "$4"; }
echo "${C_D}$(qrow "" "" "cuenta en $ME" "cuenta en $PEER_LABEL")${C_0}"
if [[ $DO_PROJECTS -eq 1 ]]; then qrow "directorio" "$(tilde "$SYNC_DIR")" "" ""
else echo "${C_D}$(qrow "directorio" "$(tilde "$SYNC_DIR")" "(se omite en esta corrida)" "")${C_0}"
fi
if [[ $DO_CLAUDE -eq 1 ]]; then
  for i in "${!CLAUDE_DIRS[@]}"; do
    qrow "perfil Claude" "$(tilde "${CLAUDE_DIRS[$i]}")" "${ACCT_LOCAL[$i]}" "${ACCT_REMOTE[$i]:-?}"
  done
  for i in "${!CLAUDE_DIRS[@]}"; do
    l="${ACCT_LOCAL[$i]}"; r="${ACCT_REMOTE[$i]:-}"
    if [[ "$l" == *@* && "$r" == *@* && "$l" != "$r" ]]; then
      warn "$(tilde "${CLAUDE_DIRS[$i]}") tiene cuentas distintas en cada equipo ($l / $r): revisa el /login antes de seguir"
    elif [[ "$r" == "sin login" ]]; then
      echo "  ${C_D}--   en $PEER_LABEL falta /login en $(tilde "${CLAUDE_DIRS[$i]}"): las sesiones viajan igual${C_0}"
    fi
  done
elif [[ $SYNC_CLAUDE -eq 1 ]]; then
  echo "${C_D}$(qrow "perfiles Claude" "(se omiten en esta corrida)" "" "")${C_0}"
fi

# ----------------------------------------------------------------- locking --
exec 9>"$LOCK_FILE"
flock -n 9 || die "ya hay un claude-sync corriendo en este equipo"

if [[ $DRY_RUN -eq 0 ]]; then
  rsh 'mkdir -p "$HOME/.claude-sync" && touch "$HOME/.claude-sync/lock.remote"' || true
  cleanup() { rsh 'rm -f "$HOME/.claude-sync/lock.remote"' >/dev/null 2>&1 || true; }
  trap cleanup EXIT INT TERM
fi

# -------------------------------------------------- aviso de sesiones vivas --
if [[ "$R_CLAUDE" == "run" && $DO_CLAUDE -eq 1 && $DRY_RUN -eq 0 ]]; then
  warn "hay un Claude Code activo en $PEER_LABEL"
  warn "una sesion viva reescribe sus transcripts; podrian pisarse entre si"
  if [[ $ASSUME_YES -eq 0 && -t 0 ]]; then
    read -r -p "  continuar igual? [s/N] " r
    [[ "$r" =~ ^[sSyY]$ ]] || die "cancelado"
  fi
fi

# ------------------------------------------------------------------ rsync --
TOTAL_UP=0; TOTAL_DOWN=0; FAILED=0

# run_rsync <etiqueta> <origen> <destino> <archivo-de-exclusiones> <dir-de-respaldo>
# El respaldo se escribe en el equipo que RECIBE, asi que su ruta depende del
# sentido (el HOME puede ser distinto en cada equipo).
# Deja la cantidad de archivos transferidos en RSYNC_COUNT (no la imprime,
# para poder escribir mensajes en stdout sin ensuciar el valor de retorno).
RSYNC_COUNT=0
run_rsync() {
  local label="$1" src="$2" dst="$3" excludes="$4" backup_dir="$5"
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
    --backup-dir="$backup_dir"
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

# sync_pair <titulo> <ruta-local> <ruta-remota> <exclusiones> <existe-en-remoto yes|no>
# Los respaldos de cada par van a conflicts/<fecha>/<nombre-de-la-carpeta>/,
# para que dos perfiles con archivos homonimos (settings.json) no se pisen.
sync_pair() {
  local title="$1" local_path="$2" remote_path="$3" excludes="$4" exists="$5"
  local do_pull=$DO_PULL bk
  bk="$(basename -- "$local_path")"
  say "$title"
  if [[ "$exists" != "yes" ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then
      warn "$(show_remote "$remote_path") no existe en $PEER_LABEL: se crearia al subir"
      do_pull=0
    else
      rsh "mkdir -p $(q_remote "$remote_path")" \
        || { echo "${C_R}  fallo${C_0} no se pudo crear $(show_remote "$remote_path") en $PEER_LABEL"; FAILED=1; return; }
      ok "creado $(show_remote "$remote_path") en $PEER_LABEL"
    fi
  fi
  local up="-" down="-"
  if [[ $DO_PUSH -eq 1 ]]; then
    run_rsync "subida  ->$PEER_LABEL" "$local_path/" "$PEER:$remote_path/" "$excludes" "$R_RHOME/.claude-sync/conflicts/$TS/$bk" \
      && { TOTAL_UP=$((TOTAL_UP + RSYNC_COUNT)); up=$RSYNC_COUNT; } || up="fallo"
  fi
  if [[ $do_pull -eq 1 ]]; then
    run_rsync "bajada  <-$PEER_LABEL" "$PEER:$remote_path/" "$local_path/" "$excludes" "$STATE_DIR/conflicts/$TS/$bk" \
      && { TOTAL_DOWN=$((TOTAL_DOWN + RSYNC_COUNT)); down=$RSYNC_COUNT; } || down="fallo"
  fi
  SUMMARY+=("$(printf '  %-18s subida %-6s bajada %s' "$(tilde "$local_path")" "$up" "$down")")
}

SUMMARY=()
if [[ $DO_PROJECTS -eq 1 ]]; then
  sync_pair "Directorio $(tilde "$SYNC_DIR")" "$SYNC_DIR" "$REMOTE_DIR" "$EXCL_DIR" "$R_RDIR"
fi

if [[ $DO_CLAUDE -eq 1 ]]; then
  for i in "${!CLAUDE_DIRS[@]}"; do
    _acct="${ACCT_LOCAL[$i]:-}"; [[ "$_acct" == *@* ]] || _acct=""
    sync_pair "Perfil Claude $(tilde "${CLAUDE_DIRS[$i]}")${_acct:+  ${C_D}($_acct)${C_0}}" \
      "${CLAUDE_DIRS[$i]}" "${REMOTE_CLAUDE[$i]}" "$EXCL_CLAUDE" "${R_RCL[$i]:-no}"
  done
fi

# --------------------------------------------------------- servidores MCP --
# El .claude.json de cada perfil NO se sincroniza: mezcla config con estado
# propio de cada maquina (machineID, onboarding, caches) y Claude lo reescribe
# todo el tiempo. Solo se compara la clave mcpServers, perfil por perfil, y se
# reporta la diferencia con el comando exacto para igualarla.
MCP_PY='
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("{}"); sys.exit()
print(json.dumps(d.get("mcpServers", {}), sort_keys=True))'

if [[ $DO_CLAUDE -eq 1 ]]; then
  if ! command -v python3 >/dev/null || [[ "$R_PY" != "ok" ]]; then
    say "Servidores MCP"
    warn "se necesita python3 en ambos equipos para compararlos; se omite"
  else
    MCP_DIFF=0
    for i in "${!CLAUDE_DIRS[@]}"; do
      c="${CLAUDE_DIRS[$i]}"
      _acct="${ACCT_LOCAL[$i]:-}"; [[ "$_acct" == *@* ]] || _acct=""
      say "Servidores MCP  $(tilde "$c")${_acct:+  ${C_D}($_acct)${C_0}}"
      if [[ "${R_RCL[$i]:-no}" != "yes" && $DRY_RUN -eq 1 ]]; then
        echo "  ${C_D}--   el perfil todavia no existe en $PEER_LABEL${C_0}"; continue
      fi
      LOCAL_MCP="$(python3 -c "$MCP_PY" "$(mcp_json_for "$c")" 2>/dev/null || echo '{}')"
      # El comando remoto corre en el HOME del otro equipo: la ruta relativa sirve.
      REMOTE_MCP="$(printf '%s\n' "$MCP_PY" | rsh "python3 - $(printf '%q' "$(mcp_json_for "${REMOTE_CLAUDE[$i]}")")" 2>/dev/null || echo '{}')"

      if [[ "$LOCAL_MCP" == "$REMOTE_MCP" ]]; then
        ok "identicos en ambos equipos ($(python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])))' "$LOCAL_MCP"))"
      else
        MCP_DIFF=1
        python3 - "$LOCAL_MCP" "$REMOTE_MCP" "$ME" "$PEER_LABEL" "$(claude_cmd_for "$c")" <<'PYEOF'
import json, sys
loc  = json.loads(sys.argv[1]); rem = json.loads(sys.argv[2])
me, peer, cmd = sys.argv[3], sys.argv[4], sys.argv[5]
def report(missing, src, dst, srcdata):
    for name in sorted(missing):
        print(f"  \033[33mdif\033[0m  '{name}' esta en {src} pero no en {dst}")
        print(f"       para copiarlo, corre EN {dst}:")
        print(f"       {cmd} mcp add-json {name} '{json.dumps(srcdata[name])}' --scope user")
report(set(loc) - set(rem), me,   peer, loc)
report(set(rem) - set(loc), peer, me,   rem)
for name in sorted(set(loc) & set(rem)):
    if loc[name] != rem[name]:
        print(f"  \033[33mdif\033[0m  '{name}' esta configurado distinto en cada equipo")
        print(f"       {me}:   {json.dumps(loc[name])}")
        print(f"       {peer}: {json.dumps(rem[name])}")
PYEOF
      fi
    done
    [[ $MCP_DIFF -eq 0 ]] || warn "los MCP no se aplican solos a proposito: editarlos mientras Claude corre se pierde"
  fi
fi

# --------------------------------------------------- limpieza de respaldos --
# Cada corrida puede dejar ~/.claude-sync/conflicts/<fecha>/ en los dos
# equipos. Se borran las carpetas mas viejas que conflicts_days. La fecha se
# toma del NOMBRE (YYYYmmdd-HHMMSS), no del mtime, que cambia al escribir.
# Del otro lado manda su propio conflicts_days si lo tiene configurado; si no,
# el de este equipo. El mismo codigo corre local y remoto (sh POSIX).
PRUNE_SH='
[ "$days" -gt 0 ] 2>/dev/null || { echo "PRUNE=off"; exit 0; }
n=0; kb=0
if [ -d "$dir" ] && limit=$(date -d "-$days days" +%Y%m%d-%H%M%S 2>/dev/null); then
  for d in "$dir"/*; do
    b=${d##*/}
    case "$b" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]) ;; *) continue ;; esac
    [ -d "$d" ] || continue
    expr "$b" \< "$limit" >/dev/null || continue
    s=$(du -sk "$d" 2>/dev/null | cut -f1); kb=$((kb + ${s:-0})); n=$((n + 1))
    [ "$mode" = dry ] || rm -rf -- "$d"
  done
fi
echo "PRUNE=$n $kb $days"'

prune_report() {  # prune_report <donde> <salida de PRUNE_SH>
  local line n kb d
  line="$(printf '%s\n' "$2" | sed -n 's/^PRUNE=//p')"
  [[ "$line" == off ]] && { echo "  ${C_D}--   $1: se conservan para siempre${C_0}"; return; }
  read -r n kb d <<< "$line"
  if [[ -z "$n" ]]; then warn "$1: no se pudo revisar"
  elif [[ "$n" -eq 0 ]]; then echo "  ${C_D}--   $1: nada de mas de $d dias${C_0}"
  elif [[ $DRY_RUN -eq 1 ]]; then ok "$1: se borrarian $n respaldo(s) de mas de $d dias ($(numfmt --to=iec $((kb * 1024))))"
  else ok "$1: $n respaldo(s) de mas de $d dias borrado(s) ($(numfmt --to=iec $((kb * 1024))) liberados)"
  fi
}

say "Respaldos de archivos sobrescritos"
PRUNE_MODE=run; [[ $DRY_RUN -eq 1 ]] && PRUNE_MODE=dry
prune_report "$ME" "$(dir="$STATE_DIR/conflicts" days="$KEEP_DAYS" mode="$PRUNE_MODE" sh -c "$PRUNE_SH")"
# Va por stdin a `sh -s` para no depender del shell de login del otro lado
# (en zsh, un glob sin resultados aborta el comando).
prune_report "$PEER_LABEL" "$(printf '%s\n' \
  'dir="$HOME/.claude-sync/conflicts"' \
  "days=\$(sed -n 's/^conflicts_days=//p' \"\$HOME/.claude-sync/config\" 2>/dev/null)" \
  "days=\${days:-$KEEP_DAYS}; mode=$PRUNE_MODE" \
  "$PRUNE_SH" | rsh 'sh -s' 2>/dev/null)"

# ------------------------------------------------------------------ cierre --
# Conserva los ultimos 30 logs.
ls -1t "$LOG_DIR"/sync-*.log 2>/dev/null | tail -n +31 | xargs -r rm -f

echo
if [[ $DRY_RUN -eq 1 ]]; then
  say "Simulacion: ${TOTAL_UP} subiria(n), ${TOTAL_DOWN} bajaria(n)"
else
  say "Listo: ${C_G}${TOTAL_UP}${C_0} subido(s), ${C_G}${TOTAL_DOWN}${C_0} bajado(s)"
fi
[[ ${#SUMMARY[@]} -eq 0 ]] || printf '%s\n' "${SUMMARY[@]}"
CONFLICT_DIR="$STATE_DIR/conflicts/$TS"
if [[ -d "$CONFLICT_DIR" ]]; then
  warn "se sobrescribieron archivos; las versiones previas quedaron en $CONFLICT_DIR"
fi
echo "  ${C_D}log: $LOG_FILE${C_0}"
exit $FAILED
