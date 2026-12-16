-- =====================================================================
-- Entradas y Salidas · Cambios de llantas entre equipos · 16-dic-2026
--
-- Registra cuando en patio se pasan llantas de un equipo (el que DA) a
-- otro (el que RECIBE), con el detalle de cada llanta.
--   * core.cambios_llantas: un registro por cambio (llantas en jsonb).
--   * El equipo que da puede quedar "pendiente de reponer llantas" hasta
--     que alguien marque que ya se le repusieron.
--   * Cada cambio deja un evento en core.eventos_equipo para los dos
--     equipos (historial común de la plataforma).
--   * core.historial_llantas(): lista de cambios con NIV, patio y quién.
--   * core.llantas_pendientes(): equipos que siguen pendientes de reponer.
--   * core.reponer_llantas(): marca como repuestas las de un cambio.
-- No toca Inventario ni ninguna regla de entradas/salidas existente.
-- Deshacer: drop function core.reponer_llantas(uuid,text),
--   core.llantas_pendientes(), core.historial_llantas(timestamptz,smallint,text,uuid,integer);
--   drop table core.cambios_llantas;
-- =====================================================================

create table if not exists core.cambios_llantas (
  id                 uuid primary key default gen_random_uuid(),
  fecha              timestamptz not null default now(),
  patio_id           smallint references core.patios(id),
  equipo_da_id       uuid not null references core.equipos(id) on delete cascade,
  equipo_recibe_id   uuid not null references core.equipos(id) on delete cascade,
  motivo             text,
  -- [{posicion_da, posicion_recibe, marca, medida, serie, dot, profundidad_mm,
  --   retirada: {destino:'DONANTE'|'DESECHO'|'ALMACEN', marca, medida, serie, dot, condicion}}]
  llantas            jsonb not null default '[]'::jsonb,
  cantidad           smallint generated always as (jsonb_array_length(llantas)::smallint) stored,
  obs                text,
  pendiente_reponer  boolean not null default true,
  repuesto_en        timestamptz,
  repuesto_por       uuid references core.perfiles(id),
  repuesto_nota      text,
  gps_lat            double precision,
  gps_lng            double precision,
  registrado_por     uuid references core.perfiles(id) default auth.uid(),
  creado_en          timestamptz not null default now(),
  constraint cambios_llantas_distintos check (equipo_da_id <> equipo_recibe_id),
  constraint cambios_llantas_con_llantas check (jsonb_typeof(llantas)='array' and jsonb_array_length(llantas) > 0)
);
create index if not exists cambios_llantas_da_idx     on core.cambios_llantas(equipo_da_id);
create index if not exists cambios_llantas_recibe_idx on core.cambios_llantas(equipo_recibe_id);
create index if not exists cambios_llantas_fecha_idx  on core.cambios_llantas(fecha desc);
create index if not exists cambios_llantas_pend_idx   on core.cambios_llantas(equipo_da_id) where pendiente_reponer and repuesto_en is null;

alter table core.cambios_llantas enable row level security;

drop policy if exists llantas_select on core.cambios_llantas;
create policy llantas_select on core.cambios_llantas for select to authenticated
  using ((select core.es_usuario_activo()));

drop policy if exists llantas_insert on core.cambios_llantas;
create policy llantas_insert on core.cambios_llantas for insert to authenticated
  with check (core.puede_escribir('movimientos') and registrado_por = (select auth.uid()));

-- La corrección / reposición se hace por core.reponer_llantas(); no hay update ni delete directo.

grant select, insert on core.cambios_llantas to authenticated;

-- ---------------------------------------------------------------------
-- Evento en el historial común de cada equipo
-- ---------------------------------------------------------------------
create or replace function core.tg_cambio_llantas_evento()
returns trigger language plpgsql security definer
set search_path to 'core','public' as $$
declare
  n_da text; n_rec text;
begin
  select niv into n_da  from core.equipos where id = new.equipo_da_id;
  select niv into n_rec from core.equipos where id = new.equipo_recibe_id;
  insert into core.eventos_equipo(equipo_id, modulo, tipo, descripcion, datos, patio_id, registrado_por, ocurrido_en)
  values
   (new.equipo_da_id, 'movimientos', 'cambio_llantas_da',
    format('Dio %s llanta(s) a %s', new.cantidad, n_rec),
    jsonb_build_object('cambio_id', new.id, 'otro_equipo_id', new.equipo_recibe_id, 'otro_niv', n_rec,
                       'cantidad', new.cantidad, 'pendiente_reponer', new.pendiente_reponer, 'motivo', new.motivo),
    new.patio_id, new.registrado_por, new.fecha),
   (new.equipo_recibe_id, 'movimientos', 'cambio_llantas_recibe',
    format('Recibió %s llanta(s) de %s', new.cantidad, n_da),
    jsonb_build_object('cambio_id', new.id, 'otro_equipo_id', new.equipo_da_id, 'otro_niv', n_da,
                       'cantidad', new.cantidad, 'motivo', new.motivo),
    new.patio_id, new.registrado_por, new.fecha);
  return new;
end $$;

drop trigger if exists cambio_llantas_evento on core.cambios_llantas;
create trigger cambio_llantas_evento after insert on core.cambios_llantas
  for each row execute function core.tg_cambio_llantas_evento();

