-- =====================================================================
-- Historico de efectivo: GARUPA (Efectivo Saladita · ARS)
-- * No modifica movimientos, aperturas, cuentas ni lineas del Excel.
-- * libro_diario_historico_partidas: tratamiento de conciliacion de filas
--   puntuales del Excel, con su evidencia (formulas de la columna R):
--     - fila 723: $7.157.000 a "la otra caja"  -> TRANSFERENCIA_INTERNA
--     - fila 725: $3.810.000 gastados desde la otra caja -> EGRESO_PENDIENTE_CLASIFICACION
--     - fila 744: $3.347.000 "de la otra caja" -> TRANSFERENCIA_INTERNA (no es ingreso)
--     - filas 2050/2051: retiros de $100.000 posteriores al saldo de apertura,
--       sin confirmacion en el Libro Diario -> PENDIENTE_CONCILIACION (fuera del calculo)
-- * El historico es del efectivo total de Garupa (caja principal + "otra caja").
-- =====================================================================

ALTER TABLE public.libro_diario_historico_vinculos DROP CONSTRAINT IF EXISTS libro_diario_historico_vinculos_cuenta_id_key;

CREATE TABLE IF NOT EXISTS public.libro_diario_historico_partidas (
  id               bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id          uuid NOT NULL,
  fuente_id        uuid NOT NULL REFERENCES public.libro_diario_fuentes_excel(id),
  hoja             text NOT NULL,
  segmento         text NOT NULL,
  fila             integer NOT NULL,
  fecha            date NOT NULL,
  fecha_aproximada boolean NOT NULL DEFAULT false,
  tratamiento      text NOT NULL CHECK (tratamiento IN ('TRANSFERENCIA_INTERNA','EGRESO_PENDIENTE_CLASIFICACION','PENDIENTE_CONCILIACION')),
  importe          numeric(14,2) NOT NULL CHECK (importe > 0),
  reemplaza_linea  boolean NOT NULL DEFAULT false,
  detalle          text NOT NULL,
  evidencia        text NOT NULL,
  created_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (fuente_id, hoja, segmento, fila, tratamiento)
);
ALTER TABLE public.libro_diario_historico_partidas ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS ld_historico_partidas_ver ON public.libro_diario_historico_partidas;
CREATE POLICY ld_historico_partidas_ver ON public.libro_diario_historico_partidas FOR SELECT
  USING (user_id = (SELECT auth.uid()) AND EXISTS (SELECT 1 FROM public.libro_diario_accesos a WHERE a.user_id = (SELECT auth.uid()) AND a.habilitado));
REVOKE ALL ON public.libro_diario_historico_partidas FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.libro_diario_historico_partidas TO authenticated;

-- ---------- Partidas y vinculo GARUPA (verificado) ----------
DO $v$
DECLARE
  v_fuente uuid := '3cdbe902-0328-4891-a64a-d055c609102f';  -- "LIBRO DIARIO (1).xlsx" (vigente)
  v_user uuid; v_cta uuid; v_si numeric; v_fsi date; v_ap numeric; v_ini date;
  v_net numeric; v_ult date; v_dup int; v_ld_pre int; v_r723 numeric; v_f725 text; v_q2049 numeric;
