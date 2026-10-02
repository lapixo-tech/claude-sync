# claude-sync

Sincronización bidireccional entre **dos equipos Linux** de:

- un **directorio de trabajo** a elección (por ejemplo `~/Projects`), y
- la **configuración y sesiones de Claude Code** (`~/.claude`), lo que permite
  hacer `/resume` en un equipo de una sesión iniciada en el otro.

Funciona con `rsync` sobre SSH, sin servicios ni demonios: se ejecuta a mano (o
desde cron) en cualquiera de los dos equipos.

> Por ahora solo Linux (incluido WSL2). macOS y Windows quedan para una
> revisión posterior.

## Instalación

Requisitos en **los dos** equipos: `bash` 4+, `rsync`, `ssh`, `flock`
(util-linux) y `python3` (opcional, solo para comparar servidores MCP).

```bash
git clone git@github.com:lapixo-tech/claude-sync.git ~/.local/share/claude-sync
mkdir -p ~/.local/bin
ln -sf ~/.local/share/claude-sync/claude-sync.sh ~/.local/bin/claude-sync
# si ~/.local/bin no está en el PATH:
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc
```

El clon puede estar en cualquier lado; los archivos de exclusión se buscan al
lado del script real (el symlink se resuelve).

Cada equipo tiene que poder entrar al otro por SSH **con clave, sin
contraseña**:

```bash
ssh-copy-id usuario@IP-DEL-OTRO-EQUIPO
```

## Primera vez

```bash
claude-sync --init
```

El asistente pregunta:

1. **Directorio a sincronizar**: propone `~/Projects` si existe.
2. **IP del otro equipo**: `IP` o `IP:PUERTO`.
3. **Usuario SSH** en el otro equipo: por defecto, el actual.
4. Qué **perfiles de Claude Code** se sincronizan: detecta `~/.claude` y
   cualquier `~/.claude-*` con configuración de Claude (ver *Varias cuentas*).
5. Cuántos **días se conservan los respaldos** de archivos sobrescritos.

Guarda las respuestas y termina con una **simulación** de la primera
sincronización: verifica la conexión y muestra qué se transferiría, sin copiar
nada. Si todo se ve bien, se corre `claude-sync`.

Lo mismo sin asistente (para scripts):

```bash
claude-sync --dir ~/Projects 192.168.1.20 -n
```

Si se ejecuta `claude-sync` sin haberlo configurado, el asistente se abre solo.
En el otro equipo se hace lo mismo, apuntando a la IP de este.

## Uso diario

```bash
claude-sync -n          # muestra la configuración vigente y qué pasaría
claude-sync             # sincroniza en ambos sentidos
claude-sync --config    # solo muestra la configuración vigente
claude-sync 192.168.1.35  # el otro equipo cambió de IP (queda recordada)
```

`--config` (y el comienzo de cada `-n`) muestra de dónde sale cada valor:

```
==> Configuracion vigente  ~/.claude-sync/config
  este equipo     ktulu  (usuario lapi)
  directorio      ~/Projects                               config
    en el otro    ~/Projects                               misma ruta
  Claude Code     ~/.claude                                se sincroniza
    en el otro    ~/.claude
  otro equipo     lapi@10.65.20.101:22                     config
    identidad     tux-alatini                              validado 2026-09-23 09:24
  exclusiones     ~/Projects/.sync/exclude-projects.txt
                  ~/Projects/.sync/exclude-claude.txt
  respaldos       se borran a los 30 dias                  predeterminado
  sentido         ambos
```

### Opciones

| Opción | Qué hace |
|---|---|
| `--init` | Asistente de configuración + simulación |
| `--config` (`--show`) | Muestra la configuración vigente y sale |
| `-d`, `--dir DIR` | Directorio a sincronizar (queda recordado) |
| `IP[:PUERTO]`, `-t`, `--to` | Otro equipo (queda recordado) |
| `-p`, `--port` | Puerto SSH del otro equipo |
| `-u`, `--user` | Usuario SSH del otro equipo |
| `--keep-days DIAS` | Días que se conservan los respaldos (`0` = siempre); queda recordado |
| `--profiles LISTA` | Perfiles de Claude, separados por `:` (queda recordado) |
| `--forget` | Olvida el equipo recordado |
| `-n`, `--dry-run` | Muestra la configuración y simula, no escribe |
| `-v`, `--verbose` | Lista archivo por archivo |
| `--projects` | Solo el directorio configurado |
| `--claude` | Solo los perfiles de Claude Code |
| `--push` / `--pull` | Un solo sentido |
| `-y`, `--yes` | Sin preguntas (para cron) |

