// Pruebas del puente uniendo pedidos al último remito sin factura. Corren el bridge.ps1 real contra un
// Dragonfish y una app de mentira: no tocan nada de Nadin.
//   node --test dragonfish-bridge/pruebas/unir-remitos.test.mjs      (Node 22.18+ y PowerShell)
import { test, before, after, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { crearDragonfish } from './dragonfish-falso.mjs';
import { abrirApp, cerrarApp, base, informes, limpiar, mandarEnvio, SECRETO } from './app-falsa.mjs';

const PUENTE = path.resolve(import.meta.dirname, '..');
const PS = process.platform === 'win32' ? 'powershell.exe' : 'pwsh';
let appUrl, df, dir;

before(async () => { appUrl = await abrirApp(); });
after(cerrarApp);
beforeEach(async (t) => {
  limpiar();
  df = crearDragonfish();
  const dfUrl = await df.abrir();
  df.clientes.add('30111222');
  Object.assign(df.stock, { 'AAA|1|S': 10, 'BBB|2|M': 10, 'CCC|3|L': 1 });
  dir = fs.mkdtempSync(path.join(os.tmpdir(), 'puente-'));
  for (const f of ['bridge.ps1', 'unir-remitos.ps1']) fs.copyFileSync(path.join(PUENTE, f), path.join(dir, f));
  configurar({ AppUrl: appUrl, BridgeSecret: SECRETO, DfUrl: dfUrl, DfIdCliente: 'X', DfToken: 'x', DfBaseDeDatos: 'DEMO', Comprobante: 'Remito', ListaDePrecios: 'LISTA1', Motivo: 'APP', Vendedor: 'APP', CrearClientes: true, ValidarStock: true, UnirRemitos: true, DryRun: false });
  t.after(async () => { await df.cerrar(); fs.rmSync(dir, { recursive: true, force: true }); });
});

function configurar(cambios) {
  const f = path.join(dir, 'config.json');
  const actual = fs.existsSync(f) ? JSON.parse(fs.readFileSync(f, 'utf8')) : {};
  fs.writeFileSync(f, JSON.stringify({ ...actual, ...cambios }));
}
const correr = () => new Promise((ok) => {
  const p = spawn(PS, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(dir, 'bridge.ps1')]);
  let salida = '';
  p.stdout.on('data', (d) => { salida += d; }); p.stderr.on('data', (d) => { salida += d; });
  p.on('close', () => ok(salida));
});
// El log del puente es UTF-8; la consola de Windows puede mostrar mal los acentos
const leerLog = () => fs.readdirSync(path.join(dir, 'logs')).map((f) => fs.readFileSync(path.join(dir, 'logs', f), 'utf8')).join('');
const escrituras = () => df.llamadas.filter((l) => l.ruta.startsWith('/Remito') && l.metodo !== 'GET').map((l) => l.metodo);
const cant = (r, art) => r.FacturaDetalle.filter((x) => x.Articulo === art).reduce((a, x) => a + x.Cantidad, 0);
const envio = (id) => base.consolidaciones.find((c) => c.id === id);
const REN = { Articulo: 'ZZZ', ArticuloDetalle: 'Corpiño de Algodón Lycra®', Color: '9', Talle: '95', Cantidad: 2, Precio: 1000 };

test('sin remitos anteriores: crea uno nuevo y no manda mail', async () => {
  mandarEnvio('envio0000001', { p1: [['AAA#1#S', 2, 500]] });
  const log = await correr();
  assert.deepEqual(escrituras(), ['POST'], log);
  assert.equal(envio('envio0000001').dfEstado, 'generado');
  assert.equal(base.mails.length, 0);
});