BEGIN
  SELECT user_id INTO v_user FROM public.libro_diario_fuentes_excel WHERE id = v_fuente;
  IF v_user IS NULL THEN RAISE NOTICE 'Fuente no encontrada: no se vincula'; RETURN; END IF;
  SELECT id, saldo_inicial, fecha_saldo_inicial INTO v_cta, v_si, v_fsi
    FROM public.libro_diario_cuentas WHERE user_id = v_user AND nombre = 'Efectivo Saladita · ARS' AND moneda = 'ARS';

  -- Evidencia en la hoja original (celdas y formulas de la columna R / Q)
  SELECT (e->'v'->>'17')::numeric INTO v_r723
    FROM public.libro_diario_fuentes_excel_hojas h, jsonb_array_elements(h.filas_json) e
   WHERE h.fuente_id = v_fuente AND h.hoja = 'GARUPA' AND (e->>'r')::int = 723 AND e->'f'->>'16' LIKE '%-R723%';
  SELECT e->'f'->>'17' INTO v_f725
    FROM public.libro_diario_fuentes_excel_hojas h, jsonb_array_elements(h.filas_json) e
   WHERE h.fuente_id = v_fuente AND h.hoja = 'GARUPA' AND (e->>'r')::int = 725;
  SELECT saldo_excel INTO v_q2049 FROM public.libro_diario_conciliacion_lineas
   WHERE fuente_id = v_fuente AND hoja = 'GARUPA' AND segmento = 'GARUPA_B' AND fila = 2049;
  IF v_cta IS NULL OR v_r723 IS DISTINCT FROM 7157000 OR v_f725 IS DISTINCT FROM '=7157000-3810000' OR v_q2049 IS DISTINCT FROM v_si THEN
    RAISE EXCEPTION 'GARUPA: evidencia no coincide (cta=% r723=% f725=% q2049=% si=%)', v_cta, v_r723, v_f725, v_q2049, v_si;
  END IF;

  INSERT INTO public.libro_diario_historico_partidas(user_id, fuente_id, hoja, segmento, fila, fecha, fecha_aproximada, tratamiento, importe, reemplaza_linea, detalle, evidencia)
  SELECT v_user, v_fuente, 'GARUPA', 'GARUPA_B', x.fila, coalesce(l.fecha_explicita, l.fecha_referencial), l.tipo_fecha <> 'EXPLICITA', x.trat, x.imp, x.reemp, x.det, x.evid
    FROM (VALUES
      (723,  'TRANSFERENCIA_INTERNA',          7157000::numeric, false, 'Caja principal → "la otra caja"',
             'Q723 =Q722-O723+P723-R723 con R723 = 7.157.000: sale de la caja principal hacia la otra caja (columna R).'),
      (725,  'EGRESO_PENDIENTE_CLASIFICACION', 3810000::numeric, false, 'Gasto pagado desde "la otra caja" sin detalle',
             'R725 =7157000-3810000: la otra caja baja de 7.157.000 a 3.347.000 sin movimiento detallado.'),
      (744,  'TRANSFERENCIA_INTERNA',          3347000::numeric, true,  '"La otra caja" → caja principal',
             'Fila 744 "de la otra caja" P744 = 3.347.000 y R744 = 0: devolución del remanente; no es ingreso.'),
      (2050, 'PENDIENTE_CONCILIACION',         100000::numeric,  true,  'Retiro "alejandro" posterior al saldo de apertura',
             'El saldo de apertura (11.476.000) es el de la fila 2049. No se pudo confirmar si este retiro es el "extraccion alejandro" del 02/12/2026 del Libro Diario.'),
      (2051, 'PENDIENTE_CONCILIACION',         100000::numeric,  true,  'Retiro "eze" posterior al saldo de apertura',
             'El saldo de apertura (11.476.000) es el de la fila 2049. No se pudo confirmar si este retiro es el "ezequiel extraccion" del 09/12/2026 del Libro Diario.')
    ) AS x(fila, trat, imp, reemp, det, evid)
    JOIN public.libro_diario_conciliacion_lineas l
      ON l.fuente_id = v_fuente AND l.hoja = 'GARUPA' AND l.segmento = 'GARUPA_B' AND l.fila = x.fila
  ON CONFLICT (fuente_id, hoja, segmento, fila, tratamiento) DO NOTHING;
  IF (SELECT count(*) FROM public.libro_diario_historico_partidas WHERE fuente_id = v_fuente AND hoja = 'GARUPA') <> 5 THEN
    RAISE EXCEPTION 'GARUPA: partidas incompletas';
  END IF;

  -- Verificacion: reconstruccion hacia atras = saldo inicial del Excel (4.071.100)
  SELECT min(coalesce(fecha_explicita, fecha_referencial)) FILTER (WHERE segmento = 'GARUPA_A'),
         max(coalesce(fecha_explicita, fecha_referencial)),
         count(*) - count(DISTINCT (segmento, fila)),
         coalesce(sum(entrada - salida) FILTER (WHERE NOT EXISTS (
           SELECT 1 FROM public.libro_diario_historico_partidas p
            WHERE p.fuente_id = l.fuente_id AND p.hoja = l.hoja AND p.segmento = l.segmento AND p.fila = l.fila AND p.reemplaza_linea)), 0)
    INTO v_ini, v_ult, v_dup, v_net
    FROM public.libro_diario_conciliacion_lineas l
   WHERE fuente_id = v_fuente AND hoja = 'GARUPA' AND tipo_registro = 'MOVIMIENTO';
  v_net := v_net - 3810000;
  SELECT saldo_excel INTO v_ap FROM public.libro_diario_conciliacion_lineas
   WHERE fuente_id = v_fuente AND hoja = 'GARUPA' AND segmento = 'GARUPA_A' AND tipo_registro = 'APERTURA';
  SELECT count(*) INTO v_ld_pre FROM public.libro_diario_movimientos m
   WHERE (m.cuenta_id = v_cta OR m.cuenta_destino_id = v_cta) AND m.fecha < v_fsi;
  IF v_ult >= v_fsi OR v_dup <> 0 OR v_ld_pre <> 0 OR abs((v_si - v_net) - v_ap) >= 1 THEN
    RAISE EXCEPTION 'GARUPA no verifica: ult=% dup=% ld_pre=% recon=% ap=%', v_ult, v_dup, v_ld_pre, v_si - v_net, v_ap;
  END IF;

  INSERT INTO public.libro_diario_historico_vinculos(user_id, fuente_id, hoja, segmento, cuenta_id, fecha_desde, diferencia_conocida, criterio)
  SELECT v_user, v_fuente, 'GARUPA', s, v_cta, v_ini, 0,
    'Garupá: efectivo total (caja principal + "la otra caja"), reconstruido hacia atrás desde la apertura del 26/11/2026 ($ 11.476.000 = saldo del Excel en la fila 2049). '
    || 'Columna R: $ 7.157.000 y $ 3.347.000 son transferencias internas; $ 3.810.000 es un egreso pendiente de clasificación. '
    || 'Retiros de las filas 2050 y 2051 ($ 200.000): pendientes de conciliación, fuera del cálculo.'
    FROM unnest(ARRAY['GARUPA_A','GARUPA_B']) s
  ON CONFLICT (user_id, hoja, segmento) DO NOTHING;
