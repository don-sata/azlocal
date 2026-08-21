param(
    [int]$Port = 8080
)

$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 puede negociar TLS 1.0 por defecto y la API de
# Application Insights lo rechaza. Forzamos TLS 1.2.
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$root      = Split-Path -Parent $MyInvocation.MyCommand.Path
$publicDir = Join-Path $root 'public'

$aiResource = 'https://api.applicationinsights.io'
$aiBatchUrl = 'https://api.applicationinsights.io/v1/$batch'

# Rango visible en la UI -> timespan ISO 8601 para la API + tamano del bin
# de la serie temporal.
$rangos = @{
    '1h'  = @{ timespan = 'PT1H';  bin = '2m'  }
    '6h'  = @{ timespan = 'PT6H';  bin = '10m' }
    '24h' = @{ timespan = 'PT24H'; bin = '30m' }
    '7d'  = @{ timespan = 'P7D';   bin = '3h'  }
}

# =========================================================================
# HELPERS
# =========================================================================

function Send-RawJson {
    param($context, [string]$json, [int]$status = 200)
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    $context.Response.StatusCode      = $status
    $context.Response.ContentType     = 'application/json; charset=utf-8'
    $context.Response.Headers['Cache-Control'] = 'no-store'
    $context.Response.ContentLength64 = $bytes.Length
    $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $context.Response.OutputStream.Close()
}

function Send-Json {
    param($context, $obj, [int]$status = 200)
    Send-RawJson $context ($obj | ConvertTo-Json -Depth 10 -Compress) $status
}

function Invoke-Az {
    param([string[]]$AzArgs)
    $out = & az @AzArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw ("az " + ($AzArgs -join ' ') + " -> " + ($out -join "`n"))
    }
    return ($out -join "`n")
}

# -------------------------------------------------------------------------
# Token de Application Insights, cacheado en memoria.
#
# Cada invocacion de 'az' cuesta 1-3 segundos de arranque y el loop del
# servidor es de un solo hilo: pedir el token en cada consulta congelaria
# el dashboard. Se guarda hasta 5 minutos antes de que expire.
#
# El token NUNCA sale hacia el navegador: se usa aqui adentro y lo que
# viaja al cliente son los datos.
# -------------------------------------------------------------------------
$script:aiToken   = $null
$script:aiTokenAt = [datetime]::MinValue

function Get-AiToken {
    if ($script:aiToken -and (Get-Date) -lt $script:aiTokenAt) {
        return $script:aiToken
    }
    $tok = Invoke-Az @('account','get-access-token','--resource',$aiResource,'--output','json') | ConvertFrom-Json
    $script:aiToken   = $tok.accessToken
    $script:aiTokenAt = ([datetime]$tok.expiresOn).AddMinutes(-5)
    return $script:aiToken
}

