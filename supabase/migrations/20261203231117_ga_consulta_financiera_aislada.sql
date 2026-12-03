-- Consulta financiera de solo lectura; no asigna usuarios ni cambia datos existentes.
begin;
do $$
begin
  if not exists (select 1 from pg_roles where rolname='ga_consulta_financiera') then
    create role ga_consulta_financiera nologin noinherit nobypassrls;
  end if;
end $$;
grant ga_consulta_financiera to authenticator;
create schema if not exists ga_consulta_privada;
revoke all on schema ga_consulta_privada from public, anon, authenticated;
grant usage on schema ga_consulta_privada to ga_consulta_financiera, supabase_auth_admin;
create table if not exists ga_consulta_privada.accesos (
  consulta_id uuid primary key references auth.users(id) on delete cascade,
  titular_id uuid not null references public.libro_diario_accesos(user_id) on delete restrict,
  habilitado boolean not null default false,
  creado_en timestamptz not null default now(),
  check (consulta_id <> titular_id)
);
alter table ga_consulta_privada.accesos enable row level security;
revoke all on ga_consulta_privada.accesos from public, anon, authenticated, ga_consulta_financiera;
grant select on ga_consulta_privada.accesos to supabase_auth_admin;
drop policy if exists ga_consulta_hook_select on ga_consulta_privada.accesos;
create policy ga_consulta_hook_select on ga_consulta_privada.accesos for select to supabase_auth_admin using (true);
create or replace function public.ga_consulta_token_hook(event jsonb)
returns jsonb language plpgsql stable security invoker set search_path=''
as $$
begin
  if exists(select 1 from ga_consulta_privada.accesos a where a.consulta_id=(event->>'user_id')::uuid)
     or event->'claims'->'app_metadata'->>'ga_consulta_financiera'='true' then
    event := jsonb_set(event,'{claims,role}',to_jsonb('ga_consulta_financiera'::text),true);
  end if;
  return event;
end $$;
revoke all on function public.ga_consulta_token_hook(jsonb) from public, anon, authenticated, ga_consulta_financiera;
grant execute on function public.ga_consulta_token_hook(jsonb) to supabase_auth_admin;

create or replace function ga_consulta_privada.resumen(p_desde date,p_hasta date)
returns jsonb language plpgsql stable security definer set search_path=''
as $$
declare
  titular uuid;
  hoy date := (now() at time zone 'America/Argentina/Cordoba')::date;
  resultado jsonb;
begin
  if auth.uid() is null or coalesce(auth.jwt()->>'role','') <> 'ga_consulta_financiera' then
    raise exception 'Acceso denegado' using errcode='42501';
  end if;
  select a.titular_id into titular from ga_consulta_privada.accesos a
  join public.libro_diario_accesos l on l.user_id=a.titular_id and l.habilitado
  where a.consulta_id=auth.uid() and a.habilitado;
  if titular is null then raise exception 'Consulta no habilitada' using errcode='42501'; end if;
  if p_desde is null or p_hasta is null or p_desde>p_hasta or p_hasta>hoy
     or p_desde<>date_trunc('month',p_desde)::date
     or (p_hasta<>hoy and p_hasta<>(date_trunc('month',p_hasta)+interval '1 month - 1 day')::date)
     or p_hasta>=p_desde+interval '12 months' then
    raise exception 'Seleccione meses completos, o el mes actual hasta hoy (maximo 12 meses)' using errcode='22023';
  end if;
  with cuentas as (
    select a.id,a.negocio,a.nombre,a.tipo,a.moneda,a.visible,a.saldo_inicial,a.fecha_saldo_inicial
    from public.libro_diario_cuentas a where a.user_id=titular and a.fecha_saldo_inicial<=p_hasta
  ), movimientos as (
    select m.fecha,m.tipo,m.importe,m.cuenta_id,m.cuenta_destino_id
    from public.libro_diario_movimientos m
    where m.user_id=titular and not m.anulado and m.fecha<=p_hasta
  ), partes as (
    select a.id,m.fecha,m.tipo,m.importe,
      case when m.tipo='INGRESO' then m.importe else -m.importe end as variacion,
      case when m.tipo='INGRESO' then m.importe else 0 end as ingreso,
      case when m.tipo='EGRESO' then m.importe else 0 end as egreso
    from movimientos m join cuentas a on a.id=m.cuenta_id and m.fecha>=a.fecha_saldo_inicial
    union all
    select a.id,m.fecha,m.tipo,m.importe,m.importe,0::numeric,0::numeric
    from movimientos m join cuentas a on a.id=m.cuenta_destino_id and m.fecha>=a.fecha_saldo_inicial
    where m.tipo='TRANSFERENCIA'
  ), por_cuenta as (
    select a.id,a.negocio,a.nombre,a.tipo,a.moneda,a.visible,
      round(a.saldo_inicial+coalesce(sum(p.variacion),0),2) saldo,
      round(coalesce(sum(p.ingreso) filter(where p.fecha>=p_desde),0),2) ingresos,
      round(coalesce(sum(p.egreso) filter(where p.fecha>=p_desde),0),2) egresos
    from cuentas a left join partes p on p.id=a.id group by a.id,a.negocio,a.nombre,a.tipo,a.moneda,a.visible,a.saldo_inicial
  ), detalle as (
    select negocio,nombre,tipo,moneda,saldo,ingresos,egresos from por_cuenta where visible
    union all
    select negocio,'Cuentas ocultas (agrupadas)'::text,'OCULTAS'::text,moneda,sum(saldo),sum(ingresos),sum(egresos)
    from por_cuenta where not visible group by negocio,moneda
  ), negocios as (
    select negocio,moneda,sum(saldo) saldo,sum(ingresos) ingresos,sum(egresos) egresos
    from por_cuenta group by negocio,moneda
  ), totales as (
    select moneda,sum(saldo) saldo,sum(ingresos) ingresos,sum(egresos) egresos
    from por_cuenta group by moneda
  ), mensual as (
    select date_trunc('month',p.fecha)::date mes,a.moneda,sum(p.ingreso) ingresos,sum(p.egreso) egresos
    from partes p join cuentas a on a.id=p.id where p.fecha>=p_desde
    group by 1,2
  )
  select jsonb_build_object('desde',p_desde,'hasta',p_hasta,
    'cuentas',coalesce((select jsonb_agg(to_jsonb(d) order by d.negocio,d.nombre,d.moneda) from detalle d),'[]'::jsonb),
    'negocios',coalesce((select jsonb_agg(to_jsonb(n) order by n.negocio,n.moneda) from negocios n),'[]'::jsonb),
    'totales',coalesce((select jsonb_agg(to_jsonb(t) order by t.moneda) from totales t),'[]'::jsonb),
    'mensual',coalesce((select jsonb_agg(to_jsonb(m) order by m.mes,m.moneda) from mensual m),'[]'::jsonb)) into resultado;
  return resultado;
end $$;
revoke all on function ga_consulta_privada.resumen(date,date) from public, anon, authenticated;
grant execute on function ga_consulta_privada.resumen(date,date) to ga_consulta_financiera;
create or replace function public.ga_consulta_resumen(p_desde date,p_hasta date)
returns jsonb language sql stable security invoker set search_path=''
as $$ select ga_consulta_privada.resumen(p_desde,p_hasta) $$;
revoke all on function public.ga_consulta_resumen(date,date) from public, anon, authenticated;
grant execute on function public.ga_consulta_resumen(date,date) to ga_consulta_financiera;
commit;
