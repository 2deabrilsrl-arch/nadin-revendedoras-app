<#
  Puente App Revendedoras -> Dragonfish (corre en la Servidora)
  ------------------------------------------------------------
  1. Pide a la app las consolidaciones que esperan remito.
  2. Se asegura de que la revendedora exista como cliente (código = DNI, o CUIT sin el verificador).
  3. Genera el Remito (o Pedido) en la REST API local de Dragonfish. Con "UnirRemitos": true, si el último
     remito de la clienta no tiene factura, le suma el pedido a ese (ver unir-remitos.ps1).
  4. Le informa a la app el número de comprobante (o el error).

  No abre puertos: solo hace pedidos salientes a la app (https) y a localhost:8010.
  Configuración en config.json (ver config.example.json). Log en logs\bridge-AAAAMMDD.log

  Para ver cómo está cargado un cliente en Dragonfish:  .\bridge.ps1 -VerCliente 30401574
  Para ver el stock de un artículo:                     .\bridge.ps1 -VerStock AC-5051
#>
param([string]$VerCliente, [string]$VerStock)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Cfg = Get-Content (Join-Path $Here 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$LogDir = Join-Path $Here 'logs'
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir | Out-Null }
$LogFile = Join-Path $LogDir ("bridge-{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
$SentFile = Join-Path $Here 'enviados.json'

function Log($msg) {
  $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
  Add-Content -Path $LogFile -Value $line -Encoding UTF8
  Write-Host $line
}

# Motivo de un error HTTP. Según la versión de PowerShell y el error, Dragonfish deja el detalle en el cuerpo,
# en ErrorDetails (PowerShell 5 ya leyó el cuerpo y lo deja ahí) o en la descripción del estado: se miran los tres.
function Get-ErrorBody($err) {
  $resp = $err.Exception.Response
  if (-not $resp) { return $err.Exception.Message }
  $cuerpo = ''
  try {
    $st = $resp.GetResponseStream()
    if ($st.CanSeek) { $st.Position = 0 }
    $cuerpo = (New-Object System.IO.StreamReader($st, [System.Text.Encoding]::UTF8)).ReadToEnd()
  } catch {}
  if (-not ("" + $cuerpo).Trim() -and $err.ErrorDetails) { $cuerpo = "" + $err.ErrorDetails.Message }
  $partes = @(("" + $cuerpo).Trim())
  $estado = ("$($resp.StatusDescription)$($resp.ReasonPhrase)").Trim()
  if ($estado -and $cuerpo -notlike "*$([System.Management.Automation.WildcardPattern]::Escape($estado))*") { $partes += $estado }
  return "HTTP $([int]$resp.StatusCode): " + ((@($partes | Where-Object { $_ })) -join ' | ')
}

function Invoke-Json($method, $url, $headers, $body) {
  # Tope de 90 segundos por llamada: si algo no responde, falla y se informa (no se queda colgado).
  # Sin keep-alive: la API de Dragonfish (desde la actualización al puerto 8010) cierra las conexiones
  # reutilizadas y Windows tira "Se ha terminado la conexión: Error inesperado de recepción".
  $params = @{ Method = $method; Uri = $url; Headers = $headers; UseBasicParsing = $true; TimeoutSec = 90; DisableKeepAlive = $true }
  # El Content-Type va solo cuando hay datos: en un GET sin cuerpo la API de Dragonfish puede responder 400/404
  if ($null -ne $body) {
    $params.ContentType = 'application/json; charset=utf-8'
    $params.Body = [System.Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Depth 10))
  }
  for ($i = 1; $i -le 3; $i++) {
    try { return Invoke-RestMethod @params }
    catch {
      # Solo se reintenta si se cortó la conexión (no si Dragonfish respondió un error), y nunca al
      # grabar un remito/pedido/cliente: si Dragonfish lo grabó antes de cortar, se duplicaría
      $corte = (-not $_.Exception.Response) -and ($_.Exception.Message -match '(?i)conexi|connection|recepci|receive')
      $seguro = ($method -eq 'GET') -or ($url -match '/Autenticar$')
      if (-not $corte -or -not $seguro -or $i -eq 3) { throw }
      Start-Sleep -Seconds (2 * $i)
    }
  }
}

function Get-DfSession {
  $df = "$($Cfg.DfUrl.TrimEnd('/'))/api.Dragonfish"
  Invoke-Json 'POST' "$df/Autenticar" @{} @{ IdCliente = $Cfg.DfIdCliente; JWToken = $Cfg.DfToken } | Out-Null
  return @{ Url = $df; Headers = @{ IdCliente = $Cfg.DfIdCliente; Authorization = $Cfg.DfToken; BaseDeDatos = $Cfg.DfBaseDeDatos } }
}