-- ---------------------------------------------------------------------
-- Historial de cambios (Entradas y Salidas, Inventario, Operaciones)
--   p_niv: filtra los cambios donde el equipo dio o recibió (por NIV,
--   así sirve también desde Inventario, que tiene sus propios ids).
-- ---------------------------------------------------------------------
create or replace function core.historial_llantas(
  p_desde  timestamptz default null,
  p_patio  smallint    default null,
  p_texto  text        default null,
  p_equipo uuid        default null,
  p_limite integer     default 300
)
returns table (
  id uuid, fecha timestamptz, patio_id smallint, patio text,
  equipo_da_id uuid, niv_da text, tipo_da text,
  equipo_recibe_id uuid, niv_recibe text, tipo_recibe text,
  motivo text, llantas jsonb, cantidad smallint, obs text,
  pendiente boolean, repuesto_en timestamptz, repuesto_nombre text, repuesto_nota text,
  registrado_por uuid, registrado_nombre text, fotos integer
)
language plpgsql stable security definer
set search_path to 'core','public' as $$
declare
  q text := nullif(upper(btrim(coalesce(p_texto,''))), '');
begin
  if not core.es_usuario_activo() then
    raise exception 'Sin acceso' using errcode = '42501';
  end if;
  return query
  select c.id, c.fecha, c.patio_id, p.nombre::text,
         c.equipo_da_id, ed.niv::text, td.nombre::text,
         c.equipo_recibe_id, er.niv::text, tr.nombre::text,
         c.motivo, c.llantas, c.cantidad, c.obs,
         (c.pendiente_reponer and c.repuesto_en is null),
         c.repuesto_en, coalesce(pr.nombre, pr.correo)::text, c.repuesto_nota,
         c.registrado_por, coalesce(pf.nombre, pf.correo, '—')::text,
         (select count(*)::int from core.fotos f where f.modulo_origen='movimientos' and f.etapa::text = c.id::text)
  from core.cambios_llantas c
  join core.equipos ed on ed.id = c.equipo_da_id
  join core.equipos er on er.id = c.equipo_recibe_id
  left join core.tipos_equipo td on td.id = ed.tipo_id
  left join core.tipos_equipo tr on tr.id = er.tipo_id
  left join core.patios   p  on p.id  = c.patio_id
  left join core.perfiles pf on pf.id = c.registrado_por
  left join core.perfiles pr on pr.id = c.repuesto_por
  where (p_desde  is null or c.fecha >= p_desde)
    and (p_patio  is null or c.patio_id = p_patio)
    and (p_equipo is null or c.equipo_da_id = p_equipo or c.equipo_recibe_id = p_equipo)
    and (q is null
         or upper(ed.niv::text) like '%'||q||'%'
         or upper(er.niv::text) like '%'||q||'%'
         or upper(c.llantas::text) like '%'||q||'%'
         or upper(coalesce(pf.nombre::text,'')) like '%'||q||'%')
  order by c.fecha desc
  limit least(greatest(coalesce(p_limite,300),1),1000);
end $$;

-- ---------------------------------------------------------------------
-- Equipos pendientes de reponer llantas (aviso en salidas, Inventario,
-- Operaciones y Levantamiento)
-- ---------------------------------------------------------------------
create or replace function core.llantas_pendientes()
returns table (cambio_id uuid, equipo_id uuid, niv text, cantidad smallint, fecha timestamptz,
               patio text, niv_recibe text, registrado_nombre text)
language sql stable security definer
set search_path to 'core','public' as $$
  select c.id, c.equipo_da_id, ed.niv::text, c.cantidad, c.fecha, p.nombre::text, er.niv::text,
         coalesce(pf.nombre, pf.correo, '—')::text
  from core.cambios_llantas c
  join core.equipos ed on ed.id = c.equipo_da_id
  join core.equipos er on er.id = c.equipo_recibe_id
  left join core.patios   p  on p.id  = c.patio_id
  left join core.perfiles pf on pf.id = c.registrado_por
  where c.pendiente_reponer and c.repuesto_en is null
    and core.es_usuario_activo()
  order by c.fecha;
$$;

-- ---------------------------------------------------------------------
-- Marcar como repuestas las llantas de un cambio
-- (Entradas y Salidas escritura, u Operaciones escritura)
-- ---------------------------------------------------------------------
create or replace function core.reponer_llantas(p_cambio uuid, p_nota text default null)
returns void language plpgsql security definer
set search_path to 'core','public' as $$
declare c core.cambios_llantas;
begin
  if not (core.puede_escribir('movimientos') or core.puede_escribir('operaciones')) then
    raise exception 'Sin permiso para marcar llantas repuestas' using errcode = '42501';
  end if;
  update core.cambios_llantas
     set repuesto_en = now(), repuesto_por = auth.uid(), repuesto_nota = nullif(btrim(coalesce(p_nota,'')),'')
   where id = p_cambio and repuesto_en is null
  returning * into c;
  if c.id is null then return; end if;
  insert into core.eventos_equipo(equipo_id, modulo, tipo, descripcion, datos, patio_id, registrado_por, ocurrido_en)
  values (c.equipo_da_id, 'movimientos', 'llantas_repuestas',
          format('Se repusieron %s llanta(s)', c.cantidad),
          jsonb_build_object('cambio_id', c.id, 'nota', c.repuesto_nota), c.patio_id, auth.uid(), now());
end $$;

revoke all on function core.historial_llantas(timestamptz,smallint,text,uuid,integer) from public, anon;
revoke all on function core.llantas_pendientes() from public, anon;
revoke all on function core.reponer_llantas(uuid,text) from public, anon;
grant execute on function core.historial_llantas(timestamptz,smallint,text,uuid,integer) to authenticated;
grant execute on function core.llantas_pendientes() to authenticated;
grant execute on function core.reponer_llantas(uuid,text) to authenticated;
