-- =====================================================================
-- Analisis financiero (2026-12-10)
--  * ga_periodos: buckets de fechas (DIA/SEMANA/MES/TRIMESTRE/ANIO/TOTAL)
--  * balance_proyeccion_anual: real vs proyectado (caja) por mes  [JEFE]
--  * ga_flujos_periodo / ga_gastos_categoria: caja del Gestor       [JEFE]
--  * ld_evolucion_saldos / ld_saldos_por_cuenta / ld_flujos_categoria:
--    Libro Diario, reconstruidos desde movimientos. SECURITY INVOKER:
--    la RLS existente (duenio + acceso habilitado) sigue aplicando.
-- Solo lectura: no modifica registros financieros.
-- =====================================================================

-- ---------- Buckets de periodos ---------------------------------------
CREATE OR REPLACE FUNCTION public.ga_periodos(p_desde date, p_hasta date, p_agrupacion text)
RETURNS TABLE(periodo_inicio date, periodo_fin date)
LANGUAGE plpgsql IMMUTABLE
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_g text := upper(coalesce(p_agrupacion,'MES'));
  v_unit text;
  v_count integer;
BEGIN
  IF p_desde IS NULL OR p_hasta IS NULL OR p_desde > p_hasta THEN
    RAISE EXCEPTION 'Rango de fechas invalido';
  END IF;
  IF v_g = 'TOTAL' THEN
    periodo_inicio := p_desde; periodo_fin := p_hasta; RETURN NEXT; RETURN;
  END IF;
  v_unit := CASE v_g WHEN 'DIA' THEN 'day' WHEN 'SEMANA' THEN 'week' WHEN 'MES' THEN 'month'
                     WHEN 'TRIMESTRE' THEN 'quarter' WHEN 'ANIO' THEN 'year' END;
  IF v_unit IS NULL THEN RAISE EXCEPTION 'Agrupacion invalida: %', p_agrupacion; END IF;
  SELECT count(*) INTO v_count
    FROM generate_series(date_trunc(v_unit, p_desde::timestamp), p_hasta::timestamp, ('1 '||v_unit)::interval);
  IF v_count > 1500 THEN
    RAISE EXCEPTION 'Demasiados periodos (%). Usa una agrupacion mayor o un rango menor', v_count;
  END IF;
  RETURN QUERY
    SELECT greatest(s::date, p_desde),
           least((s + ('1 '||v_unit)::interval)::date - 1, p_hasta)
      FROM generate_series(date_trunc(v_unit, p_desde::timestamp), p_hasta::timestamp, ('1 '||v_unit)::interval) s
     ORDER BY 1;
END;
$function$;

-- ---------- Balance Real: proyeccion anual ----------------------------
-- Criterio (caja):
--  * Real: recibos por fecha de pago y gastos por fecha (mismo criterio que
--    balance_real_operativo_anual).
--  * Ingreso estimado de un mes = facturacion prevista x tasa de conversion.
--    Facturacion prevista = cuotas del mes; si el mes aun no tiene cuotas,
--    alquiler mensual de contratos ACTIVOS (sin ajustes futuros).
--    Tasa de conversion = caja / facturacion de los 3 ultimos meses cerrados
--    (anteriores al mes estimado o al mes en curso, lo que sea menor).
--  * Gasto estimado = promedio de los 3 ultimos meses cerrados con gastos.
--  * Proyectado: mes cerrado = real; mes en curso = max(real, estimado);
--    mes futuro = estimado.
CREATE OR REPLACE FUNCTION public.balance_proyeccion_anual(p_anio integer, p_fecha_corte date DEFAULT NULL)
RETURNS TABLE(
  mes integer, mes_nombre text, estado text,
  facturacion_prevista numeric, fuente_facturacion text, tasa_conversion numeric,
  ingresos_reales numeric, gastos_reales numeric,
  ingresos_estimados numeric, gastos_estimados numeric,
  ingresos_proyectados numeric, gastos_proyectados numeric,
  resultado_real numeric, resultado_proyectado numeric, resultado_acumulado numeric)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_corte date := coalesce(p_fecha_corte, (now() AT TIME ZONE 'America/Argentina/Buenos_Aires')::date);
  v_mes_actual date := date_trunc('month', v_corte)::date;
  v_contratos numeric;
