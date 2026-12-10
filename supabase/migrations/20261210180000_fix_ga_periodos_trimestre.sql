-- Fix: la agrupacion TRIMESTRE fallaba ('1 quarter' no es un intervalo valido).
-- date_trunc acepta 'quarter', pero el paso de la serie debe ser '3 months'.
CREATE OR REPLACE FUNCTION public.ga_periodos(p_desde date, p_hasta date, p_agrupacion text)
RETURNS TABLE(periodo_inicio date, periodo_fin date)
LANGUAGE plpgsql IMMUTABLE
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_g text := upper(coalesce(p_agrupacion,'MES'));
  v_unit text;
  v_step interval;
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
  v_step := CASE v_unit WHEN 'quarter' THEN interval '3 months' ELSE ('1 '||v_unit)::interval END;
  SELECT count(*) INTO v_count
    FROM generate_series(date_trunc(v_unit, p_desde::timestamp), p_hasta::timestamp, v_step);
  IF v_count > 1500 THEN
    RAISE EXCEPTION 'Demasiados periodos (%). Usa una agrupacion mayor o un rango menor', v_count;
  END IF;
  RETURN QUERY
    SELECT greatest(s::date, p_desde),
           least((s + v_step)::date - 1, p_hasta)
      FROM generate_series(date_trunc(v_unit, p_desde::timestamp), p_hasta::timestamp, v_step) s
     ORDER BY 1;
END;
$function$;
