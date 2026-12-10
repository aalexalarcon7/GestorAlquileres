-- =====================================================================
-- Historico de EFECTIVO del Libro Diario (Excel conciliado)
-- * No copia ni modifica movimientos, aperturas ni lineas del Excel.
-- * libro_diario_historico_vinculos: que segmento del Excel (de una fuente
--   fija y verificada) corresponde a que cuenta de efectivo.
-- * Saldo(d) = apertura - movimientos Excel posteriores a d (y anteriores a
--   la apertura) + movimientos del Libro Diario hasta d.
--   => los saldos actuales no cambian y no hay superposicion de fechas.
-- * Se vincula solo JARDIN -> Efectivo VTV (ARS), previa verificacion.
--   GARUPA queda pendiente de decisiones del jefe (ver reporte).
-- =====================================================================

CREATE TABLE IF NOT EXISTS public.libro_diario_historico_vinculos (
  id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id       uuid NOT NULL,
  fuente_id     uuid NOT NULL REFERENCES public.libro_diario_fuentes_excel(id),
  hoja          text NOT NULL,
  segmento      text NOT NULL,
  cuenta_id     uuid NOT NULL REFERENCES public.libro_diario_cuentas(id),
  fecha_desde   date NOT NULL,
  diferencia_conocida numeric(14,2) NOT NULL DEFAULT 0,
  criterio      text NOT NULL,
  verificado_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, hoja, segmento),
  UNIQUE (cuenta_id)
);
ALTER TABLE public.libro_diario_historico_vinculos ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS ld_historico_vinculos_ver ON public.libro_diario_historico_vinculos;
CREATE POLICY ld_historico_vinculos_ver ON public.libro_diario_historico_vinculos FOR SELECT
  USING (user_id = (SELECT auth.uid()) AND EXISTS (SELECT 1 FROM public.libro_diario_accesos a WHERE a.user_id = (SELECT auth.uid()) AND a.habilitado));
REVOKE ALL ON public.libro_diario_historico_vinculos FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.libro_diario_historico_vinculos TO authenticated;

-- ---------- Vinculo JARDIN -> Efectivo VTV · ARS (verificado) ----------
DO $v$
DECLARE
  v_fuente uuid := '3cdbe902-0328-4891-a64a-d055c609102f';  -- "LIBRO DIARIO (1).xlsx" (vigente)
  v_user uuid; v_cta uuid; v_si numeric; v_fsi date; v_ini date; v_ap numeric;
  v_net numeric; v_ult date; v_dup int; v_ld_pre int;
BEGIN
  SELECT user_id INTO v_user FROM public.libro_diario_fuentes_excel WHERE id = v_fuente;
  IF v_user IS NULL THEN RAISE NOTICE 'Fuente no encontrada: no se vincula'; RETURN; END IF;
  SELECT id, saldo_inicial, fecha_saldo_inicial INTO v_cta, v_si, v_fsi
    FROM public.libro_diario_cuentas WHERE user_id = v_user AND nombre = 'Efectivo VTV · ARS' AND moneda = 'ARS';
  SELECT min(coalesce(fecha_explicita, fecha_referencial)), max(saldo_excel) FILTER (WHERE tipo_registro = 'APERTURA')
    INTO v_ini, v_ap
    FROM public.libro_diario_conciliacion_lineas
   WHERE fuente_id = v_fuente AND hoja = 'JARDIN' AND segmento = 'JARDIN' AND tipo_registro = 'APERTURA';
  SELECT coalesce(sum(entrada - salida), 0), max(coalesce(fecha_explicita, fecha_referencial)),
         count(*) - count(DISTINCT fila)
    INTO v_net, v_ult, v_dup
    FROM public.libro_diario_conciliacion_lineas
   WHERE fuente_id = v_fuente AND hoja = 'JARDIN' AND segmento = 'JARDIN' AND tipo_registro = 'MOVIMIENTO';
  SELECT count(*) INTO v_ld_pre FROM public.libro_diario_movimientos m
   WHERE (m.cuenta_id = v_cta OR m.cuenta_destino_id = v_cta) AND m.fecha < v_fsi;
  -- Verificaciones: cuenta existe, Excel termina antes de la apertura, sin filas duplicadas,
  -- sin movimientos del Libro Diario anteriores a la apertura, y la reconstruccion hacia
  -- atras llega a la apertura del Excel con diferencia < $1 (centavos de redondeo).
  IF v_cta IS NULL OR v_ult >= v_fsi OR v_dup <> 0 OR v_ld_pre <> 0 OR abs((v_si - v_net) - v_ap) >= 1 THEN
    RAISE EXCEPTION 'JARDIN no verifica: cta=% ult=% dup=% ld_pre=% recon=% ap=%', v_cta, v_ult, v_dup, v_ld_pre, v_si - v_net, v_ap;
  END IF;
  INSERT INTO public.libro_diario_historico_vinculos(user_id, fuente_id, hoja, segmento, cuenta_id, fecha_desde, diferencia_conocida, criterio)
  VALUES (v_user, v_fuente, 'JARDIN', 'JARDIN', v_cta, v_ini, round((v_si - v_net) - v_ap, 2),
    'Hoja JARDIN del Excel = caja de efectivo VTV. Reconstruccion hacia atras desde la apertura del 26/11/2026; '
    || 'diferencia con la apertura del Excel: centavos de redondeo (ajuste no documentado de $0,26 en la fila 107).')
  ON CONFLICT (user_id, hoja, segmento) DO NOTHING;
