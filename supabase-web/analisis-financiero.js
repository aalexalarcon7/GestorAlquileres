/* Analisis financiero (2026-12-10)
 * - Balance Real: proyeccion anual (real vs estimado).        window.gaProyeccionAnual
 * - Evolucion Patrimonial: modulo propio (ruta 'evolucion-patrimonial'), mismo acceso privado que el Libro Diario.
 * Solo lectura. Los permisos los aplica la base (JEFE / RLS del Libro Diario).
 */
(function () {
  'use strict';
  if (typeof sb === 'undefined') return;

  // ---------- utilidades ----------
  const $ = id => document.getElementById(id);
  const esc = v => String(v ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const pad = n => String(n).padStart(2, '0');
  const iso = d => `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
  const parse = s => { const [y, m, d] = String(s).split('-').map(Number); return new Date(y, m - 1, d || 1); };
  const addDays = (s, n) => { const d = parse(s); d.setDate(d.getDate() + n); return iso(d); };
  const daysBetween = (a, b) => Math.round((parse(b) - parse(a)) / 86400000);
  const today = () => iso(new Date());
  const fmtDay = s => s ? String(s).slice(0, 10).split('-').reverse().join('/') : '—';
  const num = v => (v === null || v === undefined || v === '') ? null : Number(v);
  const money = (v, c = 'ARS') => v === null || v === undefined || !Number.isFinite(Number(v)) ? '—'
    : new Intl.NumberFormat('es-AR', { style: 'currency', currency: c, minimumFractionDigits: 2, maximumFractionDigits: 2 }).format(Number(v));
  const moneyAxis = (v, c = 'ARS') => (c === 'USD' ? 'US$ ' : '$ ') + new Intl.NumberFormat('es-AR', { notation: 'compact', maximumFractionDigits: 1 }).format(v);
  const signedMoney = (v, c) => v === null ? '—' : (v > 0 ? '+' : v < 0 ? '−' : '') + money(Math.abs(v), c);
  const pctChange = (cur, prev) => (cur === null || prev === null || prev === 0) ? null : (cur - prev) / Math.abs(prev) * 100;
  const fmtPct = p => p === null || !Number.isFinite(p) ? '—' : (p > 0 ? '+' : p < 0 ? '−' : '') + Math.abs(p).toLocaleString('es-AR', { maximumFractionDigits: 1 }) + ' %';
  const deltaClass = v => v > 0 ? 'af-up' : v < 0 ? 'af-down' : '';
  const MESES = ['ene', 'feb', 'mar', 'abr', 'may', 'jun', 'jul', 'ago', 'sep', 'oct', 'nov', 'dic'];
  const NEGOCIOS = [['GARUPA', 'GARUPÁ'], ['JARDIN', 'JARDÍN'], ['OTROS', 'Otras cuentas']];
  // Paleta categorica validada (orden fijo; el color sigue a la entidad)
  const C = { ing: '#257de0', egr: '#f47230', third: '#00b894', pos: '#257de0', neg: '#ec4647', grid: '#e7e7e7', axis: '#c2c2c2', ink2: '#666666' };
  const NEG_COLOR = { GARUPA: '#257de0', JARDIN: '#f47230', OTROS: '#00b894' };
  const alpha = (hex, a) => { const n = parseInt(hex.slice(1), 16); return `rgba(${n >> 16 & 255},${n >> 8 & 255},${n & 255},${a})`; };

  function periodLabel(ini, fin, g) {
    const d = parse(ini);
    switch (g) {
      case 'DIA': return `${pad(d.getDate())}/${pad(d.getMonth() + 1)}`;
      case 'SEMANA': return `Sem ${pad(d.getDate())}/${pad(d.getMonth() + 1)}`;
      case 'MES': return `${MESES[d.getMonth()]} ${d.getFullYear()}`;
      case 'TRIMESTRE': return `T${Math.floor(d.getMonth() / 3) + 1} ${d.getFullYear()}`;
      case 'ANIO': return String(d.getFullYear());
      default: return `${fmtDay(ini)} – ${fmtDay(fin)}`;
    }
  }
  // Un período es incompleto si el rango lo recorta (inicio o fin no coinciden con el calendario).
  function isPartial(ini, fin, g) {
    const starts = x => { const d = parse(x); return g === 'SEMANA' ? d.getDay() === 1 : g === 'MES' ? d.getDate() === 1
      : g === 'TRIMESTRE' ? d.getDate() === 1 && d.getMonth() % 3 === 0 : g === 'ANIO' ? d.getDate() === 1 && d.getMonth() === 0 : true; };
    return g !== 'DIA' && g !== 'TOTAL' && !(starts(ini) && starts(addDays(fin, 1)));
  }
  function resolveRange(preset, from, to, minDate) {
    const t = today();
    switch (preset) {
      case '30d': return { desde: addDays(t, -29), hasta: t };
      case '90d': return { desde: addDays(t, -89), hasta: t };
      case 'ytd': return { desde: t.slice(0, 4) + '-01-01', hasta: t };
      case '12m': { const d = parse(t); d.setMonth(d.getMonth() - 11, 1); return { desde: iso(d), hasta: t }; }
      case 'all': return { desde: minDate || addDays(t, -89), hasta: t };
      default: return { desde: from || t, hasta: to || t };
    }
  }
  async function rpc(name, args) {
    const { data, error } = await sb.rpc(name, args);
    if (error) throw error;
    return Array.isArray(data) ? data : (data ? [data] : []);
  }

  // ---------- graficos (Chart.js ya cargado por la app) ----------
  const registry = new Map();
  function chart(id, config) {
    if (registry.has(id)) { try { registry.get(id).destroy(); } catch (_) {} registry.delete(id); }
    const canvas = $(id);
    if (!canvas || typeof Chart === 'undefined') return null;
    const c = new Chart(canvas.getContext('2d'), config);
    registry.set(id, c);
    return c;
  }
  function destroyPrefix(prefix) { for (const [k, c] of registry) if (k.startsWith(prefix)) { try { c.destroy(); } catch (_) {} registry.delete(k); } }
  function baseOptions(cur, opts = {}) {
    const horizontal = opts.indexAxis === 'y';
    const valueAxis = { grid: { color: C.grid }, border: { color: C.axis }, ticks: { color: C.ink2, callback: v => moneyAxis(v, cur) } };
    const catAxis = { grid: { display: false }, border: { color: C.axis }, ticks: { color: C.ink2, maxRotation: 0, autoSkip: true, autoSkipPadding: 12 } };
    return {
      responsive: true, maintainAspectRatio: false, animation: { duration: 250 },
      interaction: { mode: opts.mode || 'index', intersect: false, axis: horizontal ? 'y' : 'x' },
      indexAxis: opts.indexAxis || 'x',
      plugins: {
        legend: { display: opts.legend !== false, position: 'top', align: 'start', labels: { color: '#334155', boxWidth: 10, boxHeight: 10, usePointStyle: true, pointStyle: 'rectRounded' } },
        tooltip: {
          backgroundColor: '#0f172a', padding: 10, titleFont: { weight: '600' }, bodyFont: { variant: 'tabular-nums' },
          callbacks: Object.assign({
            label: ctx => {
              const v = horizontal ? ctx.parsed.x : ctx.parsed.y;
              if (v === null || v === undefined) return `${ctx.dataset.label}: sin datos`;
              let s = `${ctx.dataset.label}: ${money(v, cur)}`;
              const pt = opts.partial || [];
              if (opts.compare && ctx.dataIndex > 0 && (pt[ctx.dataIndex] || pt[ctx.dataIndex - 1])) s += '  (período incompleto: sin comparación)';
              else if (opts.compare && ctx.dataIndex > 0) {
                const prev = ctx.dataset.data[ctx.dataIndex - 1];
                const p = pctChange(v, prev === null || prev === undefined ? null : Number(prev));
                if (p !== null) s += `  (${fmtPct(p)} vs anterior)`;
              }
              return s;
            }
          }, opts.callbacks || {})
        }
      },
      scales: horizontal ? { x: valueAxis, y: catAxis } : { x: catAxis, y: valueAxis }
    };
  }
  const lineDs = (label, data, color, extra = {}) => Object.assign({ label, data, borderColor: color, backgroundColor: color, borderWidth: 2, pointRadius: data.length > 40 ? 0 : 3, pointHoverRadius: 5, tension: 0.25, spanGaps: false }, extra);
  const barDs = (label, data, color, extra = {}) => Object.assign({ label, data, backgroundColor: color, borderRadius: 4, borderSkipped: 'start', maxBarThickness: 28, categoryPercentage: 0.75, barPercentage: 0.85 }, extra);

  // =====================================================================
  // 1) BALANCE REAL · PROYECCION ANUAL
  // =====================================================================
  let proySeq = 0;
  async function renderProyeccion(year) {
    const box = $('balanceRealProyeccion');
    if (!box) return;
    const seq = ++proySeq;
    destroyPrefix('afProy');
    box.innerHTML = `<div class="balance-live-title"><h3>Proyección anual · ${esc(year)}</h3><span class="badge b-info">Real vs estimado</span></div><div class="af-loading">Calculando proyección…</div>`;
    let rows;
    try { rows = await rpc('balance_proyeccion_anual', { p_anio: Number(year) }); }
    catch (e) {
      if (seq !== proySeq) return;
      box.innerHTML = `<div class="balance-live-title"><h3>Proyección anual · ${esc(year)}</h3></div><div class="af-error" role="alert">No se pudo calcular la proyección: ${esc(e?.message || e)}</div>`;
      return;
    }
    if (seq !== proySeq || !$('balanceRealProyeccion')) return;
    rows = rows.map(r => ({ ...r, mes: Number(r.mes), ir: num(r.ingresos_reales), gr: num(r.gastos_reales), ie: num(r.ingresos_estimados), ge: num(r.gastos_estimados), ip: num(r.ingresos_proyectados), gp: num(r.gastos_proyectados), rp: num(r.resultado_proyectado), acum: num(r.resultado_acumulado), tasa: num(r.tasa_conversion), fact: num(r.facturacion_prevista) })).sort((a, b) => a.mes - b.mes);
    const sum = (k, f = () => true) => rows.filter(f).reduce((t, r) => t + (r[k] || 0), 0);
    const conReal = r => r.estado !== 'PROYECTADO';
    const ingReal = sum('ir', conReal), gasReal = sum('gr', conReal);
    const ingProy = sum('ip'), gasProy = sum('gp');
    const resProy = rows.length ? rows[rows.length - 1].acum : null;
    const enCurso = rows.find(r => r.estado === 'EN_CURSO');
    const proyectados = rows.filter(r => r.estado !== 'REAL').length;
    const sinGastosRows = rows.filter(r => r.estado === 'REAL' && (r.gr || 0) === 0 && (r.ir || 0) > 0);
    const sinGastos = sinGastosRows.map(r => r.mes_nombre);
    // Ajuste de referencia (no se registra nada): a los meses cerrados sin gastos cargados se les imputa
    // el promedio de gasto de los meses cerrados del año que sí tienen gastos.
    const conCarga = rows.filter(r => r.estado === 'REAL' && (r.gr || 0) > 0);
    const gImp = sinGastosRows.length && conCarga.length ? conCarga.reduce((t, r) => t + r.gr, 0) / conCarga.length : null;
    const ajusteTot = gImp === null ? 0 : gImp * sinGastosRows.length;
    let impAcum = 0;
    const acumAj = rows.map(r => { if (gImp !== null && sinGastosRows.includes(r)) impAcum += gImp; return r.acum === null ? null : r.acum - impAcum; });
    const resAj = gImp === null || resProy === null ? null : resProy - ajusteTot;
    const rango = sinGastos.length > 1 ? `${sinGastos[0].slice(0, 3)}–${sinGastos[sinGastos.length - 1].slice(0, 3)}` : (sinGastos[0] || '');
    const faltaBase = rows.filter(r => r.estado !== 'REAL' && (r.ie === null || r.ge === null)).map(r => r.mes_nombre);
    const tasaRef = (enCurso || rows.find(r => r.estado === 'PROYECTADO') || {}).tasa;
    const card = (l, v, s, strong) => typeof balanceCard === 'function' ? balanceCard(l, v, s, strong) : `<div class="balance-live-kpi"><div class="balance-live-label">${l}</div><div class="balance-live-value">${v}</div><div class="balance-live-sub">${s}</div></div>`;
    const estadoBadge = e => e === 'REAL' ? '<span class="af-tag af-tag-real">Real</span>' : e === 'EN_CURSO' ? '<span class="af-tag af-tag-curso">En curso</span>' : '<span class="af-tag af-tag-est">Estimado</span>';
    const desvio = (real, est, inv) => { const p = pctChange(real, est); return p === null ? '—' : `<span class="${deltaClass(inv ? -p : p)}">${fmtPct(p)}</span>`; };
    const mesLbl = r => r.mes_nombre.slice(0, 3) + (r.estado === 'REAL' ? '' : '*');

    box.innerHTML = `
      <div class="balance-live-title"><h3>Proyección anual · ${esc(year)}</h3><span class="badge b-info">Caja: real vs estimado</span></div>
      <div class="balance-live-grid af-proy-kpis">
        ${card('Ingresos reales', money(ingReal), proyectados ? 'Cobrado en caja a la fecha' : 'Cobrado en caja en el año')}
        ${card('Gastos reales', money(gasReal), 'Registrados a la fecha')}
        ${card('Resultado registrado', `<span class="${deltaClass(ingReal - gasReal)}">${money(ingReal - gasReal)}</span>`, 'Cobros − gastos cargados a la fecha', true)}
        ${card('Meses sin gastos cargados', String(sinGastos.length), sinGastos.length ? esc(sinGastos.join(', ')) : 'Todos los meses cerrados tienen gastos')}
      </div>
      <div class="af-proy-compare">
        <div class="af-proy-opt"><span class="af-tag af-tag-real">Con datos registrados</span>
          <strong class="${deltaClass(resProy)}">${money(resProy)}</strong>
          <small>Resultado al cierre: meses cerrados tal como están cargados${proyectados ? ` + estimación de los meses restantes (ingresos ${money(ingProy)} · gastos ${money(gasProy)})` : ''}.</small></div>
        ${gImp !== null ? `<div class="af-proy-opt af-proy-adj"><span class="af-tag af-tag-est">Estimación ajustada</span>
          <strong class="${deltaClass(resAj)}">${money(resAj)}</strong>
          <small>Imputa a ${esc(rango)} el gasto promedio de los meses con carga (${money(gImp)} por mes, ${money(ajusteTot)} en total). Es una referencia: no se registran gastos.</small></div>` : ''}
      </div>
      <div class="balance-grid af-grid-2">
        <section class="card balance-chart-card"><h3>Ingresos y gastos por mes</h3><p>Barras sólidas: real · claras con * : estimado o mes en curso.</p><div class="balance-chart-canvas af-canvas"><canvas id="afProyBars" role="img" aria-label="Ingresos y gastos mensuales, reales y estimados"></canvas></div></section>
        <section class="card balance-chart-card"><h3>Resultado acumulado</h3><p>Ingresos − gastos acumulados. No es saldo bancario. Tramo punteado: proyección. Línea verde: estimación ajustada por meses sin gastos.</p><div class="balance-chart-canvas af-canvas"><canvas id="afProyAcum" role="img" aria-label="Resultado acumulado real y proyectado"></canvas></div></section>
      </div>
      <div class="tableWrap balance-live-table"><table class="balance-table af-table"><thead><tr>
        <th>Mes</th><th>Estado</th><th class="right">Ingresos reales</th><th class="right">Ingresos estimados</th><th class="right">Desvío</th>
        <th class="right">Gastos reales</th><th class="right">Gastos estimados</th><th class="right">Desvío</th>
        <th class="right">Resultado</th><th class="right">Acumulado</th></tr></thead><tbody>
        ${rows.map(r => `<tr class="${r.estado === 'REAL' ? '' : 'af-row-est'}"><td>${esc(r.mes_nombre)}</td><td>${estadoBadge(r.estado)}</td>
          <td class="right">${money(r.ir)}</td><td class="right">${money(r.ie)}</td><td class="right">${r.estado === 'REAL' ? desvio(r.ir, r.ie) : '—'}</td>
          <td class="right">${money(r.gr)}${sinGastosRows.includes(r) ? ' <span class="af-tag af-tag-curso">sin carga</span>' : ''}</td><td class="right">${gImp !== null && sinGastosRows.includes(r) ? `${money(gImp)}<small class="af-sub">imputado solo en el ajuste</small>` : money(r.ge)}</td><td class="right">${r.estado === 'REAL' ? desvio(r.gr, r.ge, true) : '—'}</td>
          <td class="right"><span class="${deltaClass(r.rp)}">${money(r.rp)}</span>${r.estado === 'REAL' ? '' : '<small class="af-sub">proyectado</small>'}</td>
          <td class="right">${money(r.acum)}${gImp !== null && acumAj[rows.indexOf(r)] !== r.acum ? `<small class="af-sub">ajustado ${money(acumAj[rows.indexOf(r)])}</small>` : ''}</td></tr>`).join('')}
        <tr class="af-total"><td>Total</td><td></td><td class="right">${money(ingReal)}</td><td></td><td></td><td class="right">${money(gasReal)}</td><td></td><td></td><td class="right">${money(resProy)}</td><td></td></tr>
      </tbody></table></div>
      ${sinGastos.length ? `<p class="af-warn">Sin gastos registrados en ${esc(sinGastos.join(', '))}: el resultado registrado de esos meses está sobrestimado.${gImp === null ? ' No hay meses con gastos para estimar un ajuste.' : ' La estimación ajustada muestra el efecto, sin modificar registros.'}</p>` : ''}
      ${faltaBase.length ? `<p class="af-warn">Sin historial suficiente para estimar ${esc(faltaBase.join(', '))}.</p>` : ''}
      <p class="balance-live-note"><strong>Criterio.</strong> Real: recibos por fecha de pago y gastos por fecha (igual que Balance).
        Ingreso estimado = facturación prevista del mes (cuotas; si el mes aún no tiene cuotas, alquiler de contratos activos sin ajustes futuros)
        × tasa de conversión a caja de los últimos 3 meses cerrados${tasaRef ? ` (actual: ${(tasaRef * 100).toLocaleString('es-AR', { maximumFractionDigits: 1 })} %)` : ''}.
        Gasto estimado = promedio de los últimos 3 meses cerrados con gastos. Mes en curso: el mayor entre lo real a la fecha y lo estimado.
        En meses cerrados, el desvío compara lo real con lo que este criterio habría estimado. Los ingresos estimados no son cobros efectivos.</p>`;

    const labels = rows.map(mesLbl);
    const isEst = rows.map(r => r.estado !== 'REAL');
    chart('afProyBars', {
      type: 'bar',
      data: { labels, datasets: [
        barDs('Ingresos', rows.map(r => r.ip), rows.map((r, i) => isEst[i] ? alpha(C.ing, .35) : C.ing)),
        barDs('Gastos', rows.map(r => r.gp), rows.map((r, i) => isEst[i] ? alpha(C.egr, .35) : C.egr))
      ] },
      options: baseOptions('ARS', { callbacks: {
        title: items => { const r = rows[items[0].dataIndex]; return `${r.mes_nombre} ${year} · ${r.estado === 'REAL' ? 'real' : r.estado === 'EN_CURSO' ? 'en curso (proyectado)' : 'estimado'}`; },
        label: ctx => { const r = rows[ctx.dataIndex], ing = ctx.datasetIndex === 0; const v = ing ? r.ip : r.gp;
          let s = `${ctx.dataset.label}: ${money(v)}`; if (r.estado === 'EN_CURSO') s += ` (real a la fecha ${money(ing ? r.ir : r.gr)} · estimado ${money(ing ? r.ie : r.ge)})`; return s; }
      } })
    });
    const firstEst = isEst.indexOf(true);
    chart('afProyAcum', {
      type: 'line',
      data: { labels, datasets: [lineDs('Con datos registrados', rows.map(r => r.acum), C.ing, {
        segment: { borderDash: ctx => firstEst >= 0 && ctx.p1DataIndex >= firstEst ? [6, 4] : undefined },
        pointBackgroundColor: rows.map((r, i) => isEst[i] ? '#fff' : C.ing), pointBorderColor: C.ing, pointRadius: 3
      })].concat(gImp !== null ? [lineDs('Estimación ajustada', acumAj, C.third, { borderDash: [2, 3], pointRadius: 2 })] : []) },
      options: baseOptions('ARS', { legend: gImp !== null })
    });
  }
  window.gaProyeccionAnual = { render: renderProyeccion };

  // =====================================================================
  // 2) LIBRO DIARIO · EVOLUCION PATRIMONIAL  +  3) GRAFICOS
  // =====================================================================
  const ld = { accounts: [], minDate: null, evoSeq: 0, chSeq: 0, histSeq: 0, vinc: null, mounted: false };
  const groupSelect = (id, def) => `<select id="${id}">${[['DIA', 'Diaria'], ['SEMANA', 'Semanal'], ['MES', 'Mensual'], ['TRIMESTRE', 'Trimestral'], ['ANIO', 'Anual']].map(([v, l]) => `<option value="${v}"${v === def ? ' selected' : ''}>${l}</option>`).join('')}</select>`;
  const rangeSelect = (id, def) => `<select id="${id}">${[['all', 'Desde el primer registro'], ['30d', 'Últimos 30 días'], ['90d', 'Últimos 90 días'], ['ytd', 'Año en curso'], ['12m', 'Últimos 12 meses'], ['custom', 'Personalizado']].map(([v, l]) => `<option value="${v}"${v === def ? ' selected' : ''}>${l}</option>`).join('')}</select>`;
  const negSelect = id => `<select id="${id}"><option value="">Todos</option>${NEGOCIOS.map(([v, l]) => `<option value="${v}">${l}</option>`).join('')}</select>`;
  const monSelect = id => `<select id="${id}"><option value="ARS">Pesos (ARS)</option><option value="USD">Dólares (USD)</option></select>`;
  const field = (label, control, cls = '') => `<div class="ld-field ${cls}"><label>${label}</label>${control}</div>`;

  // Tarjeta con el mismo lenguaje visual que el Libro Diario (.ld-card + .ld-card-title).
  const epCard = (title, sub, body, extra = '', cls = '', titleId = '') => `<section class="ld-card ep-card ${cls}"><div class="ld-card-title"><div><h2${titleId ? ` id="${titleId}"` : ''}>${title}</h2>${sub ? `<div class="ld-muted"${titleId ? ` id="${titleId.replace('Title', 'Sub')}"` : ''}>${sub}</div>` : ''}</div>${extra}</div>${body}</section>`;
  function evoMarkup() {
    const t = today();
    return `
      <div class="ld-period af-filters">
        ${field('Agrupación', groupSelect('afEvoGroup', 'SEMANA'))}
        ${field('Rango', rangeSelect('afEvoRange', 'all'))}
        ${field('Desde', `<input type="date" id="afEvoFrom" value="${addDays(t, -27)}">`, 'af-custom')}
        ${field('Hasta', `<input type="date" id="afEvoTo" value="${t}">`, 'af-custom')}
        ${field('Negocio', negSelect('afEvoNeg'))}
        ${field('Cuenta', '<select id="afEvoCta"><option value="">Todas</option></select>')}
        ${field('Moneda', monSelect('afEvoMon'))}
      </div>
      <div id="afEvoAlert" class="ld-alert" hidden></div>
      <div class="af-kpis" id="afEvoKpis"></div>
      ${epCard('Evolución del saldo', 'Saldos reconstruidos desde los movimientos registrados. Sin saldo inicial registrado no se muestran valores.',
        '<div class="af-chart-box af-chart-main"><canvas id="afEvoLine" role="img" aria-label="Evolución del saldo total por período"></canvas></div>', '<span class="af-pill">Pesos y dólares por separado</span>')}
      ${epCard('Detalle por período', 'Saldo inicial, movimientos y saldo final de cada período, del más reciente al más antiguo.',
        `<div class="ld-table-scroll"><table class="af-table"><thead><tr><th>Período</th><th class="right">Saldo inicial</th><th class="right">Ingresos</th><th class="right">Egresos</th><th class="right">Transf. netas</th><th class="right">Aperturas</th><th class="right">Saldo final</th><th class="right">Variación</th><th class="right">%</th></tr></thead><tbody id="afEvoBody"></tbody></table></div>
        <p class="ld-muted af-note">Las transferencias entre cuentas incluidas en el filtro no son ingresos ni egresos. "Transf. netas" son traspasos con cuentas fuera del filtro. "Aperturas" son saldos iniciales de cuentas que empiezan en ese período. Las cuentas ocultas se incluyen, igual que en el consolidado.</p>`)}
      <div class="ep-duo">
        ${epCard('Comparar dos fechas', 'Saldo total entre dos días y su variación.',
          `<div class="af-filters af-compact">${field('Fecha A', `<input type="date" id="afCmpA" value="${addDays(t, -7)}">`)}${field('Fecha B', `<input type="date" id="afCmpB" value="${t}">`)}<button type="button" class="ld-btn ld-primary" id="afCmpBtn">Comparar</button></div>
          <div id="afCmpOut" class="af-cmp" aria-live="polite"></div>`)}
        ${epCard('Saldos por cuenta y negocio', '<span id="afCtaSub"></span>',
          '<div class="ld-table-scroll"><table class="af-table"><thead><tr><th>Negocio</th><th>Cuenta</th><th class="right">Hace 7 días</th><th class="right">Saldo</th><th class="right">Variación</th></tr></thead><tbody id="afCtaBody"></tbody></table></div>')}
      </div>`;
  }
  function histMarkup() {
    return `
      <section class="ld-card ep-card af-hist"><div class="ld-card-title"><div><h2>Histórico de efectivo</h2><div class="ld-muted">Cajas de efectivo con historial del Excel conciliado, continuado con el Libro Diario.</div></div><span class="af-pill af-pill-hist">Solo efectivo · no es el consolidado</span></div>
        <div class="af-hist-note" id="afHistNote">Cargando vínculos…</div></section>
      <div class="ld-period af-filters">
        ${field('Caja', '<select id="afHistNeg"><option value="">Todas (Garupá + Jardín)</option><option value="GARUPA">Garupá</option><option value="JARDIN">Jardín</option></select>')}
        ${field('Agrupación', groupSelect('afHistGroup', 'MES'))}
        ${field('Rango', rangeSelect('afHistRange', 'all'))}
        ${field('Desde', `<input type="date" id="afHistFrom" value="${addDays(today(), -364)}">`, 'af-custom-hist')}
        ${field('Hasta', `<input type="date" id="afHistTo" value="${today()}">`, 'af-custom-hist')}
      </div>
      <div id="afHistAlert" class="ld-alert" hidden></div>
      <div class="af-kpis" id="afHistKpis"></div>
      ${epCard('Saldo de efectivo', 'Tramo punteado: histórico del Excel. Línea continua: Libro Diario.',
        '<div class="af-chart-box af-chart-main"><canvas id="afHistLine" role="img" aria-label="Saldo de efectivo: histórico del Excel y Libro Diario"></canvas></div>')}
      ${epCard('Detalle por período', 'Origen de cada período, flujos y saldo de cierre.',
        '<div class="ld-table-scroll"><table class="af-table"><thead><tr><th>Período</th><th>Origen</th><th class="right">Saldo inicial</th><th class="right">Ingresos</th><th class="right">Egresos</th><th class="right">Traspasos</th><th class="right">Saldo final</th></tr></thead><tbody id="afHistBody"></tbody></table></div>')}
      ${epCard('Partidas de conciliación del Excel', 'Tratamiento de filas puntuales con su evidencia. No modifican el Excel ni el Libro Diario.',
        '<div class="ld-table-scroll"><table class="af-table"><thead><tr><th>Fecha</th><th>Caja</th><th>Fila</th><th>Tratamiento</th><th class="right">Importe</th><th>En el cálculo</th><th>Evidencia</th></tr></thead><tbody id="afHistPart"></tbody></table></div>')}`;
  }
  function chartsMarkup() {
    return `
      <div class="ld-period af-filters">
        ${field('Fuente', '<select id="afChSrc"><option value="LD">Libro Diario</option><option value="GESTOR">Alquileres (caja del Gestor)</option></select>')}
        ${field('Agrupación', groupSelect('afChGroup', 'SEMANA'))}
        ${field('Rango', rangeSelect('afChRange', 'all'))}
        ${field('Desde', `<input type="date" id="afChFrom" value="${addDays(today(), -89)}">`, 'af-custom-ch')}
        ${field('Hasta', `<input type="date" id="afChTo" value="${today()}">`, 'af-custom-ch')}
        ${field('Negocio', negSelect('afChNeg'), 'af-only-ld')}
        ${field('Moneda', monSelect('afChMon'), 'af-only-ld')}
      </div>
      <div id="afChAlert" class="ld-alert" hidden></div>
      <div class="af-kpis" id="afChKpis"></div>
      <div class="af-grid">
        ${epCard('Ingresos y egresos', 'Tendencia por período. Sin transferencias propias.', '<div class="af-chart-box"><canvas id="afChLine" role="img" aria-label="Ingresos y egresos por período"></canvas></div>', '', 'af-panel')}
        ${epCard('Resultado neto por período', 'Ingresos − egresos. Azul: positivo · rojo: negativo.', '<div class="af-chart-box"><canvas id="afChNet" role="img" aria-label="Resultado neto por período"></canvas></div>', '', 'af-panel')}
        ${epCard('Saldo acumulado', '&nbsp;', '<div class="af-chart-box"><canvas id="afChAcum" role="img" aria-label="Evolución acumulada"></canvas></div>', '', 'af-panel', 'afChAcumTitle')}
        ${epCard('Gastos por categoría', 'Distribución de egresos del rango seleccionado.', '<div class="af-chart-box af-chart-tall"><canvas id="afChCat" role="img" aria-label="Distribución de gastos por categoría"></canvas></div>', '', 'af-panel')}
        <section class="ld-card ep-card af-panel af-wide" id="afChNegPanel"><div class="ld-card-title"><div><h2>Comparación entre negocios</h2><div class="ld-muted">Ingresos y egresos del rango, por negocio.</div></div></div><div class="af-chart-box"><canvas id="afChNegChart" role="img" aria-label="Ingresos y egresos por negocio"></canvas></div></section>
      </div>
      <details class="ld-card ep-card af-data"><summary>Ver datos en tabla</summary><div class="ld-table-scroll"><table class="af-table"><thead id="afChHead"></thead><tbody id="afChBody"></tbody></table></div></details>`;
  }
  function showAlert(id, msg) { const el = $(id); if (!el) return; el.hidden = !msg; el.textContent = msg || ''; }
  function toggleCustom(rangeId, cls) { const custom = $(rangeId)?.value === 'custom'; document.querySelectorAll('.' + cls).forEach(e => e.style.display = custom ? '' : 'none'); }
  function fillAccounts() {
    const sel = $('afEvoCta'); if (!sel) return;
    const neg = $('afEvoNeg').value, mon = $('afEvoMon').value, cur = sel.value;
    const opts = ld.accounts.filter(a => a.moneda === mon && (!neg || a.negocio === neg));
    sel.innerHTML = '<option value="">Todas</option>' + opts.map(a => `<option value="${esc(a.cuenta_id)}">${esc(a.nombre)}${a.visible === false ? ' (oculta)' : ''}</option>`).join('');
    if (opts.some(a => a.cuenta_id === cur)) sel.value = cur;
  }

  async function loadAccounts() {
    const rows = await rpc('ld_saldos_por_cuenta', { p_fecha: today() });
    ld.accounts = rows; ld.accountsDate = today();
    ld.minDate = rows.reduce((m, a) => (!m || a.fecha_saldo_inicial < m) ? a.fecha_saldo_inicial : m, null);
    fillAccounts();
  }

  async function refreshEvo() {
    if (!$('afEvoRoot')) return;
    const seq = ++ld.evoSeq;
    const g = $('afEvoGroup').value, mon = $('afEvoMon').value, neg = $('afEvoNeg').value || null, cta = $('afEvoCta').value || null;
    const { desde, hasta } = resolveRange($('afEvoRange').value, $('afEvoFrom').value, $('afEvoTo').value, ld.minDate);
    if (desde > hasta) { showAlert('afEvoAlert', 'La fecha inicial no puede ser posterior a la final.'); return; }
    showAlert('afEvoAlert', '');
    try {
      const args = { p_moneda: mon, p_negocio: neg, p_cuenta_id: cta };
      const [rows, week, now, prev] = await Promise.all([
        rpc('ld_evolucion_saldos', { p_desde: desde, p_hasta: hasta, p_agrupacion: g, ...args }),
        rpc('ld_evolucion_saldos', { p_desde: addDays(hasta, -6), p_hasta: hasta, p_agrupacion: 'TOTAL', ...args }),
        // Saldos a hoy ya cargados con las cuentas: se reutilizan (evita una consulta repetida).
        hasta === ld.accountsDate && ld.accounts.length ? Promise.resolve(ld.accounts) : rpc('ld_saldos_por_cuenta', { p_fecha: hasta }),
        rpc('ld_saldos_por_cuenta', { p_fecha: addDays(hasta, -7) })
      ]);
      if (seq !== ld.evoSeq || !$('afEvoRoot')) return;
      const w = week[0] || {};
      const sNow = num(w.saldo_final), sPrev = num(w.saldo_inicial);
      const varW = sNow !== null && sPrev !== null ? sNow - sPrev : null;
      const data = rows.map(r => ({ ...r, si: num(r.saldo_inicial), sf: num(r.saldo_final), ing: Number(r.ingresos), egr: Number(r.egresos), tn: Number(r.transferencias_entrada) - Number(r.transferencias_salida), ap: Number(r.aperturas), sinDatos: Number(r.cuentas_sin_datos) }));
      const withData = data.filter(r => r.sf !== null);
      const last = withData[withData.length - 1], before = withData[withData.length - 2];
      const varP = last && before ? last.sf - before.sf : null;
      const gName = { DIA: 'día', SEMANA: 'semana', MES: 'mes', TRIMESTRE: 'trimestre', ANIO: 'año' }[g];
      $('afEvoKpis').innerHTML = `
        <div class="af-kpi af-kpi-main"><span>Saldo al ${fmtDay(hasta)}</span><strong>${sNow === null ? 'Sin datos' : money(sNow, mon)}</strong><small>${neg ? esc(NEGOCIOS.find(n => n[0] === neg)[1]) : 'Todos los negocios'}${cta ? ' · 1 cuenta' : ''}</small></div>
        <div class="af-kpi"><span>Hace 7 días (${fmtDay(addDays(hasta, -7))})</span><strong>${sPrev === null ? 'Sin datos' : money(sPrev, mon)}</strong><small>${sPrev === null ? 'No hay saldo registrado a esa fecha' : 'Saldo al cierre del día'}</small></div>
        <div class="af-kpi"><span>Variación semanal</span><strong class="${deltaClass(varW)}">${signedMoney(varW, mon)}</strong><small class="${deltaClass(varW)}">${fmtPct(pctChange(sNow, sPrev))}</small></div>
        <div class="af-kpi"><span>Vs ${gName} anterior</span><strong class="${deltaClass(varP)}">${signedMoney(varP, mon)}</strong><small>${last && before ? `${esc(periodLabel(before.periodo_inicio, before.periodo_fin, g))} → ${esc(periodLabel(last.periodo_inicio, last.periodo_fin, g))} · ${fmtPct(pctChange(last.sf, before.sf))}` : 'Se necesitan dos períodos con datos'}</small></div>`;
      chart('afEvoLine', {
        type: 'line',
        data: { labels: data.map(r => periodLabel(r.periodo_inicio, r.periodo_fin, g)), datasets: [lineDs(`Saldo ${mon}`, data.map(r => r.sf), C.ing, { fill: { target: 'origin', above: alpha(C.ing, .08) } })] },
        options: Object.assign(baseOptions(mon, { legend: false, compare: true }), {})
      });
      let prevSf = null;
      const body = data.map(r => { const v = r.sf !== null && prevSf !== null ? r.sf - prevSf : null; const p = r.sf !== null ? pctChange(r.sf, prevSf) : null; if (r.sf !== null) prevSf = r.sf; return { r, v, p }; }).reverse();
      $('afEvoBody').innerHTML = body.map(({ r, v, p }) => r.sf === null
        ? `<tr class="af-row-empty"><td>${esc(periodLabel(r.periodo_inicio, r.periodo_fin, g))}</td><td colspan="8">Sin datos: no hay saldo inicial registrado para este período</td></tr>`
        : `<tr><td>${esc(periodLabel(r.periodo_inicio, r.periodo_fin, g))}<small class="af-sub">${fmtDay(r.periodo_inicio)} – ${fmtDay(r.periodo_fin)}${r.sinDatos ? ` · ${r.sinDatos} cuenta(s) sin datos` : ''}</small></td>
          <td class="right">${money(r.si, mon)}</td><td class="right">${money(r.ing, mon)}</td><td class="right">${money(r.egr, mon)}</td><td class="right">${r.tn ? signedMoney(r.tn, mon) : money(0, mon)}</td><td class="right">${r.ap ? money(r.ap, mon) : '—'}</td>
          <td class="right"><strong>${money(r.sf, mon)}</strong></td><td class="right ${deltaClass(v)}">${signedMoney(v, mon)}</td><td class="right ${deltaClass(p)}">${fmtPct(p)}</td></tr>`).join('') || '<tr><td colspan="9" class="ld-empty">Sin períodos</td></tr>';
      // Saldos por cuenta
      const prevMap = new Map(prev.map(a => [a.cuenta_id, num(a.saldo)]));
      const list = now.filter(a => a.moneda === mon && (!neg || a.negocio === neg) && (!cta || a.cuenta_id === cta));
      $('afCtaSub').textContent = `Al ${fmtDay(hasta)} · ${mon === 'USD' ? 'dólares' : 'pesos'} · variación contra el ${fmtDay(addDays(hasta, -7))}`;
      const groups = NEGOCIOS.map(([k, l]) => ({ k, l, items: list.filter(a => a.negocio === k) })).filter(x => x.items.length);
      $('afCtaBody').innerHTML = groups.map(gr => {
        const tot = gr.items.reduce((s, a) => s + (num(a.saldo) ?? 0), 0), totP = gr.items.reduce((s, a) => s + (prevMap.get(a.cuenta_id) ?? 0), 0);
        const anyNow = gr.items.some(a => num(a.saldo) !== null), anyPrev = gr.items.some(a => prevMap.get(a.cuenta_id) !== null && prevMap.get(a.cuenta_id) !== undefined);
        return gr.items.map(a => { const s = num(a.saldo), p = prevMap.get(a.cuenta_id) ?? null, v = s !== null && p !== null ? s - p : null;
          return `<tr><td>${esc(gr.l)}</td><td>${esc(a.nombre)}${a.visible === false ? ' <small class="af-sub">oculta</small>' : ''}</td><td class="right">${p === null ? 'Sin datos' : money(p, mon)}</td><td class="right">${s === null ? 'Sin datos' : money(s, mon)}</td><td class="right ${deltaClass(v)}">${signedMoney(v, mon)}</td></tr>`; }).join('')
          + `<tr class="af-total"><td colspan="2">Total ${esc(gr.l)}</td><td class="right">${anyPrev ? money(totP, mon) : 'Sin datos'}</td><td class="right">${anyNow ? money(tot, mon) : 'Sin datos'}</td><td class="right ${deltaClass(anyNow && anyPrev ? tot - totP : null)}">${anyNow && anyPrev ? signedMoney(tot - totP, mon) : '—'}</td></tr>`;
      }).join('') || '<tr><td colspan="5" class="ld-empty">No hay cuentas para este filtro</td></tr>';
    } catch (e) {
      if (seq !== ld.evoSeq) return;
      console.error('[Evolución patrimonial]', e);
      showAlert('afEvoAlert', 'No se pudo consultar la evolución: ' + (e?.message || e) + '. No se muestran cifras parciales.');
    }
  }

  async function refreshHist() {
    if (!$('afHistRoot')) return;
    const seq = ++ld.histSeq;
    showAlert('afHistAlert', '');
    try {
      if (!ld.vinc) { const [v, p] = await Promise.all([rpc('ld_historico_vinculos', {}), rpc('ld_historico_partidas', {})]); ld.vinc = v; ld.part = p; }
      if (seq !== ld.histSeq || !$('afHistRoot')) return;
      const neg = $('afHistNeg').value || null;
      const vin = ld.vinc.filter(v => !neg || v.negocio === neg), part = (ld.part || []).filter(x => !neg || x.negocio === neg);
      const TRAT = { TRANSFERENCIA_INTERNA: ['Transferencia interna', 'af-tag-ld'], EGRESO_PENDIENTE_CLASIFICACION: ['Egreso pendiente de clasificación', 'af-tag-curso'], PENDIENTE_CONCILIACION: ['Pendiente de conciliación', 'af-tag-warn'] };
      $('afHistPart').innerHTML = part.map(x => `<tr><td>${fmtDay(x.fecha)}${x.fecha_aproximada ? '<small class="af-sub">fecha aprox.</small>' : ''}</td><td>${esc(x.cuenta)}</td><td>${esc(x.hoja)} · ${esc(x.fila)}</td>
        <td><span class="af-tag ${(TRAT[x.tratamiento] || ['', ''])[1]}">${esc((TRAT[x.tratamiento] || [x.tratamiento])[0])}</span><small class="af-sub">${esc(x.detalle)}</small></td><td class="right">${money(x.importe)}</td>
        <td>${x.en_calculo ? 'Sí' : 'No (pendiente)'}</td><td class="af-evid">${esc(x.evidencia)}</td></tr>`).join('') || '<tr><td colspan="7" class="ld-empty">Sin partidas para esta caja</td></tr>';
      if (!vin.length) {
        $('afHistNote').textContent = 'Todavía no hay cajas de efectivo con histórico conciliado vinculado.';
        $('afHistKpis').innerHTML = ''; $('afHistBody').innerHTML = ''; destroyPrefix('afHist'); return;
      }
      const ini = vin.reduce((m, v) => (!m || v.fecha_desde > m) ? v.fecha_desde : m, null);
      const ape = vin.reduce((m, v) => (!m || v.fecha_apertura < m) ? v.fecha_apertura : m, null);
      const movs = vin.reduce((t, v) => t + Number(v.movimientos || 0), 0), aprox = vin.reduce((t, v) => t + Number(v.fechas_heredadas || 0), 0);
      const pendCl = vin.reduce((t, v) => t + Number(v.egresos_pendientes || 0), 0), pendCo = vin.reduce((t, v) => t + Number(v.pendiente_conciliacion || 0), 0);
      $('afHistNote').innerHTML = `<strong>Incluye solo:</strong> ${vin.map(v => esc(v.cuenta)).join(', ')}. No incluye bancos ni otras cajas: <strong>no es el patrimonio consolidado</strong> (no hay datos bancarios anteriores al ${fmtDay(ape)}).
        Antes del ${fmtDay(ape)} el saldo se reconstruye hacia atrás desde la apertura con ${movs} movimientos del Excel conciliado${aprox ? ` (${aprox} con fecha heredada de la fila anterior: fecha aproximada)` : ''}. ${vin.map(v => esc(v.criterio)).join(' ')}
${pendCl ? ` Egresos pendientes de clasificación: <strong>${money(pendCl)}</strong>.` : ''}${pendCo ? ` Pendiente de conciliación (fuera del cálculo): <strong>${money(pendCo)}</strong>.` : ''}`;
      const g = $('afHistGroup').value;
      const { desde, hasta } = resolveRange($('afHistRange').value, $('afHistFrom').value, $('afHistTo').value, ini);
      if (desde > hasta) { showAlert('afHistAlert', 'La fecha inicial no puede ser posterior a la final.'); return; }
      const raw = await rpc('ld_evolucion_efectivo_historico', { p_desde: desde, p_hasta: hasta, p_agrupacion: g, p_negocio: neg });
      if (seq !== ld.histSeq || !$('afHistRoot')) return;
      const rows = raw.map(r => ({ ini: r.periodo_inicio, fin: r.periodo_fin, o: r.origen, si: num(r.saldo_inicial), sf: num(r.saldo_final), ing: Number(r.ingresos), egr: Number(r.egresos), pend: Number(r.pendiente_clasificacion || 0), tr: Number(r.traspasos), ap: Number(r.fechas_aproximadas) }));
      const withData = rows.filter(r => r.sf !== null), first = withData[0], last = withData[withData.length - 1];
      const startVal = first ? (first.si !== null ? first.si : first.sf - first.ing + first.egr - first.tr) : null;
      const varR = last && startVal !== null ? last.sf - startVal : null;
      $('afHistKpis').innerHTML = `
        <div class="af-kpi af-kpi-main"><span>Efectivo al ${fmtDay(last ? last.fin : hasta)}</span><strong>${last ? money(last.sf) : 'Sin datos'}</strong><small>${last && last.o === 'EXCEL' ? 'Histórico del Excel' : 'Incluye Libro Diario'}</small></div>
        <div class="af-kpi"><span>Al inicio del rango</span><strong>${startVal === null ? 'Sin datos' : money(startVal)}</strong><small>${first ? fmtDay(first.ini) : '—'}</small></div>
        <div class="af-kpi"><span>Variación del rango</span><strong class="${deltaClass(varR)}">${signedMoney(varR)}</strong><small class="${deltaClass(varR)}">${fmtPct(pctChange(last?.sf ?? null, startVal))}</small></div>
        <div class="af-kpi"><span>Apertura contable</span><strong class="af-small">${fmtDay(ape)}</strong><small>Desde acá: Libro Diario</small></div>`;
      const labels = rows.map(r => periodLabel(r.ini, r.fin, g));
      chart('afHistLine', { type: 'line', data: { labels, datasets: [
        lineDs('Histórico Excel (solo efectivo)', rows.map(r => r.o === 'LIBRO_DIARIO' ? null : r.sf), C.third, { borderDash: [6, 4], fill: { target: 'origin', above: alpha(C.third, .07) } }),
        lineDs('Libro Diario', rows.map(r => r.o === 'EXCEL' ? null : r.sf), C.ing)
      ] }, options: baseOptions('ARS', { compare: true, callbacks: { afterBody: items => { const r = rows[items[0].dataIndex]; return r.ap ? [`${r.ap} movimiento(s) con fecha aproximada`] : []; } } }) });
      const tag = o => o === 'EXCEL' ? '<span class="af-tag af-tag-excel">Excel</span>' : o === 'LIBRO_DIARIO' ? '<span class="af-tag af-tag-ld">Libro Diario</span>' : '<span class="af-tag af-tag-curso">Excel + Libro Diario</span>';
      $('afHistBody').innerHTML = rows.slice().reverse().map(r => r.sf === null
        ? `<tr class="af-row-empty"><td>${esc(periodLabel(r.ini, r.fin, g))}</td><td colspan="6">Sin datos: anterior al inicio del histórico</td></tr>`
        : `<tr><td>${esc(periodLabel(r.ini, r.fin, g))}<small class="af-sub">${fmtDay(r.ini)} – ${fmtDay(r.fin)}${r.ap ? ` · ${r.ap} con fecha aprox.` : ''}</small></td><td>${tag(r.o)}</td>
          <td class="right">${r.si === null ? '—' : money(r.si)}</td><td class="right">${money(r.ing)}</td><td class="right">${money(r.egr)}${r.pend ? `<small class="af-sub">incluye ${money(r.pend)} pend. de clasificación</small>` : ''}</td><td class="right">${r.tr ? signedMoney(r.tr) : money(0)}</td><td class="right"><strong>${money(r.sf)}</strong></td></tr>`).join('') || '<tr><td colspan="7" class="ld-empty">Sin períodos</td></tr>';
    } catch (e) {
      if (seq !== ld.histSeq) return;
      console.error('[Histórico de efectivo]', e);
      showAlert('afHistAlert', 'No se pudo consultar el histórico: ' + (e?.message || e) + '.');
    }
  }

  async function compareDates() {
    const out = $('afCmpOut'); if (!out) return;
    const a = $('afCmpA').value, b = $('afCmpB').value, mon = $('afEvoMon').value, neg = $('afEvoNeg').value || null, cta = $('afEvoCta').value || null;
    if (!a || !b || a >= b) { out.innerHTML = '<span class="af-warn">La fecha A debe ser anterior a la fecha B.</span>'; return; }
    out.textContent = 'Consultando…';
    try {
      const [r] = await rpc('ld_evolucion_saldos', { p_desde: addDays(a, 1), p_hasta: b, p_agrupacion: 'TOTAL', p_moneda: mon, p_negocio: neg, p_cuenta_id: cta });
      const sa = num(r?.saldo_inicial), sb2 = num(r?.saldo_final), v = sa !== null && sb2 !== null ? sb2 - sa : null;
      const tn = Number(r?.transferencias_entrada || 0) - Number(r?.transferencias_salida || 0);
      out.innerHTML = `<div class="af-cmp-grid">
        <div><span>Saldo al ${fmtDay(a)}</span><strong>${sa === null ? 'Sin datos' : money(sa, mon)}</strong></div>
        <div><span>Saldo al ${fmtDay(b)}</span><strong>${sb2 === null ? 'Sin datos' : money(sb2, mon)}</strong></div>
        <div><span>Variación</span><strong class="${deltaClass(v)}">${signedMoney(v, mon)} <small>${fmtPct(pctChange(sb2, sa))}</small></strong></div></div>
        <div class="ld-muted">Entre ambas fechas: ingresos ${money(r?.ingresos, mon)} · egresos ${money(r?.egresos, mon)}${tn ? ` · transferencias netas ${signedMoney(tn, mon)}` : ''}${Number(r?.aperturas) ? ` · aperturas de cuentas ${money(r.aperturas, mon)}` : ''}.${sa === null ? ' Sin saldo registrado en la fecha A: no se calcula la variación.' : ''}</div>`;
    } catch (e) { out.innerHTML = `<span class="af-warn">${esc(e?.message || e)}</span>`; }
  }

  async function refreshCharts() {
    if (!$('afChartsRoot')) return;
    const seq = ++ld.chSeq;
    const src = $('afChSrc').value, g = $('afChGroup').value;
    const isLD = src === 'LD';
    document.querySelectorAll('.af-only-ld').forEach(e => e.style.display = isLD ? '' : 'none');
    const mon = isLD ? $('afChMon').value : 'ARS', neg = isLD ? ($('afChNeg').value || null) : null;
    // "Desde el primer registro": Libro Diario = primer saldo inicial; Gestor = 1 de enero del año anterior.
    const { desde, hasta } = resolveRange($('afChRange').value, $('afChFrom').value, $('afChTo').value, isLD ? ld.minDate : (Number(today().slice(0, 4)) - 1) + '-01-01');
    if (desde > hasta) { showAlert('afChAlert', 'La fecha inicial no puede ser posterior a la final.'); return; }
    const len = daysBetween(desde, hasta) + 1, pHasta = addDays(desde, -1), pDesde = addDays(desde, -len);
    showAlert('afChAlert', '');
    try {
      let rows, prevTot, cats, negRows = null;
      if (isLD) {
        const a = { p_moneda: mon, p_negocio: neg, p_cuenta_id: null };
        const [r, p, c, ...n] = await Promise.all([
          rpc('ld_evolucion_saldos', { p_desde: desde, p_hasta: hasta, p_agrupacion: g, ...a }),
          rpc('ld_evolucion_saldos', { p_desde: pDesde, p_hasta: pHasta, p_agrupacion: 'TOTAL', ...a }),
          rpc('ld_flujos_categoria', { p_desde: desde, p_hasta: hasta, p_moneda: mon, p_negocio: neg, p_cuenta_id: null }),
          ...NEGOCIOS.map(([k]) => rpc('ld_evolucion_saldos', { p_desde: desde, p_hasta: hasta, p_agrupacion: 'TOTAL', p_moneda: mon, p_negocio: k, p_cuenta_id: null }))
        ]);
        // Sin saldo registrado en el periodo: los flujos son desconocidos (null), no cero.
        rows = r.map(x => { const ok = num(x.saldo_final) !== null; return { ini: x.periodo_inicio, fin: x.periodo_fin, ing: ok ? Number(x.ingresos) : null, egr: ok ? Number(x.egresos) : null, acum: num(x.saldo_final) }; });
        prevTot = p[0] ? { ing: Number(p[0].ingresos), egr: Number(p[0].egresos), hasData: num(p[0].saldo_final) !== null } : null;
        cats = c.filter(x => x.tipo === 'EGRESO').map(x => ({ cat: x.categoria, total: Number(x.total) }));
        negRows = NEGOCIOS.map(([k, l], i) => ({ k, l, ing: Number(n[i][0]?.ingresos || 0), egr: Number(n[i][0]?.egresos || 0), sf: num(n[i][0]?.saldo_final) }));
      } else {
        const [r, p, c] = await Promise.all([
          rpc('ga_flujos_periodo', { p_desde: desde, p_hasta: hasta, p_agrupacion: g }),
          rpc('ga_flujos_periodo', { p_desde: pDesde, p_hasta: pHasta, p_agrupacion: 'TOTAL' }),
          rpc('ga_gastos_categoria', { p_desde: desde, p_hasta: hasta })
        ]);
        let run = 0;
        rows = r.map(x => { run += Number(x.resultado); return { ini: x.periodo_inicio, fin: x.periodo_fin, ing: Number(x.ingresos), egr: Number(x.gastos), acum: run }; });
        prevTot = p[0] ? { ing: Number(p[0].ingresos), egr: Number(p[0].gastos), hasData: Number(p[0].ingresos) + Number(p[0].gastos) > 0 } : null;
        cats = c.map(x => ({ cat: x.categoria, total: Number(x.total) }));
      }
      if (seq !== ld.chSeq || !$('afChartsRoot')) return;
      const partial = rows.map(r => isPartial(r.ini, r.fin, g));
      const labels = rows.map((r, i) => periodLabel(r.ini, r.fin, g) + (partial[i] ? '*' : ''));
      const sinGastos = isLD ? [] : rows.filter(r => r.ing > 0 && r.egr === 0);
      if (sinGastos.length) showAlert('afChAlert', `${sinGastos.length} de ${rows.length} períodos tienen cobros pero ningún gasto registrado en el Gestor (se marcan en la tabla): en esos períodos el resultado y el flujo acumulado están sobrestimados.`);
      const tIng = rows.reduce((s, r) => s + (r.ing || 0), 0), tEgr = rows.reduce((s, r) => s + (r.egr || 0), 0), tRes = tIng - tEgr;
      const pv = prevTot && prevTot.hasData ? prevTot : null;
      const kpi = (l, v, p, invert) => { const pc = pv ? pctChange(v, p) : null; const cls = pc === null ? '' : deltaClass(invert ? -pc : pc);
        return `<div class="af-kpi"><span>${l}</span><strong>${money(v, mon)}</strong><small class="${cls}">${pv ? `${fmtPct(pc)} vs período anterior (${money(p, mon)})` : 'Sin datos del período anterior'}</small></div>`; };
      $('afChKpis').innerHTML = kpi('Ingresos', tIng, pv?.ing) + kpi('Egresos', tEgr, pv?.egr, true) + kpi('Resultado neto', tRes, pv ? pv.ing - pv.egr : null)
        + `<div class="af-kpi"><span>Rango</span><strong class="af-small">${fmtDay(desde)} – ${fmtDay(hasta)}</strong><small>Anterior: ${fmtDay(pDesde)} – ${fmtDay(pHasta)}${partial.some(Boolean) ? ' · * período incompleto' : ''}</small></div>`;
      chart('afChLine', { type: 'line', data: { labels, datasets: [lineDs('Ingresos', rows.map(r => r.ing), C.ing), lineDs('Egresos', rows.map(r => r.egr), C.egr)] }, options: baseOptions(mon, { compare: true, partial }) });
      chart('afChNet', { type: 'bar', data: { labels, datasets: [barDs('Resultado neto', rows.map(r => r.ing === null ? null : r.ing - r.egr), rows.map(r => (r.ing || 0) - (r.egr || 0) >= 0 ? C.pos : C.neg))] }, options: baseOptions(mon, { legend: false, compare: true, partial }) });
      $('afChAcumTitle').textContent = isLD ? 'Saldo acumulado' : 'Flujo neto acumulado';
      $('afChAcumSub').textContent = isLD ? 'Saldo total de las cuentas al cierre de cada período. No es ganancia.' : 'Suma de ingresos − gastos desde el inicio del rango. No es saldo bancario ni ganancia del año.';
      chart('afChAcum', { type: 'line', data: { labels, datasets: [lineDs(isLD ? `Saldo ${mon}` : 'Flujo neto acumulado', rows.map(r => r.acum), C.third, { fill: { target: 'origin', above: alpha(C.third, .08), below: alpha(C.neg, .08) } })] }, options: baseOptions(mon, { legend: false, compare: true }) });
      // Categorias: top 7 + "Otras" (no se generan colores nuevos)
      const sorted = cats.slice().sort((a, b) => b.total - a.total), totCat = sorted.reduce((s, x) => s + x.total, 0);
      const top = sorted.slice(0, 7); if (sorted.length > 7) top.push({ cat: 'Otras', total: sorted.slice(7).reduce((s, x) => s + x.total, 0) });
      chart('afChCat', { type: 'bar', data: { labels: top.map(x => x.cat), datasets: [barDs('Gastos', top.map(x => x.total), C.egr, { borderSkipped: 'start' })] },
        options: baseOptions(mon, { indexAxis: 'y', legend: false, mode: 'nearest', callbacks: { label: ctx => `${money(ctx.parsed.x, mon)} · ${totCat ? (ctx.parsed.x / totCat * 100).toLocaleString('es-AR', { maximumFractionDigits: 1 }) : 0} % del total` } }) });
      const negPanel = $('afChNegPanel');
      if (isLD && !neg) {
        negPanel.style.display = '';
        chart('afChNegChart', { type: 'bar', data: { labels: negRows.map(n => n.l), datasets: [barDs('Ingresos', negRows.map(n => n.ing), C.ing), barDs('Egresos', negRows.map(n => n.egr), C.egr)] },
          options: baseOptions(mon, { callbacks: { afterBody: items => { const n = negRows[items[0].dataIndex]; return [`Resultado: ${money(n.ing - n.egr, mon)}`, `Saldo al ${fmtDay(hasta)}: ${n.sf === null ? 'sin datos' : money(n.sf, mon)}`]; } } }) });
      } else { negPanel.style.display = 'none'; destroyPrefix('afChNegChart'); }
      $('afChHead').innerHTML = `<tr><th>Período</th><th class="right">Ingresos</th><th class="right">Egresos</th><th class="right">Resultado</th><th class="right">${isLD ? 'Saldo al cierre' : 'Flujo acumulado'}</th></tr>`;
      $('afChBody').innerHTML = rows.map((r, i) => `<tr><td>${esc(labels[i])}</td><td class="right">${r.ing === null ? 'Sin datos' : money(r.ing, mon)}</td><td class="right">${r.egr === null ? 'Sin datos' : money(r.egr, mon)}${sinGastos.includes(r) ? ' <span class="af-tag af-tag-curso">sin gastos</span>' : ''}</td><td class="right ${deltaClass(r.ing === null ? null : r.ing - r.egr)}">${r.ing === null ? '—' : money(r.ing - r.egr, mon)}</td><td class="right">${r.acum === null ? 'Sin datos' : money(r.acum, mon)}</td></tr>`).join('')
        + (cats.length ? `<tr class="af-total"><td colspan="5">Gastos por categoría</td></tr>` + sorted.map(x => `<tr><td>${esc(x.cat)}</td><td></td><td class="right">${money(x.total, mon)}</td><td class="right">${totCat ? (x.total / totCat * 100).toLocaleString('es-AR', { maximumFractionDigits: 1 }) + ' %' : '—'}</td><td></td></tr>`).join('') : '');
    } catch (e) {
      if (seq !== ld.chSeq) return;
      console.error('[Gráficos financieros]', e);
      showAlert('afChAlert', 'No se pudieron cargar los gráficos: ' + (e?.message || e) + '.');
    }
  }

  // =====================================================================
  // MODULO "EVOLUCION PATRIMONIAL": ruta propia, mismo permiso privado que el Libro Diario.
  // Las consultas se hacen solo al entrar y solo para la pestaña visible.
  // =====================================================================
  const ROUTE = 'evolucion-patrimonial';
  const TABS = [['consolidado', 'Patrimonio consolidado', 'afEvo'], ['efectivo', 'Histórico de efectivo', 'afHist'], ['flujos', 'Ingresos y egresos', 'afCh']];
  const ep = { view: null, nav: null, tab: 'consolidado', fresh: {}, accounts: false };
  const hasAccess = () => typeof window.gaLibroDiarioAccess === 'function' && window.gaLibroDiarioAccess() === true;

  function viewMarkup() {
    return `
      <div class="ld-head ep-head"><div><span class="ld-eyebrow">Área financiera privada · Solo jefe</span><h1>Evolución Patrimonial</h1>
        <div class="ld-muted">Saldos, comparaciones e históricos por negocio. Las cuentas y los movimientos se administran en el Libro Diario.</div></div>
        <div class="ld-controls"><button type="button" class="ld-btn" id="epReload">↻ Actualizar datos</button></div></div>
      <div class="ep-tabs" role="tablist" aria-label="Secciones">${TABS.map(([k, l]) => `<button type="button" role="tab" class="ep-tab" id="epTab-${k}" data-tab="${k}" aria-controls="epPanel-${k}" aria-selected="false" tabindex="-1">${l}</button>`).join('')}</div>
      <div id="afEvoRoot" class="ep-panel" data-panel="consolidado" role="tabpanel" aria-labelledby="epTab-consolidado" hidden>${evoMarkup()}</div>
      <div id="afHistRoot" class="ep-panel" data-panel="efectivo" role="tabpanel" aria-labelledby="epTab-efectivo" hidden>${histMarkup()}</div>
      <div id="afChartsRoot" class="ep-panel" data-panel="flujos" role="tabpanel" aria-labelledby="epTab-flujos" hidden>${chartsMarkup()}</div>`;
  }
  function bindControls() {
    toggleCustom('afEvoRange', 'af-custom'); toggleCustom('afHistRange', 'af-custom-hist'); toggleCustom('afChRange', 'af-custom-ch');
    ['afEvoGroup', 'afEvoFrom', 'afEvoTo', 'afEvoCta'].forEach(id => $(id).addEventListener('change', refreshEvo));
    $('afEvoRange').addEventListener('change', () => { toggleCustom('afEvoRange', 'af-custom'); refreshEvo(); });
    ['afEvoNeg', 'afEvoMon'].forEach(id => $(id).addEventListener('change', () => { fillAccounts(); refreshEvo(); }));
    $('afCmpBtn').addEventListener('click', compareDates);
    ['afHistNeg', 'afHistGroup', 'afHistFrom', 'afHistTo'].forEach(id => $(id).addEventListener('change', refreshHist));
    $('afHistRange').addEventListener('change', () => { toggleCustom('afHistRange', 'af-custom-hist'); refreshHist(); });
    // Agrupación sugerida por fuente: el Gestor tiene historia larga (mensual); el Libro Diario es reciente (semanal).
    $('afChSrc').addEventListener('change', () => { $('afChGroup').value = $('afChSrc').value === 'GESTOR' ? 'MES' : 'SEMANA'; refreshCharts(); });
    ['afChGroup', 'afChFrom', 'afChTo', 'afChNeg', 'afChMon'].forEach(id => $(id).addEventListener('change', refreshCharts));
    $('afChRange').addEventListener('change', () => { toggleCustom('afChRange', 'af-custom-ch'); refreshCharts(); });
    const tabs = [...ep.view.querySelectorAll('.ep-tab')];
    tabs.forEach((b, i) => {
      b.addEventListener('click', () => showTab(b.dataset.tab));
      b.addEventListener('keydown', e => { const d = e.key === 'ArrowRight' ? 1 : e.key === 'ArrowLeft' ? -1 : 0; if (!d) return; e.preventDefault(); const n = tabs[(i + d + tabs.length) % tabs.length]; n.focus(); showTab(n.dataset.tab); });
    });
    $('epReload').addEventListener('click', () => { invalidate(); loadTab(ep.tab); });
  }
  function invalidate() { ep.fresh = {}; ep.accounts = false; ld.vinc = null; ld.part = null; }
  async function loadTab(tab) {
    if (ep.fresh[tab]) return;
    ep.fresh[tab] = true;
    if (tab === 'efectivo') return refreshHist();
    if (!ep.accounts) {
      ep.accounts = true;
      try { await loadAccounts(); } catch (e) { ep.accounts = false; showAlert(tab === 'consolidado' ? 'afEvoAlert' : 'afChAlert', 'No se pudieron cargar las cuentas: ' + (e?.message || e)); }
    }
    return tab === 'consolidado' ? refreshEvo() : refreshCharts();
  }
  function showTab(tab) {
    ep.tab = tab;
    ep.view.querySelectorAll('.ep-tab').forEach(b => { const on = b.dataset.tab === tab; b.setAttribute('aria-selected', String(on)); b.tabIndex = on ? 0 : -1; });
    ep.view.querySelectorAll('.ep-panel').forEach(p => { p.hidden = p.dataset.panel !== tab; });
    // Chart.js no dimensiona bien en paneles ocultos: se redimensionan al mostrarlos.
    const prefix = (TABS.find(t => t[0] === tab) || [])[2];
    for (const [k, c] of registry) if (prefix && k.startsWith(prefix)) { try { c.resize(); } catch (_) {} }
    try { sessionStorage.setItem('ga-ep-tab', tab); } catch (_) {}
    loadTab(tab);
  }
  function teardown() {
    destroyPrefix('afEvo'); destroyPrefix('afHist'); destroyPrefix('afCh');
    invalidate(); ld.accounts = []; ld.minDate = null;
    if (ep.view) { ep.view.style.display = 'none'; ep.view.replaceChildren(); }
  }
  function enter() {
    if (!ep.view.querySelector('#afEvoRoot')) { ep.view.innerHTML = viewMarkup(); bindControls(); }
    let tab = ep.tab; try { tab = sessionStorage.getItem('ga-ep-tab') || tab; } catch (_) {}
    showTab(TABS.some(t => t[0] === tab) ? tab : 'consolidado');
  }
  function updateNav() {
    if (!ep.nav) return;
    const ok = hasAccess();
    ep.nav.hidden = !ok; ep.nav.style.display = ok ? '' : 'none'; ep.nav.tabIndex = ok ? 0 : -1;
    if (!ok) { teardown(); if (typeof route !== 'undefined' && route === ROUTE && typeof getDefaultRouteForRole === 'function') window.setRoute(getDefaultRouteForRole()); }
  }
  function install() {
    const app = $('app');
    if (!app || typeof window.setRoute !== 'function' || ep.view) return;
    ep.view = document.createElement('section'); ep.view.id = 'viewEvolucionPatrimonial'; ep.view.style.display = 'none';
    app.append(ep.view);
    ep.nav = document.createElement('button');
    ep.nav.type = 'button'; ep.nav.className = 'sb-item'; ep.nav.dataset.route = ROUTE; ep.nav.title = 'Evolución Patrimonial · Privado';
    ep.nav.setAttribute('aria-label', 'Evolución Patrimonial'); ep.nav.hidden = true; ep.nav.style.display = 'none';
    ep.nav.innerHTML = '<span class="sb-item-icon" style="font-size:18px">↗</span><span class="sb-item-label">Evolución Patrimonial</span>';
    ep.nav.addEventListener('click', () => window.setRoute(ROUTE));
    const ldNav = document.querySelector('.sb-item[data-route="libro-diario"]');
    if (ldNav) ldNav.insertAdjacentElement('afterend', ep.nav); else document.querySelector('.sb-nav')?.append(ep.nav);
    const prevSetRoute = window.setRoute;
    window.setRoute = function (next) {
      if (next !== ROUTE) {
        ep.view.style.display = 'none';
        // Al volver de otra sección los datos pueden haber cambiado (p. ej. movimientos del Libro Diario).
        if (next === 'libro-diario') invalidate();
        return prevSetRoute.call(this, next);
      }
      if (!hasAccess()) { console.warn('[Evolución Patrimonial] Acceso denegado.'); return prevSetRoute.call(this, typeof getDefaultRouteForRole === 'function' ? getDefaultRouteForRole() : 'inicio'); }
      try { route = ROUTE; } catch (_) {}
      document.querySelectorAll('#app > section[id^="view"]').forEach(el => { el.style.display = 'none'; });
      ep.view.style.display = 'block';
      document.querySelectorAll('.sb-item,.mobile-nav-item').forEach(el => el.classList.toggle('active', el.dataset.route === ROUTE));
      if (typeof saveCurrentRoute === 'function') saveCurrentRoute(ROUTE);
      if (typeof updateTopSearchUI === 'function') updateTopSearchUI();
      if (typeof closeSidebarIfMobile === 'function') closeSidebarIfMobile();
      enter();
    };
    window.addEventListener('ga:ld-access', updateNav);
    updateNav();
  }
  install();
  if (!ep.view) document.addEventListener('DOMContentLoaded', install, { once: true });
})();
