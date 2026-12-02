-- Libro Diario: edición, visibilidad independiente y auditoría de cuentas.
-- Idempotente: puede aplicarse en producción donde estos cambios ya estén desplegados.
BEGIN;
ALTER TABLE public.libro_diario_cuentas
  ADD COLUMN IF NOT EXISTS visible boolean NOT NULL DEFAULT true;
ALTER TABLE public.libro_diario_cuentas
  DROP CONSTRAINT IF EXISTS libro_diario_cuentas_tipo_check;
ALTER TABLE public.libro_diario_cuentas
  ADD CONSTRAINT libro_diario_cuentas_tipo_check
  CHECK (tipo = ANY (ARRAY['BANCO','EFECTIVO','MERCADO_PAGO','BILLETERA_VIRTUAL','PLAZO_FIJO','OTRA']::text[]));

CREATE OR REPLACE FUNCTION public.ld_auditar_cuenta()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE v_operacion text;
BEGIN
  NEW.updated_at := now();
  IF TG_OP = 'INSERT' THEN
    v_operacion := 'ACCOUNT_INSERT';
    INSERT INTO public.libro_diario_auditoria
      (user_id,actor_id,movimiento_id,operacion,anterior,nuevo)
    VALUES (NEW.user_id,auth.uid(),NULL,v_operacion,NULL,to_jsonb(NEW));
    RETURN NEW;
  END IF;
  IF OLD.visible IS DISTINCT FROM NEW.visible THEN
    v_operacion := CASE WHEN NEW.visible THEN 'ACCOUNT_SHOW' ELSE 'ACCOUNT_HIDE' END;
  ELSE
    v_operacion := 'ACCOUNT_UPDATE';
  END IF;
  INSERT INTO public.libro_diario_auditoria
    (user_id,actor_id,movimiento_id,operacion,anterior,nuevo)
  VALUES (NEW.user_id,auth.uid(),NULL,v_operacion,to_jsonb(OLD),to_jsonb(NEW));
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS ld_auditoria_cuentas ON public.libro_diario_cuentas;
CREATE TRIGGER ld_auditoria_cuentas
BEFORE INSERT OR UPDATE ON public.libro_diario_cuentas
FOR EACH ROW EXECUTE FUNCTION public.ld_auditar_cuenta();
COMMIT;