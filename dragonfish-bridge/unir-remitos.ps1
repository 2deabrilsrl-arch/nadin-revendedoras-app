<#
  Unir pedidos de la app al último remito SIN FACTURA de la clienta
  ----------------------------------------------------------------
  Lo carga bridge.ps1 (usa sus funciones: Log, Invoke-Json, Get-ErrorBody, Ajustar-PorStock, Format-Numero).
  Se prende con "UnirRemitos": true en config.json. Apagado, el puente trabaja como siempre.

  Regla (Nadin, 24/12/2026):
   1. Se mira SOLO el último remito de la clienta (fecha más nueva), sin contar anulados ni cancelados.
   2. Sin factura (manual o electrónica) -> se le agrega el pedido. Con factura, o sin remito -> remito nuevo.
   3. Al agregar, la app avisa por mail a Nadin qué se sumó y a qué remito.

  Cuidados:
   - La marca "+APP-XXXXXXXX" en Observaciones dice qué pedidos ya están en el remito: un reintento no suma dos veces.
   - Antes de modificar se guarda el remito como estaba en respaldos\ y después se relee y se compara renglón por renglón.
   - Si Dragonfish no deja modificarlo, se hace un remito nuevo y se avisa: el pedido no se pierde.
#>

$TiposFactura = @(1, 27)      # 1 = Factura manual, 27 = Factura electrónica
$TipoCancelacion = 12
$TipoOpEcommerce = 99
$LargoObs = 250

# GET que lee la respuesta como UTF-8. Hace falta acá porque lo leído se vuelve a grabar: si PowerShell 5
# interpretara mal los acentos, "Algodón" quedaría roto en el remito.
function Get-DfUtf8($url, $headers) {
  for ($i = 1; $i -le 3; $i++) {
    try {
      $w = Invoke-WebRequest -Method GET -Uri $url -Headers $headers -UseBasicParsing -TimeoutSec 90 -DisableKeepAlive
      $texto = [System.Text.Encoding]::UTF8.GetString($w.RawContentStream.ToArray())
      return @{ Texto = $texto; Datos = ($texto | ConvertFrom-Json) }
    }
    catch {
      $corte = (-not $_.Exception.Response) -and ($_.Exception.Message -match '(?i)conexi|connection|recepci|receive|response ended')
      if (-not $corte -or $i -eq 3) { throw }
      Start-Sleep -Seconds (2 * $i)
    }
  }
}

function Test-No404($err) { return -not ($err.Exception.Response -and [int]$err.Exception.Response.StatusCode -eq 404) }

# Fecha de Dragonfish ("/Date(1797732308000-0300)/", que PowerShell a veces ya convierte a fecha) -> milisegundos
function Get-Ms($v) {
  if ($null -eq $v) { return [int64]0 }
  if ($v -is [datetime]) {
    $epoca = New-Object DateTime 1970, 1, 1, 0, 0, 0, ([DateTimeKind]::Utc)
    return [int64][Math]::Round(($v.ToUniversalTime() - $epoca).TotalMilliseconds)
  }
  if (("" + $v) -match '/Date\((-?\d+)') { return [int64]$Matches[1] }
  return [int64]0
}

function Txt($v) { return ([string]$v).Trim() }
function Get-Renglones($r) { return @(@($r.FacturaDetalle) | Where-Object { $_ -and (Txt $_.Articulo) }) }
function Get-Afectados($r) { return @(@($r.CompAfec) | Where-Object { $_ }) }

function Test-Anulado($r) { return (@(Get-Renglones $r).Count -eq 0) }   # al anular, Dragonfish vacía el detalle
function Test-Cancelado($r) {
  return (@(Get-Afectados $r | Where-Object { [int]$_.TipoComprobante -eq $TipoCancelacion -or $_.TipoCompCaracter -match '^\s*Cancelaci' }).Count -gt 0)
}
function Get-Factura($r) {
  return (Get-Afectados $r | Where-Object { $TiposFactura -contains [int]$_.TipoComprobante -or $_.TipoCompCaracter -match '^\s*Factura' } | Select-Object -First 1)
}

# La referencia del pedido figura en el remito (como remito propio o como agregado)
function Test-TieneReferencia($r, $ref) {
  $patron = '(^|[^A-Z0-9])' + [regex]::Escape($ref) + '($|[^A-Z0-9])'
  return ((("" + $r.NroOPEcommerce) -match $patron) -or (("" + $r.Obs) -match $patron))
}