# Separa "Maria Laura Gomez" en nombres y apellido (la última palabra es el apellido)
function Split-Nombre($full) {
  $partes = @((("" + $full).Trim() -split '\s+') | Where-Object { $_ })
  if ($partes.Count -le 1) { return @{ Primer = ("" + $full).Trim(); Segundo = ''; Apellido = '' } }
  $ape = $partes[-1]
  $noms = $partes[0..($partes.Count - 2)]
  return @{ Primer = $noms[0]; Segundo = (($noms | Select-Object -Skip 1) -join ' '); Apellido = $ape }
}

# Situación fiscal y tipo de documento para Consumidor Final con DNI:
# se toman del config o se copian de un cliente "plantilla" ya cargado así en Dragonfish
$script:FiscalCF = $null
function Get-FiscalCF($dfs) {
  if ($script:FiscalCF) { return $script:FiscalCF }
  $sf = $Cfg.SituacionFiscalCF; $td = $Cfg.TipoDocumentoDNI
  if ((-not $sf -or -not $td) -and $Cfg.ClientePlantilla) {
    $p = Invoke-Json 'GET' "$($dfs.Url)/Cliente/$($Cfg.ClientePlantilla)/" $dfs.Headers $null
    if (-not $p -or -not $p.Codigo) { throw "No encontré el cliente plantilla $($Cfg.ClientePlantilla) en Dragonfish" }
    if (-not $sf) { $sf = $p.SituacionFiscal }
    if (-not $td) { $td = $p.TipoDocumento }
    Log "Plantilla $($Cfg.ClientePlantilla) ($($p.Nombre)): SituacionFiscal=$sf TipoDocumento=$td"
  }
  # Valores de Dragonfish (verificados con un cliente real): 3 = Consumidor Final, "05" = D.N.I.
  if (-not $sf) { $sf = 3 }
  if (-not $td) { $td = '05' }
  $script:FiscalCF = @{ SituacionFiscal = [int]$sf; TipoDocumento = ("" + $td) }
  return $script:FiscalCF
}

# Situación fiscal para clientas con CUIT. Los números salen de Dragonfish (ver un cliente con -VerCliente)
# y se cargan en config.json: "SituacionFiscalRI", "SituacionFiscalMONO", "SituacionFiscalEXENTO"
function Get-SituacionCuit($sit) {
  $v = $Cfg."SituacionFiscal$sit"
  # Verificados en Dragonfish: 1 = Responsable Inscripto, 7 = Responsable Monotributo
  if (($null -eq $v -or "$v" -eq '') -and $sit -eq 'RI') { $v = 1 }
  if (($null -eq $v -or "$v" -eq '') -and $sit -eq 'MONO') { $v = 7 }
  if ($null -eq $v -or "$v" -eq '') {
    throw "Falta en config.json 'SituacionFiscal$sit' (el número de esa situación fiscal en Dragonfish)"
  }
  return [int]$v
}

# Stock actual en Dragonfish de un artículo: devuelve @{ "COLOR|TALLE" = stock }
function Get-StockArticulo($dfs, $articulo) {
  $mapa = Get-StockConsulta $dfs $articulo $articulo $true
  # La búsqueda exacta de Dragonfish a veces no encuentra códigos con espacio (ej. "XY-501 J"):
  # en ese caso se busca por la parte de antes del espacio y se filtra el código exacto acá.
  if ($mapa.Count -eq 0 -and $articulo.Trim() -match '\s') {
    $prefijo = ($articulo.Trim() -split '\s+')[0]
    try { $mapa = Get-StockConsulta $dfs $articulo $prefijo $false }
    catch { $e = Get-ErrorBody $_; if ($e -notmatch 'HTTP 404') { throw } }
  }
  return $mapa
}

function Get-StockConsulta($dfs, $articulo, $query, $exacto) {
  $q = [uri]::EscapeDataString($query)
  $ex = if ($exacto) { '&exacto=true' } else { '' }
  $url = "$($dfs.Url)/ConsultaStockYPrecios/?query=$q$ex&stockcero=true&limit=500"
  $mapa = @{}
  try { $res = Invoke-Json 'GET' $url $dfs.Headers $null }
  catch { $e = Get-ErrorBody $_; if ($exacto -and $e -match 'HTTP 404') { return $mapa }; throw }
  $buscado = (($articulo.Trim()) -replace '\s+', ' ').ToUpper()
  foreach ($r in @($res.Resultados)) {
    if (((("" + $r.Articulo).Trim()) -replace '\s+', ' ').ToUpper() -ne $buscado) { continue }
    $k = (("" + $r.Color).Trim() + '|' + ("" + $r.Talle).Trim()).ToUpper()
    $mapa[$k] = [double]$r.Stock
  }
  return $mapa
}

