param(
    [int]$Port = 8080
)

$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 puede negociar TLS 1.0 por defecto y la API de
# Application Insights lo rechaza. Forzamos TLS 1.2 solo ahi: en PowerShell 7
# (Windows, Linux y macOS) .NET ya negocia TLS 1.2/1.3 y forzarlo le quitaria
# TLS 1.3.
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}

$root      = Split-Path -Parent $MyInvocation.MyCommand.Path
$publicDir = Join-Path $root 'public'

$aiResource = 'https://api.applicationinsights.io'
$aiBatchUrl = 'https://api.applicationinsights.io/v1/$batch'

# Azure Resource Manager: metricas de plataforma (App Service Plan y App
# Service) y listado de recursos. Mismo token para ambas cosas.
$armResource   = 'https://management.azure.com'
$armBatchUrl   = 'https://management.azure.com/batch?api-version=2020-06-01'
$armApiWeb     = '2023-12-01'
$armApiMetrics = '2024-02-01'

# Cosmos DB for MongoDB vCore (mongoClusters) y Service Bus: listado de
# recursos por suscripcion, GET del recurso y colas. Mismo token ARM.
$armApiMongo = '2024-07-01'
$armApiSb    = '2021-11-01'

# Rango visible en la UI -> timespan ISO 8601 para la API de Application
# Insights + tamano del bin KQL + 'interval' para la API de metricas de ARM
# (que solo acepta PT1M, PT5M, PT15M, PT30M, PT1H, PT6H, PT12H, P1D).
$rangos = @{
    '1h'  = @{ timespan = 'PT1H';  bin = '2m';  intervalo = 'PT1M'  }
    '6h'  = @{ timespan = 'PT6H';  bin = '10m'; intervalo = 'PT5M'  }
    '24h' = @{ timespan = 'PT24H'; bin = '30m'; intervalo = 'PT30M' }
    '7d'  = @{ timespan = 'P7D';   bin = '3h';  intervalo = 'PT1H'  }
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

# Suscripcion pedida en ?sub=<guid>; si falta, la activa de la sesion az.
# Lo comparten los endpoints de descubrimiento por suscripcion.
function Resolve-Sub {
    param($context)
    $sub = $context.Request.QueryString['sub']
    if (-not $sub) {
        $sub = (Invoke-Az @('account','show','--output','json') | ConvertFrom-Json).id
    }
    if ($sub -notmatch '^[0-9a-fA-F-]{36}$') {
        throw "Parametro 'sub' invalido: se espera el id (GUID) de la suscripcion."
    }
    return $sub
}

# -------------------------------------------------------------------------
# Tokens de Azure cacheados en memoria, uno por recurso (audiencia).
#
# Cada invocacion de 'az' cuesta 1-3 segundos de arranque y el loop del
# servidor es de un solo hilo: pedir el token en cada consulta congelaria
# el dashboard. Se guarda hasta 5 minutos antes de que expire.
#
# El token NUNCA sale hacia el navegador: se usa aqui adentro y lo que
# viaja al cliente son los datos.
# -------------------------------------------------------------------------
$script:tokens = @{}

function Get-AzToken {
    param([string]$Resource)
    $entry = $script:tokens[$Resource]
    if ($entry -and (Get-Date) -lt $entry.hasta) {
        return $entry.token
    }
    $tok = Invoke-Az @('account','get-access-token','--resource',$Resource,'--output','json') | ConvertFrom-Json
    $script:tokens[$Resource] = @{
        token = $tok.accessToken
        hasta = ([datetime]$tok.expiresOn).AddMinutes(-5)
    }
    return $tok.accessToken
}

function Get-AiToken  { return Get-AzToken $aiResource }
function Get-ArmToken { return Get-AzToken $armResource }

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
# Ejecuta N peticiones GET contra ARM en UNA sola llamada HTTP, via el
# endpoint /batch de management.azure.com. Es el gemelo de Invoke-AiBatch
# para metricas de plataforma: un refresco del panel de infraestructura
# cuesta una ida y vuelta, no una por recurso.
#
# Cada peticion lleva 'name' y 'url' (ruta relativa a management.azure.com,
# que DEBE empezar por /subscriptions/...). La respuesta trae
# 'responses[]' con 'name', 'httpStatusCode' y 'content'; el cliente mapea
# por 'name', nunca por posicion. Devuelve el JSON crudo por la misma razon
# que Invoke-AiBatch.
# -------------------------------------------------------------------------
function Invoke-ArmBatch {
    param($Requests)

    $token = Get-ArmToken
    $reqs  = @()
    foreach ($r in $Requests) {
        $reqs += @{ httpMethod = 'GET'; name = $r.name; url = $r.url }
    }
    $body  = @{ requests = $reqs } | ConvertTo-Json -Depth 6
    $bytes = [Text.Encoding]::UTF8.GetBytes($body)

    $resp = Invoke-WebRequest -Method Post -Uri $armBatchUrl `
                -Headers @{ Authorization = "Bearer $token" } `
                -ContentType 'application/json; charset=utf-8' `
                -Body $bytes -UseBasicParsing
    return $resp.Content
}

# Construye la URL de la API de metricas de Azure Monitor para un recurso.
# 'timespan' va como inicio/fin absolutos en UTC.
function New-ArmMetricsUrl {
    param([string]$ResourceId, [string]$Metrics, [string]$Aggregation, [string]$Interval, [datetime]$Desde, [datetime]$Hasta)
    $span = '{0:yyyy-MM-ddTHH:mm:ssZ}/{1:yyyy-MM-ddTHH:mm:ssZ}' -f $Desde, $Hasta
    return ($ResourceId + '/providers/microsoft.insights/metrics?api-version=' + $armApiMetrics +
            '&metricnames=' + $Metrics + '&aggregation=' + $Aggregation +
            '&interval=' + $Interval + '&timespan=' + $span)
}

# Rango de la UI -> intervalo de la API de metricas y ventana absoluta en
# UTC. Lo comparten los paneles de plataforma (ASP, Mongo, Service Bus).
function Get-RangoArm {
    param([string]$Rango)
    if ((-not $Rango) -or (-not $rangos.ContainsKey($Rango))) { $Rango = '24h' }
    $duracion = [Xml.XmlConvert]::ToTimeSpan($rangos[$Rango].timespan)
    $hasta    = [datetime]::UtcNow
    return @{
        rango     = $Rango
        intervalo = $rangos[$Rango].intervalo
        segundos  = [int]$duracion.TotalSeconds
        desde     = $hasta - $duracion
        hasta     = $hasta
    }
}

# Responde el sobre 'Meta' con el JSON crudo de Azure pegado como 'batch'.
# Deliberadamente no se reserializa el batch (ver Invoke-AiBatch).
function Send-Sobre {
    param($context, $Meta, [string]$Raw)
    $json = $Meta | ConvertTo-Json -Depth 5 -Compress
    $json = $json.Substring(0, $json.Length - 1) + ',"batch":' + $Raw + '}'
    Send-RawJson $context $json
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

    # Cada comando a Mongo es una dependencia type == "mongodb" con
    # name = "<operacion> <coleccion>" (OpenTelemetry). Sin filtro de ruido a
    # proposito: la tabla debe reflejar todo lo que la app le pide a la base.
    # itemCount es siempre 1, asi que count() es exacto.
    $qMongo = @"
dependencies
$roleReq
| where type == "mongodb"
| summarize llamadas=count(), fallas=countif(success == false), p50=round(percentile(duration,50),1), p95=round(percentile(duration,95),1), maxima=round(max(duration),0), ultima=max(timestamp) by name
| order by llamadas desc
| take 20
"@

    # 'take 20' trunca la tabla y el p95 global no se deriva de las filas.
    $qMongoTotal = @"
dependencies
$roleReq
| where type == "mongodb"
| summarize llamadas=count(), fallas=countif(success == false), p95=round(percentile(duration,95),1), lentas=countif(duration > 1000)
"@

    return @(
        @{ id = 'fallas';      query = $qFallas     }
        @{ id = 'serie';       query = $qSerie      }
        @{ id = 'kpi_http';    query = $qHttp       }
        @{ id = 'kpi_blazor';  query = $qBlazor     }
        @{ id = 'circuitos';   query = $qCircuitos  }
        @{ id = 'paginas';     query = $qPaginas    }
        @{ id = 'deps';        query = $qDeps       }
        @{ id = 'ruido';       query = $qRuido      }
        @{ id = 'roles';       query = $qRoles      }
        @{ id = 'mongo';       query = $qMongo      }
        @{ id = 'mongo_total'; query = $qMongoTotal }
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

# ?res=arm prueba el token de Resource Manager (metricas de plataforma);
# sin parametro, el de Application Insights.
function Handle-TokenTest {
    param($context)
    try {
        $res = if ($context.Request.QueryString['res'] -eq 'arm') { $armResource } else { $aiResource }
        $tok = Invoke-Az @('account','get-access-token','--resource',$res,'--output','json') | ConvertFrom-Json
        Send-Json $context @{
            ok        = $true
            resource  = $res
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

        Send-Sobre $context @{
            ok          = $true
            app         = $appId
            rango       = $rango
            rol         = $role
            timespan    = $rangos[$rango].timespan
            bin         = $rangos[$rango].bin
            ruidoReglas = @($noise).Count
            ms          = [int]$sw.ElapsedMilliseconds
        } $raw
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

# -------------------------------------------------------------------------
# App Service Plans y sitios de una suscripcion, via ARM (dos GET en un
# /batch, menos de un segundo) en vez de 'az webapp list' + 'az appservice
# plan list' (6-7 segundos entre ambos). Se cachea por suscripcion;
# ?refresh=1 vuelve a pedirlo.
# -------------------------------------------------------------------------
$script:aspPlanes = @{}

function Get-AspPlanes {
    param([string]$Sub, [bool]$Refresh)

    if ($script:aspPlanes.ContainsKey($Sub) -and -not $Refresh) {
        return $script:aspPlanes[$Sub]
    }

    $raw = Invoke-ArmBatch @(
        @{ name = 'planes'; url = "/subscriptions/$Sub/providers/Microsoft.Web/serverfarms?api-version=$armApiWeb" }
        @{ name = 'sitios'; url = "/subscriptions/$Sub/providers/Microsoft.Web/sites?api-version=$armApiWeb" }
    )
    $resp = ($raw | ConvertFrom-Json).responses
    foreach ($r in $resp) {
        if ($r.httpStatusCode -ne 200) {
            $msg = "ARM respondio $($r.httpStatusCode) listando $($r.name)"
            if ($r.content.error.message) { $msg += ': ' + $r.content.error.message }
            throw $msg
        }
    }
    $planes = @(($resp | Where-Object { $_.name -eq 'planes' }).content.value)
    $sitios = @(($resp | Where-Object { $_.name -eq 'sitios' }).content.value)

    $list = @()
    foreach ($p in $planes) {
        if (-not $p) { continue }
        $mios = @()
        foreach ($s in $sitios) {
            # -eq no distingue mayusculas: el serverFarmId del sitio puede
            # venir con el resource group en otra capitalizacion.
            if ($s.properties.serverFarmId -eq $p.id) {
                $mios += @{
                    nombre = $s.name
                    armId  = $s.id
                    estado = $s.properties.state
                    host   = $s.properties.defaultHostName
                    kind   = $s.kind
                }
            }
        }
        $list += @{
            nombre     = $p.name
            armId      = $p.id
            grupo      = $p.id.Split('/')[4]
            region     = $p.location
            kind       = $p.kind
            sku        = $p.sku.name
            tier       = $p.sku.tier
            instancias = $p.sku.capacity
            sitios     = @($mios | Sort-Object -Property @{ Expression = { $_['nombre'] } })
        }
    }
    $script:aspPlanes[$Sub] = @($list | Sort-Object -Property @{ Expression = { $_['nombre'] } })
    return $script:aspPlanes[$Sub]
}

function Handle-AspPlanes {
    param($context)
    try {
        $sub = Resolve-Sub $context
        $planes = Get-AspPlanes -Sub $sub -Refresh ($context.Request.QueryString['refresh'] -eq '1')
        Send-Json $context @{ ok = $true; sub = $sub; planes = @($planes) }
    } catch {
        $msg = "$_"
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $msg = $_.ErrorDetails.Message }
        Send-Json $context @{
            ok    = $false
            error = $msg
            hint  = "Requiere 'az login' activo y lectura (Reader) sobre la suscripcion."
        } 500
    }
}

# -------------------------------------------------------------------------
# Panel de infraestructura: metricas del plan + metricas y estado de cada
# sitio del plan, todo en UN /batch de ARM.
#
# Nombres de las respuestas (el cliente mapea por 'name'):
#   plan        -> metricas del App Service Plan
#   m:<sitio>   -> metricas del sitio
#   i:<sitio>   -> GET del sitio (estado en vivo, workers, ultimo deploy)
#
# Se piden varias agregaciones a la vez y el cliente elige la que aplica a
# cada metrica: CpuTime y los contadores HTTP son 'total' por bin,
# MemoryWorkingSet y HttpResponseTime son 'average'. El /batch de ARM admite
# hasta 20 sub-peticiones; se limita a 8 sitios por plan (1 + 8*2 = 17).
# -------------------------------------------------------------------------
$aspMaxSitios = 8

function Handle-AspOverview {
    param($context)
    try {
        $qs = $context.Request.QueryString

        $planId = $qs['plan']
        if ((-not $planId) -or ($planId -notmatch '^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[A-Za-z0-9._()-]+/providers/Microsoft\.Web/serverfarms/[A-Za-z0-9-]+$')) {
            throw "Parametro 'plan' ausente o invalido: se espera el id ARM del App Service Plan."
        }
        $sub = $planId.Split('/')[2]
        $r   = Get-RangoArm $qs['rango']

        $plan = Get-AspPlanes -Sub $sub -Refresh $false | Where-Object { $_.armId -eq $planId } | Select-Object -First 1
        if (-not $plan) {
            throw "El plan no esta en la suscripcion $sub (o el cache esta viejo: prueba /api/asp/planes?refresh=1)."
        }

        # TcpEstablished y los contadores de sockets figuran en las definiciones
        # pero en planes Linux vienen siempre en 0; BytesSent/BytesReceived si
        # reportan. Por eso la cuarta tarjeta es de red y no de conexiones.
        $reqs = @(
            @{ name = 'plan'; url = (New-ArmMetricsUrl -ResourceId $planId `
                 -Metrics 'CpuPercentage,MemoryPercentage,HttpQueueLength,BytesSent,BytesReceived' `
                 -Aggregation 'Average,Maximum,Total' -Interval $r.intervalo -Desde $r.desde -Hasta $r.hasta) }
        )
        $sitios   = @($plan.sitios)
        $omitidos = 0
        if ($sitios.Count -gt $aspMaxSitios) {
            $omitidos = $sitios.Count - $aspMaxSitios
            $sitios   = @($sitios | Select-Object -First $aspMaxSitios)
        }
        foreach ($s in $sitios) {
            $reqs += @{ name = 'm:' + $s.nombre; url = (New-ArmMetricsUrl -ResourceId $s.armId `
                 -Metrics 'CpuTime,MemoryWorkingSet,Requests,Http2xx,Http4xx,Http5xx,Http101,HttpResponseTime' `
                 -Aggregation 'Average,Maximum,Total' -Interval $r.intervalo -Desde $r.desde -Hasta $r.hasta) }
            $reqs += @{ name = 'i:' + $s.nombre; url = ($s.armId + '?api-version=' + $armApiWeb) }
        }

        $sw  = [Diagnostics.Stopwatch]::StartNew()
        $raw = Invoke-ArmBatch $reqs
        $sw.Stop()

        Send-Sobre $context @{
            ok             = $true
            plan           = @{
                nombre = $plan.nombre; armId = $plan.armId; sku = $plan.sku; tier = $plan.tier
                instancias = $plan.instancias; kind = $plan.kind; region = $plan.region
            }
            sitios         = @($sitios | ForEach-Object { $_.nombre })
            sitiosOmitidos = $omitidos
            rango          = $r.rango
            intervalo      = $r.intervalo
            segundos       = $r.segundos
            desde          = $r.desde.ToString('o')
            hasta          = $r.hasta.ToString('o')
            ms             = [int]$sw.ElapsedMilliseconds
        } $raw
    } catch {
        $msg = "$_"
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $msg = $_.ErrorDetails.Message }
        Send-Json $context @{
            ok    = $false
            error = $msg
            hint  = "Verifica que 'az login' siga activo y que tengas lectura sobre el plan y sus sitios."
        } 500
    }
}

# -------------------------------------------------------------------------
# Clusteres de Cosmos DB for MongoDB vCore y namespaces de Service Bus de
# una suscripcion, via ARM (dos GET en un /batch, menos de un segundo).
# Se cachea por suscripcion; ?refresh=1 vuelve a pedirlo. Una suscripcion
# sin recursos devuelve listas vacias con ok = true.
# -------------------------------------------------------------------------
$script:datosRecursos = @{}

function Get-DatosRecursos {
    param([string]$Sub, [bool]$Refresh)

    if ($script:datosRecursos.ContainsKey($Sub) -and -not $Refresh) {
        return $script:datosRecursos[$Sub]
    }

    $raw = Invoke-ArmBatch @(
        @{ name = 'clusters';   url = "/subscriptions/$Sub/providers/Microsoft.DocumentDB/mongoClusters?api-version=$armApiMongo" }
        @{ name = 'namespaces'; url = "/subscriptions/$Sub/providers/Microsoft.ServiceBus/namespaces?api-version=$armApiSb" }
    )
    $resp = ($raw | ConvertFrom-Json).responses
    foreach ($r in $resp) {
        if ($r.httpStatusCode -ne 200) {
            $msg = "ARM respondio $($r.httpStatusCode) listando $($r.name)"
            if ($r.content.error.message) { $msg += ': ' + $r.content.error.message }
            throw $msg
        }
    }

    $clusters = @()
    foreach ($c in @(($resp | Where-Object { $_.name -eq 'clusters' }).content.value)) {
        if (-not $c) { continue }
        $p = $c.properties
        $clusters += @{
            nombre           = $c.name
            armId            = $c.id
            grupo            = $c.id.Split('/')[4]
            region           = $c.location
            tier             = $p.compute.tier
            almacenamientoGb = $p.storage.sizeGb
            ha               = $p.highAvailability.targetMode
            version          = $p.serverVersion
            shards           = $p.sharding.shardCount
            estado           = $p.clusterStatus
        }
    }

    $namespaces = @()
    foreach ($n in @(($resp | Where-Object { $_.name -eq 'namespaces' }).content.value)) {
        if (-not $n) { continue }
        $namespaces += @{
            nombre = $n.name
            armId  = $n.id
            grupo  = $n.id.Split('/')[4]
            region = $n.location
            sku    = $n.sku.name
            estado = $n.properties.status
        }
    }

    $script:datosRecursos[$Sub] = @{
        clusters   = @($clusters   | Sort-Object -Property @{ Expression = { $_['nombre'] } })
        namespaces = @($namespaces | Sort-Object -Property @{ Expression = { $_['nombre'] } })
    }
    return $script:datosRecursos[$Sub]
}

function Handle-DatosRecursos {
    param($context)
    try {
        $sub = Resolve-Sub $context
        $rec = Get-DatosRecursos -Sub $sub -Refresh ($context.Request.QueryString['refresh'] -eq '1')
        Send-Json $context @{
            ok         = $true
            sub        = $sub
            clusters   = @($rec.clusters)
            namespaces = @($rec.namespaces)
        }
    } catch {
        $msg = "$_"
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $msg = $_.ErrorDetails.Message }
        Send-Json $context @{
            ok    = $false
            error = $msg
            hint  = "Requiere 'az login' activo y lectura (Reader) sobre la suscripcion."
        } 500
    }
}

# -------------------------------------------------------------------------
# Panel "Base de datos": GET del cluster de Cosmos DB for MongoDB vCore
# (tier, GB, HA, version, estado en vivo) + sus metricas, en UN /batch.
#
# Nombres de las respuestas (el cliente mapea por 'name'):
#   info -> GET del cluster
#   met  -> metricas (Average y Maximum por bin)
#
# Solo se piden las metricas que se muestran (la API admite 20 nombres por
# peticion). No se resuelve el cluster desde la cache de /api/datos/recursos:
# 'info' trae todo en vivo. El GET incluye 'connectionString' (plantilla sin
# credenciales) y el usuario administrador: se blanquean antes de enviar,
# por la misma regla que los tokens.
# -------------------------------------------------------------------------
function Handle-MongoOverview {
    param($context)
    try {
        $qs = $context.Request.QueryString

        $clusterId = $qs['cluster']
        if ((-not $clusterId) -or ($clusterId -notmatch '^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[A-Za-z0-9._()-]+/providers/Microsoft\.DocumentDB/mongoClusters/[A-Za-z0-9-]+$')) {
            throw "Parametro 'cluster' ausente o invalido: se espera el id ARM del cluster de MongoDB vCore."
        }
        $r = Get-RangoArm $qs['rango']

        $reqs = @(
            @{ name = 'info'; url = ($clusterId + '?api-version=' + $armApiMongo) }
            @{ name = 'met';  url = (New-ArmMetricsUrl -ResourceId $clusterId `
                 -Metrics 'CpuPercent,MemoryPercent,CommittedMemoryPercent,StoragePercent,StorageUsed,IOPS,MongoRequestDurationMs' `
                 -Aggregation 'Average,Maximum' -Interval $r.intervalo -Desde $r.desde -Hasta $r.hasta) }
        )

        $sw  = [Diagnostics.Stopwatch]::StartNew()
        $raw = Invoke-ArmBatch $reqs
        $sw.Stop()

        # Blanqueo de lo que no debe llegar al navegador, sobre el JSON crudo.
        # Se blanquean campos concretos por nombre (connectionString, userName),
        # no una categoria: si una api-version futura los renombra, hay que
        # actualizar estas dos expresiones.
        $raw = $raw -replace '"connectionString"\s*:\s*"[^"]*"', '"connectionString":"(omitida)"'
        $raw = $raw -replace '"userName"\s*:\s*"[^"]*"', '"userName":"(omitido)"'

        Send-Sobre $context @{
            ok        = $true
            cluster   = $clusterId
            rango     = $r.rango
            intervalo = $r.intervalo
            segundos  = $r.segundos
            desde     = $r.desde.ToString('o')
            hasta     = $r.hasta.ToString('o')
            ms        = [int]$sw.ElapsedMilliseconds
        } $raw
    } catch {
        $msg = "$_"
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $msg = $_.ErrorDetails.Message }
        Send-Json $context @{
            ok    = $false
            error = $msg
            hint  = "Verifica que 'az login' siga activo y que tengas lectura sobre el cluster."
        } 500
    }
}

# -------------------------------------------------------------------------
# Panel "Service Bus": GET del namespace, listado de colas y metricas por
# cola, en UN /batch.
#
# Nombres de las respuestas (el cliente mapea por 'name'):
#   info  -> GET del namespace (sku, estado)
#   colas -> GET /queues: contadores EN VIVO (activos, dead-letter,
#            programados, tamano, ultimo acceso), sin el retraso de 1-3 min
#            de las metricas. accessedAt = 0001-01-01 significa nunca.
#   met   -> metricas del namespace partidas por cola ($filter=EntityName).
#            Solo vienen series de las colas con datos en el rango: una
#            cola sin serie es cero trafico, no error. Solo se piden las
#            seis metricas que la UI pinta; los contadores en vivo salen
#            de 'colas'.
#
# Si /queues trae nextLink (mas de 100 colas) se ignora: hay 4 por namespace.
# -------------------------------------------------------------------------
function Handle-SbOverview {
    param($context)
    try {
        $qs = $context.Request.QueryString

        $nsId = $qs['ns']
        if ((-not $nsId) -or ($nsId -notmatch '^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[A-Za-z0-9._()-]+/providers/Microsoft\.ServiceBus/namespaces/[A-Za-z0-9-]+$')) {
            throw "Parametro 'ns' ausente o invalido: se espera el id ARM del namespace de Service Bus."
        }
        $r = Get-RangoArm $qs['rango']

        # El filtro por dimension va en comillas simples: entre comillas
        # dobles PowerShell interpolaria $filter como variable. El /batch
        # acepta los espacios sin codificar.
        $metUrl = (New-ArmMetricsUrl -ResourceId $nsId `
            -Metrics 'DeadletteredMessages,IncomingMessages,OutgoingMessages,ServerErrors,UserErrors,ThrottledRequests' `
            -Aggregation 'Average,Maximum,Total' -Interval $r.intervalo -Desde $r.desde -Hasta $r.hasta) +
            '&$filter=EntityName eq ''*'''

        $reqs = @(
            @{ name = 'info';  url = ($nsId + '?api-version=' + $armApiSb) }
            @{ name = 'colas'; url = ($nsId + '/queues?api-version=' + $armApiSb) }
            @{ name = 'met';   url = $metUrl }
        )

        $sw  = [Diagnostics.Stopwatch]::StartNew()
        $raw = Invoke-ArmBatch $reqs
        $sw.Stop()

        Send-Sobre $context @{
            ok        = $true
            ns        = $nsId
            rango     = $r.rango
            intervalo = $r.intervalo
            segundos  = $r.segundos
            desde     = $r.desde.ToString('o')
            hasta     = $r.hasta.ToString('o')
            ms        = [int]$sw.ElapsedMilliseconds
        } $raw
    } catch {
        $msg = "$_"
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $msg = $_.ErrorDetails.Message }
        Send-Json $context @{
            ok    = $false
            error = $msg
            hint  = "Verifica que 'az login' siga activo y que tengas lectura sobre el namespace."
        } 500
    }
}

$routes = @{
    '/api/health'          = ${function:Handle-Health}
    '/api/token-test'      = ${function:Handle-TokenTest}
    '/api/ai/subs'         = ${function:Handle-AiSubs}
    '/api/ai/apps'         = ${function:Handle-AiApps}
    '/api/ai/overview'     = ${function:Handle-AiOverview}
    '/api/asp/planes'      = ${function:Handle-AspPlanes}
    '/api/asp/overview'    = ${function:Handle-AspOverview}
    '/api/datos/recursos'  = ${function:Handle-DatosRecursos}
    '/api/mongo/overview'  = ${function:Handle-MongoOverview}
    '/api/sb/overview'     = ${function:Handle-SbOverview}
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
    # $IsWindows no existe en 5.1 (vale $null), pero 5.1 solo corre en Windows.
    if (($PSVersionTable.PSEdition -eq 'Desktop') -or $IsWindows) {
        Write-Host "Si es problema de permisos, ejecuta PowerShell como administrador o corre una vez:" -ForegroundColor Yellow
        Write-Host "  netsh http add urlacl url=$prefix user=$env:USERNAME" -ForegroundColor Yellow
    } else {
        # Linux y macOS no exigen permisos para localhost en puertos > 1024:
        # casi siempre es el puerto ocupado.
        Write-Host "Revisa que el puerto $Port no este en uso (Linux: ss -ltnp | grep :$Port, macOS: lsof -i :$Port)" -ForegroundColor Yellow
        Write-Host "o prueba otro con -Port. Los puertos menores a 1024 exigen privilegios." -ForegroundColor Yellow
    }
    exit 1
}

Write-Host ""
Write-Host "  azlocal activo en $prefix" -ForegroundColor Green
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