# Todos los remitos de una clienta. Dragonfish ignora los filtros que no conoce y devuelve todo:
# si viene un remito de otra clienta, el filtro no funcionó y no se puede confiar en el resultado.
# Tampoco los manda ordenados por fecha: hay que leer todas las páginas para saber cuál es el último.
function Get-RemitosCliente($dfs, $cod) {
  $todos = @()
  $porPagina = 50
  for ($pag = 1; $pag -le 20; $pag++) {
    $url = "$($dfs.Url)/Remito/?Cliente=$([uri]::EscapeDataString($cod))&page=$pag&limit=$porPagina"
    try { $res = (Get-DfUtf8 $url $dfs.Headers).Datos }
    catch { if (Test-No404 $_) { throw }; return $todos }   # 404 = sin remitos (o sin más páginas)
    $filas = @(@($res.Resultados) | Where-Object { $_ })
    foreach ($r in $filas) {
      $cli = (Txt $r.Cliente)
      if ($cli -and $cli -ne $cod) { throw "Dragonfish no filtró los remitos por clienta (pedí $cod y vino $cli)" }
      if ($cli) { $todos += $r }
    }
    if ($filas.Count -lt $porPagina) { return $todos }
  }
  throw "La clienta $cod tiene demasiados remitos para revisar"
}

# El último remito vivo (ni anulado ni cancelado): fecha más nueva y, si empatan, número más alto
function Get-UltimoRemito($remitos) {
  return (@($remitos) | Where-Object { $_ -and -not (Test-Anulado $_) -and -not (Test-Cancelado $_) } |
    Sort-Object @{ Expression = { Get-Ms $_.Fecha } }, @{ Expression = { [int64]$_.Numero } } |
    Select-Object -Last 1)
}

# Por qué NO se le puede sumar un pedido a este remito ('' = se puede)
function Get-MotivoNoUnir($r) {
  if (Test-Anulado $r) { return 'está anulado' }
  if (Test-Cancelado $r) { return 'está cancelado' }
  $f = Get-Factura $r
  if ($f) { return "ya tiene factura ($(Txt $f.TipoCompCaracter))" }
  $otro = Get-Afectados $r | Where-Object { [int]$_.TipoComprobante -ne $TipoOpEcommerce } | Select-Object -First 1
  if ($otro) { return "tiene otro comprobante asociado ($(Txt $otro.TipoCompCaracter))" }
  $motivo = (Txt $r.Motivo).ToUpper()
  $excluidos = if ($null -ne $Cfg.UnirMotivosExcluidos) { @($Cfg.UnirMotivosExcluidos) } else { @('WEB', 'MEL') }
  if (@($excluidos | ForEach-Object { (Txt $_).ToUpper() }) -contains $motivo) { return "es de otro canal (motivo $motivo)" }
  if ((Txt $r.ListaDePrecios).ToUpper() -ne (Txt $Cfg.ListaDePrecios).ToUpper()) { return "usa otra lista de precios ($($r.ListaDePrecios))" }
  if (("" + $r.ClienteDescripcion) -match '(?i)consumidor\s+final') { return 'es de Consumidor Final' }
  if ($r.MercaderiaConsignacion -eq $true) { return 'es mercadería en consignación' }
  if (@(@($r.KitsDetalle) | Where-Object { $_ }).Count -gt 0) { return 'tiene kits' }
  return ''
}

# Observaciones con la marca del pedido. Nunca se recorta la marca: si no entra, devuelve $null
function New-Obs($obsActual, $c) {
  $base = (Txt $obsActual)
  $marca = "+$($c.referencia)"
  $detalle = " | Pago: $($c.formaPago) | Entrega: $($c.tipoEnvio)"
  if ($c.transporte) { $detalle += " ($($c.transporte))" }
  foreach ($agregado in @("$marca$detalle", $marca)) {
    $nueva = "$base $agregado".Trim()
    if ($nueva.Length -le $LargoObs) { return $nueva }
  }
  return $null
}

