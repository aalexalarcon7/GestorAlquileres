-- =====================================================================
-- Empleados: pago de sueldo manual + reinicio de adelantos (2026-12-09)
--
-- 1) Respaldo de adelantos, aplicaciones y pagos de empleados.
-- 2) Nuevo estado CERRADO para adelantos (con fecha y motivo).
-- 3) Cierre de los adelantos PENDIENTES: saldo pendiente = 0.
--    NO se modifican montos, monto_aplicado, aplicaciones, liquidaciones
--    ni gastos: el historial financiero queda intacto.
-- 4) RPC ga_registrar_pago_empleado_manual: el JEFE decide el importe.
--    No descuenta adelantos ni descuentos automaticamente.
--    Gasto = importe efectivamente pagado (el trigger existente
--    ga_imputar_gasto_sueldo_por_periodo lo imputa al periodo).
-- =====================================================================

-- 1) Respaldos (RLS sin politicas: inaccesibles desde la API publica)
CREATE TABLE IF NOT EXISTS public.respaldo_adelantos_empleados_20261209 AS
  SELECT now() AS respaldado_at, a.* FROM public.adelantos_empleados a;
CREATE TABLE IF NOT EXISTS public.respaldo_adelantos_aplicaciones_20261209 AS
  SELECT now() AS respaldado_at, a.* FROM public.adelantos_empleados_aplicaciones a;
CREATE TABLE IF NOT EXISTS public.respaldo_pagos_empleados_20261209 AS
  SELECT now() AS respaldado_at, p.* FROM public.pagos_empleados p;

ALTER TABLE public.respaldo_adelantos_empleados_20261209 ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.respaldo_adelantos_aplicaciones_20261209 ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.respaldo_pagos_empleados_20261209 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.respaldo_adelantos_empleados_20261209 FROM anon, authenticated;
REVOKE ALL ON public.respaldo_adelantos_aplicaciones_20261209 FROM anon, authenticated;
REVOKE ALL ON public.respaldo_pagos_empleados_20261209 FROM anon, authenticated;

-- 2) Estado CERRADO + trazabilidad del cierre
ALTER TABLE public.adelantos_empleados
  ADD COLUMN IF NOT EXISTS cerrado_at timestamptz,
  ADD COLUMN IF NOT EXISTS cerrado_motivo text;

ALTER TABLE public.adelantos_empleados DROP CONSTRAINT IF EXISTS adelantos_empleados_estado_check;
ALTER TABLE public.adelantos_empleados ADD CONSTRAINT adelantos_empleados_estado_check
  CHECK (estado = ANY (ARRAY['PENDIENTE','APLICADO','ANULADO','CERRADO']));

ALTER TABLE public.adelantos_empleados DROP CONSTRAINT IF EXISTS adelantos_empleados_cerrado_chk;
ALTER TABLE public.adelantos_empleados ADD CONSTRAINT adelantos_empleados_cerrado_chk
  CHECK (estado <> 'CERRADO' OR (cerrado_at IS NOT NULL AND nullif(btrim(cerrado_motivo),'') IS NOT NULL));

-- 3) Reinicio: cerrar adelantos pendientes (sin tocar importes ni vinculos)
--    Operacion unica: aplicada en produccion el 2026-12-09 23:58:36 UTC.
--    El limite por created_at evita que una re-ejecucion cierre adelantos
--    registrados despues del reinicio.
UPDATE public.adelantos_empleados
   SET estado = 'CERRADO',
       cerrado_at = now(),
       cerrado_motivo = 'Reinicio de adelantos: pago de sueldos manual (2026-12-09)',
       updated_at = now()
 WHERE estado = 'PENDIENTE'
   AND created_at < '2026-12-09 23:58:36+00';

-- 4) RPC de pago manual
CREATE OR REPLACE FUNCTION public.ga_registrar_pago_empleado_manual(
  p_empleado_id bigint,
  p_fecha_programada date,
  p_anio integer,
  p_mes integer,
  p_monto numeric,
  p_fecha_pago date,
  p_observacion text DEFAULT NULL,
  p_adelantos_saldar bigint[] DEFAULT '{}',
  p_medio text DEFAULT 'Transferencia'
)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_empleado public.empleados%rowtype;
  v_monto numeric(14,2);
  v_periodo text;
  v_pago_id bigint;
  v_gasto_id uuid;
  v_ids bigint[] := coalesce(p_adelantos_saldar, '{}');
  v_adelantos numeric(14,2) := 0;
  v_cant integer := 0;
  v_obs text := nullif(btrim(coalesce(p_observacion,'')),'');