END $v$;

-- ---------- Vinculos visibles para el usuario ----------
CREATE OR REPLACE FUNCTION public.ld_historico_vinculos()
RETURNS TABLE(cuenta_id uuid, cuenta text, negocio text, moneda text, hoja text, fecha_desde date,
              fecha_apertura date, diferencia_conocida numeric, criterio text, fechas_heredadas integer, movimientos integer)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT v.cuenta_id, c.nombre, c.negocio, c.moneda, v.hoja, v.fecha_desde, c.fecha_saldo_inicial, v.diferencia_conocida, v.criterio,
         count(*) FILTER (WHERE l.tipo_fecha <> 'EXPLICITA')::integer, count(l.id)::integer
    FROM public.libro_diario_historico_vinculos v
    JOIN public.libro_diario_cuentas c ON c.id = v.cuenta_id
    LEFT JOIN public.libro_diario_conciliacion_lineas l
      ON l.fuente_id = v.fuente_id AND l.hoja = v.hoja AND l.segmento = v.segmento AND l.tipo_registro = 'MOVIMIENTO'
         AND coalesce(l.fecha_explicita, l.fecha_referencial) < c.fecha_saldo_inicial
   GROUP BY v.cuenta_id, c.nombre, c.negocio, c.moneda, v.hoja, v.fecha_desde, c.fecha_saldo_inicial, v.diferencia_conocida, v.criterio
   ORDER BY c.nombre;
$function$;

-- ---------- Evolucion del efectivo con historico ----------
-- origen: EXCEL (todo el periodo antes de la apertura), LIBRO_DIARIO, MIXTO.
-- Los "posibles traspasos o cambios" del Excel van a traspasos (no son ingresos ni egresos).
CREATE OR REPLACE FUNCTION public.ld_evolucion_efectivo_historico(p_desde date, p_hasta date, p_agrupacion text DEFAULT 'MES')
RETURNS TABLE(periodo_inicio date, periodo_fin date, origen text, saldo_inicial numeric, ingresos numeric, egresos numeric,
              traspasos numeric, saldo_final numeric, fechas_aproximadas integer)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path TO 'public', 'pg_temp'