# Cuerpo del PUT: la cabecera y TODOS los renglones que ya estaban (con lo cargado a mano en el local),
# más los del pedido. Los totales e impuestos no se mandan: los calcula Dragonfish.
function New-CuerpoUnido($r, $obs, $lineas) {
  $cuerpo = [ordered]@{}
  foreach ($k in @('Codigo', 'Letra', 'PuntoDeVenta', 'Numero', 'Cliente', 'ClienteDescripcion', 'Vendedor', 'ListaDePrecios', 'ForPago',
      'Motivo', 'Transportista', 'DireccionEntrega', 'Despachos', 'NroOPEcommerce', 'MonedaComprobante', 'Cotizacion',
      'EntregaPosteriorVirtual', 'MercaderiaConsignacion', 'PorcentajeDescuento', 'MontoDescuento3', 'RecargoPorcentaje', 'RecargoMonto2')) {
    if ($null -ne $r.$k) { $cuerpo[$k] = $r.$k }
  }
  $cuerpo['Fecha'] = "/Date($(Get-Ms $r.Fecha)-0300)/"
  $cuerpo['Obs'] = $obs
  $detalle = @()
  $max = 0
  foreach ($x in (Get-Renglones $r)) {
    $max = [Math]::Max($max, [int]$x.NroItem)
    $ren = [ordered]@{
      NroItem = [int]$x.NroItem; Articulo = $x.Articulo; ArticuloDetalle = $x.ArticuloDetalle; Color = $x.Color; Talle = $x.Talle
      Cantidad = [double]$x.Cantidad; Precio = [double]$x.Precio
    }
    if ([double]$x.Descuento -ne 0) { $ren['Descuento'] = [double]$x.Descuento }
    elseif ([double]$x.MontoDescuento -ne 0) { $ren['MontoDescuento'] = [double]$x.MontoDescuento }
    $detalle += $ren
  }
  foreach ($l in $lineas) {
    $max++
    $detalle += [ordered]@{ NroItem = $max; Articulo = $l.articulo; Color = $l.color; Talle = $l.talle; Cantidad = [double]$l.cantidad; Precio = [double]$l.precio }
  }
  $cuerpo['FacturaDetalle'] = $detalle
  return $cuerpo
}

function Get-Clave($articulo, $color, $talle, $precio) {
  return ("{0}|{1}|{2}|{3:0.00}" -f (Txt $articulo), (Txt $color), (Txt $talle), [double]$precio).ToUpper()
}
function Get-Cantidades($renglones, [switch]$SinPrecio) {
  $m = @{}
  foreach ($x in @($renglones)) { $k = Get-Clave $x.Articulo $x.Color $x.Talle $(if ($SinPrecio) { 0 } else { $x.Precio }); $m[$k] = [double]$m[$k] + [double]$x.Cantidad }
  return $m
}

function Get-Firma($lineas) {
  return ((@($lineas | Where-Object { $_ } | ForEach-Object { "$(Get-Clave $_.articulo $_.color $_.talle $_.precio)=$([double]$_.cantidad)" }) | Sort-Object) -join ';')
}

# Compara el remito releído con lo que tenía que quedar. Devuelve los renglones que no coinciden.
# Dragonfish junta en un solo renglón la misma prenda, y ahí queda un solo precio: por eso las cantidades
# (lo que no puede fallar) se comparan sin precio, y las diferencias de precio van aparte, como aviso.
function Compare-Remito($antes, $despues, $lineas, [switch]$ConPrecio) {
  $esperado = Get-Cantidades (Get-Renglones $antes) -SinPrecio:(-not $ConPrecio)
  foreach ($l in $lineas) { $k = Get-Clave $l.articulo $l.color $l.talle $(if ($ConPrecio) { $l.precio } else { 0 }); $esperado[$k] = [double]$esperado[$k] + [double]$l.cantidad }
  $real = Get-Cantidades (Get-Renglones $despues) -SinPrecio:(-not $ConPrecio)
  $difs = @()
  foreach ($k in @(@($esperado.Keys) + @($real.Keys) | Sort-Object -Unique)) {
    if ([Math]::Abs([double]$esperado[$k] - [double]$real[$k]) -gt 0.001) {
      $que = if ($ConPrecio) { ($k -replace '\|', ' ') } else { (($k -split '\|')[0..2] -join ' ') }
      $difs += "$que tenía que quedar en $([double]$esperado[$k]) y quedó en $([double]$real[$k])"
    }
  }
  return $difs
}

function Save-Respaldo($numero, $ref, $texto) {
  $dir = Join-Path $Here 'respaldos'
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
  $archivo = Join-Path $dir ("{0}_{1}_{2}.json" -f ($numero -replace '[^0-9A-Za-z-]', '_'), $ref, (Get-Date -Format 'yyyyMMdd-HHmmss'))
  [System.IO.File]::WriteAllText($archivo, $texto, (New-Object System.Text.UTF8Encoding $false))
  return $archivo
}

