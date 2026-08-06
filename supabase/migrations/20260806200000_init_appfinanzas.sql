-- AppFinanzas — esquema inicial (fiel al estado de producción).
-- Generado a partir de la base de datos viva. Aplicar con:
--   supabase link --project-ref <PROJECT_REF>
--   supabase db push
--
-- Requisitos: extensiones habilitadas en el proyecto Supabase:
--   pgcrypto, supabase_vault (Vault), pg_cron, pg_net.
-- Pueden habilitarse desde el Dashboard (Database → Extensions) o con:
--   create extension if not exists pgcrypto;
--   create extension if not exists supabase_vault with schema vault;
--   create extension if not exists pg_cron;
--   create extension if not exists pg_net;

create extension if not exists pgcrypto;

-- ===========================================================================
-- TABLAS
-- ===========================================================================

create table if not exists public.categorias (
  id uuid primary key default gen_random_uuid(),
  nombre text not null,
  icono_color text,
  activo boolean default true,
  created_at timestamptz default now(),
  updated_at timestamptz default now(),
  deleted_at timestamptz
);

create table if not exists public.ingresos (
  id uuid primary key default gen_random_uuid(),
  monto numeric not null check (monto >= 0),
  descripcion text not null,
  fecha date not null default current_date,
  created_at timestamptz default now(),
  updated_at timestamptz default now(),
  deleted_at timestamptz
);

create table if not exists public.gastos_fijos (
  id uuid primary key default gen_random_uuid(),
  nombre text not null,
  monto_estimado numeric not null check (monto_estimado >= 0),
  categoria_id uuid not null references public.categorias(id),
  dia_del_mes integer not null check (dia_del_mes >= 1 and dia_del_mes <= 31),
  activo boolean default true,
  frecuencia text not null default 'mensual'
    check (frecuencia in ('semanal', 'quincenal', 'mensual')),
  created_at timestamptz default now(),
  updated_at timestamptz default now(),
  deleted_at timestamptz
);

create table if not exists public.gastos (
  id uuid primary key default gen_random_uuid(),
  monto numeric not null check (monto >= 0),
  tipo text not null check (tipo in ('fijo', 'hormiga', 'variable')),
  categoria_id uuid not null references public.categorias(id),
  fecha date not null default current_date,
  nota text,
  gasto_fijo_id uuid references public.gastos_fijos(id),
  created_at timestamptz default now(),
  updated_at timestamptz default now(),
  deleted_at timestamptz
);

-- Gastos capturados automáticamente desde los correos BCP/Yape.
create table if not exists public.gastos_automaticos (
  id uuid primary key default gen_random_uuid(),
  monto numeric check (monto >= 0),
  comercio text,
  fecha timestamptz,
  origen text not null default 'correo_bcp',
  estado text not null default 'pendiente'
    check (estado in ('pendiente', 'confirmado', 'descartado', 'error_parseo')),
  tipo_gasto_sugerido text
    check (tipo_gasto_sugerido in ('fijo', 'hormiga', 'variable')),
  message_id text not null unique,
  cuerpo_html text,
  parse_error text,
  creado_en timestamptz not null default now()
);

-- Auditoría de correos ya procesados (dedup por message_id).
create table if not exists public.correos_procesados (
  id uuid primary key default gen_random_uuid(),
  message_id text not null unique,
  resultado text not null
    check (resultado in ('gasto', 'ingreso', 'no_parseable', 'error', 'omitido')),
  detalle text,
  procesado_en timestamptz not null default now()
);