## Configuración

Vive en `~/.claude-sync/config`, un archivo `clave=valor` que el script lee
**sin ejecutarlo**. Se puede editar a mano:

| Clave | Qué es | Por defecto |
|---|---|---|
| `sync_dir` | Directorio a sincronizar (ruta absoluta) | — (obligatorio) |
| `peer_dir` | Ruta en el otro equipo, si no es la misma | la misma ruta |
| `sync_claude` | `yes` / `no` | `yes` |
| `claude_dirs` | Perfiles de Claude Code, separados por `:` | `~/.claude` |
| `conflicts_days` | Días que se conservan los respaldos (`0` = para siempre) | `30` |
| `peer_user` | Usuario SSH en el otro equipo | usuario actual |
| `peer_host`, `peer_port` | Último destino que funcionó | — |
| `peer_name`, `peer_ok` | Hostname validado y cuándo (lo escribe el script) | — |

La ubicación de todo el estado se puede cambiar con la variable
`CLAUDE_SYNC_HOME`.

**Misma ruta en los dos equipos.** Lo que está bajo tu `$HOME` se ubica
relativo al `$HOME` del otro equipo, así que `~/Projects` funciona aunque el
usuario se llame distinto en cada máquina. Fuera de `$HOME` se usa la misma
ruta absoluta. Si en el otro equipo el directorio no existe, se crea en la
primera sincronización real.

No se permite sincronizar `/` ni el `$HOME` entero, ni un directorio que se
superponga con `~/.claude` o `~/.claude-sync`.

**Actualización desde v1.0 / v1.1:** la configuración anterior (IP recordada
en `~/.claude-sync/peer` y `~/Projects` fijo) se migra sola la primera vez;
los originales quedan como `*.v1`. En un equipo sin nada recordado, la primera
ejecución abre el asistente.

## Varias cuentas de Claude Code (perfiles)

Claude Code guarda todo (login, sesiones, ajustes) en una carpeta: `~/.claude`
por defecto, u otra si se define `CLAUDE_CONFIG_DIR`. Con una carpeta por
cuenta se pueden usar dos cuentas a la vez sin que se mezclen, por ejemplo
personal y trabajo:

```bash
# en ~/.bashrc o ~/.zshrc
claude()      { env -u CLAUDE_CONFIG_DIR claude "$@"; }                    # personal: ~/.claude
claude-work() { CLAUDE_CONFIG_DIR="$HOME/.claude-work" command claude "$@"; }  # trabajo
```

⚠️ Para el perfil por defecto hay que **quitar** la variable, no apuntarla a
`~/.claude`: si está definida, Claude Code guarda `.claude.json` dentro de la
carpeta en vez de en `~/.claude.json`, y el perfil arranca como uno nuevo.

claude-sync sincroniza **cada perfil solo con la misma carpeta del otro
equipo, nunca entre perfiles**:

```bash
claude-sync --profiles '~/.claude:~/.claude-work' -n
```

```
                 este equipo                   otro equipo
personal     ~/.claude        <------>     ~/.claude
trabajo      ~/.claude-work   <------>     ~/.claude-work
```

- El login (`.credentials.json`) y `.claude.json` no viajan: se hace
  `/login` una vez por perfil en cada equipo.
- Los MCP se comparan perfil por perfil; el comando sugerido ya incluye el
  `CLAUDE_CONFIG_DIR` que corresponde.
- Los plugins, skills y políticas que claude.ai baja para cada cuenta
  (`plugins/`, `skills/synced/`, `policy-limits.json`) tampoco viajan: cada
  equipo los descarga al hacer login.

### Compartir skills, agents y MCP entre perfiles

No se copia de un perfil al otro: se arma **una fuente común** que los dos
perfiles usan. Lo más simple es un plugin de Claude Code dentro del directorio
sincronizado, enlazado desde el `skills/` de cada perfil:

```bash
claude plugin init claude-shared            # crea la estructura
mv ~/.claude/skills/claude-shared ~/Projects/claude-shared
ln -s ../../Projects/claude-shared ~/.claude/skills/claude-shared
ln -s ../../Projects/claude-shared ~/.claude-work/skills/claude-shared
```