# -------------------------------------------------------------------------
# Ejecuta N consultas KQL en UNA sola llamada HTTP contra el endpoint batch.
#
# Devuelve el JSON crudo tal cual lo manda Azure. Deliberadamente no se
# hace ConvertFrom-Json + ConvertTo-Json: PowerShell colapsa las tablas de
# una sola fila a objeto en vez de arreglo y el cliente se rompe.
#
# OJO: las respuestas del batch vuelven DESORDENADAS. El cliente mapea por
# el campo 'id' de cada respuesta, nunca por posicion.
# -------------------------------------------------------------------------
function Invoke-AiBatch {
    param([string]$AppId, $Queries, [string]$Timespan)

    $token = Get-AiToken
    $reqs  = @()
    foreach ($q in $Queries) {
        $reqs += @{
            id          = $q.id
            method      = 'POST'
            path        = '/query'
            application = $AppId
            body        = @{ timespan = $Timespan; query = $q.query }
        }
    }
    $body  = @{ requests = $reqs } | ConvertTo-Json -Depth 12
    $bytes = [Text.Encoding]::UTF8.GetBytes($body)

    $resp = Invoke-WebRequest -Method Post -Uri $aiBatchUrl `
                -Headers @{ Authorization = "Bearer $token" } `
                -ContentType 'application/json; charset=utf-8' `
                -Body $bytes -UseBasicParsing
    return $resp.Content
}

# -------------------------------------------------------------------------
# Consultas del panel "Salud y fallas".
#
# La app es Blazor Server instrumentada con OpenTelemetry, y eso obliga a
# clasificar el trafico en vez de sumarlo:
#
#  - 'requests' mezcla tres cosas distintas: paginas HTTP reales, metodos
#    del ComponentHub (SignalR) y el websocket 'GET /_blazor', que dura lo
#    que dure la sesion del usuario. Un percentil sobre todo junto da
#    latencias de decenas de minutos.
#  - 'dependencies' esta dominado por pollers de background. El filtro de
#    ruido los saca de los conteos de volumen.
#
# REGLA: el filtro de ruido NUNCA se aplica a la banda de fallas. En esta
# app el poller y las llamadas que fallan comparten nombre exacto
# ('GET /cola-salida.dev'), asi que filtrarlas ahi esconderia los errores.
# -------------------------------------------------------------------------
function New-OverviewQueries {
    param([string]$Role, $Noise, [string]$Bin)

    $roleReq = ''
    $roleUni = ''
    if ($Role) {
        $roleReq = "| where cloud_RoleName == '$Role'"
        $roleUni = "| where rol == '$Role'"
    }

    # Las reglas coinciden como SUBCADENA, no exacto: las colas de Service Bus
    # se llaman distinto en cada ambiente ('cola-salida.dev' en DEV,
    # 'prod.cola-salida' en produccion) y una regla corta cubre todos.
    $noiseWhere  = ''
    $ocultasExpr = 'countif(false)'
    if ($Noise -and @($Noise).Count -gt 0) {
        $neg = @()
        $pos = @()
        foreach ($n in @($Noise)) {
            $neg += "name !contains '$n'"
            $pos += "name contains '$n'"
        }
        $noiseWhere  = "| where " + ($neg -join ' and ')
        $ocultasExpr = "countif(" + ($pos -join ' or ') + ")"
    }

    $estaticos = '".js",".css",".png",".ico",".svg",".woff",".woff2",".map",".webmanifest",".jpg",".jpeg",".gif"'
    $circuito  = '"OnConnectedAsync","OnDisconnectedAsync","ConnectCircuit","StartCircuit","ResumeCircuit","PauseCircuit"'

    # Los percentiles se calculan SOLO sobre respuestas 2xx. Este endpoint
    # esta expuesto a internet y recibe escaneo de bots (/.env, /debug/...)
    # que responde 302 en menos de 1 ms; incluirlos aplasta la latencia real.
    $qHttp = @"
requests
$roleReq
| where name !startswith "Microsoft.AspNetCore.Components.Server.ComponentHub/"
| where name !has "/_blazor"
| extend estatico = name has_any ($estaticos)
| extend pagina = estatico == false
| summarize paginas=countif(pagina), estaticos=countif(estatico), ok2xx=countif(pagina and resultCode startswith "2"), redir=countif(pagina and resultCode startswith "3"), err4xx=countif(pagina and resultCode startswith "4"), err5xx=countif(pagina and resultCode startswith "5"), p50=round(percentile(iff(pagina and resultCode startswith "2", duration, real(null)),50),1), p95=round(percentile(iff(pagina and resultCode startswith "2", duration, real(null)),95),1)
"@

    $qPaginas = @"
requests
$roleReq
| where name !startswith "Microsoft.AspNetCore.Components.Server.ComponentHub/"
| where name !has "/_blazor"
| extend estatico = name has_any ($estaticos)
| where estatico == false
| summarize n=count(), p95=round(percentile(duration,95),1), ultima=max(timestamp) by name, resultCode
| order by n desc
| take 12
"@

    $qBlazor = @"
requests
$roleReq
| where name startswith "Microsoft.AspNetCore.Components.Server.ComponentHub/"
| extend op = tostring(split(name,"/")[1])
| extend circuito = op in ($circuito)
| summarize eventos=countif(circuito == false), fallas=countif(circuito == false and success == false), ciclo=countif(circuito), p95=round(percentile(iff(circuito, real(null), duration),95),1)
"@

    # El ciclo de vida del circuito Blazor NO esta en 'requests': los
    # OnConnectedAsync / OnDisconnectedAsync del ComponentHub se emiten como
    # dependencias InProc, y el span del circuito se llama 'Circuit <id>'.
    $qCircuitos = @"
dependencies
$roleReq
| where name has "ComponentHub/OnConnectedAsync" or name has "ComponentHub/OnDisconnectedAsync" or name startswith "Circuit "
| summarize conexiones=countif(name has "OnConnectedAsync"), desconexiones=countif(name has "OnDisconnectedAsync"), spans=countif(name startswith "Circuit ")
"@

    $qDeps = @"
dependencies
$roleReq
$noiseWhere
| summarize llamadas=count(), fallas=countif(success == false), p95=round(percentile(duration,95),1), ultima=max(timestamp) by type, target, name
| order by llamadas desc
| take 15
"@

    $qRuido = @"
dependencies
$roleReq
| summarize total=count(), ocultas=$ocultasExpr
"@

    $qFallas = @"
let f_req = requests | where success == false | project timestamp, origen="request", operacion=name, detalle=strcat("HTTP ", resultCode), id=operation_Id, rol=cloud_RoleName;
let f_dep = dependencies | where success == false | project timestamp, origen="dependency", operacion=name, detalle=strcat(target, " -> ", resultCode), id=operation_Id, rol=cloud_RoleName;
let f_exc = exceptions | project timestamp, origen="exception", operacion=iff(isempty(operation_Name), "(sin operacion)", operation_Name), detalle=strcat(type, ": ", outerMessage), id=operation_Id, rol=cloud_RoleName;
union f_req, f_dep, f_exc
$roleUni
| summarize veces=count(), ultima=max(timestamp), ejemplo=take_any(id) by origen, operacion, detalle, rol
| order by ultima desc
| take 50
"@

    $qSerie = @"
union
  (requests     | project timestamp, falla = iff(success == false, 1, 0), rol=cloud_RoleName),
  (dependencies | project timestamp, falla = iff(success == false, 1, 0), rol=cloud_RoleName),
  (exceptions   | project timestamp, falla = 1, rol=cloud_RoleName)
$roleUni
| summarize eventos=count(), fallas=sum(falla) by bin(timestamp, $Bin)
| order by timestamp asc
"@

    $qRoles = @"
union (requests | project rol=cloud_RoleName), (dependencies | project rol=cloud_RoleName)
| summarize n=count() by rol
| order by n desc
| take 20
"@

    return @(
        @{ id = 'fallas';     query = $qFallas    }
        @{ id = 'serie';      query = $qSerie     }
        @{ id = 'kpi_http';   query = $qHttp      }
        @{ id = 'kpi_blazor'; query = $qBlazor    }
        @{ id = 'circuitos';  query = $qCircuitos }
        @{ id = 'paginas';    query = $qPaginas   }
        @{ id = 'deps';       query = $qDeps      }
        @{ id = 'ruido';      query = $qRuido     }
        @{ id = 'roles';      query = $qRoles     }
    )
}

# =========================================================================
# HANDLERS
#
# Para agregar un nuevo endpoint:
#   1. Escribe una funcion Handle-MiEndpoint que reciba $context y responda
#      con Send-Json.
#   2. Registrala en el hashtable $routes de mas abajo con su path exacto.
# =========================================================================

function Handle-Health {
    param($context)
    try {
        $acct = Invoke-Az @('account','show','--output','json') | ConvertFrom-Json
        Send-Json $context @{
            ok     = $true
            server = @{ port = $Port; time = (Get-Date).ToString('o') }
            azure  = @{
                user         = $acct.user.name
                subscription = $acct.name
                subId        = $acct.id
                tenantId     = $acct.tenantId
            }
        }
    } catch {
        Send-Json $context @{
            ok    = $false
            error = "$_"
            hint  = "Ejecuta 'az login' y vuelve a intentar."
        } 500
    }
}

function Handle-TokenTest {
    param($context)
    try {
        $tok = Invoke-Az @('account','get-access-token','--resource',$aiResource,'--output','json') | ConvertFrom-Json
        Send-Json $context @{
            ok        = $true
            resource  = $aiResource
            expiresOn = $tok.expiresOn
            tokenType = $tok.tokenType
        }
    } catch {
        Send-Json $context @{ ok = $false; error = "$_" } 500
    }
}

# Suscripciones visibles para la sesion activa.
#
# Se listan SOLO las del tenant de la sesion: la API de Application Insights
# valida un token por tenant, y consultar otro exige 'az login --tenant'.
# Mostrarlas aqui solo produciria 403 al primer refresco.
$script:aiSubs = $null

function Handle-AiSubs {
    param($context)
    try {
        if ((-not $script:aiSubs) -or ($context.Request.QueryString['refresh'] -eq '1')) {
            $actual = Invoke-Az @('account','show','--output','json') | ConvertFrom-Json
            $todas  = Invoke-Az @('account','list','--output','json') | ConvertFrom-Json
            $list   = @()
            foreach ($s in @($todas)) {
                if ($s.tenantId -ne $actual.tenantId) { continue }
                if ($s.state -ne 'Enabled') { continue }
                $list += @{
                    nombre = $s.name
                    subId  = $s.id
                    activa = [bool]$s.isDefault
                }
            }
            $script:aiSubs = @($list | Sort-Object -Property @{ Expression = { $_['nombre'] } })
        }
        Send-Json $context @{ ok = $true; subs = @($script:aiSubs) }
    } catch {
        Send-Json $context @{ ok = $false; error = "$_"; hint = "Ejecuta 'az login' y vuelve a intentar." } 500
    }
}

# Recursos de Application Insights de una suscripcion (la activa si no se
# indica 'sub'). Se cachea por suscripcion porque 'az' tarda varios segundos;
# ?refresh=1 vuelve a pedirla.
$script:aiApps = @{}

function Handle-AiApps {
    param($context)
    try {
        $sub = $context.Request.QueryString['sub']
        if ($sub -and ($sub -notmatch '^[0-9a-fA-F-]{36}$')) {
            throw "Parametro 'sub' invalido: se espera el id (GUID) de la suscripcion."
        }
        $clave = if ($sub) { $sub } else { 'activa' }

        if ((-not $script:aiApps.ContainsKey($clave)) -or ($context.Request.QueryString['refresh'] -eq '1')) {
            $azArgs = @('monitor','app-insights','component','show','--output','json')
            if ($sub) { $azArgs += @('--subscription', $sub) }
            $comps = Invoke-Az $azArgs | ConvertFrom-Json
            $list  = @()
            foreach ($c in @($comps)) {
                $list += @{
                    nombre = $c.name
                    appId  = $c.appId
                    grupo  = $c.resourceGroup
                    region = $c.location
                    armId  = $c.id
                }
            }
            $script:aiApps[$clave] = $list
        }
        Send-Json $context @{ ok = $true; sub = $clave; apps = @($script:aiApps[$clave]) }
    } catch {
        Send-Json $context @{
            ok    = $false
            error = "$_"
            hint  = "Requiere la extension 'application-insights' de az y lectura sobre la suscripcion."
        } 500
    }
}

function Handle-AiOverview {
    param($context)
    try {
        $qs = $context.Request.QueryString

        $appId = $qs['app']
        if ((-not $appId) -or ($appId -notmatch '^[0-9a-fA-F-]{36}$')) {
            throw "Parametro 'app' ausente o invalido: se espera el AppId (GUID) de Application Insights."
        }

        $rango = $qs['rango']
        if ((-not $rango) -or (-not $rangos.ContainsKey($rango))) { $rango = '24h' }

        $role = $qs['rol']
        if ($role) {
            $role = $role.Trim()
            if ($role -notmatch '^[A-Za-z0-9 ._:-]{1,120}$') {
                throw "Parametro 'rol' invalido."
            }
        }

        # Reglas de ruido separadas por barra vertical. Se quitan comillas
        # simples y barras invertidas para que no rompan el literal KQL.
        $noise = @()
        if ($qs['ruido']) {
            foreach ($n in ($qs['ruido'] -split '\|')) {
                $clean = ($n -replace "['\\]", '').Trim()
                if ($clean) { $noise += $clean }
            }
        }

        $sw      = [Diagnostics.Stopwatch]::StartNew()
        $queries = New-OverviewQueries -Role $role -Noise $noise -Bin $rangos[$rango].bin
        $raw     = Invoke-AiBatch -AppId $appId -Queries $queries -Timespan $rangos[$rango].timespan
        $sw.Stop()

        $meta = @{
            ok          = $true
            app         = $appId
            rango       = $rango
            rol         = $role
            timespan    = $rangos[$rango].timespan
            bin         = $rangos[$rango].bin
            ruidoReglas = @($noise).Count
            ms          = [int]$sw.ElapsedMilliseconds
        } | ConvertTo-Json -Depth 5 -Compress

        # Se pega el batch crudo dentro del sobre en vez de reserializarlo.
        $json = $meta.Substring(0, $meta.Length - 1) + ',"batch":' + $raw + '}'
        Send-RawJson $context $json
    } catch {
        $msg = "$_"
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $msg = $_.ErrorDetails.Message }
        Send-Json $context @{
            ok    = $false
            error = $msg
            hint  = "Verifica que 'az login' siga activo y que tengas lectura sobre el recurso."
        } 500
    }
}

$routes = @{
    '/api/health'      = ${function:Handle-Health}
    '/api/token-test'  = ${function:Handle-TokenTest}
    '/api/ai/subs'     = ${function:Handle-AiSubs}
    '/api/ai/apps'     = ${function:Handle-AiApps}
    '/api/ai/overview' = ${function:Handle-AiOverview}
}

# =========================================================================
# ARCHIVOS ESTATICOS
# =========================================================================

$mime = @{
    '.html' = 'text/html; charset=utf-8'
    '.css'  = 'text/css; charset=utf-8'
    '.js'   = 'application/javascript; charset=utf-8'
    '.json' = 'application/json; charset=utf-8'
    '.svg'  = 'image/svg+xml'
    '.png'  = 'image/png'
    '.ico'  = 'image/x-icon'
}

function Serve-Static {
    param($context, [string]$urlPath)
    $rel = $urlPath.TrimStart('/')
    if ([string]::IsNullOrWhiteSpace($rel)) { $rel = 'index.html' }
    $full = Join-Path $publicDir $rel

    $fullResolved   = [IO.Path]::GetFullPath($full)
    $publicResolved = [IO.Path]::GetFullPath($publicDir)
    if (-not $fullResolved.StartsWith($publicResolved)) {
        $context.Response.StatusCode = 403
        $context.Response.OutputStream.Close()
        return
    }
    if (-not (Test-Path $fullResolved -PathType Leaf)) {
        $context.Response.StatusCode = 404
        $context.Response.OutputStream.Close()
        return
    }

    $ext = [IO.Path]::GetExtension($fullResolved).ToLowerInvariant()
    $ct  = $mime[$ext]
    if (-not $ct) { $ct = 'application/octet-stream' }

    $bytes = [IO.File]::ReadAllBytes($fullResolved)
    $context.Response.ContentType     = $ct
    $context.Response.ContentLength64 = $bytes.Length
    $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $context.Response.OutputStream.Close()
}

# =========================================================================
# LOOP DEL SERVIDOR
# =========================================================================

$prefix   = "http://localhost:$Port/"
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add($prefix)

try {
    $listener.Start()
} catch {
    Write-Host "No se pudo iniciar el listener en $prefix" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    Write-Host ""
    Write-Host "Si es problema de permisos, ejecuta PowerShell como administrador o corre una vez:" -ForegroundColor Yellow
    Write-Host "  netsh http add urlacl url=$prefix user=$env:USERNAME" -ForegroundColor Yellow
    exit 1
}

Write-Host ""
Write-Host "  Monitor activo en $prefix" -ForegroundColor Green
Write-Host "  Abre en el navegador: $prefix"
Write-Host "  Ctrl+C para detener."
Write-Host ""

try {
    while ($listener.IsListening) {
        $context = $listener.GetContext()
        try {
            $path = $context.Request.Url.AbsolutePath
            if ($routes.ContainsKey($path)) {
                & $routes[$path] $context
            } else {
                Serve-Static $context $path
            }
        } catch {
            Write-Host "Error atendiendo $($context.Request.Url): $_" -ForegroundColor Red
            try {
                $context.Response.StatusCode = 500
                $context.Response.OutputStream.Close()
            } catch { }
        }
    }
} finally {
    if ($listener.IsListening) { $listener.Stop() }
    $listener.Close()
}