# Lo que la app pone en el mail a Nadin
function New-InfoUnion($antes, $despues, $c, $lineas) {
  $notas = @()
  $pd = [double]$antes.PorcentajeDescuento
  if ($pd -gt 0) { $notas += "El remito tiene $pd% de descuento, que ahora también alcanza a lo agregado." }
  $caja = @(Get-Renglones $antes | Where-Object { $_.Articulo -match '^(CONTROL|EMBALAJE|SUC|DOM|CADETE|ENVIO|FLETE)' } | ForEach-Object { (Txt $_.Articulo) })
  if ($caja.Count) { $notas += "El remito ya tenía cargado: $($caja -join ', '). Fijate si la caja ya está armada o despachada." }
  $yaEstaban = Get-Cantidades (Get-Renglones $antes) -SinPrecio
  $rep = @($lineas | Where-Object { $yaEstaban.ContainsKey((Get-Clave $_.articulo $_.color $_.talle 0)) } | ForEach-Object { "$($_.articulo) $($_.color) $($_.talle)" })
  if ($rep.Count) { $notas += "Estos artículos ya estaban en el remito, fijate que no sea un pedido repetido: $($rep -join ', ')." }
  if (("" + $antes.Obs) -match 'Pago: ([^|+]+)' -and $Matches[1].Trim() -ne (Txt $c.formaPago)) { $notas += "Cambia la forma de pago: el remito decía $($Matches[1].Trim()) y este pedido dice $($c.formaPago)." }
  if (("" + $antes.Obs) -match 'Entrega: ([^|+]+)') {
    $entrega = "$($c.tipoEnvio)" + $(if ($c.transporte) { " ($($c.transporte))" } else { '' })
    if ($Matches[1].Trim() -ne $entrega.Trim()) { $notas += "Cambia la entrega: el remito decía $($Matches[1].Trim()) y este pedido dice $entrega." }
  }
  if (@(Compare-Remito $antes $despues $lineas -ConPrecio).Count) {
    $precios = @(foreach ($l in $lineas) {
      $viejo = Get-Renglones $antes | Where-Object { (Get-Clave $_.Articulo $_.Color $_.Talle 0) -eq (Get-Clave $l.articulo $l.color $l.talle 0) -and [double]$_.Precio -ne [double]$l.precio } | Select-Object -First 1
      if ($viejo) { "$($l.articulo) $($l.color) $($l.talle) estaba a $([double]$viejo.Precio) y el pedido dice $([double]$l.precio)" }
    })
    $notas += "Revisá los precios$(if ($precios.Count) { ': ' + ($precios -join '; ') }). Dragonfish junta la misma prenda en un renglón y deja un solo precio."
  }
  if ((Txt $antes.Motivo) -ne (Txt $Cfg.Motivo)) { $notas += "El remito no era de la app (motivo $(Txt $antes.Motivo))." }
  $agregado = 0.0
  foreach ($l in $lineas) { $agregado += [double]$l.cantidad * [double]$l.precio }
  $esperado = [double]$antes.Total + $agregado * (1 - $pd / 100)
  if ([double]$antes.RecargoPorcentaje -eq 0 -and [Math]::Abs([double]$despues.Total - $esperado) -gt 5) {
    $notas += "Revisá el total: esperaba $([Math]::Round($esperado, 2)) y quedó en $($despues.Total)."
  }
  return @{
    cliente = (Txt $antes.ClienteDescripcion); codigoCliente = (Txt $antes.Cliente)
    totalAntes = [double]$antes.Total; totalDespues = [double]$despues.Total; notas = $notas
    agregados = @($lineas | ForEach-Object { @{ sku = $_.sku; nombre = $_.nombre; articulo = $_.articulo; color = $_.color; talle = $_.talle; cantidad = [double]$_.cantidad; precio = [double]$_.precio } })
  }
}

