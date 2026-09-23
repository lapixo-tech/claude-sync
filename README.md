# claude-sync

Sincronización bidireccional de `/home/lapi/Projects` y de la configuración de
Claude Code entre **KTULU** (PC, WSL2) y **tux-alatini** (notebook), sobre SSH.

## Uso

```bash
claude-sync -n      # simulación: muestra qué haría, sin tocar nada
claude-sync         # sincroniza en ambos sentidos
claude-sync -h      # ayuda completa
claude-sync 10.65.20.57        # sincronizar con el peer en otra IP (queda recordada)
claude-sync 10.65.20.10:2222   # IP y puerto
```

El mismo comando corre en los dos equipos: detecta el `hostname` y resuelve
solo cuál es el peer y por qué puerto llegarle.

## IP de destino

La IP del otro equipo se puede indicar al ejecutar (como argumento o con
`--to IP[:PUERTO]`, y el puerto también con `-p`). **Queda recordada** en
`~/.claude-sync/peer` y las corridas siguientes la usan sin tener que volver a
escribirla.

Orden de prioridad:

1. La IP indicada en el comando.
2. La última IP con la que la sincronización conectó bien.
3. La predeterminada según el hostname de este equipo (o `~/.claude-sync/config`).

Junto con la IP se guarda el **hostname que respondió**. En cada corrida se
compara con el de la vez anterior:

- Si se usa la IP recordada y del otro lado responde **otro equipo** (por
  ejemplo, DHCP le dio esa IP a otra máquina), el script **aborta antes de
  tocar nada** y pide indicar la IP correcta.
- Si se indica una IP nueva y responde un equipo distinto al recordado, pide
  confirmación (con `-y` avisa y sigue) y lo recuerda como nuevo peer.
- Si la IP apunta a este mismo equipo, aborta.

La IP solo se recuerda cuando la conexión se valida; un destino que no
responde no reemplaza al anterior. `--dry-run` también la recuerda.

```bash
claude-sync --show     # qué destino está recordado
claude-sync --forget   # olvidarlo y volver al predeterminado
```

`~/.claude-sync/peer` es estado propio de cada equipo y no se sincroniza.

| Opción | Qué hace |
|---|---|
| `-n`, `--dry-run` | Simula, no escribe |
| `-v`, `--verbose` | Lista archivo por archivo |
| `--projects` | Solo `~/Projects` |
| `--claude` | Solo `~/.claude` |
| `--push` / `--pull` | Un solo sentido |
| `-y`, `--yes` | Sin preguntas (para cron) |
| `IP[:PUERTO]`, `-t`, `--to` | Destino; queda recordado |
| `-p`, `--port` | Puerto SSH del peer |
| `--show` / `--forget` | Ver / olvidar el destino recordado |

## Cómo resuelve los conflictos

**Gana el archivo con `mtime` más reciente, sin importar en qué equipo se editó.**

Se corre `rsync --update` en las dos direcciones. En cada pasada rsync saltea
los archivos que en el destino son más nuevos, así que al terminar los dos
equipos tienen la versión más reciente de cada archivo.

Garantías:

- **No se propagan borrados** (sin `--delete`). Nunca se pierde información.
  Contrapartida: un archivo que borres reaparece desde el otro equipo en la
  próxima corrida. Para eliminarlo de verdad, borralo en los dos lados.
- **Todo lo que se sobrescribe queda respaldado** en
  `~/.claude-sync/conflicts/<fecha>/` del equipo que recibió el cambio.
- El script **aborta si los relojes difieren más de 120 s**, porque toda la
  lógica depende de `mtime`.

⚠️ **Si editás el mismo archivo en los dos equipos sin sincronizar en el
medio, la versión más vieja se pierde** (queda en `conflicts/`). No hay merge
de contenido: la unidad de resolución es el archivo entero.

## Qué se sincroniza

**`/home/lapi/Projects`** completo, salvo lo regenerable (ver
`exclude-projects.txt`): `node_modules/`, `.venv/`, `__pycache__/`, `dist/`,
`build/`, `.git/`, temporales.

**`~/.claude`**, solo la parte que es tu entorno de trabajo (ver
`exclude-claude.txt`):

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
| `cache/` `image-cache/` `paste-cache/` `file-history/` `downloads/` `backups/` | Regenerable (~65 MB solo en `downloads/`) |
| `plugins/` | Instalaciones locales atadas a `~/.claude.json` |

⚠️ `settings.json` se copia **entero**, no se hace merge. Si preferís que el
modelo o el tema sean distintos en cada equipo, agregá `settings.json` a
`exclude-claude.txt`.

### Servidores MCP

`~/.claude.json` **no** se sincroniza: mezcla configuración con estado propio
de cada máquina (`machineID`, onboarding, caches) y Claude lo reescribe
constantemente, así que copiarlo rompería cosas.

