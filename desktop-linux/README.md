# Perfiles para la app de escritorio de Claude (Linux)

Complemento de claude-sync para quien usa **varias cuentas** de Claude (por
ejemplo, personal y trabajo) y también la **app de escritorio**. En la
terminal, cada cuenta es una carpeta de Claude Code (`CLAUDE_CONFIG_DIR`, ver
el README principal). Esto hace lo mismo con la app: una entrada en el menú
por perfil, cada una con su propio login, y las dos abiertas a la vez.

Probado con el paquete `claude-desktop` en KDE Plasma (Wayland). Debería
funcionar en cualquier escritorio que use `xdg-open` y systemd de usuario.

## Qué resuelve

La app guarda todo (login, chats, MCP de la app, Cowork) en
`~/.config/Claude`. Al ser una app Electron se le puede indicar otra carpeta, y
su pestaña **Code** respeta `CLAUDE_CONFIG_DIR` igual que la terminal:

| | App predeterminada | Perfil `work` |
|---|---|---|
| Datos de la app | `~/.config/Claude` | `~/.config/Claude-work` |
| Pestaña Code | `~/.claude` | `~/.claude-work` (las mismas sesiones que en la terminal) |
| Se abre con | la entrada "Claude" de siempre | `claude-desktop-profile work` |

### El problema del login

Al iniciar sesión, la app abre el navegador y el navegador devuelve el
resultado con un enlace `claude://`. El navegador **no elige** a qué app
mandarlo: llama a `xdg-open`, que tiene **un único destino** para `claude://`,
y ese destino es la app predeterminada. Así, el login de un perfil termina en
la ventana de otro.

Además, la app **se vuelve a registrar como destino** al arrancar y cada vez
que regenera sus entradas del menú, así que cambiarlo una vez no alcanza.

### La solución

```
navegador → xdg-open claude://… → claude-url-router
     ├─ ninguna app abierta  → la predeterminada
     ├─ una sola abierta     → esa
     └─ varias               → pregunta en cuál

la app re-registra el destino → systemd lo detecta → claude-url-router-guard lo restaura
```

- `claude-url-router` es el destino de `claude://`. Reconoce cada app abierta
  por la carpeta de datos con la que se lanzó.
- `claude-url-router.path` (systemd de usuario) vigila
  `~/.config/mimeapps.list` y, si la app se re-registra, vuelve a poner el
  repartidor en el acto.

En la práctica: para el login de un perfil basta con tener abierta solo esa
app; si hay varias abiertas, se elige en un diálogo.

## Instalación

Requisitos: la app (`claude-desktop` en el `PATH`), `xdg-utils`, systemd de
usuario y `zenity` o `kdialog` para el diálogo. `~/.local/bin` tiene que estar
en el `PATH` de la sesión gráfica.

```bash
./install.sh work "Claude (Trabajo)"
```

Agrega "Claude (Trabajo)" al menú, instala el repartidor y activa el guardián.
Se repite por cada perfil. La entrada "Claude" original sigue abriendo la app
predeterminada.

Después: abrir "Claude (Trabajo)", iniciar sesión con esa cuenta y revisar que
la pestaña Code muestre las sesiones de `~/.claude-work`.

| Comando | Qué hace |
|---|---|
| `./install.sh <perfil> ["Nombre"]` | Agrega un perfil al menú (y el repartidor) |
| `./install.sh --router` | Solo repartidor y guardián |
| `./install.sh --uninstall <perfil>` | Quita la entrada del perfil (no borra sus datos) |
| `./install.sh --uninstall-router` | Quita repartidor y guardián, y devuelve `claude://` a la app |

## Archivos

| Archivo | Para qué |
|---|---|
| `bin/claude-desktop-profile` | Abre la app con un perfil: `claude-desktop-profile <perfil> [url]` |
| `bin/claude-url-router` | Destino de `claude://`: reparte entre las apps abiertas |
| `bin/claude-url-router-guard` | Vuelve a poner el repartidor si la app lo pisó |
| `install.sh` | Instala lo anterior más la entrada del menú y las unidades de systemd |

## Diagnóstico

```bash
xdg-mime query default x-scheme-handler/claude   # debe ser claude-router.desktop
CLAUDE_ROUTER_DRY=1 claude-url-router claude://test   # qué decidiría ahora
journalctl --user -t claude-url-router            # cuándo restauró el destino el guardián
```

## Limitaciones

- Las ventanas de todos los perfiles comparten ícono en el dock: Electron les
  da el mismo identificador de ventana.
- La carpeta de datos de la app (`~/.config/Claude*`) es de cada equipo y no la
  sincroniza claude-sync; los chats viven en la nube, así que no hace falta.
- macOS y Windows usan otro mecanismo para `claude://`; esto es solo para
  Linux.