# Suma el pedido al último remito de la clienta. Devuelve Estado:
#   unido   -> quedó sumado y verificado
#   crear   -> hay que hacer un remito nuevo (Motivo; Aviso = $true si conviene avisarle a Nadin)
#   revisar -> se grabó algo que no coincide: lo tiene que mirar una persona, no se reintenta
# Tira error si no se sabe qué pasó (se cortó la conexión): la próxima corrida busca la marca y sigue.
function Add-PedidoARemito($dfs, $c, $ultimo, $lineas, $faltantes) {
  if (-not $ultimo) { return @{ Estado = 'crear'; Motivo = 'la clienta no tiene remitos' } }
  $numero = Format-Numero $ultimo 'R'
  $porque = Get-MotivoNoUnir $ultimo
  if ($porque) { return @{ Estado = 'crear'; Motivo = "el último remito $numero $porque" } }

  $url = "$($dfs.Url)/Remito/$([uri]::EscapeDataString((Txt $ultimo.Codigo)))/"
  for ($intento = 1; $intento -le 2; $intento++) {
    # Se relee justo antes de modificar: pudo cambiar en el local mientras tanto
    $leido = Get-DfUtf8 $url $dfs.Headers
    $antes = $leido.Datos
    if ((Txt $antes.Codigo) -ne (Txt $ultimo.Codigo)) { throw "Dragonfish devolvió otro remito al pedir $numero" }
    $porque = Get-MotivoNoUnir $antes
    if ($porque) { return @{ Estado = 'crear'; Motivo = "el último remito $numero $porque" } }
    $obs = New-Obs $antes.Obs $c
    if (-not $obs) { return @{ Estado = 'crear'; Motivo = "en las observaciones del remito $numero no entra otro pedido"; Aviso = $true } }

    if ($Cfg.DryRun) {
      Log "[$($c.referencia)] (prueba) sumaría $(@($lineas).Count) líneas al remito $($numero): $((New-CuerpoUnido $antes $obs $lineas) | ConvertTo-Json -Depth 6 -Compress)"
      return @{ Estado = 'prueba' }
    }

    $respaldo = Save-Respaldo $numero $c.referencia $leido.Texto
    $rechazo = $null
    try { Invoke-Json 'PUT' $url $dfs.Headers (New-CuerpoUnido $antes $obs $lineas) | Out-Null }
    catch {
      $rechazo = Get-ErrorBody $_
      $respondio = [bool]$_.Exception.Response
      Log "[$($c.referencia)] Dragonfish no confirmó el cambio en $($numero): $rechazo"
      # Sin respuesta no se sabe si grabó. Se relee abajo; si tampoco está la marca, se corta y se reintenta después
      if (-not $respondio) {
        $ahora = (Get-DfUtf8 $url $dfs.Headers).Datos
        if (-not (Test-TieneReferencia $ahora $c.referencia)) { throw "Se cortó la conexión al sumar el pedido al remito $numero" }
      }
    }

    $despues = (Get-DfUtf8 $url $dfs.Headers).Datos
    if (-not (Test-TieneReferencia $despues $c.referencia)) {
      $intacto = (@(Compare-Remito $antes $despues @()).Count -eq 0)
      if (-not $intacto) {
        return @{ Estado = 'revisar'; Motivo = "El remito $numero cambió mientras le sumaba el pedido y el pedido no quedó. Agregalo a mano. Copia del remito como estaba: $respaldo" }
      }
      if ($rechazo -and $intento -eq 1) {
        # Pudo venderse en el salón en el medio. Dragonfish no siempre dice que fue por stock, así que se vuelve
        # a mirar: si cambió lo que hay, se reintenta una vez con eso
        $aj = Ajustar-PorStock $dfs @($c.lineas) $c.referencia
        if ((Get-Firma $aj.Lineas) -ne (Get-Firma $lineas)) {
          Log "[$($c.referencia)] cambió el stock, reintento con lo que hay"
          $lineas = @($aj.Lineas); $faltantes = @($aj.Faltantes)
          if ($lineas.Count -eq 0) { return @{ Estado = 'sinstock'; Faltantes = $faltantes } }
          continue
        }
      }
      $detalle = if ($rechazo) { $rechazo.Substring(0, [Math]::Min(300, $rechazo.Length)) } else { 'Dragonfish no guardó el cambio' }
      return @{ Estado = 'crear'; Motivo = "Dragonfish no dejó modificar el remito $numero ($detalle)"; Aviso = $true; Lineas = $lineas; Faltantes = $faltantes }
    }

    $difs = @(Compare-Remito $antes $despues $lineas)
    if ($difs.Count) {
      return @{ Estado = 'revisar'; Motivo = "Sumé el pedido al remito $numero pero al releerlo no coincide: $($difs -join '; '). Revisalo a mano. Copia del remito como estaba: $respaldo" }
    }
    return @{ Estado = 'unido'; Numero = $numero; Codigo = (Txt $antes.Codigo); Info = (New-InfoUnion $antes $despues $c $lineas); Lineas = $lineas; Faltantes = $faltantes }
  }
}

