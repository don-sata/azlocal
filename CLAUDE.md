# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Qué es

**azlocal** es un dashboard local para consultar Azure (Application Insights, App Service / App Service Plan, Cosmos DB for MongoDB vCore y Service Bus) sin abrir el portal. Todo corre en la máquina del usuario: un servidor HTTP escrito en PowerShell puro sirve una SPA de un solo archivo y expone endpoints `/api/*` que envuelven llamadas a la CLI de Azure.

**Sin dependencias, sin build, sin gestor de paquetes, sin suite de tests.** No hay `npm install`, ni compilación, ni linter configurado. El único requisito externo es la CLI `az` con sesión activa.

## Comandos

```powershell
.\server.ps1              # levantar en http://localhost:8080/
.\server.ps1 -Port 9000   # puerto alternativo
.\start-azlocal.bat       # doble clic: levanta y abre el navegador
.\start-azlocal.bat 9000  # con puerto
./start-azlocal.sh        # Linux / macOS: lo mismo (requiere pwsh)
pwsh ./server.ps1         # Linux / macOS sin lanzador
az login                  # requisito previo: sin esto todos los endpoints devuelven ok:false
```

En VS Code, F5 usa `.vscode/launch.json` (extensión de PowerShell).

En Windows, si el listener falla por permisos, una sola vez como administrador (en Linux y macOS no hace falta: si falla, es el puerto ocupado):

```powershell
netsh http add urlacl url=http://localhost:8080/ user=$env:USERNAME
```

No hay hot reload: **cualquier cambio en `server.ps1` exige reiniciar el proceso**. Los cambios en `public/index.html` solo necesitan refrescar el navegador.

## Arquitectura

Tres piezas y nada más: [server.ps1](server.ps1) (servidor + rutas), [public/index.html](public/index.html) (UI completa, CSS y JS inline) y la CLI `az` como capa de autenticación.

### El loop es de un solo hilo

`$listener.GetContext()` bloquea y las peticiones se atienden **una por una**. Un `az` lento congela el dashboard entero mientras dura. Tenlo presente antes de agregar endpoints que hagan varias llamadas encadenadas a Azure; si en algún momento hace falta concurrencia, hay que rediseñar el loop (runspaces o `GetContextAsync`), no parchear el handler.

### Routing

`$routes` es un hashtable de **coincidencia exacta** de path a scriptblock, construido con la sintaxis `${function:Handle-X}`. Consecuencias prácticas:

- Las funciones `Handle-*` deben estar definidas **antes** del hashtable; `${function:...}` captura el valor en ese momento.
- No hay rutas con parámetros ni prefijos. `/api/foo/123` no matchea `/api/foo`.
- Todo path que no esté en `$routes` cae a `Serve-Static` sobre `public/`.

Para un endpoint nuevo: función `Handle-MiEndpoint` que reciba `$context` y responda con `Send-Json`, más su entrada en `$routes`.

### Contrato de las respuestas

Toda respuesta JSON lleva un booleano `ok` en la raíz. El frontend (`callApi` en index.html) colorea el resultado según `data.ok` y no según el código HTTP, así que **un handler que falle debe devolver `ok = $false` explícitamente**, no solo un 500. El patrón es `try { ... } catch { Send-Json $context @{ ok = $false; error = "$_" } 500 }`.

### Azure y secretos

No hay credenciales en el repo ni en el código. `Invoke-Az` invoca la CLI, y si `$LASTEXITCODE` no es 0 lanza excepción con el stderr completo — de ahí que cada handler envuelva su lógica en try/catch.

**Los tokens nunca se envían al navegador.** `Handle-TokenTest` pide un token y devuelve solo `expiresOn` y `tokenType`. Mantén esa regla en cualquier endpoint nuevo: el token se usa dentro del servidor para llamar a la API de Azure y lo que viaja al cliente son los datos, nunca el bearer.

Hay dos audiencias de token y una sola caché: `Get-AzToken -Resource` guarda uno por recurso en `$script:tokens`. `Get-AiToken` (Application Insights) y `Get-ArmToken` (`management.azure.com`, métricas de plataforma y listado de recursos) son envoltorios de esa función. Si agregas otra API, agrega otro envoltorio, no otra caché.

### Consultas a Application Insights

Tres reglas que no son negociables si tocas `/api/ai/*`:

**El token se cachea, no se pide por consulta.** `Get-AiToken` lo guarda en `$script:aiToken` hasta cinco minutos antes de que expire. Cada invocación de `az` cuesta 1–3 segundos de arranque de Python y el loop es de un solo hilo: pedirlo en cada panel congelaría el dashboard.

**Todas las consultas de una vista van en un solo `$batch`.** `Invoke-AiBatch` manda N consultas KQL en una única llamada HTTP a `api.applicationinsights.io/v1/$batch`. Un panel con once consultas cuesta una ida y vuelta, no once. Los errores llegan por consulta (`status` por ítem), así que una tarjeta rota no tumba el resto. **Las respuestas vuelven desordenadas**: el cliente mapea por el campo `id`, nunca por posición.

