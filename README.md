# AppFinanzas

Aplicación personal de finanzas (monousuario, sin autenticación) construida con Next.js y Supabase. Incluye captura **automática** de gastos de tarjetas de crédito/débito BCP y Yape a partir de los correos de confirmación, mediante IMAP + un parser tolerante a los formatos reales de BCP.

> ⚠️ **Aviso de seguridad**: es una app monousuario con políticas RLS abiertas (`Allow all`). No la despliegues con datos reales hacia un entorno público.

## Stack

- **Next.js 16** (App Router, Server Actions, TypeScript)
- **Supabase** (Postgres, RLS, Vault para secretos, `pg_cron` + `pg_net` para el disparador de captura)
- **IMAP** (`imapflow`) + `mailparser` para leer la bandeja de Gmail
- **Vercel** para el deploy

## Características

- Dashboard con gráficos (por categoría, tipo y tendencia mensual)
- Gastos, gastos fijos (frecuencia semanal/quincenal/mensual), ingresos y categorías
- **Captura automática BCP/Yape**: el parser clasifica cada correo (`src/lib/gmail/parser.ts`) en gasto, ingreso u omitido (transferencias internas, recordatorios, yapeos recibidos), con dedup por `message_id` y tabla de auditoría
- Credenciales IMAP guardadas en el Vault de Supabase (nunca en el repo)

## Estructura

```
src/
  app/                  # páginas (dashboard, gastos, gastos-fijos, ingresos, categorías)
  components/           # UI + gráficos (recharts)
  lib/
    actions/            # server actions (CRUD)
    gmail/              # parser.ts, process.ts (captura), imap.ts, vault.ts
    supabase/           # clientes (browser, server, service_role)
  store/                # estado de UI (zustand)
  types/ utils/         # tipos y formateadores
supabase/migrations/    # esquema completo y reproducible
```

## Setup

Requisitos: Node 20+, un proyecto en [Supabase](https://supabase.com) y, para la captura, una cuenta de Gmail con una [app password](https://support.google.com/accounts/answer/185833).

1. **Clonar e instalar**

   ```bash
   npm install
   ```

2. **Base de datos**

   Habilita en el Dashboard las extensiones `pg_cron`, `pg_net`, `pgcrypto` y `supabase_vault` (Vault). Luego aplica el esquema:

   ```bash
   npm i -g supabase
   supabase login
   supabase link --project-ref TU_PROJECT_REF
   supabase db push
   ```

   El esquema crea las tablas, políticas RLS, funciones (`ejecutar_cron_bcp`, `guardar_secreto`, `obtener_secreto`), triggers y el job de cron que llama al endpoint cada 15 minutos.

3. **Variables de entorno**

   ```bash
   cp .env.example .env.local
   ```

   Completa `NEXT_PUBLIC_SUPABASE_URL`, `NEXT_PUBLIC_SUPABASE_ANON_KEY` y `SUPABASE_SERVICE_ROLE_KEY` desde *Project Settings → API* de Supabase. Genera un valor aleatorio para `CRON_SECRET`.

4. **Credenciales de Gmail (para la captura)**

   Con `SUPABASE_SERVICE_ROLE_KEY` configurada, ejecuta (una sola vez) desde la consola de Supabase o un script con el service role:

   ```sql
   select public.guardar_secreto('gmail_imap_user', 'tu.correo@gmail.com');
   select public.guardar_secreto('gmail_imap_app_password', 'TU_APP_PASSWORD');
   ```

   Estas funciones solo son ejecutables con `service_role`, nunca desde el cliente público.

5. **Endpoint de cron**

   El job `bcp-gastos-cada-15min` de `pg_cron` llama a `ejecutar_cron_bcp()`, que hace un `POST` a la URL guardada en el Vault con clave `cron_bcp_url` y envía `x-cron-secret` como cabecera. En el despliegue de producción ese `POST` aterriza en el endpoint `/api/cron/bcp-gastos`, que lee los correos vía IMAP, los parsea y registra los gastos en `gastos_automaticos`.

   > **Nota sobre esta copia compartida**: por saneamiento, este repositorio no incluye el endpoint `/api/cron/bcp-gastos` ni la página de revisión `/gastos-pendientes` (ambos viven en el despliegue privado). El módulo de captura completo (`src/lib/gmail/*`: parser, process, imap, vault) sí está incluido y se puede reconectar creando un endpoint que llame a `procesarCorreosBcp()`.

6. **Correr**

   ```bash
   npm run dev
   ```

## Deploy en Vercel

Conecta el repositorio en Vercel y configura las variables de entorno del paso 3 (más `CRON_SECRET`). No subas `.env.local` al repo: está en `.gitignore`.

## Flujo de captura (arquitectura en producción)

```
pg_cron (cada 15 min) → ejecutar_cron_bcp() → POST /api/cron/bcp-gastos
  → IMAP (Gmail) → parser.ts → gastos_automaticos (pendiente) + correos_procesados (dedup)
```

Cada correo se marca como `gasto`, `ingreso`, `no_parseable`, `error` u `omitido`; los duplicados se ignoran por `message_id`.