# Se cortó después de grabar y antes de confirmar: con lo anotado y el remito actual se arma el mismo informe
function Get-ExtraDelPlan($plan, $remito, $c) {
  $faltantes = @(@($plan.faltantes) | Where-Object { $_ })
  $extra = @{ faltantes = $faltantes }
  # Remito propio del pedido (no hubo unión): alcanza con los faltantes
  if ((Txt $remito.NroOPEcommerce) -eq $c.referencia) { return $extra }
  $lineas = @(@($plan.lineas) | Where-Object { $_ })
  $agregado = 0.0
  foreach ($l in $lineas) { $agregado += [double]$l.cantidad * [double]$l.precio }
  $antes = [double]$remito.Total - $agregado * (1 - [double]$remito.PorcentajeDescuento / 100)
  $extra.unido = @{
    cliente = (Txt $remito.ClienteDescripcion); codigoCliente = (Txt $remito.Cliente)
    totalAntes = [Math]::Round($antes, 2); totalDespues = [double]$remito.Total
    notas = @('Se cortó la conexión justo al sumarlo: dale una mirada al remito para confirmar que esté todo.')
    agregados = @($lineas | ForEach-Object { @{ sku = $_.sku; nombre = $_.nombre; articulo = $_.articulo; color = $_.color; talle = $_.talle; cantidad = [double]$_.cantidad; precio = [double]$_.precio } })
  }
  return $extra
}

# ── Control posterior ────────────────────────────────────────────────────────
# Si una vendedora tenía el remito abierto en pantalla y lo guarda después, puede pisar lo agregado.
# Durante 48 hs se relee cada remito unido (cada 15 minutos) y, si perdió la marca, se avisa a Nadin una vez.
function Read-Unidos {
  $f = Join-Path $Here 'unidos.json'
  if (-not (Test-Path $f)) { return @() }
  return @((Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json) | ForEach-Object { $_ } | Where-Object { $_ })
}
function Write-Unidos($lista) {
  ConvertTo-Json -InputObject @($lista) -Depth 4 | Set-Content -Path (Join-Path $Here 'unidos.json') -Encoding UTF8
}
function Add-Unido($c, $codigo, $numero) {
  $ahora = [DateTime]::UtcNow
  Write-Unidos (@(Read-Unidos) + [pscustomobject]@{ id = $c.id; referencia = $c.referencia; codigo = $codigo; numero = $numero; hasta = $ahora.AddHours(48).ToString('s'); proximo = $ahora.AddMinutes(15).ToString('s') })
}
function Watch-Unidos {
  $lista = @(Read-Unidos)
  if ($lista.Count -eq 0) { return }
  $ahora = [DateTime]::UtcNow
  $tocar = @($lista | Where-Object { [datetime]$_.proximo -le $ahora })
  if ($tocar.Count -eq 0) { return }
  $dfs = Get-DfSession
  $quedan = @($lista | Where-Object { [datetime]$_.proximo -gt $ahora })
  foreach ($u in $tocar) {
    $seguir = $true
    try {
      $r = $null
      try { $r = (Get-DfUtf8 "$($dfs.Url)/Remito/$([uri]::EscapeDataString($u.codigo))/" $dfs.Headers).Datos } catch { if (Test-No404 $_) { throw } }
      if (-not $r -or (Test-Anulado $r)) { Log "[$($u.referencia)] el remito $($u.numero) fue anulado o eliminado en el local"; $seguir = $false }
      elseif (-not (Test-TieneReferencia $r $u.referencia)) {
        Informar $u.id $false $u.numero $null $false @{ pisado = $true }
        Log "[$($u.referencia)] ATENCION: el remito $($u.numero) ya no tiene el pedido agregado, avisado a Nadin"
        $seguir = $false
      }
      elseif ((Get-Factura $r) -or [datetime]$u.hasta -le $ahora) { $seguir = $false }
    }
    catch {
      Log "[$($u.referencia)] no pude controlar el remito $($u.numero): $(Get-ErrorBody $_)"
      if ([datetime]$u.hasta -le $ahora) { $seguir = $false }
    }
    if ($seguir) { $u.proximo = $ahora.AddMinutes(15).ToString('s'); $quedan += $u }
  }
  Write-Unidos $quedan
}