BEGIN
  IF NOT public.ga_adelanto_es_jefe() THEN
    RAISE EXCEPTION 'Solo el JEFE puede registrar pagos de sueldo';
  END IF;
  IF p_empleado_id IS NULL OR p_fecha_programada IS NULL OR p_fecha_pago IS NULL THEN
    RAISE EXCEPTION 'Empleado, fecha programada y fecha de pago son obligatorios';
  END IF;
  IF p_anio IS NULL OR p_anio NOT BETWEEN 2000 AND 2100 OR p_mes IS NULL OR p_mes NOT BETWEEN 1 AND 12 THEN
    RAISE EXCEPTION 'Periodo invalido';
  END IF;
  IF p_monto IS NULL OR p_monto <= 0 OR p_monto <> round(p_monto,2) OR p_monto > 999999999999 THEN
    RAISE EXCEPTION 'El importe a pagar debe ser positivo y tener como maximo 2 decimales';
  END IF;
  IF cardinality(v_ids) > 500 OR cardinality(v_ids) <> (SELECT count(DISTINCT x) FROM unnest(v_ids) x) THEN
    RAISE EXCEPTION 'Lista de adelantos invalida';
  END IF;

  -- Serializa pagos del mismo empleado
  SELECT * INTO v_empleado FROM public.empleados WHERE id = p_empleado_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Empleado inexistente o sin permiso'; END IF;

  IF EXISTS (SELECT 1 FROM public.pagos_empleados
             WHERE empleado_id = p_empleado_id AND fecha_programada = p_fecha_programada) THEN
    RAISE EXCEPTION 'Ya existe un pago registrado para este empleado en esa fecha programada';
  END IF;

  -- Adelantos que el JEFE da por saldados con este pago (solo informativo: no descuenta)
  IF cardinality(v_ids) > 0 THEN
    PERFORM 1 FROM public.adelantos_empleados
     WHERE id = ANY(v_ids) AND empleado_id = p_empleado_id AND estado = 'PENDIENTE'
     FOR UPDATE;
    SELECT count(*), coalesce(sum(greatest(0, monto - coalesce(monto_aplicado,0))),0)
      INTO v_cant, v_adelantos
      FROM public.adelantos_empleados
     WHERE id = ANY(v_ids) AND empleado_id = p_empleado_id AND estado = 'PENDIENTE';
    IF v_cant <> cardinality(v_ids) THEN
      RAISE EXCEPTION 'Algun adelanto ya no esta pendiente o no pertenece al empleado. Volve a abrir el pago';
    END IF;
  END IF;

  v_monto := round(p_monto,2);
  v_periodo := lpad(p_mes::text,2,'0') || '/' || p_anio::text;

  INSERT INTO public.pagos_empleados (
    empleado_id, anio, mes, periodo,
    monto, monto_bruto, monto_adelantos, monto_descuentos, monto_neto,
    estado, fecha_pago, fecha_programada, observacion
  ) VALUES (
    p_empleado_id, p_anio, p_mes, v_periodo,
    v_monto, v_monto + v_adelantos, v_adelantos, 0, v_monto,
    'PAGADO', p_fecha_pago, p_fecha_programada, v_obs
  ) RETURNING id INTO v_pago_id;

  IF cardinality(v_ids) > 0 THEN
    UPDATE public.adelantos_empleados
       SET estado = 'CERRADO',
           pago_empleado_id = v_pago_id,
           cerrado_at = now(),
           cerrado_motivo = 'Considerado en el pago de sueldo #' || v_pago_id || ' (' || v_periodo || ')',
           updated_at = now()
     WHERE id = ANY(v_ids) AND empleado_id = p_empleado_id AND estado = 'PENDIENTE';
  END IF;

  -- Gasto: exactamente el dinero pagado en esta liquidacion
  INSERT INTO public.gastos (fecha, categoria, concepto, beneficiario, medio, monto, observaciones)
  VALUES (
    p_fecha_pago, 'Sueldos',
    'Sueldo ' || coalesce(v_empleado.nombre,'Empleado') || ' - ' || v_periodo,
    coalesce(v_empleado.nombre,'Empleado'),
    coalesce(nullif(btrim(p_medio),''),'Transferencia'),
    v_monto,
    concat_ws(' | ',
      v_obs,
      'Pago manual',
      'Fecha de pago: ' || to_char(p_fecha_pago,'DD/MM/YYYY'),
      'Programado: ' || to_char(p_fecha_programada,'DD/MM/YYYY'),
      CASE WHEN v_adelantos > 0 THEN 'Adelantos saldados (informativo): ' || v_adelantos END)
  ) RETURNING id INTO v_gasto_id;

  -- Dispara ga_imputar_gasto_sueldo_por_periodo (gasto al 1er dia del periodo)
  UPDATE public.pagos_empleados SET gasto_id = v_gasto_id, updated_at = now() WHERE id = v_pago_id;

  RETURN jsonb_build_object(
    'pago_id', v_pago_id,
    'gasto_id', v_gasto_id,
    'periodo', v_periodo,
    'monto', v_monto,
    'adelantos_saldados', v_cant,
    'monto_adelantos_saldados', v_adelantos
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.ga_registrar_pago_empleado_manual(bigint,date,integer,integer,numeric,date,text,bigint[],text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ga_registrar_pago_empleado_manual(bigint,date,integer,integer,numeric,date,text,bigint[],text) TO authenticated;
