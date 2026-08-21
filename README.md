# Monitor

Dashboard local en PowerShell para consultar Azure (Application Insights y, más adelante, App Service / App Service Plan) sin abrir el portal.

## Requisitos

- **PowerShell** 5.1 o 7+.
- **Azure CLI** (`az`) instalada y con sesión activa:
  ```powershell
  az login
  ```
- Ninguna dependencia adicional. El servidor usa `System.Net.HttpListener` (integrado en .NET).

## Ejecutar

Desde la raíz del proyecto:

```powershell
.\server.ps1
```

Puerto personalizado:

```powershell
.\server.ps1 -Port 9000
```

O con doble clic, sin abrir una consola a mano:

```
start-monitor.bat                  puerto 8080 + abre el navegador
start-monitor.bat 9000             puerto alternativo
start-monitor.bat 9000 nobrowser   sin abrir el navegador
```

Luego abre en el navegador: <http://localhost:8080/>

Detén con `Ctrl+C`.

> Si el listener falla por permisos, ejecuta una vez como administrador:
> ```powershell
> netsh http add urlacl url=http://localhost:8080/ user=$env:USERNAME
> ```

## Estructura

```
monitor/
├── server.ps1          # Servidor HTTP + rutas /api/*
├── start-monitor.bat   # Doble clic: levanta el server + abre el navegador
├── public/
│   └── index.html      # Dashboard (sin frameworks)
├── .vscode/
│   └── launch.json     # F5 en VS Code
├── README.md
└── CLAUDE.md           # Contexto de arquitectura para Claude Code
```

## Endpoints actuales

| Ruta                  | Descripción                                                            |
|-----------------------|------------------------------------------------------------------------|
| `GET /api/health`     | Valida sesión de Azure (`az account show`). Devuelve user + suscripción. |
| `GET /api/token-test` | Solicita un token para `api.applicationinsights.io` (sin exponerlo).     |
| `GET /api/ai/subs`    | Suscripciones del tenant activo. Cacheado; `?refresh=1` lo vuelve a pedir. |
| `GET /api/ai/apps`    | Recursos de Application Insights de una suscripción (`?sub=<guid>`; la activa si se omite). Cacheado por suscripción. |
| `GET /api/ai/overview`| Panel de salud y fallas: 9 consultas KQL en una sola llamada al endpoint `$batch`. |

### `GET /api/ai/overview`

| Parámetro | Obligatorio | Valores                          | Descripción                                    |
|-----------|-------------|----------------------------------|------------------------------------------------|
| `app`     | sí          | GUID                             | AppId del recurso (el que devuelve `/api/ai/apps`). |
| `rango`   | no          | `1h`, `6h`, `24h` (def.), `7d`   | Se traduce a `timespan` ISO 8601 y al tamaño del bin. |
| `rol`     | no          | nombre                           | Filtra por `cloud_RoleName`.                    |
| `ruido`   | no          | reglas separadas por `\|`         | Subcadenas del `name` de la dependencia a excluir de los conteos de volumen. |

La respuesta lleva el sobre habitual (`ok`, `ms`, `rango`, …) y el campo `batch` con
el JSON crudo de Azure. **Las respuestas del batch vuelven desordenadas**: hay que
mapearlas por su campo `id`, nunca por posición.

No recibe la suscripción: la API de consulta resuelve el recurso por su `appId`, así que
funciona igual para DEV, QA y producción con un solo token.

## Ambientes

Nada está fijo en el código: suscripciones, recursos de Application Insights, planes de
App Service, clústeres de Mongo vCore y namespaces de Service Bus se descubren desde la
sesión activa de `az` y se eligen en los selectores.

El selector de suscripción solo lista las del **tenant de la sesión activa**. La API de
Application Insights valida el token por tenant, así que consultar otro exige
`az login --tenant <id>` primero.

## Agregar un endpoint nuevo

En `server.ps1`:

1. Crea una función `Handle-MiEndpoint` que reciba `$context` y responda con `Send-Json`.
2. Regístrala en el hashtable `$routes` con su path exacto.

Ejemplo mínimo:

```powershell
function Handle-Ping {
    param($context)
    Send-Json $context @{ ok = $true; pong = (Get-Date).ToString('o') }
}

$routes = @{
    '/api/health'     = ${function:Handle-Health}
    '/api/token-test' = ${function:Handle-TokenTest}
    '/api/ping'       = ${function:Handle-Ping}
}
```

## Panel de salud y fallas

La app monitoreada es **Blazor Server con OpenTelemetry**, y eso obliga a clasificar la
telemetría en vez de sumarla. Tres decisiones que explican lo que ves en pantalla:

- **`requests` mezcla tres cosas.** Páginas HTTP reales, invocaciones del `ComponentHub`
  por SignalR y el websocket `GET /_blazor`, que dura lo que dure la sesión del usuario.
  Un percentil sobre todo junto da latencias de decenas de minutos, así que se cuentan
  por separado.
- **Los percentiles de página solo miran 2xx.** El endpoint está expuesto a internet y
  recibe escaneo de bots (`/.env`, `/debug/…`) que responde 302 en menos de 1 ms.
- **El filtro de ruido nunca se aplica a la banda de fallas.** Los pollers de background
  copan el volumen de `dependencies`, pero el poller de Service Bus y las llamadas que
  fallan comparten nombre exacto: filtrarlas ahí escondería los errores.

El ciclo de vida del circuito Blazor (`OnConnectedAsync` / `OnDisconnectedAsync`) se emite
como dependencia InProc, **no** como request.

## Roadmap

- [x] Overview de Application Insights (requests, % fallas, latencia).
- [x] Refresco automático configurable.
- [x] Selector de recurso de Application Insights y de `cloud_RoleName`.
- [ ] Tail de `traces` en vivo con filtro por texto y severidad.
- [ ] Debug de una transacción end-to-end por `operation_Id`.
- [ ] Consola KQL libre con historial y exportación a CSV.
- [ ] Métricas de App Service Plan (CPU, memoria).
- [ ] Métricas de App Service (respuesta, errores).
- [ ] Selector de suscripción.