En su lugar el script **compara la clave `mcpServers`** y, si difiere, imprime
el comando `claude mcp add-json ...` exacto para igualarlos. Se reporta en vez
de aplicarse porque editar ese archivo mientras Claude corre se pierde.

## Requisitos de red

| Sentido | Estado |
|---|---|
| KTULU → notebook | Funciona (SSH directo al `10.65.20.101:22`) |
| notebook → KTULU | Necesita los dos pasos de setup de abajo |

WSL2 usa red NAT: su IP (`172.19.x.x`) no es alcanzable desde la LAN. Para
poder lanzar la sincronización *desde el notebook* hay que publicar un sshd de
WSL en la IP LAN de Windows.

```
notebook  ->  10.65.20.10:2222 (Windows)  ->  127.0.0.1:2222  ->  WSL sshd
```

El salto a `127.0.0.1` aprovecha el `localhostForwarding` que WSL2 ya hace
solo, así que la regla **no se rompe** cuando WSL cambia de IP interna al
reiniciar.

### Setup (una sola vez)

**Paso 1** — en WSL, pide sudo:

```bash
~/Projects/.sync/setup-wsl-ssh.sh
```

**Paso 2** — en Windows, PowerShell **como Administrador**:

```powershell
powershell -ExecutionPolicy Bypass -File \\wsl$\Ubuntu\home\lapi\Projects\.sync\setup-windows-portproxy.ps1
```

**Verificación** — desde el notebook:

```bash
ssh -p 2222 lapi@10.65.20.10 hostname     # debe responder: KTULU
claude-sync -n
```

Notas:

- Se usa el puerto **2222** para no chocar con un OpenSSH Server de Windows en
  el 22.
- Se eligió `netsh portproxy` en vez de `networkingMode=mirrored` porque este
  equipo tiene OpenVPN, Tailscale y varios switches Hyper-V, y el modo
  espejado suele romper ese tipo de configuraciones.
- **WSL tiene que estar corriendo** en Windows para que responda. Si está
  apagado: abrir una terminal WSL, o `wsl.exe -d Ubuntu -- true`.
- Hay que volver a correr el Paso 2 si cambia la IP LAN de Windows.

### Instalar el comando en el notebook

El script se sincroniza solo (vive dentro de `Projects/`), pero el atajo hay
que crearlo una vez en cada equipo:

```bash
mkdir -p ~/.local/bin && ln -sf ~/Projects/.sync/claude-sync.sh ~/.local/bin/claude-sync
# si ~/.local/bin no está en el PATH:
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc
```

## Archivos

| Archivo | Para qué |
|---|---|
| `claude-sync.sh` | El sincronizador |
| `exclude-projects.txt` | Qué ignorar de `~/Projects` |
| `exclude-claude.txt` | Qué ignorar de `~/.claude` |
| `setup-wsl-ssh.sh` | Paso 1: sshd dentro de WSL |
| `setup-windows-portproxy.ps1` | Paso 2: publicar ese sshd en la LAN |

Estado en runtime (fuera de `Projects`, no se sincroniza):

```
~/.claude-sync/
├── config             # opcional: pisa host/puerto predeterminado del peer
├── peer               # último destino validado (IP, puerto, hostname)
├── lock               # evita corridas simultáneas
├── logs/              # últimas 30 corridas
└── conflicts/<fecha>/ # versiones sobrescritas, por si hay que recuperarlas
```

## Problemas comunes

**`no se pudo conectar`** → el otro equipo está apagado, o (desde el notebook)
WSL no está corriendo en Windows.

**`ahora responde 'X', pero la ultima vez era 'Y'`** → la IP recordada ya no
es del peer. Indicar la nueva: `claude-sync <IP>`.

**`los relojes difieren en Ns`** → `sudo timedatectl set-ntp true` en ambos.

**`hay otra sincronización corriendo`** → si quedó colgada:
`rm ~/.claude-sync/lock.remote` en el peer.

**`fallo ... (rsync rc=N)`** → el detalle completo queda siempre en
`~/.claude-sync/logs/`. Los códigos que más aparecen:

| rc | Qué pasó |
|---|---|
| 11 | No pudo abrir un archivo. Si menciona `exclude-*.txt`, el script no encontró su propio directorio |
| 20 | Interrumpido (Ctrl-C o se cortó la sesión) |
| 23 | Algunos archivos no se transfirieron (permisos) |
| 24 | Un archivo desapareció durante la copia. **No es error**, pasa cuando Claude escribe mientras se sincroniza |
| 255 | Se cayó el SSH a mitad de camino. Reintentar |

**Sesiones de Claude activas** → el script avisa si hay un Claude corriendo en
el otro equipo. Una sesión viva reescribe su transcript, y con "gana el más
nuevo" las dos versiones pueden pisarse. Conviene cerrar Claude antes de
sincronizar `~/.claude`, o usar `claude-sync --projects`.