BEGIN
  IF NOT public.ga_adelanto_es_jefe() THEN
    RAISE EXCEPTION 'Solo el JEFE puede consultar la proyeccion';
  END IF;
  IF p_anio IS NULL OR p_anio < 2000 OR p_anio > extract(year FROM v_corte)::integer + 1 THEN
    RAISE EXCEPTION 'Anio fuera de rango para proyectar';
  END IF;
  SELECT coalesce(sum(c.monto_mensual),0) INTO v_contratos
    FROM public.contratos c WHERE upper(coalesce(c.estado,'')) = 'ACTIVO';

  RETURN QUERY
  WITH hist AS (
    SELECT (p_anio-1) AS anio, b.* FROM public.balance_real_operativo_anual(p_anio-1) b
    UNION ALL
    SELECT p_anio, b.* FROM public.balance_real_operativo_anual(p_anio) b
  ),
  serie AS (
    SELECT make_date(h.anio, h.mes, 1) AS m0, h.anio, h.mes, h.mes_nombre,
           h.recaudacion_caja AS caja, h.gastos_registrados AS gastos, h.facturacion AS fact,
           (h.cuotas_pagadas + h.cuotas_parciales + h.cuotas_pendientes + h.cuotas_sin_cargo) AS n_cuotas
      FROM hist h
  ),
  objetivo AS (
    SELECT s.*,
      CASE WHEN s.m0 < v_mes_actual THEN 'REAL'
           WHEN s.m0 = v_mes_actual THEN 'EN_CURSO'
           ELSE 'PROYECTADO' END AS est,
      least(s.m0, v_mes_actual) AS limite_base
      FROM serie s WHERE s.anio = p_anio
  ),
  calc AS (
    SELECT o.*,
      CASE WHEN o.n_cuotas > 0 THEN o.fact ELSE v_contratos END AS fact_prev,
      CASE WHEN o.n_cuotas > 0 THEN 'CUOTAS' ELSE 'CONTRATOS_ACTIVOS' END AS fuente,
      (SELECT CASE WHEN sum(b.fact) > 0 THEN sum(b.caja)/sum(b.fact) END
         FROM (SELECT x.caja, x.fact FROM serie x
                WHERE x.m0 < o.limite_base AND x.m0 < v_mes_actual AND x.fact > 0
                ORDER BY x.m0 DESC LIMIT 3) b) AS tasa,
      (SELECT avg(g.gastos)
         FROM (SELECT x.gastos FROM serie x
                WHERE x.m0 < o.limite_base AND x.m0 < v_mes_actual AND x.gastos > 0
                ORDER BY x.m0 DESC LIMIT 3) g) AS gasto_prom
      FROM objetivo o
  ),
  fin AS (
    SELECT c.mes, c.mes_nombre, c.est,
      round(c.fact_prev,2) AS fact_prev, c.fuente, round(c.tasa,4) AS tasa,
      CASE WHEN c.est <> 'PROYECTADO' THEN round(c.caja,2) END AS ing_real,
      CASE WHEN c.est <> 'PROYECTADO' THEN round(c.gastos,2) END AS gas_real,
      round(c.fact_prev * c.tasa, 2) AS ing_est,
      round(c.gasto_prom, 2) AS gas_est
      FROM calc c
  ),
  proy AS (
    SELECT f.*,
      CASE f.est WHEN 'REAL' THEN f.ing_real
                 WHEN 'EN_CURSO' THEN greatest(f.ing_real, coalesce(f.ing_est, f.ing_real))
                 ELSE f.ing_est END AS ing_proy,
      CASE f.est WHEN 'REAL' THEN f.gas_real
                 WHEN 'EN_CURSO' THEN greatest(f.gas_real, coalesce(f.gas_est, f.gas_real))
                 ELSE f.gas_est END AS gas_proy
      FROM fin f
  )
  SELECT p.mes, p.mes_nombre, p.est, p.fact_prev, p.fuente, p.tasa,
         p.ing_real, p.gas_real, p.ing_est, p.gas_est, p.ing_proy, p.gas_proy,
         p.ing_real - p.gas_real,
         p.ing_proy - p.gas_proy,
         sum(p.ing_proy - p.gas_proy) OVER (ORDER BY p.mes)
    FROM proy p ORDER BY p.mes;