create table if not exists public.integraciones (
  id uuid primary key default gen_random_uuid(),
  servicio text not null default 'gmail_bcp' unique,
  email text,
  conectado boolean not null default false,
  ultima_revision timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- ===========================================================================
-- ROW LEVEL SECURITY
-- ===========================================================================
-- App monousuario, sin autenticación: las políticas permiten todo al rol
-- `public` (anon/authenticated). No exponer la URL pública con datos reales.

alter table public.categorias enable row level security;
alter table public.ingresos enable row level security;
alter table public.gastos_fijos enable row level security;
alter table public.gastos enable row level security;
alter table public.gastos_automaticos enable row level security;
alter table public.correos_procesados enable row level security;
alter table public.integraciones enable row level security;

create policy "Allow all for categorias" on public.categorias
  for all to public using (true) with check (true);
create policy "Allow all for ingresos" on public.ingresos
  for all to public using (true) with check (true);
create policy "Allow all for gastos_fijos" on public.gastos_fijos
  for all to public using (true) with check (true);
create policy "Allow all for gastos" on public.gastos
  for all to public using (true) with check (true);
create policy "Allow all for gastos_automaticos" on public.gastos_automaticos
  for all to public using (true) with check (true);
create policy "Allow all for correos_procesados" on public.correos_procesados
  for all to public using (true) with check (true);
create policy "Allow all for integraciones" on public.integraciones
  for all to public using (true) with check (true);

-- ===========================================================================
-- FUNCIONES
-- ===========================================================================

create or replace function public.update_updated_at()
returns trigger
language plpgsql
as $function$
begin
  NEW.updated_at = now();
  RETURN NEW;
end;
$function$;

-- Guarda/actualiza un secreto en Vault (llamada solo con service_role).
create or replace function public.guardar_secreto(p_nombre text, p_secreto text)
returns void
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_id uuid;
begin
  select id into v_id from vault.decrypted_secrets where name = p_nombre;
  if v_id is not null then
    perform vault.update_secret(v_id, p_secreto);
  else
    perform vault.create_secret(p_secreto, p_nombre);
  end if;
end;
$function$;

-- Lee un secreto de Vault (llamada solo con service_role).
create or replace function public.obtener_secreto(p_nombre text)
returns text
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  secreto text;
begin
  select decrypted_secret into secreto from vault.decrypted_secrets where name = p_nombre;
  return secreto;
end;
$function$;

-- Invocada por pg_cron: llama al endpoint /api/cron/bcp-gastos en Vercel.
create or replace function public.ejecutar_cron_bcp()
returns void
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_secret text;
  v_url text;
begin
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'cron_secret';
  select decrypted_secret into v_url from vault.decrypted_secrets where name = 'cron_bcp_url';
  if v_url is null or v_url = '' then
    raise notice 'cron_bcp_url no configurado en Vault';
    return;
  end if;
  perform net.http_post(
    url := v_url,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', v_secret),
    timeout_milliseconds := 20000
  );
end;
$function$;

-- ===========================================================================
-- TRIGGERS
-- ===========================================================================

create trigger trigger_categorias_updated before update on public.categorias
  for each row execute function public.update_updated_at();
create trigger trigger_ingresos_updated before update on public.ingresos
  for each row execute function public.update_updated_at();
create trigger trigger_gastos_fijos_updated before update on public.gastos_fijos
  for each row execute function public.update_updated_at();
create trigger trigger_gastos_updated before update on public.gastos
  for each row execute function public.update_updated_at();
create trigger trigger_integraciones_updated before update on public.integraciones
  for each row execute function public.update_updated_at();

-- ===========================================================================
-- GRANTS (seguridad)
-- ===========================================================================
-- Las funciones de Vault y el disparador del cron solo deben ejecutarse con
-- service_role (o postgres, como hace pg_cron), nunca desde el cliente público.

revoke execute on function public.guardar_secreto(text, text) from public, anon, authenticated;
grant execute on function public.guardar_secreto(text, text) to service_role;

revoke execute on function public.obtener_secreto(text) from public, anon, authenticated;
grant execute on function public.obtener_secreto(text) to service_role;

revoke execute on function public.ejecutar_cron_bcp() from public, anon, authenticated;
grant execute on function public.ejecutar_cron_bcp() to service_role;

-- ===========================================================================
-- CRON (requiere pg_cron + pg_net habilitados)
-- ===========================================================================

select cron.schedule(
  'bcp-gastos-cada-15min',
  '*/15 * * * *',
  $$ select public.ejecutar_cron_bcp(); $$
);