# Código real del artículo en Dragonfish. Tiendanube no acepta espacios en el SKU y cambia cada espacio
# por "___" (ej. "ACC-CINTA BIFAZ" llega como "ACC-CINTA___BIFAZ"): si el código tal cual no existe, se prueba con espacios.
$CodigosArticulo = @{}
function Resolver-Articulo($dfs, $art, $ref) {
  if ($CodigosArticulo.ContainsKey($art)) { return $CodigosArticulo[$art] }
  $real = $art
  if ($art -match '_') {
    # Tal cual; si no existe, "___" = un espacio (lo que hace Tiendanube); por las dudas, cada "_" = un espacio.
    # Ojo: cuando el artículo no existe, Dragonfish responde 404 (no una lista vacía).
    foreach ($cand in @($art, ($art -replace '___', ' '), ($art -replace '_', ' ')) | Select-Object -Unique) {
      $hay = $false
      try { $hay = (Get-StockArticulo $dfs $cand).Count -gt 0 }
      catch { $e = Get-ErrorBody $_; if ($e -notmatch 'HTTP 404') { Log "[$ref] no pude verificar el código '$cand': $e" } }
      if ($hay) {
        $real = $cand
        if ($cand -ne $art) { Log "[$ref] artículo $art -> '$cand' (Tiendanube cambia espacios por ___)" }
        break
      }
    }
  }
  $CodigosArticulo[$art] = $real
  return $real
}

# Saca del remito lo que no tiene stock (Dragonfish no deja vender en negativo).
# Devuelve @{ Lineas = <las que van>; Faltantes = <lo que no hay> }
function Ajustar-PorStock($dfs, $lineas, $ref) {
  $stockPorArt = @{}
  $van = @(); $faltan = @()
  foreach ($l in $lineas) {
    $art = "" + $l.articulo
    if (-not $stockPorArt.ContainsKey($art)) {
      try { $stockPorArt[$art] = Get-StockArticulo $dfs $art }
      catch { Log "[$ref] no pude consultar stock de $($art): $(Get-ErrorBody $_)"; $stockPorArt[$art] = $null }
    }
    $mapa = $stockPorArt[$art]
    $k = (("" + $l.color).Trim() + '|' + ("" + $l.talle).Trim()).ToUpper()
    $pedida = [double]$l.cantidad
    if ($null -eq $mapa -or -not $mapa.ContainsKey($k)) {
      # Sin dato de stock: se manda igual y decide Dragonfish
      $van += $l; continue
    }
    $hay = [Math]::Floor([Math]::Max(0, $mapa[$k]))
    $enviar = [Math]::Min($pedida, $hay)
    $mapa[$k] = $mapa[$k] - $enviar   # por si el mismo artículo aparece dos veces
    if ($enviar -lt $pedida) {
      $faltan += @{ sku = $l.sku; nombre = "$($l.nombre) $($l.color) $($l.talle)".Trim(); pedida = $pedida; enviada = $enviar }
      Log "[$ref] sin stock suficiente: $($l.sku) pedida $pedida, hay $hay"
    }
    if ($enviar -gt 0) {
      $copia = @{}; foreach ($p in $l.PSObject.Properties) { $copia[$p.Name] = $p.Value }
      $copia.cantidad = $enviar
      $van += [pscustomobject]$copia
    }
  }
  return @{ Lineas = $van; Faltantes = $faltan }
}

# "R 0001-00030704" (la letra solo si es distinta de la inicial del comprobante)
function Format-Numero($r, $ini) {
  $letra = if ($r.Letra -and ("" + $r.Letra).Trim() -ne $ini) { "$($r.Letra) " } else { '' }
  return "{0} {1}{2:0000}-{3:00000000}" -f $ini, $letra, [int]$r.PuntoDeVenta, [int]$r.Numero
}

# Unir pedidos al último remito sin factura (apagado si no está en config.json)
$Unir = ($Cfg.UnirRemitos -eq $true -and $Cfg.Comprobante -ne 'Pedido')
if ($Unir) {
  $archivoUnir = Join-Path $Here 'unir-remitos.ps1'
  if (Test-Path $archivoUnir) { . $archivoUnir }
  else { Log 'Falta unir-remitos.ps1 en la carpeta del puente: sigo haciendo un remito por pedido'; $Unir = $false }
}