END;
$function$;

-- ---------- Gestor: flujos de caja por periodo -------------------------
CREATE OR REPLACE FUNCTION public.ga_flujos_periodo(p_desde date, p_hasta date, p_agrupacion text DEFAULT 'MES')
RETURNS TABLE(periodo_inicio date, periodo_fin date, ingresos numeric, gastos numeric, resultado numeric)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF NOT public.ga_adelanto_es_jefe() THEN RAISE EXCEPTION 'Solo el JEFE puede consultar estos datos'; END IF;
  RETURN QUERY
  WITH per AS (SELECT * FROM public.ga_periodos(p_desde, p_hasta, p_agrupacion)),
  rec AS (
    SELECT r.fecha_pago::date AS f,
           COALESCE(NULLIF(r.monto_total,0), NULLIF(r.monto,0),
             NULLIF(COALESCE(r.monto_alquiler,0)+COALESCE(r.monto_impuesto,0),0), 0)::numeric AS v
      FROM public.recibos_historicos_operativos r
     WHERE r.fecha_pago::date BETWEEN p_desde AND p_hasta
       AND r.deleted_at IS NULL AND upper(COALESCE(r.estado,'')) <> 'ANULADO'
  ),
  gas AS (
    SELECT g.fecha::date AS f, COALESCE(g.monto,0)::numeric AS v
      FROM public.gastos g WHERE g.fecha::date BETWEEN p_desde AND p_hasta
  )
  SELECT p.periodo_inicio, p.periodo_fin,
         coalesce((SELECT sum(v) FROM rec WHERE f BETWEEN p.periodo_inicio AND p.periodo_fin),0),
         coalesce((SELECT sum(v) FROM gas WHERE f BETWEEN p.periodo_inicio AND p.periodo_fin),0),
         coalesce((SELECT sum(v) FROM rec WHERE f BETWEEN p.periodo_inicio AND p.periodo_fin),0)
         - coalesce((SELECT sum(v) FROM gas WHERE f BETWEEN p.periodo_inicio AND p.periodo_fin),0)
    FROM per p ORDER BY 1;
END;
$function$;

CREATE OR REPLACE FUNCTION public.ga_gastos_categoria(p_desde date, p_hasta date)
RETURNS TABLE(categoria text, total numeric, cantidad integer)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF NOT public.ga_adelanto_es_jefe() THEN RAISE EXCEPTION 'Solo el JEFE puede consultar estos datos'; END IF;
  IF p_desde IS NULL OR p_hasta IS NULL OR p_desde > p_hasta THEN RAISE EXCEPTION 'Rango de fechas invalido'; END IF;
  RETURN QUERY
    SELECT x.cat, sum(x.v)::numeric, count(*)::integer
      FROM (SELECT CASE WHEN upper(btrim(coalesce(g.categoria,''))) IN ('SUELDO','SUELDOS') THEN 'SUELDOS'
                        WHEN btrim(coalesce(g.categoria,'')) = '' THEN 'SIN CATEGORIA'
                        ELSE upper(btrim(g.categoria)) END AS cat,
                   coalesce(g.monto,0)::numeric AS v
              FROM public.gastos g WHERE g.fecha::date BETWEEN p_desde AND p_hasta) x
     GROUP BY x.cat ORDER BY 2 DESC;
END;
$function$;