END $v$;

-- ---------- Funciones (reemplazan las de 20261210200000) ----------
DROP FUNCTION IF EXISTS public.ld_evolucion_efectivo_historico(date, date, text);
DROP FUNCTION IF EXISTS public.ld_historico_vinculos();

-- Una fila por cuenta de efectivo con historico.
CREATE FUNCTION public.ld_historico_vinculos()
RETURNS TABLE(cuenta_id uuid, cuenta text, negocio text, moneda text, hojas text, fecha_desde date, fecha_apertura date,
              criterio text, fechas_heredadas integer, movimientos integer, egresos_pendientes numeric, pendiente_conciliacion numeric)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path TO 'public', 'pg_temp'
AS $function$
  WITH v AS (
    SELECT v.cuenta_id, string_agg(DISTINCT v.hoja, ', ') AS hojas, min(v.fecha_desde) AS fecha_desde, string_agg(DISTINCT v.criterio, ' ') AS criterio
      FROM public.libro_diario_historico_vinculos v GROUP BY v.cuenta_id
  )
  SELECT v.cuenta_id, c.nombre, c.negocio, c.moneda, v.hojas, v.fecha_desde, c.fecha_saldo_inicial, v.criterio,
    (SELECT count(*) FILTER (WHERE l.tipo_fecha <> 'EXPLICITA') FROM public.libro_diario_historico_vinculos x JOIN public.libro_diario_conciliacion_lineas l
       ON l.fuente_id = x.fuente_id AND l.hoja = x.hoja AND l.segmento = x.segmento AND l.tipo_registro = 'MOVIMIENTO'
      WHERE x.cuenta_id = v.cuenta_id AND coalesce(l.fecha_explicita, l.fecha_referencial) < c.fecha_saldo_inicial)::integer,
    (SELECT count(*) FROM public.libro_diario_historico_vinculos x JOIN public.libro_diario_conciliacion_lineas l
       ON l.fuente_id = x.fuente_id AND l.hoja = x.hoja AND l.segmento = x.segmento AND l.tipo_registro = 'MOVIMIENTO'
      WHERE x.cuenta_id = v.cuenta_id AND coalesce(l.fecha_explicita, l.fecha_referencial) < c.fecha_saldo_inicial)::integer,
    coalesce((SELECT sum(p.importe) FROM public.libro_diario_historico_vinculos x JOIN public.libro_diario_historico_partidas p
       ON p.fuente_id = x.fuente_id AND p.hoja = x.hoja AND p.segmento = x.segmento
      WHERE x.cuenta_id = v.cuenta_id AND p.tratamiento = 'EGRESO_PENDIENTE_CLASIFICACION'), 0),
    coalesce((SELECT sum(p.importe) FROM public.libro_diario_historico_vinculos x JOIN public.libro_diario_historico_partidas p
       ON p.fuente_id = x.fuente_id AND p.hoja = x.hoja AND p.segmento = x.segmento
      WHERE x.cuenta_id = v.cuenta_id AND p.tratamiento = 'PENDIENTE_CONCILIACION'), 0)
  FROM v JOIN public.libro_diario_cuentas c ON c.id = v.cuenta_id
  ORDER BY c.negocio, c.nombre;
