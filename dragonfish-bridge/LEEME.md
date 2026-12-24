# Puente App Revendedoras → Dragonfish

Corre en la **Servidora** (donde está Dragonfish y su REST API en `localhost:8010`; antes era 8008 — si Dragonfish se actualiza y cambia el puerto, corregí `DfUrl` en config.json).
Cada 2 minutos toma las consolidaciones nuevas de la app y genera el **Remito** en Dragonfish.

- Cliente Dragonfish = DNI de la revendedora (igual que la integración con Tiendanube). Si no existe, se crea.
- Artículo / color / talle salen del SKU de Tiendanube (`ARTICULO#COLOR#TALLE`).
- Precio = precio mayorista del momento del pedido. Lista de precios configurable (`LISTA1`).
- Motivo del comprobante: `APP` (obligatorio en Dragonfish, configurable con `Motivo`).
- En `Obs` queda la referencia `APP-XXXXXXXX`, la forma de pago y la entrega.
- `enviados.json` evita remitos duplicados si se corta internet justo después de generar.
- `DryRun: true` = modo prueba: no crea nada, solo escribe en `logs\` lo que haría.

Archivos: `bridge.ps1` (el puente), `unir-remitos.ps1` (unir pedidos), `config.json` (claves — NO subir a GitHub), `instalar-tarea.ps1`.

Archivos que arma solo: `enviados.json`, `unidos.json`, `respaldos\`, `logs\` (tampoco van a GitHub).

## Unir pedidos en un solo remito (`UnirRemitos`)

Con `"UnirRemitos": true`, cuando entra un pedido el puente mira **solo el último remito** de la clienta (fecha más nueva, sin contar anulados ni cancelados):

| Último remito | Qué hace |
|---|---|
| Sin factura | Le agrega el pedido y manda un mail a Nadin con lo agregado, el número de remito y la clienta |
| Con factura manual o electrónica | Remito nuevo |
| No tiene | Remito nuevo |

- Lo que ya estaba en el remito (control, etiqueta de correo, embalaje, descuentos) queda como estaba.
- `UnirMotivosExcluidos`: remitos que nunca se tocan, por motivo. De fábrica `WEB` (Tienda Nube) y `MEL` (Mercado Libre), porque pueden estar pagados en la web.
- Tampoco se suma si el remito usa otra lista de precios, es de Consumidor Final, de consignación o tiene kits.
- En `Obs` se agrega `+APP-XXXXXXXX`. **No borrar esa marca**: es lo que evita que un reintento sume dos veces.
- Si Dragonfish no deja modificarlo (por ejemplo, si está en uso), hace un remito nuevo y avisa por mail.
- Si la revendedora vuelve a mandar un pedido que ya estaba en un remito vivo, no lo carga otra vez.
- Antes de modificar guarda el remito como estaba en `respaldos\`. Después lo relee y compara; si algo no coincide, frena y avisa.
- Dragonfish **no bloquea** un remito abierto en pantalla (probado en la base DEMO): si alguien lo tenía abierto y lo guarda después, puede pisar lo agregado.
- Por eso, durante 48 horas controla que nadie haya pisado lo agregado (una vendedora con el remito abierto en pantalla). Si pasó, avisa por mail.
- Si `UnirRemitos` no está o es `false`, trabaja como siempre: un remito por envío.

Para activarlo hacen falta los dos archivos en la carpeta (`bridge.ps1` y `unir-remitos.ps1`) y la app ya publicada con este cambio.

Pruebas (no tocan Dragonfish ni la app reales): `node --test dragonfish-bridge/pruebas/unir-remitos.test.mjs`
