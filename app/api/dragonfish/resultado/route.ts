// El puente informa el resultado de generar el remito en Dragonfish.
import { NextResponse } from 'next/server';
import { prisma } from '@/lib/prisma';
import { bridgeAutorizado, noAutorizado, MAX_INTENTOS, notificarFaltantes, leerIds, type Faltante } from '@/lib/dragonfish';
import { avisoPisado, avisoUnion, leerRepetidos, leerUnion } from '@/lib/dragonfish-avisos';
import { sendAvisoNadin } from '@/lib/email';

export const dynamic = 'force-dynamic';

export async function POST(req: Request) {
  if (!bridgeAutorizado(req)) return noAutorizado();
  const b: any = await req.json().catch(() => ({}));
  const id = String(b.id || '');
  const c = await prisma.consolidacion.findUnique({
    where: { id },
    select: { id: true, dfEstado: true, dfIntentos: true, dfError: true, pedidoIds: true, formaPago: true, tipoEnvio: true, transporteNombre: true, user: { select: { name: true } } },
  });
  if (!c) return NextResponse.json({ error: 'No existe' }, { status: 404 });

  const pedido = {
    referencia: `APP-${c.id.slice(-8).toUpperCase()}`, revendedora: c.user?.name || 'una revendedora',
    formaPago: c.formaPago, tipoEnvio: c.tipoEnvio, transporte: c.transporteNombre,
  };
  const comprobante = String(b.comprobante || '').slice(0, 60);

  // El remito unido perdió lo agregado: solo se avisa. Si el mail falla, el puente lo vuelve a informar
  if (b.pisado) {
    const lineas = await prisma.linea.findMany({ where: { pedidoId: { in: leerIds(c.pedidoIds) } } });
    const m = avisoPisado(pedido, comprobante, lineas);
    await sendAvisoNadin(m.asunto, m.html);
    return NextResponse.json({ ok: true });
  }

  // Productos sin stock que el puente sacó del remito
  const faltantes: Faltante[] = Array.isArray(b.faltantes)
    ? b.faltantes.slice(0, 200).map((f: any) => ({
        sku: String(f.sku || ''), nombre: String(f.nombre || ''),
        pedida: Number(f.pedida) || 0, enviada: Number(f.enviada) || 0,
      })).filter((f: Faltante) => f.sku && f.pedida > f.enviada)
    : [];
  const yaAvisado = await prisma.consolidacion.findUnique({ where: { id }, select: { dfFaltantes: true } });
  const avisar = faltantes.length > 0 && !yaAvisado?.dfFaltantes;

  if (b.ok) {
    // Aviso a Nadin (una sola vez): qué se sumó y a qué remito. Va antes de marcarlo como generado: si el mail
    // falla, el puente reintenta el informe (el remito no se vuelve a tocar). En el último intento sigue igual.
    const aviso = c.dfEstado === 'generado' ? null
      : avisoUnion(pedido, comprobante, leerUnion(b.unido), leerRepetidos(b.repetidos), b.noUnido ? String(b.noUnido).slice(0, 1000) : null);
    let errorAviso: string | null = null;
    if (aviso) {
      try { await sendAvisoNadin(aviso.asunto, aviso.html); }
      catch (e: any) {
        console.error('Aviso remito unido:', e);
        if (c.dfIntentos < MAX_INTENTOS - 2) return NextResponse.json({ error: 'No se pudo mandar el aviso a Nadin' }, { status: 502 });
        errorAviso = `No se pudo mandar el mail de aviso: ${aviso.asunto}`;
      }
    }
    await prisma.consolidacion.update({
      where: { id },
      data: {
        dfEstado: 'generado',
        dfComprobante: comprobante || null,
        dfError: errorAviso,
        dfActualizadoAt: new Date(),
        ...(faltantes.length ? { dfFaltantes: faltantes as any } : {}),
      },
    });
    if (avisar) await notificarFaltantes(id, faltantes, false).catch((e) => console.error('Aviso faltantes:', e));
  } else if (b.sinStock) {
    // No había nada en stock: no se genera remito y se avisa a la revendedora
    await prisma.consolidacion.update({
      where: { id },
      data: { dfEstado: 'sin_stock', dfError: 'Sin stock de ningún producto', dfFaltantes: faltantes as any, dfActualizadoAt: new Date() },
    });
    if (avisar) await notificarFaltantes(id, faltantes, true).catch((e) => console.error('Aviso faltantes:', e));
  } else if (b.conexion) {
    // El puente no pudo hablar con Dragonfish (cerrado, otro puerto, etc.): sigue en cola sin gastar intentos
    const error = String(b.error || 'No se pudo conectar con Dragonfish').slice(0, 1000);
    await prisma.consolidacion.update({
      where: { id },
      data: { dfEstado: 'pendiente', dfError: error, dfActualizadoAt: new Date() },
    });
    // Avisamos por mail una sola vez (la primera vez que falla)
    if (!c.dfError) {
      await sendAvisoNadin(
        '⚠️ El puente no se puede conectar con Dragonfish',
        `<p>El pedido consolidado de <b>${c.user?.name || 'una revendedora'}</b> está esperando el remito, pero el puente de la Servidora no se puede conectar con Dragonfish.</p>
         <p><b>Error:</b> ${error.replace(/</g, '&lt;')}</p>
         <p>Revisá que Dragonfish esté abierto y que en <b>config.json</b> del puente la dirección (<b>DfUrl</b>) tenga el puerto correcto. Cuando se arregle, el remito se genera solo.</p>`
      ).catch((e) => console.error('Aviso Dragonfish:', e));
    }
  } else {
    const intentos = c.dfIntentos + 1;
    const definitivo = intentos >= MAX_INTENTOS || !!b.definitivo;
    if (definitivo) {
      await sendAvisoNadin(
        `⚠️ No se pudo generar el remito de ${c.user?.name || 'una revendedora'}`,
        `<p>El puente no pudo generar el remito en Dragonfish y dejó de reintentar.</p>
         <p><b>Error:</b> ${String(b.error || 'Error desconocido').slice(0, 1000).replace(/</g, '&lt;')}</p>
         <p>Revisalo en Pendientes de armado.</p>`
      ).catch((e) => console.error('Aviso Dragonfish:', e));
    }
    await prisma.consolidacion.update({
      where: { id },
      data: {
        // reintenta hasta MAX_INTENTOS; después queda en "error" para revisarlo a mano
        dfEstado: definitivo ? 'error' : 'pendiente',
        dfIntentos: intentos,
        dfError: String(b.error || 'Error desconocido').slice(0, 1000),
        dfActualizadoAt: new Date(),
      },
    });
  }
  return NextResponse.json({ ok: true });
}
