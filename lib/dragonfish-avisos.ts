// lib/dragonfish-avisos.ts — mails a Nadin cuando el puente suma un pedido a un remito que ya existía.
// Funciones puras: arman asunto y HTML, no mandan nada (lo manda /api/dragonfish/resultado).

export interface RenglonAgregado { sku?: string; nombre?: string; articulo?: string; color?: string; talle?: string; cantidad: number; precio: number }
export interface InfoUnion {
  cliente: string; codigoCliente: string;
  totalAntes: number; totalDespues: number;
  agregados: RenglonAgregado[]; notas: string[];
}
export interface Repetido { comprobante: string; pedidos: number }
interface Pedido { referencia: string; revendedora: string; formaPago?: string | null; tipoEnvio?: string | null; transporte?: string | null }

const esc = (v: unknown) => String(v ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
const pesos = (n: number) => '$' + (Number(n) || 0).toLocaleString('es-AR', { maximumFractionDigits: 2 });
const texto = (v: unknown, max: number) => String(v ?? '').slice(0, max);
const numero = (v: unknown) => Number(v) || 0;
// El asunto no puede tener saltos de línea
const asunto = (s: string) => s.replace(/\s+/g, ' ').trim().slice(0, 180);

/** Valida lo que manda el puente (nada de esto se guarda sin recortar). */
export function leerUnion(v: any): InfoUnion | null {
  if (!v || typeof v !== 'object' || !Array.isArray(v.agregados)) return null;
  return {
    cliente: texto(v.cliente, 185), codigoCliente: texto(v.codigoCliente, 20),
    totalAntes: numero(v.totalAntes), totalDespues: numero(v.totalDespues),
    notas: (Array.isArray(v.notas) ? v.notas : []).slice(0, 20).map((n: unknown) => texto(n, 500)),
    agregados: v.agregados.slice(0, 300).map((a: any) => ({
      sku: texto(a?.sku, 60), nombre: texto(a?.nombre, 160), articulo: texto(a?.articulo, 30),
      color: texto(a?.color, 30), talle: texto(a?.talle, 20), cantidad: numero(a?.cantidad), precio: numero(a?.precio),
    })),
  };
}

export function leerRepetidos(v: any): Repetido[] {
  return (Array.isArray(v) ? v : []).slice(0, 50)
    .map((r: any) => ({ comprobante: texto(r?.comprobante, 60), pedidos: numero(r?.pedidos) }))
    .filter((r: Repetido) => r.comprobante);
}

const datosPedido = (p: Pedido) =>
  `<p>Pedido ${esc(p.referencia)} · Pago: ${esc(p.formaPago || 'sin dato')} · Entrega: ${esc(p.tipoEnvio || 'sin dato')}${p.transporte ? ` (${esc(p.transporte)})` : ''}</p>`;

/** Mail por lo que hizo el puente con un pedido, o null si fue un remito nuevo común (no hace falta avisar). */
export function avisoUnion(p: Pedido, comprobante: string, union: InfoUnion | null, repetidos: Repetido[], noUnido: string | null) {
  const bloqueRepetidos = repetidos.length
    ? `<p><b>Pedidos repetidos:</b> ${esc(p.revendedora)} volvió a mandar ${repetidos.map((r) => `${r.pedidos} ${r.pedidos === 1 ? 'pedido que ya estaba' : 'pedidos que ya estaban'} en el remito ${esc(r.comprobante)}`).join(' y ')}. No los cargué otra vez.</p>`
    : '';

  if (union) {
    const quien = union.cliente || p.revendedora;
    const unidades = union.agregados.reduce((a, r) => a + r.cantidad, 0);
    const filas = union.agregados.map((r) =>
      `<tr><td>${esc(r.articulo)}</td><td>${esc(r.nombre)}</td><td>${esc(r.color)}</td><td>${esc(r.talle)}</td><td align="right">${r.cantidad}</td><td align="right">${pesos(r.precio)}</td></tr>`).join('');
    return {
      asunto: asunto(`Agregué un pedido al remito ${comprobante} de ${quien}`),
      html: `<p>Agregué <b>${unidades} ${unidades === 1 ? 'prenda' : 'prendas'}</b> al remito <b>${esc(comprobante)}</b> de <b>${esc(quien)}</b> (cliente ${esc(union.codigoCliente)}), que todavía no tenía factura.</p>
        <table border="1" cellpadding="6" style="border-collapse:collapse"><tr><th>Artículo</th><th>Descripción</th><th>Color</th><th>Talle</th><th>Cant.</th><th>Precio</th></tr>${filas}</table>
        <p>Total del remito: ${pesos(union.totalAntes)} → <b>${pesos(union.totalDespues)}</b></p>
        ${datosPedido(p)}
        ${union.notas.length ? `<p><b>Para mirar:</b></p><ul>${union.notas.map((n) => `<li>${esc(n)}</li>`).join('')}</ul>` : ''}
        ${bloqueRepetidos}`,
    };
  }
  if (noUnido) {
    return {
      asunto: asunto(`⚠️ No pude sumar el pedido de ${p.revendedora}: hice el remito ${comprobante}`),
      html: `<p>Quise sumar el pedido al último remito sin factura de <b>${esc(p.revendedora)}</b>, pero no se pudo. Para no perderlo, hice un remito nuevo: <b>${esc(comprobante)}</b>.</p>
        <p><b>Motivo:</b> ${esc(noUnido)}</p>${datosPedido(p)}<p>Si querés uno solo, unilos a mano en Dragonfish.</p>${bloqueRepetidos}`,
    };
  }
  if (repetidos.length) {
    return {
      asunto: asunto(`Pedido repetido de ${p.revendedora}: ya estaba en ${repetidos.map((r) => r.comprobante).join(', ')}`),
      html: `${bloqueRepetidos}${datosPedido(p)}<p>Remito de este envío: <b>${esc(comprobante)}</b>.</p>`,
    };
  }
  return null;
}

/** El remito unido perdió lo agregado (alguien lo tenía abierto y lo guardó después). */
export function avisoPisado(p: Pedido, comprobante: string, lineas: { name: string; sku?: string | null; color?: string | null; talle?: string | null; qty: number }[]) {
  return {
    asunto: asunto(`⚠️ Revisá el remito ${comprobante} de ${p.revendedora}: falta un pedido agregado`),
    html: `<p>Había agregado un pedido al remito <b>${esc(comprobante)}</b> de <b>${esc(p.revendedora)}</b>, pero el remito ya no lo tiene. Suele pasar si estaba abierto en una pantalla y lo guardaron después.</p>
      <p>Fijate que estén estas prendas y, si faltan, agregalas a mano:</p>
      <ul>${lineas.map((l) => `<li>${l.qty} × ${esc([l.name, l.color, l.talle].filter(Boolean).join(' · '))} (${esc(l.sku || 'sin código')})</li>`).join('')}</ul>${datosPedido(p)}`,
  };
}