$function$;

-- Partidas de conciliacion visibles para el usuario.
CREATE OR REPLACE FUNCTION public.ld_historico_partidas()
RETURNS TABLE(cuenta text, negocio text, hoja text, fila integer, fecha date, fecha_aproximada boolean, tratamiento text,
              importe numeric, en_calculo boolean, detalle text, evidencia text)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT DISTINCT c.nombre, c.negocio, p.hoja, p.fila, p.fecha, p.fecha_aproximada, p.tratamiento, p.importe,
         p.tratamiento <> 'PENDIENTE_CONCILIACION', p.detalle, p.evidencia
    FROM public.libro_diario_historico_partidas p
    JOIN public.libro_diario_historico_vinculos v ON v.fuente_id = p.fuente_id AND v.hoja = p.hoja AND v.segmento = p.segmento
    JOIN public.libro_diario_cuentas c ON c.id = v.cuenta_id
   ORDER BY p.fecha, p.fila;
$function$;

-- Evolucion del efectivo con historico. p_negocio: NULL = todas las cajas vinculadas.
-- origen: EXCEL / MIXTO / LIBRO_DIARIO. Traspasos: con cuentas fuera de las cajas vinculadas.
CREATE FUNCTION public.ld_evolucion_efectivo_historico(p_desde date, p_hasta date, p_agrupacion text DEFAULT 'MES', p_negocio text DEFAULT NULL)
RETURNS TABLE(periodo_inicio date, periodo_fin date, origen text, saldo_inicial numeric, ingresos numeric, egresos numeric,
              pendiente_clasificacion numeric, traspasos numeric, saldo_final numeric, fechas_aproximadas integer)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path TO 'public', 'pg_temp'