if ($VerStock) {
  $dfs = Get-DfSession
  $m = Get-StockArticulo $dfs $VerStock
  if ($m.Count -eq 0) { Write-Host "Dragonfish no devolvió stock para $VerStock" }
  $m.GetEnumerator() | Sort-Object Name | ForEach-Object { "{0,-20} {1}" -f $_.Name, $_.Value }
  exit 0
}

if ($VerCliente) {
  $dfs = Get-DfSession
  Invoke-Json 'GET' "$($dfs.Url)/Cliente/$VerCliente/" $dfs.Headers $null | ConvertTo-Json -Depth 6
  exit 0
}

# Evita dos ejecuciones al mismo tiempo
$Lock = Join-Path $Here 'bridge.lock'
if ((Test-Path $Lock) -and ((Get-Date) - (Get-Item $Lock).LastWriteTime).TotalMinutes -lt 10) { exit 0 }
Set-Content -Path $Lock -Value $PID

# Registro local de lo ya generado (si la app no recibió el aviso, no se duplica el remito)
$Enviados = @{}
if (Test-Path $SentFile) {
  (Get-Content $SentFile -Raw -Encoding UTF8 | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $Enviados[$_.Name] = $_.Value }
}
function Guardar-Enviados { $Enviados | ConvertTo-Json | Set-Content -Path $SentFile -Encoding UTF8 }

$AppHeaders = @{ Authorization = "Bearer $($Cfg.BridgeSecret)" }
# Las URLs de prueba de Vercel están protegidas: este header deja pasar al puente
if ($Cfg.VercelBypass) { $AppHeaders['x-vercel-protection-bypass'] = "" + $Cfg.VercelBypass }
function Informar($id, $ok, $comprobante, $errorMsg, $definitivo, $extra) {
  $body = @{ id = $id; ok = $ok; comprobante = $comprobante; error = $errorMsg; definitivo = [bool]$definitivo }
  if ($extra) { foreach ($k in $extra.Keys) { $body[$k] = $extra[$k] } }
  Invoke-Json 'POST' "$($Cfg.AppUrl)/api/dragonfish/resultado" $AppHeaders $body | Out-Null
}