test('último remito sin factura: suma el pedido, conserva lo cargado a mano y avisa por mail', async () => {
  const r = df.agregarRemito({ Vendedor: '0000000004', Obs: 'App Revendedoras APP-VIEJO001 | Pago: transferencia | Entrega: envio (Andreani)', FacturaDetalle: [REN, { Articulo: 'CONTROL MARIA', ArticuloDetalle: '21/12   9.45', Color: '369', Talle: 'UNICO', Cantidad: 1, Precio: 1 }, { Articulo: 'BBB', Color: '2', Talle: 'M', Cantidad: 1, Precio: 700, Descuento: 10 }] });
  mandarEnvio('envio0000002', { p1: [['AAA#1#S', 2, 500]] }, { formaPago: 'mercadopago' });
  const log = await correr();
  assert.deepEqual(escrituras(), ['PUT'], log);
  assert.equal(df.remitos.length, 1);
  assert.equal(cant(r, 'AAA'), 2);
  assert.equal(r.FacturaDetalle.length, 4);
  assert.equal(r.FacturaDetalle[0].ArticuloDetalle, 'Corpiño de Algodón Lycra®'); // acentos intactos
  assert.equal(r.FacturaDetalle[1].ArticuloDetalle, '21/12   9.45');
  assert.equal(r.FacturaDetalle[2].Descuento, 10);
  assert.equal(r.Vendedor, '0000000004');
  assert.match(r.Fecha, /^\/Date\(\d{13}-0300\)\/$/);
  assert.match(r.Obs, /^App Revendedoras APP-VIEJO001 .* \+APP-O0000002 \| Pago: mercadopago/);
  assert.equal(df.stock['AAA|1|S'], 8);
  assert.equal(envio('envio0000002').dfComprobante, 'R 0001-00000100');
  assert.equal(base.mails.length, 1);
  assert.match(base.mails[0].asunto, /Agregué un pedido al remito R 0001-00000100 de PRUEBA, ANA/);
  assert.match(base.mails[0].html, /<b>2 prendas<\/b>/);
  assert.match(base.mails[0].html, /CONTROL MARIA/);
  assert.match(base.mails[0].html, /Cambia la forma de pago/);
  assert.equal(fs.readdirSync(path.join(dir, 'respaldos')).length, 1);
});

for (const [nombre, tipo] of [['manual', 1], ['electrónica', 27]]) {
  test(`último remito con factura ${nombre}: crea uno nuevo`, async () => {
    df.facturar(df.agregarRemito({ FacturaDetalle: [REN] }), tipo);
    mandarEnvio('envio0000003', { p1: [['AAA#1#S', 1, 500]] });
    const log = await correr();
    assert.deepEqual(escrituras(), ['POST'], log);
    assert.equal(base.mails.length, 0);
  });
}

