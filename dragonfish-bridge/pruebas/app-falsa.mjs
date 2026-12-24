// La app para las pruebas: corre las rutas REALES (/api/dragonfish/pendientes y /resultado) con una base en
// memoria y un correo de mentira. No se conecta a Supabase ni manda mails.
import http from 'node:http';
import { registerHooks } from 'node:module';
import { pathToFileURL } from 'node:url';
import path from 'node:path';

const RAIZ = path.resolve(import.meta.dirname, '../..');
export const SECRETO = 'secreto-de-prueba-para-el-puente';
process.env.DRAGONFISH_BRIDGE_SECRET = SECRETO;

const cumple = (fila, where = {}) => Object.entries(where).every(([k, v]) => {
  if (v === null || typeof v !== 'object' || v instanceof Date) return fila[k] === v;
  if ('in' in v) return v.in.includes(fila[k]);
  if ('not' in v) return fila[k] !== v.not;
  if ('lt' in v) return fila[k] != null && fila[k] < v.lt;
  throw new Error(`Filtro sin soporte en la prueba: ${k}`);
});

export const base = { consolidaciones: [], pedidos: [], lineas: [], notificaciones: [], mails: [], correoCaido: false };
const usuaria = { id: 'u1', dni: '30111222', name: 'Ana Prueba', email: 'ana@example.com', telefono: '3410000000', situacionFiscal: 'CF', cuit: null, razonSocial: null, codigoDragonfish: null };
globalThis.__pruebas = {
  prisma: {
    consolidacion: {
      findMany: async ({ where, orderBy, take }) => {
        const [campo] = Object.keys(orderBy);
        return base.consolidaciones.filter((c) => cumple(c, where)).sort((a, b) => a[campo] - b[campo]).slice(0, take).map((c) => ({ ...c, user: usuaria }));
      },
      findUnique: async ({ where }) => { const c = base.consolidaciones.find((x) => x.id === where.id); return c ? { ...c, user: usuaria } : null; },
      updateMany: async ({ where, data }) => { const f = base.consolidaciones.filter((c) => cumple(c, where)); f.forEach((c) => Object.assign(c, data)); return { count: f.length }; },
      update: async ({ where, data }) => Object.assign(base.consolidaciones.find((c) => c.id === where.id), data),
    },
    linea: { findMany: async ({ where }) => base.lineas.filter((l) => cumple(l, where)) },
    pedido: { findMany: async ({ where }) => base.pedidos.filter((p) => cumple(p, where)).map((p) => ({ ...p, lineas: base.lineas.filter((l) => l.pedidoId === p.id) })) },
    notificacion: { create: async ({ data }) => base.notificaciones.push(data) },
  },
  correo: async (asunto, html) => { if (base.correoCaido) throw new Error('SMTP caído'); base.mails.push({ asunto, html }); },
};

const modulo = (codigo) => 'data:text/javascript,' + encodeURIComponent(codigo);
const REEMPLAZOS = {
  'next/server': modulo('export const NextResponse = { json: (b, i) => Response.json(b, i) };'),
  '@/lib/prisma': modulo('export const prisma = globalThis.__pruebas.prisma;'),
  '@/lib/email': modulo('export const sendAvisoNadin = (a, h) => globalThis.__pruebas.correo(a, h);'),
};
registerHooks({
  resolve(spec, ctx, next) {
    if (REEMPLAZOS[spec]) return { url: REEMPLAZOS[spec], shortCircuit: true };
    if (spec.startsWith('@/')) return next(pathToFileURL(path.join(RAIZ, spec.slice(2) + '.ts')).href, ctx);
    return next(spec, ctx);
  },
});
const pendientes = await import(pathToFileURL(path.join(RAIZ, 'app/api/dragonfish/pendientes/route.ts')).href);
const resultado = await import(pathToFileURL(path.join(RAIZ, 'app/api/dragonfish/resultado/route.ts')).href);

export const informes = [];
const server = http.createServer(async (req, res) => {
  let cuerpo = '';
  for await (const t of req) cuerpo += t;
  if (cuerpo) informes.push(JSON.parse(cuerpo));
  const r = new Request(`http://app${req.url}`, { method: req.method, headers: req.headers, ...(cuerpo ? { body: cuerpo } : {}) });
  let resp;
  try { resp = req.method === 'GET' ? await pendientes.GET(r) : await resultado.POST(r); }
  catch (e) { resp = Response.json({ error: String(e) }, { status: 500 }); }
  res.writeHead(resp.status, Object.fromEntries(resp.headers));
  res.end(await resp.text());
});
export const abrirApp = () => new Promise((ok) => server.listen(0, '127.0.0.1', () => ok(`http://127.0.0.1:${server.address().port}`)));
export const cerrarApp = () => { server.closeAllConnections(); return new Promise((ok) => server.close(ok)); };

let orden = 0;
export function limpiar() {
  for (const k of ['consolidaciones', 'pedidos', 'lineas', 'notificaciones', 'mails']) base[k].length = 0;
  base.correoCaido = false; informes.length = 0; orden = 0;
}
/** pedidos: { idPedido: ['ARTICULO#COLOR#TALLE', cantidad, precio][] } — si el pedido ya existe se reutiliza */
export function mandarEnvio(id, pedidos, datos = {}) {
  for (const [pid, lineas] of Object.entries(pedidos)) {
    if (base.pedidos.some((p) => p.id === pid)) continue;
    base.pedidos.push({ id: pid, cliente: `Clienta de ${pid}`, createdAt: new Date() });
    for (const [sku, qty, mayorista] of lineas) base.lineas.push({ pedidoId: pid, sku, name: `Prenda ${sku.split('#')[0]}`, color: sku.split('#')[1], talle: sku.split('#')[2], qty, mayorista });
  }
  const c = {
    id, userId: 'u1', pedidoIds: JSON.stringify(Object.keys(pedidos)), formaPago: 'transferencia', tipoEnvio: 'envio', transporteNombre: 'Andreani',
    totalMayorista: 0, estado: 'enviado', enviadoAt: new Date(1797700000000 + ++orden * 60000), dfEstado: 'pendiente', dfComprobante: null, dfError: null, dfIntentos: 0, dfActualizadoAt: null, dfFaltantes: null, ...datos,
  };
  base.consolidaciones.push(c);
  return c;
}
