// Dragonfish de mentira para las pruebas: remitos en memoria con las mismas respuestas que la API real
// (campos tomados del swagger 16.0004.14968 y de respuestas reales, con datos inventados).
import http from 'node:http';

const fecha = (ms) => `/Date(${ms}-0300)/`;

export function crearDragonfish() {
  const df = {
    remitos: [], stock: {}, clientes: new Set(), llamadas: [], proximoNumero: 100,
    fallas: {}, // 'PUT', 'POST', 'LISTA': función (req, res, cuerpo, aplicar) que reemplaza la respuesta normal
    alLeer: null, // (remito, vez) => void, para simular a alguien tocando el remito
  };
  const total = (r) => {
    const bruto = r.FacturaDetalle.reduce((a, x) => a + x.Cantidad * x.Precio - (x.MontoDescuento || 0), 0);
    r.Total = Math.round(bruto * (1 - (r.PorcentajeDescuento || 0) / 100) * 100) / 100;
  };
  const renglon = (x, i, codigo) => ({
    NroItem: x.NroItem || i + 1, Codigo: codigo, Articulo: x.Articulo, ArticuloDetalle: x.ArticuloDetalle ?? `Descripción de ${x.Articulo}`,
    Color: x.Color, Talle: x.Talle, Cantidad: x.Cantidad, Precio: x.Precio, Descuento: x.Descuento || 0, MontoDescuento: x.MontoDescuento || 0,
  });
  df.agregarRemito = (d) => {
    const n = d.Numero ?? df.proximoNumero++;
    const codigo = d.Codigo ?? `COD${n}`;
    const r = {
      Codigo: codigo, Letra: 'R', PuntoDeVenta: 1, Numero: n, Fecha: fecha(d.ms ?? 1797700000000 + n * 1000), Cliente: '30111222',
      ClienteDescripcion: 'PRUEBA, ANA', Vendedor: 'APP', ListaDePrecios: 'LISTA1', ForPago: '', Motivo: 'APP', Transportista: '', DireccionEntrega: 'Argentina',
      NroOPEcommerce: '', Obs: '', PorcentajeDescuento: 0, MontoDescuento3: 0, RecargoPorcentaje: 0, RecargoMonto2: 0, MercaderiaConsignacion: false,
      KitsDetalle: [], CompAfec: [], InformacionAdicional: {}, ...d,
    };
    delete r.ms;
    r.FacturaDetalle = (d.FacturaDetalle || []).map((x, i) => renglon(x, i, codigo));
    total(r);
    df.remitos.push(r);
    return r;
  };
  df.facturar = (r, tipo = 27) => r.CompAfec.push({ TipoComprobante: tipo, TipoCompCaracter: tipo === 27 ? 'Factura Electrónica De Venta B 0004-00000001' : 'Factura Manual De Venta B 0001-00000001' });

  const claveStock = (x) => `${x.Articulo}|${x.Color}|${x.Talle}`;
  // Descuenta stock como el ERP: solo la diferencia con lo que el remito ya tenía. Si no alcanza, rechaza todo.
  const moverStock = (antes, despues) => {
    const dif = {};
    for (const x of despues) dif[claveStock(x)] = (dif[claveStock(x)] || 0) + x.Cantidad;
    for (const x of antes) dif[claveStock(x)] = (dif[claveStock(x)] || 0) - x.Cantidad;
    for (const [k, n] of Object.entries(dif)) if (k in df.stock && df.stock[k] < n) return `Combinacion sin stock o afectada: ${k}`;
    for (const [k, n] of Object.entries(dif)) if (k in df.stock) df.stock[k] -= n;
    return null;
  };

  const server = http.createServer(async (req, res) => {
    let crudo = '';
    for await (const t of req) crudo += t;
    const cuerpo = crudo ? JSON.parse(crudo) : null;
    const url = new URL(req.url, 'http://x');
    const ruta = url.pathname.replace('/api.Dragonfish', '');
    df.llamadas.push({ metodo: req.method, ruta, query: Object.fromEntries(url.searchParams), cuerpo });
    // Los rechazos vienen con el cuerpo vacío y el motivo en la descripción del estado (visto en la base DEMO).
    // Sin charset, igual que Dragonfish: el puente tiene que leer bien los acentos
    const json = (code, o, motivo) => {
      if (motivo) { res.writeHead(code, Buffer.from(motivo, 'utf8').toString('latin1')); return res.end(); }
      res.writeHead(code, { 'Content-Type': 'application/json' }); res.end(JSON.stringify(o));
    };
    const conFalla = (tipo, aplicar) => (df.fallas[tipo] ? df.fallas[tipo](req, res, cuerpo, aplicar, json) : (() => { const [c, o, e] = aplicar(); json(c, o, e); })());

    if (ruta === '/Autenticar') return json(200, {});
    let m;
    if ((m = ruta.match(/^\/Cliente\/([^/]+)\/$/))) return df.clientes.has(m[1]) ? json(200, { Codigo: m[1], Nombre: 'PRUEBA, ANA' }) : json(404, {});
    if (ruta === '/Cliente/' && req.method === 'POST') { df.clientes.add(cuerpo.Codigo); return json(201, cuerpo); }
    if (ruta === '/ConsultaStockYPrecios/') {
      const q = url.searchParams.get('query');
      const filas = Object.entries(df.stock).filter(([k]) => k.split('|')[0] === q).map(([k, s]) => ({ Articulo: q, Color: k.split('|')[1], Talle: k.split('|')[2], Stock: s }));
      return filas.length ? json(200, { Resultados: filas }) : json(404, {});
    }
    if (ruta === '/Remito/' && req.method === 'GET') {
      return conFalla('LISTA', () => {
        const filas = df.remitos.filter((r) => r.Cliente === url.searchParams.get('Cliente'));
        const lim = Number(url.searchParams.get('limit')), pag = Number(url.searchParams.get('page'));
        return filas.length ? [200, { TotalRegistros: filas.length, Resultados: filas.slice((pag - 1) * lim, pag * lim) }] : [404, {}];
      });
    }
    if (ruta === '/Remito/' && req.method === 'POST') {
      return conFalla('POST', () => {
        const error = moverStock([], cuerpo.FacturaDetalle);
        if (error) return [400, null, error];
        return [201, df.agregarRemito({ ...cuerpo, ms: 1797700000000 + df.proximoNumero * 1000 })];
      });
    }
    if ((m = ruta.match(/^\/Remito\/([^/]+)\/$/))) {
      const r = df.remitos.find((x) => x.Codigo === decodeURIComponent(m[1]));
      if (!r) return json(404, {});
      if (req.method === 'GET') { r.lecturas = (r.lecturas || 0) + 1; df.alLeer?.(r, r.lecturas); return json(200, { ...r, lecturas: undefined }); }
      if (req.method === 'PUT') {
        return conFalla('PUT', () => {
          if (r.CompAfec.some((c) => c.TipoComprobante !== 99)) return [400, { Message: 'El comprobante está afectado y no se puede modificar' }];
          const error = moverStock(r.FacturaDetalle, cuerpo.FacturaDetalle);
          if (error) return [400, null, error];
          const { FacturaDetalle, ...cab } = cuerpo;
          Object.assign(r, cab);
          // Como el real: la misma prenda se junta en el renglón que ya estaba (y queda el precio de ese renglón)
          const juntos = [];
          for (const x of FacturaDetalle) {
            const ya = juntos.find((j) => claveStock(j) === claveStock(x));
            if (ya) ya.Cantidad += x.Cantidad; else juntos.push({ ...x });
          }
          r.FacturaDetalle = juntos.map((x, i) => renglon(x, i, r.Codigo));
          total(r);
          return [200, r];
        });
      }
    }
    json(404, {});
  });
  df.abrir = () => new Promise((ok) => server.listen(0, '127.0.0.1', () => ok(`http://127.0.0.1:${server.address().port}`)));
  df.cerrar = () => { server.closeAllConnections(); return new Promise((ok) => server.close(ok)); };
  return df;
}