Claude Code carga como plugin cualquier carpeta de `skills/` que tenga
`.claude-plugin/plugin.json` (`claude plugin list` lo muestra como
`claude-shared@skills-dir`). Lo que se agrega ahí aparece en los dos perfiles y
viaja entre equipos con el directorio. Usá enlaces **relativos**, así
funcionan aunque el usuario se llame distinto en cada equipo.

Los MCP que dan acceso a datos de una sola cuenta (por ejemplo, sistemas de la
empresa) conviene definirlos solo en ese perfil.

### La app de escritorio

Para tener también la app de escritorio separada por perfil en Linux (una
entrada en el menú por cuenta, las dos abiertas a la vez, y el login de cada
una en su ventana), ver [`desktop-linux/`](desktop-linux/README.md).

## IP del otro equipo y validación de identidad

La IP indicada por comando se usa y **queda recordada**; sin indicarla se usa
la última que funcionó. Junto con la IP se guarda el **hostname que
respondió**, y en cada corrida se compara:

- Si se usa la IP recordada y responde **otro equipo** (por ejemplo, DHCP le
  dio esa IP a otra máquina), el script **aborta antes de tocar nada** y pide
  indicar la IP correcta.
- Si se indica una IP nueva y responde un equipo distinto al recordado, pide
  confirmación (con `-y` avisa y sigue) y lo recuerda como el nuevo.
- Si la IP apunta a este mismo equipo, aborta.

Solo se recuerda un destino después de validar la conexión: uno que no
responde no reemplaza al anterior.

## Cómo resuelve los conflictos

**Gana el archivo con `mtime` más reciente, sin importar en qué equipo se editó.**

Se corre `rsync --update` en las dos direcciones. En cada pasada rsync saltea
los archivos que en el destino son más nuevos, así que al terminar los dos
equipos tienen la versión más reciente de cada archivo.

- **No se propagan borrados** (sin `--delete`). Nunca se pierde información.
  Contrapartida: un archivo que borres reaparece desde el otro equipo en la
  próxima corrida. Para eliminarlo de verdad, borralo en los dos lados.
- **Todo lo que se sobrescribe queda respaldado** en
  `~/.claude-sync/conflicts/<fecha>/` del equipo que recibió el cambio.
  Esos respaldos se borran solos pasados `conflicts_days` días (30 por
  defecto; `0` los conserva para siempre). La limpieza se hace en los dos
  equipos en cada corrida: en el otro equipo manda su propio
  `conflicts_days` si lo tiene configurado. Con `-n` se muestra qué se
  borraría, sin borrar.
- El script **aborta si los relojes difieren más de 120 s**, porque toda la
  lógica depende de `mtime`.

⚠️ **Si editás el mismo archivo en los dos equipos sin sincronizar en el
medio, la versión más vieja se pierde** (queda en `conflicts/`). No hay merge
de contenido: la unidad de resolución es el archivo entero.

## Qué se sincroniza

**El directorio configurado** completo, salvo lo regenerable
(`exclude-projects.txt`): `node_modules/`, `.venv/`, `__pycache__/`, `dist/`,
`build/`, `.git/`, temporales.

**Cada perfil de Claude** (`~/.claude` y los que se agreguen), solo la parte que es tu entorno de trabajo
(`exclude-claude.txt`):

| Se sincroniza | Por qué |
|---|---|
| `projects/` | Transcripts de sesión y memoria → permite `/resume` cruzado |
| `plans/` | Planes de plan mode |
| `agents/` `commands/` `skills/` `hooks/` | Personalizaciones |
| `settings.json` `settings.local.json` | Config y allowlist de permisos |

| NO se sincroniza | Por qué |
|---|---|
| `.credentials.json` | Token OAuth propio de cada equipo; pisarlo desloguea el otro |
| `history.jsonl` | Ambos equipos le hacen append; "gana el más nuevo" perdería entradas |
| `sessions/` `session-env/` `shell-snapshots/` `tasks/` | Estado de la sesión en curso |
| `cache/` `image-cache/` `paste-cache/` `file-history/` `downloads/` `backups/` | Regenerable |
| `plugins/` `skills/synced/` | Instalaciones locales, o lo que claude.ai baja para cada cuenta |
| `.claude.json` `state/` `policy-limits.json` `remote-settings.json` | Estado propio del equipo y de la cuenta (dentro del perfil cuando se usa `CLAUDE_CONFIG_DIR`) |