-- ---------- Libro Diario: evolucion patrimonial ------------------------
-- Saldo(cuenta, d) = saldo_inicial + movimientos desde fecha_saldo_inicial
-- hasta d (mismo criterio que el panel). Sin saldo inicial a esa fecha:
-- la cuenta no se suma y se informa como "sin datos" (no se inventa).
-- Transferencias entre cuentas incluidas en el filtro: internas (no son
-- ingresos, egresos ni transferencias externas).
CREATE OR REPLACE FUNCTION public.ld_evolucion_saldos(
  p_desde date, p_hasta date, p_agrupacion text DEFAULT 'MES', p_moneda text DEFAULT 'ARS',
  p_negocio text DEFAULT NULL, p_cuenta_id uuid DEFAULT NULL)
RETURNS TABLE(periodo_inicio date, periodo_fin date, cuentas integer, cuentas_sin_datos integer,
  saldo_inicial numeric, aperturas numeric, ingresos numeric, egresos numeric,
  transferencias_entrada numeric, transferencias_salida numeric, saldo_final numeric)
LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF upper(coalesce(p_moneda,'')) NOT IN ('ARS','USD') THEN RAISE EXCEPTION 'Moneda invalida'; END IF;
  RETURN QUERY
  WITH acc AS (
    SELECT c.id, c.saldo_inicial AS si, c.fecha_saldo_inicial AS fsi
      FROM public.libro_diario_cuentas c
     WHERE c.moneda = upper(p_moneda)
       AND (p_negocio IS NULL OR coalesce(c.negocio,'OTROS') = upper(p_negocio))
       AND (p_cuenta_id IS NULL OR c.id = p_cuenta_id)
  ),
  mov AS (
    SELECT m.* FROM public.libro_diario_movimientos m
     WHERE NOT m.anulado AND m.fecha <= p_hasta
  ),
  legs AS (
    SELECT m.fecha AS f,
           CASE WHEN m.tipo='INGRESO' THEN m.importe ELSE -m.importe END AS delta,
           CASE WHEN m.tipo='INGRESO' THEN 'I' WHEN m.tipo='EGRESO' THEN 'E'
                WHEN EXISTS (SELECT 1 FROM acc d WHERE d.id = m.cuenta_destino_id AND m.fecha >= d.fsi) THEN 'INT'
                ELSE 'TO' END AS k
      FROM mov m JOIN acc a ON a.id = m.cuenta_id AND m.fecha >= a.fsi
    UNION ALL
    SELECT m.fecha, m.importe,
           CASE WHEN EXISTS (SELECT 1 FROM acc o WHERE o.id = m.cuenta_id AND m.fecha >= o.fsi) THEN 'INT' ELSE 'TI' END
      FROM mov m JOIN acc d ON d.id = m.cuenta_destino_id AND m.fecha >= d.fsi
     WHERE m.tipo = 'TRANSFERENCIA'
  ),
  per AS (SELECT * FROM public.ga_periodos(p_desde, p_hasta, p_agrupacion))
  SELECT p.periodo_inicio, p.periodo_fin,
    (SELECT count(*)::integer FROM acc WHERE fsi <= p.periodo_fin),
    (SELECT count(*)::integer FROM acc WHERE fsi >  p.periodo_fin),
    CASE WHEN EXISTS (SELECT 1 FROM acc WHERE fsi <= p.periodo_inicio - 1) THEN
      (SELECT coalesce(sum(si),0) FROM acc WHERE fsi <= p.periodo_inicio - 1)
      + coalesce((SELECT sum(delta) FROM legs WHERE f <= p.periodo_inicio - 1),0) END,
    coalesce((SELECT sum(si) FROM acc WHERE fsi BETWEEN p.periodo_inicio AND p.periodo_fin),0),
    coalesce((SELECT sum(delta) FROM legs WHERE k='I' AND f BETWEEN p.periodo_inicio AND p.periodo_fin),0),
    coalesce((SELECT -sum(delta) FROM legs WHERE k='E' AND f BETWEEN p.periodo_inicio AND p.periodo_fin),0),
    coalesce((SELECT sum(delta) FROM legs WHERE k='TI' AND f BETWEEN p.periodo_inicio AND p.periodo_fin),0),
    coalesce((SELECT -sum(delta) FROM legs WHERE k='TO' AND f BETWEEN p.periodo_inicio AND p.periodo_fin),0),
    CASE WHEN EXISTS (SELECT 1 FROM acc WHERE fsi <= p.periodo_fin) THEN
      (SELECT coalesce(sum(si),0) FROM acc WHERE fsi <= p.periodo_fin)
      + coalesce((SELECT sum(delta) FROM legs WHERE f <= p.periodo_fin),0) END
  FROM per p ORDER BY 1;