try {
  if ($Unir -and -not $Cfg.DryRun) { try { Watch-Unidos } catch { Log "No pude controlar los remitos unidos: $(Get-ErrorBody $_)" } }

  $cola = Invoke-Json 'GET' "$($Cfg.AppUrl)/api/dragonfish/pendientes$(if ($Unir) { '?unir=1' })" $AppHeaders $null
  $lista = @($cola.consolidaciones)
  if ($lista.Count -eq 0) { Remove-Item $Lock -ErrorAction SilentlyContinue; exit 0 }
  Log "Pendientes: $($lista.Count)"

  try { $dfs = Get-DfSession }
  catch {
    # No se pudo hablar con Dragonfish: se avisa a la app (sigue en cola, la app manda un mail a Nadin)
    $msg = "No me pude conectar con Dragonfish en $($Cfg.DfUrl): $(Get-ErrorBody $_). Revisá que Dragonfish esté abierto y el puerto en config.json (DfUrl)."
    Log "ERROR $msg"
    if (-not $Cfg.DryRun) {
      foreach ($c in $lista) { try { Informar $c.id $false $null $msg $false @{ conexion = $true } } catch { Log "No se pudo informar el error: $(Get-ErrorBody $_)" } }
    }
    return
  }
  $Df = $dfs.Url
  $DfHeaders = $dfs.Headers

  foreach ($c in $lista) {
    try {
      # Ya generado en una corrida anterior: solo re-informamos
      if ($Enviados.ContainsKey($c.id)) {
        $fGuardados = @{}
        if ($Enviados.ContainsKey("$($c.id):faltantes")) { $fGuardados.faltantes = @(("" + $Enviados["$($c.id):faltantes"]) | ConvertFrom-Json) }
        if ($Enviados.ContainsKey("$($c.id):unido")) { $fGuardados.unido = ("" + $Enviados["$($c.id):unido"]) | ConvertFrom-Json }
        Informar $c.id $true $Enviados[$c.id] $null $false $fGuardados
        Log "[$($c.referencia)] ya estaba generado ($($Enviados[$c.id])), re-informado"
        continue
      }

      if (@($c.sinCodigo).Count -gt 0) {
        $msg = "Productos sin código Dragonfish (SKU ARTICULO#COLOR#TALLE): " + (@($c.sinCodigo) -join '; ')
        Log "[$($c.referencia)] ERROR $msg"
        if (-not $Cfg.DryRun) { Informar $c.id $false $null $msg $true }
        continue
      }

      $rev = $c.revendedora
      $sit = if ($rev.situacionFiscal) { ("" + $rev.situacionFiscal).ToUpper() } else { 'CF' }
      $cuit = ("" + $rev.cuit) -replace '\D', ''
      $dni = ("" + $rev.dni) -replace '\D', ''

      # Qué código de cliente usar (regla Nadin: el código es el DNI; si no tiene, el CUIT)
      #  - Si Nadin le cargó un código de Dragonfish (clientes viejos), se usa ese y no se crea nada.
      #  - Si no, se busca en este orden: DNI del perfil -> DNI dentro del CUIT -> primeros 10 del CUIT.
      #  - Si no existe con ninguno, se crea: persona = DNI; empresa (CUIT 30/33/34) = primeros 10 del CUIT.
      $codFijo = ("" + $rev.codigoDragonfish).Trim()
      $usaCuit = ($sit -ne 'CF')
      $dniValido = ($dni -and [int64]$dni -ge 100000)   # descarta DNI vacíos o de relleno (00000002)
      if ($usaCuit -and $cuit.Length -ne 11 -and -not $codFijo) {
        $msg = "La revendedora $($rev.name) es $sit pero no tiene un CUIT válido cargado. Que lo complete en su perfil y reintentá."
        Log "[$($c.referencia)] ERROR $msg"
        if (-not $Cfg.DryRun) { Informar $c.id $false $null $msg $true }
        continue
      }
      if (-not $usaCuit -and -not $dniValido -and -not $codFijo) {
        $msg = "La revendedora $($rev.name) tiene un DNI inválido ('$($rev.dni)'). Corregilo en la app y reintentá."
        Log "[$($c.referencia)] ERROR $msg"
        if (-not $Cfg.DryRun) { Informar $c.id $false $null $msg $true }
        continue
      }

      $candidatos = @()
      if ($codFijo) {
        $candidatos = @($codFijo)
        $codCliente = $codFijo
      }
      else {
        $dniCorto = if ($dniValido) { $dni.Substring(0, [Math]::Min(10, $dni.Length)) } else { $null }
        $esEmpresa = $false; $dniDeCuit = $null; $cuit10 = $null
        if ($cuit.Length -eq 11) {
          $esEmpresa = @('30', '33', '34') -contains $cuit.Substring(0, 2)
          $dniDeCuit = ($cuit.Substring(2, 8)).TrimStart('0')
          $cuit10 = $cuit.Substring(0, 10)
        }
        foreach ($x in @($dniCorto, $(if (-not $esEmpresa) { $dniDeCuit }), $cuit10)) {
          if ($x -and -not ($candidatos -contains $x)) { $candidatos += $x }
        }
        # Código con el que se crearía si no existe
        $codCliente = if ($esEmpresa) { $cuit10 } elseif ($dniCorto) { $dniCorto } elseif ($dniDeCuit) { $dniDeCuit } else { $cuit10 }
      }

      # Cliente: existe solo si Dragonfish devuelve ESE código (algunas versiones responden 200 vacío)
      $existe = $false
      foreach ($cand in $candidatos) {
        try {
          $cliDf = Invoke-Json 'GET' "$Df/Cliente/$cand/" $DfHeaders $null
          if ($cliDf -and $cliDf.Codigo -and (("" + $cliDf.Codigo).Trim() -eq $cand)) {
            $existe = $true
            $codCliente = $cand
            Log "[$($c.referencia)] cliente $cand encontrado: $($cliDf.Nombre)"
            break
          }
        }
        catch {
          $e = Get-ErrorBody $_
          if ($e -match '(HTTP 404|\b404\b)') { continue }   # no existe con este código
          # 400 al LEER un cliente: la API de Dragonfish tiene un error interno al mostrar clientes
          # ("Additional text encountered after finished reading JSON content"), exista o no.
          # No sabemos si existe: se intenta crear con el código del DNI/CUIT y, si el alta da 400, ya existe.
          if ($e -match '(HTTP 400|\b400\b)') {
            Log "[$($c.referencia)] Dragonfish no pudo mostrar el cliente $cand (HTTP 400, error de la API de Zoo Logic)"
            continue
          }
          throw
        }
      }
      if (-not $existe) { Log "[$($c.referencia)] no está con ninguno de estos códigos: $($candidatos -join ', ')" }
      if (-not $existe) {
        if ($codFijo) { throw "El código de Dragonfish $codFijo cargado para $($rev.name) no existe" }
        if (-not $Cfg.CrearClientes) { throw "El cliente $codCliente no existe en Dragonfish" }
        $telCliente = ("" + $rev.telefono) -replace '\D', ''
        if ($telCliente.Length -gt 15) { $telCliente = $telCliente.Substring($telCliente.Length - 15) }
        $base = @{
          Codigo = $codCliente
          Pais = 'AR'
          EMail = $rev.email
          # Teléfono solo con números (los "+54 9 341 ..." con espacios y guiones pueden hacer fallar el alta)
          Movil = $telCliente
          ListaDePrecio = $Cfg.ListaDePrecios
        }
        if ($Cfg.Vendedor) { $base.Vendedor = $Cfg.Vendedor }
        if ($usaCuit) {
          # Monotributo / RI / Exento: CUIT con guiones (30-71825417-1) y razón social como nombre
          $sfCodigo = Get-SituacionCuit $sit
          $base.SituacionFiscal = $sfCodigo
          # Así lo guarda Dragonfish (verificado con un cliente RI): CUIT sin guiones y razón social en Nombre y PrimerNombre
          $base.CUIT = $cuit
          $base.CUITDocumento = $cuit
          $razon = (("" + $(if ($rev.razonSocial) { $rev.razonSocial } else { $rev.name })).Trim())
          $base.Nombre = $razon
          $base.PrimerNombre = $razon
        }
        else {
          # Consumidor Final con DNI -> el DNI va en Código y en Nro. de documento
          $fis = Get-FiscalCF $dfs
          $n = Split-Nombre $rev.name
          $base.SituacionFiscal = $fis.SituacionFiscal
          $base.TipoDocumento = $fis.TipoDocumento
          $base.NroDocumento = $codCliente
          $base.PrimerNombre = $n.Primer.ToUpper()
          $base.SegundoNombre = $n.Segundo.ToUpper()
          $base.Apellido = $n.Apellido.ToUpper()
          # Mismo formato que Dragonfish: "APELLIDO, NOMBRES"
          $base.Nombre = ($(if ($n.Apellido) { "$($n.Apellido), " } else { '' }) + ("$($n.Primer) $($n.Segundo)").Trim()).ToUpper()
        }
        if ($Cfg.DryRun) { Log "[$($c.referencia)] (prueba) crearía cliente: $($base | ConvertTo-Json -Compress)" }
        else {
          $creado = $true
          try { Invoke-Json 'POST' "$Df/Cliente/" $DfHeaders $base | Out-Null }
          catch {
            $e = Get-ErrorBody $_
            # 400 al crear: casi siempre es que ya existe (cargado a mano). Se sigue con ese código;
            # si de verdad no existe, el remito va a fallar y se informa.
            if ($e -notmatch '(HTTP 400|\b400\b)') { throw "Dragonfish no dejó crear el cliente $codCliente ($e). Datos enviados: $($base | ConvertTo-Json -Compress)" }
            Log "[$($c.referencia)] Dragonfish no dejó crear el cliente $codCliente (HTTP 400): seguramente ya existe, sigo con ese código"
            $creado = $false
          }
          $chk = $null
          if ($creado) { try { $chk = Invoke-Json 'GET' "$Df/Cliente/$codCliente/" $DfHeaders $null } catch { } }
          if ($creado) { Log "[$($c.referencia)] cliente $codCliente creado: $($chk.Nombre) (SF=$($chk.SituacionFiscal) Doc=$($chk.TipoDocumento) $($chk.NroDocumento) CUIT=$($chk.CUIT))" }
        }
      }

      # Código real de cada artículo en Dragonfish (los "_" del SKU pueden ser espacios)
      foreach ($l in @($c.lineas)) { $l.articulo = Resolver-Articulo $dfs ("" + $l.articulo) $c.referencia }

      # Unir remitos: ¿este pedido ya está en un remito (se cortó antes de confirmarlo)? ¿cuál es el último de la clienta?
      $ultimo = $null
      $noUnido = $null
      $yaCargados = @()
      if ($Unir) {
        $remitos = @()
        try { $remitos = @(Get-RemitosCliente $dfs $codCliente) }
        catch {
          # Sin la lista no se sabe si hay que sumar: se reintenta en las próximas corridas y, si sigue, va en remito nuevo
          $e = Get-ErrorBody $_
          if ([int]$c.intentos -lt 2) { throw "No pude ver los remitos de la clienta $($codCliente): $e" }
          $noUnido = "No pude ver los remitos anteriores de la clienta ($e)"
          Log "[$($c.referencia)] $noUnido"
        }
        # Pedidos que ya se habían mandado antes: si ese remito sigue vivo no se cargan otra vez; si lo borraron, sí
        foreach ($g in @(@($c.repetidos) | Where-Object { $_ })) {
          $vivo = $remitos | Where-Object { -not (Test-Anulado $_) -and -not (Test-Cancelado $_) -and (Format-Numero $_ 'R') -eq $g.comprobante } | Select-Object -First 1
          if ($vivo) {
            $yaCargados += @{ comprobante = $g.comprobante; pedidos = $g.pedidos }
            Log "[$($c.referencia)] $($g.pedidos) pedidos ya estaban en $($g.comprobante), no se cargan otra vez"
          }
          else { $c.lineas = @(@($c.lineas) + @($g.lineas) | Where-Object { $_ }) }
        }
        $previo = $remitos | Where-Object { Test-TieneReferencia $_ $c.referencia } | Select-Object -First 1
        if ($previo) {
          $numero = Format-Numero $previo 'R'
          $extra = @{}
          if ($Enviados.ContainsKey("$($c.id):plan")) { $extra = Get-ExtraDelPlan (("" + $Enviados["$($c.id):plan"]) | ConvertFrom-Json) $previo $c }
          if (-not $Cfg.DryRun) {
            $Enviados[$c.id] = $numero
            Guardar-Enviados
            $extra.repetidos = $yaCargados
            Informar $c.id $true $numero $null $false $extra
          }
          Log "[$($c.referencia)] el pedido ya estaba en el remito $numero, no se vuelve a cargar"
          continue
        }
        if (@($c.lineas).Count -eq 0 -and $yaCargados.Count) {
          if (-not $Cfg.DryRun) { Informar $c.id $true $yaCargados[0].comprobante $null $false @{ repetidos = $yaCargados } }
          continue
        }
        $ultimo = Get-UltimoRemito $remitos
      }

      # Stock: lo que no hay se saca del remito y se le avisa a la revendedora (no se frena todo el envío)
      $lineasEnviar = @($c.lineas)
      $faltantes = @()
      if ($Cfg.ValidarStock -ne $false) {
        $aj = Ajustar-PorStock $dfs $lineasEnviar $c.referencia
        $lineasEnviar = @($aj.Lineas); $faltantes = @($aj.Faltantes)
      }
      if ($lineasEnviar.Count -eq 0) {
        $msg = "Sin stock de ningún producto del envío"
        Log "[$($c.referencia)] $msg"
        if (-not $Cfg.DryRun) { Informar $c.id $false $null $msg $true @{ sinStock = $true; faltantes = $faltantes } }
        continue
      }

      if ($Unir -and -not $noUnido) {
        if (-not $Cfg.DryRun) {
          # Se anota qué se va a cargar: si se corta justo al grabar, la próxima corrida lo reconoce
          $Enviados["$($c.id):plan"] = (@{ lineas = $lineasEnviar; faltantes = $faltantes } | ConvertTo-Json -Compress -Depth 5)
          Guardar-Enviados
        }
        $u = Add-PedidoARemito $dfs $c $ultimo $lineasEnviar $faltantes
        if ($u.Lineas) { $lineasEnviar = @($u.Lineas) }
        if ($u.ContainsKey('Faltantes')) { $faltantes = @($u.Faltantes) }
        if ($u.Estado -eq 'prueba') { continue }
        if ($u.Estado -eq 'revisar') {
          Log "[$($c.referencia)] ERROR $($u.Motivo)"
          Informar $c.id $false $null $u.Motivo $true
          continue
        }
        if ($u.Estado -eq 'sinstock') {
          Informar $c.id $false $null 'Sin stock de ningún producto del envío' $true @{ sinStock = $true; faltantes = $faltantes }
          continue
        }
        if ($u.Estado -eq 'unido') {
          $Enviados[$c.id] = $u.Numero
          $Enviados["$($c.id):unido"] = ($u.Info | ConvertTo-Json -Compress -Depth 5)
          if ($faltantes.Count) { $Enviados["$($c.id):faltantes"] = ($faltantes | ConvertTo-Json -Compress -Depth 4) }
          $Enviados.Remove("$($c.id):plan")
          Guardar-Enviados
          Add-Unido $c $u.Codigo $u.Numero
          Informar $c.id $true $u.Numero $null $false @{ faltantes = $faltantes; unido = $u.Info; repetidos = $yaCargados }
          Log "[$($c.referencia)] OK sumado al remito $($u.Numero) ($($lineasEnviar.Count) líneas, $($faltantes.Count) sin stock)"
          continue
        }
        Log "[$($c.referencia)] remito nuevo: $($u.Motivo)"
        if ($u.Aviso) { $noUnido = $u.Motivo }
      }

      $endpoint = if ($Cfg.Comprobante -eq 'Pedido') { 'Pedido' } else { 'Remito' }
      $motivo = if ($Cfg.Motivo) { "" + $Cfg.Motivo } else { 'APP' }   # sin motivo Dragonfish no graba
      $r = $null
      for ($intento = 1; $intento -le 2 -and -not $r; $intento++) {
        $detalle = @()
        foreach ($l in $lineasEnviar) {
          $detalle += @{ Articulo = $l.articulo; Color = $l.color; Talle = $l.talle; Cantidad = [double]$l.cantidad; Precio = [double]$l.precio }
        }
        $obs = "App Revendedoras $($c.referencia) | Pago: $($c.formaPago) | Entrega: $($c.tipoEnvio)"
        if ($c.transporte) { $obs += " ($($c.transporte))" }
        if ($faltantes.Count) { $obs += " | Sin stock: $($faltantes.Count)" }
        $comp = @{
          Cliente = $codCliente
          Motivo = $motivo
          ListaDePrecios = $Cfg.ListaDePrecios
          NroOPEcommerce = $c.referencia
          Obs = $obs.Substring(0, [Math]::Min(250, $obs.Length))
          FacturaDetalle = $detalle
        }
        if ($Cfg.Vendedor) { $comp.Vendedor = $Cfg.Vendedor }

        if ($Cfg.DryRun) {
          Log "[$($c.referencia)] (prueba) generaría $endpoint con $($detalle.Count) líneas, $($faltantes.Count) sin stock: $($comp | ConvertTo-Json -Depth 6 -Compress)"
          break
        }
        try { $r = Invoke-Json 'POST' "$Df/$endpoint/" $DfHeaders $comp }
        catch {
          $err = Get-ErrorBody $_
          # Se vendió en el salón justo en el medio: se vuelve a mirar el stock y se reintenta una vez
          if ($intento -eq 1 -and $err -match '(?i)stock') {
            Log "[$($c.referencia)] Dragonfish rechazó por stock, reviso de nuevo: $err"
            $aj = Ajustar-PorStock $dfs @($c.lineas) $c.referencia
            $lineasEnviar = @($aj.Lineas); $faltantes = @($aj.Faltantes)
            if ($lineasEnviar.Count -eq 0) { break }
            continue
          }
          # Dragonfish a veces rechaza con 400 sin explicar: casi siempre es un artículo/color/talle que no existe
          if ($err -match 'HTTP 400') {
            $arts = (@($lineasEnviar) | ForEach-Object { "$($_.articulo) $($_.color) $($_.talle)" }) -join '; '
            throw "Dragonfish rechazó el remito ($err). Revisá que existan estos artículos con ese color y talle: $arts"
          }
          throw
        }
      }
      if ($Cfg.DryRun) { continue }
      if (-not $r) {
        $msg = "Sin stock de ningún producto del envío"
        Log "[$($c.referencia)] $msg"
        Informar $c.id $false $null $msg $true @{ sinStock = $true; faltantes = $faltantes }
        continue
      }

      $numero = Format-Numero $r $endpoint.Substring(0,1)
      $Enviados[$c.id] = $numero
      if ($faltantes.Count) { $Enviados["$($c.id):faltantes"] = ($faltantes | ConvertTo-Json -Compress -Depth 4) }
      $Enviados.Remove("$($c.id):plan")
      Guardar-Enviados
      Informar $c.id $true $numero $null $false @{ faltantes = $faltantes; noUnido = $noUnido; repetidos = $yaCargados }
      Log "[$($c.referencia)] OK $endpoint $numero ($($detalle.Count) líneas, $($faltantes.Count) sin stock)"
    }
    catch {
      $msg = Get-ErrorBody $_
      Log "[$($c.referencia)] ERROR $msg"
      if (-not $Cfg.DryRun) { try { Informar $c.id $false $null $msg $false } catch { Log "No se pudo informar el error: $(Get-ErrorBody $_)" } }
    }
  }
}
catch {
  Log "ERROR general: $(Get-ErrorBody $_)"
}
finally {
  Remove-Item $Lock -ErrorAction SilentlyContinue
}
