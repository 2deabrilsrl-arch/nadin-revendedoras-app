// Cola de consolidaciones que esperan remito en Dragonfish (solo para el puente).
import { NextResponse } from 'next/server';
import { prisma } from '@/lib/prisma';
import { bridgeAutorizado, noAutorizado, agruparLineas, leerIds, pedidosYaEnviados, MAX_INTENTOS } from '@/lib/dragonfish';

export const dynamic = 'force-dynamic';

export async function GET(req: Request) {
  if (!bridgeAutorizado(req)) return noAutorizado();
  // ?unir=1: el puente suma el pedido al último remito sin factura, así que hay que separar los pedidos repetidos
  const unir = new URL(req.url).searchParams.get('unir') === '1';

  // Las que quedaron "procesando" más de 15 min (el puente se cortó) vuelven a la cola
  await prisma.consolidacion.updateMany({
    where: { dfEstado: 'procesando', dfActualizadoAt: { lt: new Date(Date.now() - 15 * 60 * 1000) } },
    data: { dfEstado: 'pendiente' },
  });

  const candidatas = await prisma.consolidacion.findMany({
    where: { dfEstado: 'pendiente', dfIntentos: { lt: MAX_INTENTOS } },
    orderBy: { enviadoAt: 'asc' },
    take: 10,
    include: { user: { select: { dni: true, name: true, email: true, telefono: true, situacionFiscal: true, cuit: true, razonSocial: true, codigoDragonfish: true } } },
  });

  const out = [];
  for (const c of candidatas) {
    const previos = unir ? await pedidosYaEnviados(c) : null;
    if (previos?.esperar) continue; // sigue en la cola hasta que el envío anterior tenga su remito

    // Reservamos la consolidación para que no la tome otra corrida
    const lock = await prisma.consolidacion.updateMany({
      where: { id: c.id, dfEstado: 'pendiente' },
      data: { dfEstado: 'procesando', dfActualizadoAt: new Date() },
    });
    if (!lock.count) continue;

    const ids = leerIds(c.pedidoIds);
    const todas = await prisma.linea.findMany({ where: { pedidoId: { in: ids } } });
    const { lineas, sinCodigo } = agruparLineas(todas.filter((l) => !previos?.repetidos.has(l.pedidoId)));

    // Los repetidos van aparte, por remito: el puente los vuelve a cargar solo si ese remito ya no existe
    const repetidos = Array.from(new Set(previos ? Array.from(previos.repetidos.values()) : [])).map((comprobante) => {
      const deEste = ids.filter((id) => previos!.repetidos.get(id) === comprobante);
      return { comprobante, pedidos: deEste.length, lineas: agruparLineas(todas.filter((l) => deEste.includes(l.pedidoId))).lineas };
    });

    out.push({
      id: c.id,
      referencia: `APP-${c.id.slice(-8).toUpperCase()}`,
      fecha: c.enviadoAt,
      revendedora: c.user,
      formaPago: c.formaPago,
      tipoEnvio: c.tipoEnvio,
      transporte: c.transporteNombre,
      total: c.totalMayorista,
      cantidadPedidos: ids.length,
      lineas,
      sinCodigo,
      ...(unir ? { repetidos, intentos: c.dfIntentos } : {}),
    });
  }

  // charset explícito: PowerShell 5 lee como Latin-1 si no viene, y los acentos/ñ llegaban rotos a Dragonfish
  return NextResponse.json({ consolidaciones: out }, { headers: { 'Content-Type': 'application/json; charset=utf-8' } });
}