END;
$function$;

CREATE OR REPLACE FUNCTION public.ld_saldos_por_cuenta(p_fecha date)
RETURNS TABLE(cuenta_id uuid, nombre text, negocio text, tipo text, moneda text, visible boolean,
  activa boolean, fecha_saldo_inicial date, saldo numeric)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT c.id, c.nombre, coalesce(c.negocio,'OTROS'), c.tipo, c.moneda, c.visible, c.activa, c.fecha_saldo_inicial,
    CASE WHEN p_fecha >= c.fecha_saldo_inicial THEN
      c.saldo_inicial
      + coalesce((SELECT sum(CASE WHEN m.tipo='INGRESO' THEN m.importe ELSE -m.importe END)
                    FROM public.libro_diario_movimientos m
                   WHERE m.cuenta_id = c.id AND NOT m.anulado
                     AND m.fecha BETWEEN c.fecha_saldo_inicial AND p_fecha),0)
      + coalesce((SELECT sum(m.importe) FROM public.libro_diario_movimientos m
                   WHERE m.cuenta_destino_id = c.id AND m.tipo='TRANSFERENCIA' AND NOT m.anulado
                     AND m.fecha BETWEEN c.fecha_saldo_inicial AND p_fecha),0)
    END
  FROM public.libro_diario_cuentas c
  ORDER BY coalesce(c.negocio,'OTROS'), c.moneda, c.nombre;
$function$;

CREATE OR REPLACE FUNCTION public.ld_flujos_categoria(
  p_desde date, p_hasta date, p_moneda text DEFAULT 'ARS', p_negocio text DEFAULT NULL, p_cuenta_id uuid DEFAULT NULL)
RETURNS TABLE(tipo text, categoria text, total numeric, cantidad integer)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT m.tipo, coalesce(nullif(btrim(m.categoria),''),'Sin categoria'), sum(m.importe), count(*)::integer
    FROM public.libro_diario_movimientos m
    JOIN public.libro_diario_cuentas c ON c.id = m.cuenta_id
   WHERE NOT m.anulado AND m.tipo IN ('INGRESO','EGRESO')
     AND m.fecha BETWEEN p_desde AND p_hasta AND m.fecha >= c.fecha_saldo_inicial
     AND c.moneda = upper(p_moneda)
     AND (p_negocio IS NULL OR coalesce(c.negocio,'OTROS') = upper(p_negocio))
     AND (p_cuenta_id IS NULL OR c.id = p_cuenta_id)
   GROUP BY 1,2 ORDER BY 1, 3 DESC;
$function$;

-- Indice para transferencias entrantes (el de cuenta_id ya existe)
CREATE INDEX IF NOT EXISTS ld_movimientos_destino
  ON public.libro_diario_movimientos (user_id, cuenta_destino_id, fecha)
  WHERE cuenta_destino_id IS NOT NULL;

-- ---------- Permisos ---------------------------------------------------
REVOKE ALL ON FUNCTION public.ga_periodos(date,date,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.balance_proyeccion_anual(integer,date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.ga_flujos_periodo(date,date,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.ga_gastos_categoria(date,date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.ld_evolucion_saldos(date,date,text,text,text,uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.ld_saldos_por_cuenta(date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.ld_flujos_categoria(date,date,text,text,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ga_periodos(date,date,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.balance_proyeccion_anual(integer,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.ga_flujos_periodo(date,date,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.ga_gastos_categoria(date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.ld_evolucion_saldos(date,date,text,text,text,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.ld_saldos_por_cuenta(date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.ld_flujos_categoria(date,date,text,text,uuid) TO authenticated;