AS $function$
  WITH vin AS (
    SELECT v.cuenta_id, v.fuente_id, v.hoja, v.segmento, v.fecha_desde, c.saldo_inicial AS si, c.fecha_saldo_inicial AS fsi
      FROM public.libro_diario_historico_vinculos v
      JOIN public.libro_diario_cuentas c ON c.id = v.cuenta_id
     WHERE p_negocio IS NULL OR coalesce(c.negocio, 'OTROS') = upper(p_negocio)
  ),
  cta AS (SELECT cuenta_id, max(si) AS si, max(fsi) AS fsi, min(fecha_desde) AS ini FROM vin GROUP BY cuenta_id),
  lim AS (SELECT sum(si) AS k, max(ini) AS ini, min(fsi) AS fsi_min, max(fsi) AS fsi_max FROM cta),
  par AS (
    SELECT p.* FROM public.libro_diario_historico_partidas p
      JOIN vin ON p.fuente_id = vin.fuente_id AND p.hoja = vin.hoja AND p.segmento = vin.segmento
  ),
  legs AS (
    SELECT coalesce(l.fecha_explicita, l.fecha_referencial) AS f, 'X'::text AS src,
           CASE WHEN l.clasificacion_preliminar = 'POSIBLE_TRASPASO_O_CAMBIO' THEN 0 ELSE l.entrada END AS ing,
           CASE WHEN l.clasificacion_preliminar = 'POSIBLE_TRASPASO_O_CAMBIO' THEN 0 ELSE l.salida END AS egr,
           0::numeric AS pend,
           CASE WHEN l.clasificacion_preliminar = 'POSIBLE_TRASPASO_O_CAMBIO' THEN l.entrada - l.salida ELSE 0 END AS tr,
           (l.tipo_fecha <> 'EXPLICITA')::int AS aprox
      FROM public.libro_diario_conciliacion_lineas l
      JOIN vin ON l.fuente_id = vin.fuente_id AND l.hoja = vin.hoja AND l.segmento = vin.segmento
     WHERE l.tipo_registro = 'MOVIMIENTO' AND coalesce(l.fecha_explicita, l.fecha_referencial) < vin.fsi
       AND NOT EXISTS (SELECT 1 FROM par WHERE par.fuente_id = l.fuente_id AND par.hoja = l.hoja AND par.segmento = l.segmento
                          AND par.fila = l.fila AND par.reemplaza_linea)
    UNION ALL
    SELECT par.fecha, 'X', 0, par.importe, par.importe, 0, par.fecha_aproximada::int
      FROM par WHERE par.tratamiento = 'EGRESO_PENDIENTE_CLASIFICACION'
    UNION ALL
    SELECT m.fecha, 'L',
           CASE WHEN m.tipo = 'INGRESO' THEN m.importe ELSE 0 END,
           CASE WHEN m.tipo = 'EGRESO' THEN m.importe ELSE 0 END,
           0,
           CASE WHEN m.tipo = 'TRANSFERENCIA' THEN CASE WHEN m.cuenta_destino_id = cta.cuenta_id THEN m.importe ELSE -m.importe END ELSE 0 END,
           0
      FROM public.libro_diario_movimientos m
      JOIN cta ON m.cuenta_id = cta.cuenta_id OR (m.tipo = 'TRANSFERENCIA' AND m.cuenta_destino_id = cta.cuenta_id)
     WHERE NOT m.anulado AND m.fecha >= cta.fsi AND m.fecha <= p_hasta
  ),
  per AS (SELECT * FROM public.ga_periodos(p_desde, p_hasta, p_agrupacion))
  SELECT p.periodo_inicio, p.periodo_fin,
    CASE WHEN p.periodo_fin < lim.fsi_min THEN 'EXCEL' WHEN p.periodo_inicio >= lim.fsi_max THEN 'LIBRO_DIARIO' ELSE 'MIXTO' END,
    CASE WHEN p.periodo_inicio - 1 >= lim.ini THEN lim.k
      - coalesce((SELECT sum(ing - egr + tr) FROM legs WHERE src = 'X' AND f > p.periodo_inicio - 1), 0)
      + coalesce((SELECT sum(ing - egr + tr) FROM legs WHERE src = 'L' AND f <= p.periodo_inicio - 1), 0) END,
    coalesce((SELECT sum(ing)  FROM legs WHERE f BETWEEN p.periodo_inicio AND p.periodo_fin), 0),
    coalesce((SELECT sum(egr)  FROM legs WHERE f BETWEEN p.periodo_inicio AND p.periodo_fin), 0),
    coalesce((SELECT sum(pend) FROM legs WHERE f BETWEEN p.periodo_inicio AND p.periodo_fin), 0),
    coalesce((SELECT sum(tr)   FROM legs WHERE f BETWEEN p.periodo_inicio AND p.periodo_fin), 0),
    CASE WHEN p.periodo_fin >= lim.ini THEN lim.k
      - coalesce((SELECT sum(ing - egr + tr) FROM legs WHERE src = 'X' AND f > p.periodo_fin), 0)
      + coalesce((SELECT sum(ing - egr + tr) FROM legs WHERE src = 'L' AND f <= p.periodo_fin), 0) END,
    coalesce((SELECT sum(aprox) FROM legs WHERE f BETWEEN p.periodo_inicio AND p.periodo_fin), 0)::integer
  FROM per p CROSS JOIN lim
  WHERE lim.k IS NOT NULL
  ORDER BY 1;
$function$;

REVOKE ALL ON FUNCTION public.ld_historico_vinculos() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.ld_historico_partidas() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.ld_evolucion_efectivo_historico(date, date, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ld_historico_vinculos() TO authenticated;
GRANT EXECUTE ON FUNCTION public.ld_historico_partidas() TO authenticated;
GRANT EXECUTE ON FUNCTION public.ld_evolucion_efectivo_historico(date, date, text, text) TO authenticated;