AS $function$
  WITH vin AS (
    SELECT v.cuenta_id, v.fuente_id, v.hoja, v.segmento, v.fecha_desde, c.saldo_inicial AS si, c.fecha_saldo_inicial AS fsi
      FROM public.libro_diario_historico_vinculos v
      JOIN public.libro_diario_cuentas c ON c.id = v.cuenta_id
  ),
  lim AS (SELECT sum(si) AS k, max(fecha_desde) AS ini, min(fsi) AS fsi_min, max(fsi) AS fsi_max FROM vin),
  legs AS (
    SELECT coalesce(l.fecha_explicita, l.fecha_referencial) AS f, 'X'::text AS src,
           CASE WHEN l.clasificacion_preliminar = 'POSIBLE_TRASPASO_O_CAMBIO' THEN 0 ELSE l.entrada END AS ing,
           CASE WHEN l.clasificacion_preliminar = 'POSIBLE_TRASPASO_O_CAMBIO' THEN 0 ELSE l.salida END AS egr,
           CASE WHEN l.clasificacion_preliminar = 'POSIBLE_TRASPASO_O_CAMBIO' THEN l.entrada - l.salida ELSE 0 END AS tr,
           (l.tipo_fecha <> 'EXPLICITA')::int AS aprox
      FROM public.libro_diario_conciliacion_lineas l
      JOIN vin ON l.fuente_id = vin.fuente_id AND l.hoja = vin.hoja AND l.segmento = vin.segmento
     WHERE l.tipo_registro = 'MOVIMIENTO' AND coalesce(l.fecha_explicita, l.fecha_referencial) < vin.fsi
    UNION ALL
    SELECT m.fecha, 'L',
           CASE WHEN m.tipo = 'INGRESO' THEN m.importe ELSE 0 END,
           CASE WHEN m.tipo = 'EGRESO' THEN m.importe ELSE 0 END,
           CASE WHEN m.tipo = 'TRANSFERENCIA' THEN CASE WHEN m.cuenta_destino_id = vin.cuenta_id THEN m.importe ELSE -m.importe END ELSE 0 END,
           0
      FROM public.libro_diario_movimientos m
      JOIN vin ON m.cuenta_id = vin.cuenta_id OR (m.tipo = 'TRANSFERENCIA' AND m.cuenta_destino_id = vin.cuenta_id)
     WHERE NOT m.anulado AND m.fecha >= vin.fsi AND m.fecha <= p_hasta
  ),
  per AS (SELECT * FROM public.ga_periodos(p_desde, p_hasta, p_agrupacion))
  SELECT p.periodo_inicio, p.periodo_fin,
    CASE WHEN p.periodo_fin < lim.fsi_min THEN 'EXCEL' WHEN p.periodo_inicio >= lim.fsi_max THEN 'LIBRO_DIARIO' ELSE 'MIXTO' END,
    CASE WHEN p.periodo_inicio - 1 >= lim.ini THEN lim.k
      - coalesce((SELECT sum(ing - egr + tr) FROM legs WHERE src = 'X' AND f > p.periodo_inicio - 1), 0)
      + coalesce((SELECT sum(ing - egr + tr) FROM legs WHERE src = 'L' AND f <= p.periodo_inicio - 1), 0) END,
    coalesce((SELECT sum(ing) FROM legs WHERE f BETWEEN p.periodo_inicio AND p.periodo_fin), 0),
    coalesce((SELECT sum(egr) FROM legs WHERE f BETWEEN p.periodo_inicio AND p.periodo_fin), 0),
    coalesce((SELECT sum(tr)  FROM legs WHERE f BETWEEN p.periodo_inicio AND p.periodo_fin), 0),
    CASE WHEN p.periodo_fin >= lim.ini THEN lim.k
      - coalesce((SELECT sum(ing - egr + tr) FROM legs WHERE src = 'X' AND f > p.periodo_fin), 0)
      + coalesce((SELECT sum(ing - egr + tr) FROM legs WHERE src = 'L' AND f <= p.periodo_fin), 0) END,
    coalesce((SELECT sum(aprox) FROM legs WHERE f BETWEEN p.periodo_inicio AND p.periodo_fin), 0)::integer
  FROM per p CROSS JOIN lim
  WHERE lim.k IS NOT NULL
  ORDER BY 1;
$function$;

REVOKE ALL ON FUNCTION public.ld_historico_vinculos() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.ld_evolucion_efectivo_historico(date, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ld_historico_vinculos() TO authenticated;
GRANT EXECUTE ON FUNCTION public.ld_evolucion_efectivo_historico(date, date, text) TO authenticated;