Para personalizar las exclusiones sin tocar el repo, copiá el archivo a
`~/.claude-sync/exclude-projects.txt` o `~/.claude-sync/exclude-claude.txt`:
si existe, se usa ese.

⚠️ `settings.json` se copia **entero**, no se hace merge. Si preferís que el
modelo o el tema sean distintos en cada equipo, agregá `settings.json` a las
exclusiones de Claude.

### Servidores MCP

`~/.claude.json` **no** se sincroniza: mezcla configuración con estado propio
de cada máquina (`machineID`, onboarding, caches) y Claude lo reescribe
constantemente.

En su lugar el script **compara la clave `mcpServers`** y, si difiere, imprime
el comando `claude mcp add-json ...` exacto para igualarlos. Requiere
`python3` en ambos equipos; si falta, se omite.

## Caso particular: un equipo con WSL2

WSL2 usa red NAT: su IP interna no es alcanzable desde la LAN. Para que el
**otro** equipo pueda iniciar la sincronización hacia WSL hay que publicar un
sshd de WSL en la IP LAN de Windows:

```
otro equipo  ->  IP-Windows:2222  ->  127.0.0.1:2222  ->  sshd de WSL
```

1. En WSL (pide sudo): `./setup-wsl-ssh.sh`
2. En Windows, PowerShell **como Administrador**:
   `setup-windows-portproxy.ps1` (hoy tiene la subred `10.65.20.0/24` fija;
   ajustarla a la red propia).
3. Desde el otro equipo: `claude-sync --init` con `IP-Windows:2222`.

WSL tiene que estar corriendo para que responda. En sentido contrario (de WSL
hacia el otro equipo) no hace falta nada de esto.

## Archivos

| Archivo | Para qué |
|---|---|
| `claude-sync.sh` | El sincronizador |
| `exclude-projects.txt` | Qué ignorar del directorio sincronizado |
| `exclude-claude.txt` | Qué ignorar de `~/.claude` |
| `setup-wsl-ssh.sh` | Solo WSL2: sshd dentro de WSL |
| `setup-windows-portproxy.ps1` | Solo WSL2: publicar ese sshd en la LAN |
| `desktop-linux/` | Perfiles para la app de escritorio en Linux ([README](desktop-linux/README.md)) |

Estado en runtime (propio de cada equipo, no se sincroniza):

```
~/.claude-sync/
├── config             # configuración (claude-sync --config)
├── lock               # evita corridas simultáneas
├── logs/              # últimas 30 corridas
└── conflicts/<fecha>/ # versiones sobrescritas; se borran a los conflicts_days días
```

## Problemas comunes

**`claude-sync todavia no esta configurado`** → `claude-sync --init`.

**`no se pudo conectar`** → el otro equipo está apagado, el sshd no escucha, o
falta autorizar la clave: `ssh-copy-id -p PUERTO usuario@IP`.

**`ahora responde 'X', pero la ultima vez era 'Y'`** → la IP recordada ya no
es la del otro equipo. Indicar la nueva: `claude-sync <IP>`.

**`los relojes difieren en Ns`** → `sudo timedatectl set-ntp true` en ambos.

**`hay otra sincronizacion corriendo`** → si quedó colgada:
`rm ~/.claude-sync/lock.remote` en el otro equipo.

**`fallo ... (rsync rc=N)`** → el detalle completo queda en
`~/.claude-sync/logs/`:

| rc | Qué pasó |
|---|---|
| 11 | No pudo abrir un archivo. Si menciona `exclude-*.txt`, el script no encontró su propio directorio |
| 20 | Interrumpido (Ctrl-C o se cortó la sesión) |
| 23 | Algunos archivos no se transfirieron (permisos) |
| 24 | Un archivo desapareció durante la copia. **No es error**, pasa cuando Claude escribe mientras se sincroniza |
| 255 | Se cayó el SSH a mitad de camino. Reintentar |

**Sesiones de Claude activas** → el script avisa si hay un Claude corriendo en
el otro equipo. Una sesión viva reescribe su transcript y, con "gana el más
nuevo", las dos versiones pueden pisarse. Conviene cerrar Claude antes de
sincronizar `~/.claude`, o usar `claude-sync --projects`.