**La suscripción solo importa para descubrir recursos, no para consultarlos.** La API de consulta resuelve por `appId`, así que `/api/ai/overview` sirve DEV, QA y producción con el mismo token. `/api/ai/subs` solo lista suscripciones del **tenant de la sesión**: la API valida el token por tenant y mostrar las de otro solo produciría 403.

**El JSON de Azure se devuelve crudo.** `Handle-AiOverview` pega la respuesta tal cual dentro del sobre en vez de reserializarla. `ConvertFrom-Json` + `ConvertTo-Json` colapsa las tablas de una sola fila a objeto en vez de arreglo y rompe el frontend.

### Métricas de plataforma (App Service Plan / App Service)

`/api/asp/*` habla con ARM, no con Application Insights, y tiene sus propias reglas:

**Todo va por REST con el token ARM, nunca por `az monitor metrics list`.** Cada invocación de `az` cuesta 2–4 segundos; la API de métricas responde en 400–800 ms por recurso. `az` solo se usa para obtener el token.

**Una vista = un `/batch` de ARM.** `Invoke-ArmBatch` manda N sub-peticiones GET a `management.azure.com/batch` y devuelve el JSON crudo. Las respuestas llevan `name` y **vuelven desordenadas**: el cliente mapea por `name` (`plan`, `m:<sitio>`, `i:<sitio>`). Límite de 20 sub-peticiones, por eso `$aspMaxSitios = 8`. Las URL de las sub-peticiones deben empezar por `/subscriptions/`; cuidado con `"$var?api-version"` en PowerShell, que parsea `$var?` como nombre de variable — usa `"${var}?api-version"`.

**El listado de planes y sitios también es REST**, dos GET en un `/batch` (<1 s) en vez de `az webapp list` + `az appservice plan list` (6–7 s). Cacheado por suscripción en `$script:aspPlanes`; `Handle-AspOverview` resuelve los sitios del plan desde esa caché, así que un plan recién creado exige `?refresh=1`.

**Semántica de las métricas que no se ve en el código:** `CpuTime` del sitio son segundos acumulados por bin, no porcentaje (el cliente lo convierte con `CORES_SKU`); `MemoryPercentage` es del plan y lo comparten todos sus sitios; `TcpEstablished` y los contadores de sockets vienen siempre en 0 en planes Linux (por eso la cuarta tarjeta es de red); `HealthCheckStatus` viene vacío si el sitio no tiene `healthCheckPath`; los bins sin dato traen solo `timeStamp`, y la UI deja hueco en vez de pintar cero. Un sitio detenido reporta ceros, no ausencia de dato. `lastModifiedTimeUtc` llega sin la `Z` final.

**Cadencia propia.** La plataforma publica con 1–3 minutos de retraso; el auto-refresco de esta sección es `max(auto, 60 s)` (`INFRA_MIN_SEG`), no el del panel de AI.

El caso típico es un plan pequeño (por ejemplo **B1 Linux, una instancia, sin autoscale**) compartido por varios sitios. Eso es lo que hace relevante la memoria del plan por encima de cualquier otra métrica.

### Base de datos (Cosmos DB for MongoDB vCore) y Service Bus

`/api/mongo/overview` y `/api/sb/overview` siguen las mismas reglas que `/api/asp/*` (REST con el token ARM, **una vista = un `/batch`**, JSON crudo, el cliente mapea por `name`). `/api/datos/recursos` lista clústeres y namespaces de la suscripción en un `/batch` de dos GET, cacheado en `$script:datosRecursos`. `Resolve-Sub`, `Get-RangoArm` y `Send-Sobre` son los helpers compartidos: resolver la suscripción, traducir el rango a intervalo/ventana y pegar el batch crudo al sobre; úsalos en cualquier endpoint nuevo en vez de copiar el bloque. Lo que no se ve en el código:

- **MongoDB es `Microsoft.DocumentDB/mongoClusters` (vCore).** Expone diez métricas sin dimensiones (`CpuPercent`, `MemoryPercent`, `CommittedMemoryPercent`, `IOPS`, `StoragePercent`, `StorageUsed`, `NetworkBytesIngress/Egress`, `MongoRequestDurationMs`, `AutoscaleUtilizationPercent`); pedir cualquier otra da 400. **ARM no lista bases ni colecciones.** `CommittedMemoryPercent` supera 100 % con normalidad. `MongoRequestDurationMs` es el promedio del servidor y lo dominan las operaciones rápidas: las lentas están en `dependencies` con `type == "mongodb"` y `name = "<operación> <colección>"`, que es lo que alimenta la tabla de operaciones (consultas `mongo` y `mongo_total` del `$batch` de AI, sin filtro de ruido a propósito). `storage.sizeGb` se comporta como GiB y `StorageUsed` viene en bytes: el 14 % de `StoragePercent` solo cuadra con base 1024³, que es la que usa `bytes()`; no lo "corrijas" a 10⁹.
- **El GET del clúster trae `connectionString` (plantilla) y el usuario administrador.** `Handle-MongoOverview` los blanquea con `-replace` sobre el JSON crudo antes de responder. Mantén eso si agregas campos.
- **Service Bus tiene dos fuentes con semántica distinta.** `GET …/queues` devuelve contadores **en vivo** (`countDetails`, `sizeInBytes`, `accessedAt`); las métricas del namespace llegan con 1–3 min de retraso y se piden con `$filter=EntityName eq '*'` para partirlas por cola (en PowerShell el `$filter` va en comillas simples o escapado). Solo hay series de las colas con datos en el rango: ausencia es cero tráfico, no error. `accessedAt = 0001-01-01T00:00:00Z` es "nunca".
- **Los namespaces son Basic:** sin topics, `maxSizeInMegabytes` fijo en 1 024. Las dependencias `HTTP GET /<cola>` hacia `servicebus.windows.net` en AI son el poller de propiedades de la app, no tráfico; el envío/recepción AMQP no está instrumentado, así que el tráfico de colas sale solo de plataforma.
- **Cadencia:** las tres secciones de plataforma (infraestructura, base de datos, Service Bus) comparten el timer `max(auto, INFRA_MIN_SEG)`; la tabla de operaciones Mongo se refresca con el `$batch` de AI.

### La app monitoreada es Blazor Server con OpenTelemetry

Esto condiciona todo el KQL y no se deduce leyendo el código del monitor:

- `requests` mezcla páginas HTTP, invocaciones del `ComponentHub` (SignalR) y el websocket `GET /_blazor`, que dura toda la sesión. **Nunca calcules percentiles sobre `requests` sin filtrar**: da latencias de decenas de minutos.
- El ciclo de vida del circuito (`OnConnectedAsync` / `OnDisconnectedAsync`) se emite como dependencia **InProc**, no como request. `ConnectCircuit` / `StartCircuit` / `ResumeCircuit` sí están en `requests`.
- `dependencies` está dominado por pollers de background (en algunos ambientes, casi todo el volumen). El filtro de ruido los saca de los conteos, pero **jamás se aplica a la banda de fallas**: el poller de Service Bus y las llamadas que fallan comparten el mismo `name`. Las reglas coinciden por **subcadena**, no exacto, porque las colas se llaman distinto en cada ambiente (`cola-salida.dev` contra `prod.cola-salida`).
- El endpoint está expuesto a internet y recibe escaneo de bots que responde 302 en <1 ms. Los percentiles de página se calculan solo sobre 2xx.
- No hay sampling: `itemCount` es siempre 1, así que `count()` es exacto y no hace falta `sum(itemCount)`.

### Archivos estáticos

`Serve-Static` resuelve la ruta y compara el prefijo con `public/` resuelto para bloquear traversal (`403`). Los tipos MIME salen del hashtable `$mime`; **un archivo con extensión no listada se sirve como `application/octet-stream`**, así que al agregar assets nuevos hay que ampliar la tabla.

### Frontend

Vanilla puro: sin frameworks, sin bundler, sin archivos externos. CSS y JS viven inline en `index.html` y el tema oscuro está en variables CSS bajo `:root`. Al crecer, primero considera separar en `public/app.js` y `public/styles.css` (habría que ampliar `$mime` — ya cubre `.css` y `.js`) antes de introducir cualquier dependencia.

## Convenciones

- **`server.ps1` va en ASCII puro**: los comentarios y las cadenas evitan acentos y eñes a propósito ("Registrala", "mas abajo", "ESTATICOS") para no depender del codepage al ejecutarse en Windows PowerShell 5.1. Respétalo. `index.html` sí es UTF-8 con acentos normales.
- Texto visible al usuario y comentarios: **español latino neutral con tuteo** (`prueba`, `revisa`, `abre`), nunca voseo.
- Debe funcionar en **Windows PowerShell 5.1 y en PowerShell 7+ sobre Windows, Linux y macOS**. En `server.ps1`: rutas solo con `Join-Path`/`[IO.Path]` (nunca `\` a mano), nada de comandos exclusivos de un sistema, y lo que dependa del sistema se decide con `$PSVersionTable.PSEdition -eq 'Desktop' -or $IsWindows` (en 5.1 `$IsWindows` no existe). Lo propio de cada sistema va en los lanzadores (`start-azlocal.bat` / `start-azlocal.sh`). El `.sh` se guarda con LF (lo fija `.gitattributes`).

## Roadmap declarado en el README

Pendiente: tail de `traces` en vivo, debug de una transacción por `operation_Id` y consola KQL libre. Ya cubierto: overview de Application Insights, refresco automático, selectores de suscripción/recurso/rol, panel de infraestructura (App Service Plan y App Service), base de datos (Mongo vCore) y Service Bus.