test('mira solo el último por fecha: uno viejo sin factura no cuenta', async () => {
  df.agregarRemito({ Numero: 90, ms: 1797000000000, FacturaDetalle: [REN] });
  df.facturar(df.agregarRemito({ Numero: 80, ms: 1797600000000, FacturaDetalle: [REN] }));
  mandarEnvio('envio0000004', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  assert.deepEqual(escrituras(), ['POST']);
});

test('los anulados y cancelados no cuentan como último remito', async () => {
  const bueno = df.agregarRemito({ Numero: 80, ms: 1797000000000, FacturaDetalle: [REN] });
  df.agregarRemito({ Numero: 81, ms: 1797100000000, FacturaDetalle: [] });
  df.agregarRemito({ Numero: 82, ms: 1797200000000, FacturaDetalle: [REN], CompAfec: [{ TipoComprobante: 12, TipoCompCaracter: 'Cancelación De Venta X 0001-00000001' }] });
  mandarEnvio('envio0000005', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  assert.deepEqual(escrituras(), ['PUT']);
  assert.equal(cant(bueno, 'AAA'), 1);
});

test('remito de Tienda Nube o de Mercado Libre: no se toca, salvo que se saque de la lista de excluidos', async () => {
  const r = df.agregarRemito({ Motivo: 'WEB', CompAfec: [{ TipoComprobante: 99, TipoCompCaracter: 'Operaciones ecommerce Nº 1' }], FacturaDetalle: [REN] });
  mandarEnvio('envio0000006', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  assert.deepEqual(escrituras(), ['POST']);
  df.remitos.splice(1); df.llamadas.length = 0;
  configurar({ UnirMotivosExcluidos: ['MEL'] });
  mandarEnvio('envio0000007', { p2: [['AAA#1#S', 1, 500]] });
  await correr();
  assert.deepEqual(escrituras(), ['PUT']);
  assert.equal(cant(r, 'AAA'), 1);
});

test('dos pedidos seguidos quedan en el mismo remito, con un mail por cada suma', async () => {
  mandarEnvio('envio0000008', { p1: [['AAA#1#S', 1, 500]] });
  mandarEnvio('envio0000009', { p2: [['BBB#2#M', 1, 700]] });
  mandarEnvio('envio0000010', { p3: [['AAA#1#S', 1, 500]] });
  const log = await correr();
  assert.deepEqual(escrituras(), ['POST', 'PUT', 'PUT'], log);
  assert.equal(df.remitos.length, 1);
  assert.equal(cant(df.remitos[0], 'AAA'), 2);
  assert.equal(base.mails.length, 2);
});

test('pedidos sueltos que después se consolidan juntos no se cargan dos veces', async () => {
  mandarEnvio('envio0000011', { p1: [['AAA#1#S', 1, 500]] });
  mandarEnvio('envio0000012', { p2: [['BBB#2#M', 1, 700]] });
  mandarEnvio('envio0000013', { p1: [], p2: [], p3: [['AAA#1#S', 3, 500]] });
  await correr(); // el tercero espera a que los dos primeros tengan remito
  assert.equal(envio('envio0000013').dfEstado, 'pendiente');
  await correr();
  assert.equal(df.remitos.length, 1);
  assert.equal(cant(df.remitos[0], 'AAA'), 4);
  assert.equal(cant(df.remitos[0], 'BBB'), 1);
  assert.match(base.mails.at(-1).html, /volvió a mandar 2 pedidos que ya estaban/);
  // y si manda todo repetido, no toca Dragonfish y avisa
  mandarEnvio('envio0000014', { p1: [], p2: [] });
  df.llamadas.length = 0;
  await correr();
  assert.deepEqual(escrituras(), []);
  assert.equal(envio('envio0000014').dfEstado, 'generado');
  assert.match(base.mails.at(-1).asunto, /Pedido repetido/);
});

test('si el local borró el remito anterior, el pedido vuelto a mandar sí se carga', async () => {
  mandarEnvio('envio0000015', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  df.remitos.length = 0;
  mandarEnvio('envio0000016', { p1: [] });
  await correr();
  assert.equal(df.remitos.length, 1);
  assert.equal(cant(df.remitos[0], 'AAA'), 1);
});

test('se corta la conexión después de grabar: el reintento no suma dos veces', async () => {
  const r = df.agregarRemito({ FacturaDetalle: [REN] });
  df.fallas.PUT = (req, res, cuerpo, aplicar) => { aplicar(); df.fallas.LEER = true; req.socket.destroy(); };
  mandarEnvio('envio0000017', { p1: [['AAA#1#S', 2, 500]] });
  await correr();
  await correr();
  assert.equal(cant(r, 'AAA'), 2);
  assert.equal(escrituras().length, 1);
  assert.equal(envio('envio0000017').dfEstado, 'generado');
  assert.equal(base.mails.length, 1);
});

test('se corta antes de grabar: queda en la cola y se suma en la corrida siguiente', async () => {
  const r = df.agregarRemito({ FacturaDetalle: [REN] });
  df.fallas.PUT = (req) => { req.socket.destroy(); };
  mandarEnvio('envio0000018', { p1: [['AAA#1#S', 2, 500]] });
  await correr();
  assert.equal(envio('envio0000018').dfEstado, 'pendiente');
  assert.equal(cant(r, 'AAA'), 0);
  df.fallas.PUT = null;
  await correr();
  assert.equal(cant(r, 'AAA'), 2);
  assert.equal(df.remitos.length, 1);
  assert.equal(base.mails.length, 1);
});

test('remito nuevo grabado con la conexión cortada: el reintento lo reconoce y no lo duplica', async () => {
  df.fallas.POST = (req, res, cuerpo, aplicar) => { aplicar(); req.socket.destroy(); };
  mandarEnvio('envio0000019', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  df.fallas.POST = null;
  await correr();
  assert.equal(df.remitos.length, 1);
  assert.equal(envio('envio0000019').dfComprobante, 'R 0001-00000100');
});

test('Dragonfish no deja modificarlo: hace un remito nuevo y avisa', async () => {
  const r = df.agregarRemito({ FacturaDetalle: [REN] });
  df.fallas.PUT = (req, res, c, a, json) => json(400, { Message: 'El registro está siendo usado por otro usuario' });
  mandarEnvio('envio0000020', { p1: [['AAA#1#S', 1, 500]] });
  const log = await correr();
  assert.deepEqual(escrituras(), ['PUT', 'POST'], log);
  assert.equal(cant(r, 'AAA'), 0);
  assert.match(base.mails[0].asunto, /No pude sumar el pedido/);
  assert.match(base.mails[0].html, /siendo usado por otro usuario/);
});

test('lo facturan justo antes de modificarlo: hace un remito nuevo', async () => {
  const r = df.agregarRemito({ FacturaDetalle: [REN] });
  df.alLeer = (x) => { if (x === r && !x.CompAfec.length) df.facturar(x); };
  mandarEnvio('envio0000021', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  assert.deepEqual(escrituras(), ['POST']);
});

test('si al releer faltan renglones que ya estaban, frena y avisa sin crear otro remito', async () => {
  const r = df.agregarRemito({ FacturaDetalle: [REN, { Articulo: 'BBB', Color: '2', Talle: 'M', Cantidad: 1, Precio: 700 }] });
  df.fallas.PUT = (req, res, c, aplicar, json) => { aplicar(); r.FacturaDetalle.splice(0, 1); json(200, r); };
  mandarEnvio('envio0000022', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  assert.deepEqual(escrituras(), ['PUT']);
  assert.equal(envio('envio0000022').dfEstado, 'error');
  assert.match(base.mails[0].html, /no coincide/);
  await correr();
  assert.deepEqual(escrituras(), ['PUT']);
});

test('sin stock de una parte: suma lo que hay y avisa a la revendedora', async () => {
  const r = df.agregarRemito({ FacturaDetalle: [REN] });
  mandarEnvio('envio0000023', { p1: [['AAA#1#S', 1, 500], ['CCC#3#L', 3, 900]] });
  await correr();
  assert.equal(cant(r, 'CCC'), 1);
  assert.equal(base.notificaciones.length, 1);
  assert.equal(envio('envio0000023').dfFaltantes[0].enviada, 1);
});

for (const [donde, responder] of [
  ['en la descripción del estado', null],
  ['en el cuerpo', (res) => { res.writeHead(400, 'Bad Request'); res.end('{"Message":"No hay stock"}'); }],
  ['en ningún lado', (res) => { res.writeHead(400); res.end(); }],
]) {
  test(`se vendió en el salón en el medio, con el motivo ${donde}: ajusta por stock y reintenta una vez`, async () => {
    const r = df.agregarRemito({ FacturaDetalle: [REN] });
    let primera = true;
    df.fallas.PUT = (req, res, c, aplicar, json) => {
      if (primera) df.stock['AAA|1|S'] = 1;
      const [cod, o, motivo] = aplicar();
      if (primera && responder) responder(res); else json(cod, o, motivo);
      primera = false;
    };
    mandarEnvio('envio0000024', { p1: [['AAA#1#S', 3, 500]] });
    const log = await correr();
    assert.deepEqual(escrituras(), ['PUT', 'PUT'], log);
    assert.equal(cant(r, 'AAA'), 1);
    assert.equal(df.remitos.length, 1);
  });
}

test('el motivo del rechazo llega al aviso aunque venga en la descripción del estado', async () => {
  df.agregarRemito({ FacturaDetalle: [REN] });
  df.fallas.PUT = (req, res) => { res.writeHead(400, 'Comprobante en uso'); res.end(); };
  mandarEnvio('envio0000032', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  assert.deepEqual(escrituras(), ['PUT', 'POST']);
  assert.match(base.mails[0].html, /Comprobante en uso/);
});

test('misma prenda con otro precio: Dragonfish la junta en un renglón, queda sumada y el mail pide revisar el precio', async () => {
  const r = df.agregarRemito({ FacturaDetalle: [{ Articulo: 'AAA', Color: '1', Talle: 'S', Cantidad: 1, Precio: 400 }] });
  mandarEnvio('envio0000033', { p1: [['AAA#1#S', 2, 500]] });
  await correr();
  assert.equal(r.FacturaDetalle.length, 1);
  assert.equal(cant(r, 'AAA'), 3);
  assert.equal(envio('envio0000033').dfEstado, 'generado');
  assert.match(base.mails[0].html, /Revisá los precios: AAA 1 S estaba a 400 y el pedido dice 500\./);
  assert.match(base.mails[0].html, /Estos artículos ya estaban/);
});

test('remito nuevo rechazado por stock: también ajusta y reintenta', async () => {
  let primera = true;
  df.fallas.POST = (req, res, c, aplicar, json) => {
    if (primera) { primera = false; df.stock['AAA|1|S'] = 1; }
    json(...aplicar());
  };
  mandarEnvio('envio0000034', { p1: [['AAA#1#S', 3, 500]] });
  const log = await correr();
  assert.deepEqual(escrituras(), ['POST', 'POST'], log);
  assert.equal(cant(df.remitos[0], 'AAA'), 1);
});

test('el último remito no viene en la primera página: igual lo encuentra', async () => {
  const ultimo = df.agregarRemito({ Numero: 9000, ms: 1797900000000, FacturaDetalle: [REN] });
  df.remitos.length = 0;
  for (let i = 0; i < 120; i++) df.facturar(df.agregarRemito({ Numero: 5000 + i, ms: 1797000000000 + i, FacturaDetalle: [REN] }));
  df.remitos.push(ultimo);
  mandarEnvio('envio0000035', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  assert.deepEqual(escrituras(), ['PUT']);
  assert.equal(cant(ultimo, 'AAA'), 1);
});

test('descuento en el remito: se conserva y el mail lo aclara', async () => {
  const r = df.agregarRemito({ PorcentajeDescuento: 5, FacturaDetalle: [REN] });
  mandarEnvio('envio0000025', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  assert.equal(r.PorcentajeDescuento, 5);
  assert.equal(r.Total, 2375);
  assert.match(base.mails[0].html, /5% de descuento/);
  assert.doesNotMatch(base.mails[0].html, /Revisá el total/);
});

test('observaciones llenas: no corta la marca, hace un remito nuevo', async () => {
  df.agregarRemito({ Obs: 'x'.repeat(240), FacturaDetalle: [REN] });
  mandarEnvio('envio0000026', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  assert.deepEqual(escrituras(), ['POST']);
});

test('Dragonfish no filtra por clienta: reintenta y a la tercera hace un remito nuevo, sin tocar otros', async () => {
  const ajeno = df.agregarRemito({ Cliente: '99999999', FacturaDetalle: [REN] });
  df.fallas.LISTA = (req, res, c, a, json) => json(200, { Resultados: df.remitos });
  mandarEnvio('envio0000027', { p1: [['AAA#1#S', 1, 500]] });
  await correr(); await correr();
  assert.deepEqual(escrituras(), []);
  await correr();
  assert.deepEqual(escrituras(), ['POST']);
  assert.equal(cant(ajeno, 'AAA'), 0);
});

test('si el mail falla, no se vuelve a tocar el remito y el aviso sale después', async () => {
  const r = df.agregarRemito({ FacturaDetalle: [REN] });
  base.correoCaido = true;
  mandarEnvio('envio0000028', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  assert.equal(base.mails.length, 0);
  base.correoCaido = false;
  await correr();
  assert.equal(base.mails.length, 1);
  assert.match(base.mails[0].asunto, /Agregué un pedido/);
  assert.equal(cant(r, 'AAA'), 1);
  assert.equal(envio('envio0000028').dfEstado, 'generado');
});

test('alguien pisa el remito después: avisa una sola vez', async () => {
  const r = df.agregarRemito({ FacturaDetalle: [REN] });
  mandarEnvio('envio0000029', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  r.FacturaDetalle = r.FacturaDetalle.filter((x) => x.Articulo !== 'AAA'); r.Obs = '';
  const f = path.join(dir, 'unidos.json');
  const adelantar = () => fs.writeFileSync(f, JSON.stringify(JSON.parse(fs.readFileSync(f, 'utf8').replace(/^\uFEFF/, '')).map((u) => ({ ...u, proximo: '2020-01-01T00:00:00' }))));
  adelantar(); await correr(); adelantar(); await correr();
  const avisos = base.mails.filter((m) => /falta un pedido agregado/.test(m.asunto));
  assert.equal(avisos.length, 1);
  assert.match(avisos[0].html, /1 × Prenda AAA/);
});

test('modo prueba (DryRun): lee, dice qué haría y no graba nada', async () => {
  df.agregarRemito({ FacturaDetalle: [REN] });
  configurar({ DryRun: true });
  mandarEnvio('envio0000030', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  assert.match(leerLog(), /\(prueba\) sumaría 1 líneas al remito R 0001-00000100/);
  assert.deepEqual(escrituras(), []);
  assert.equal(informes.length, 0);
});

test('apagado (sin UnirRemitos): trabaja como siempre, un remito por pedido', async () => {
  configurar({ UnirRemitos: undefined });
  fs.rmSync(path.join(dir, 'unir-remitos.ps1'));
  df.agregarRemito({ FacturaDetalle: [REN] });
  mandarEnvio('envio0000031', { p1: [['AAA#1#S', 1, 500]] });
  await correr();
  assert.deepEqual(escrituras(), ['POST']);
  assert.equal(df.llamadas.some((l) => l.ruta === '/Remito/' && l.metodo === 'GET'), false);
  assert.equal(base.mails.length, 0);
});
