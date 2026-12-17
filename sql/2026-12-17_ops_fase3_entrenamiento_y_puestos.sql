-- =====================================================================
-- Operaciones unificada · Fase 3 · 17-dic-2026
--
-- A) MODO ENTRENAMIENTO también en Caseta (Entradas y Salidas)
--    Gestión, Patio y Taller ya tenían "modo prueba" (operaciones.modo_prueba,
--    columna es_prueba). Ahora la Caseta también:
--    * core.movimientos y core.cambios_llantas reciben la columna es_prueba
--      (la manda la app al capturar; si no viene, vale el modo de quien sube).
--    * Un movimiento o cambio de llantas de entrenamiento NO entra a esas
--      tablas: se desvía a core.registros_prueba (trigger BEFORE que regresa
--      NULL). Así no corre ningún trigger que toque Inventario, ubicación,
--      entregas, devoluciones, historial del equipo, mapa ni REPUVE.
--    * Las fotos de esos registros tampoco entran a core.fotos.
--    * En entrenamiento, la salida se bloquea si la unidad tiene una orden
--      abierta (real o de práctica), igual que en la vida real.
--    * El historial de Caseta muestra los registros de práctica (marcados
--      [PRÁCTICA]) solo a quien está en modo entrenamiento.
--    * Cualquiera con acceso a Operaciones, Taller o Entradas y Salidas puede
--      prender el modo entrenamiento.
--    * operaciones.borrar_entrenamiento() borra la práctica de quien la llama
--      (o de todos, si es administrador).
-- B) PUESTOS DEL TALLER (mecánico, eléctrico, carrocero, soldador, pintor)
--    * operaciones.puestos (catálogo editable en Configuración).
--    * operaciones.personal_puestos: qué puestos tiene cada persona.
--    * operaciones.orden_tareas.puesto: qué puesto hace cada tarea.
--    * personal() regresa los puestos; tarea_guardar() recibe p_puesto;
--      v_tareas y orden_para_taller() regresan el puesto.
--
-- Deshacer (en este orden):
--   drop trigger if exists a_prueba_desvio on core.movimientos;
--   drop trigger if exists a_prueba_desvio on core.cambios_llantas;
--   drop trigger if exists a_prueba_desvio on core.fotos;
--   drop function if exists core.tg_movimiento_prueba(), core.tg_llantas_prueba(), core.tg_foto_prueba();
--   (historial_movimientos y cambiar_modo_prueba: volver a la versión anterior)
--   alter table core.movimientos drop column es_prueba; alter table core.cambios_llantas drop column es_prueba;
--   drop table core.registros_prueba;
--   (puestos) drop table operaciones.personal_puestos; alter table operaciones.orden_tareas drop column puesto;
--   drop table operaciones.puestos;
-- =====================================================================

-- ============================ A) ENTRENAMIENTO ============================
alter table core.movimientos     add column if not exists es_prueba boolean;
alter table core.cambios_llantas add column if not exists es_prueba boolean;

create table if not exists core.registros_prueba(
  id             uuid primary key,
  tipo           text not null check (tipo in ('movimiento','llantas')),
  equipo_id      uuid,
  registrado_por uuid,
  creado_en      timestamptz not null default now(),
  fila           jsonb not null
);
create index if not exists registros_prueba_por on core.registros_prueba(registrado_por, creado_en desc);
alter table core.registros_prueba enable row level security;   -- solo por funciones
revoke all on core.registros_prueba from anon, authenticated;

create or replace function core.tg_movimiento_prueba()
returns trigger language plpgsql security definer
set search_path to 'core','operaciones','public' as $$
declare v_folio text;
begin
  if not coalesce(new.es_prueba, operaciones.en_prueba()) then
    new.es_prueba := false;
    return new;
  end if;
  -- práctica: la salida se bloquea igual que en la vida real
  if new.tipo_mov = 'salida' and coalesce(new.destino_tipo,'') <> 'Taller' then
    select case when o.es_prueba then 'PRUEBA-' else 'OT-' end || lpad(o.folio::text,4,'0') into v_folio
      from operaciones.ordenes o
     where o.equipo_id = new.equipo_id and o.estatus not in ('entregada','cancelada') limit 1;
    if v_folio is not null then
      raise exception 'Salida bloqueada (entrenamiento): el equipo tiene la orden % abierta. Solo puede salir a Taller.', v_folio;
    end if;
  end if;
  new.es_prueba := true;
  insert into core.registros_prueba(id, tipo, equipo_id, registrado_por, fila)
  values (new.id, 'movimiento', new.equipo_id, coalesce(new.registrado_por, auth.uid()), to_jsonb(new))
  on conflict (id) do update set fila = excluded.fila;
  return null;   -- no entra a core.movimientos: no toca Inventario ni nada más
end $$;

drop trigger if exists a_prueba_desvio on core.movimientos;
create trigger a_prueba_desvio before insert on core.movimientos
  for each row execute function core.tg_movimiento_prueba();

create or replace function core.tg_llantas_prueba()
returns trigger language plpgsql security definer
set search_path to 'core','operaciones','public' as $$
begin
  if not coalesce(new.es_prueba, operaciones.en_prueba()) then
    new.es_prueba := false;
    return new;
  end if;
  new.es_prueba := true;
  insert into core.registros_prueba(id, tipo, equipo_id, registrado_por, fila)
  values (new.id, 'llantas', new.equipo_recibe_id, coalesce(new.registrado_por, auth.uid()), to_jsonb(new))
  on conflict (id) do update set fila = excluded.fila;
  return null;
end $$;

drop trigger if exists a_prueba_desvio on core.cambios_llantas;
create trigger a_prueba_desvio before insert on core.cambios_llantas
  for each row execute function core.tg_llantas_prueba();

-- fotos de un movimiento o cambio de llantas de práctica: no se guardan
create or replace function core.tg_foto_prueba()
returns trigger language plpgsql security definer
set search_path to 'core','public' as $$
begin
  if new.modulo_origen = 'movimientos'
     and exists (select 1 from core.registros_prueba r where r.id::text = new.etapa::text) then
    return null;
  end if;
  return new;
end $$;

drop trigger if exists a_prueba_desvio on core.fotos;
create trigger a_prueba_desvio before insert on core.fotos
  for each row execute function core.tg_foto_prueba();

-- cualquiera con Operaciones, Taller o Entradas y Salidas puede entrenar
create or replace function operaciones.cambiar_modo_prueba(p_activo boolean)
returns boolean language plpgsql security definer
set search_path to 'operaciones','core','public' as $$
begin
  if not (core.puede_leer('operaciones') or core.puede_leer('taller') or core.puede_leer('movimientos')) then
    raise exception 'Sin acceso';
  end if;
  if p_activo then insert into operaciones.modo_prueba(perfil_id) values (auth.uid()) on conflict do nothing;
  else delete from operaciones.modo_prueba where perfil_id = auth.uid(); end if;
  return p_activo;
end $$;

-- borra la práctica de quien la llama (o de todos, si es administrador)
create or replace function operaciones.borrar_entrenamiento(p_todas boolean default false)
returns jsonb language plpgsql security definer
set search_path to 'operaciones','core','public' as $$
declare v_o int := 0; v_r int := 0; v_c int := 0; v_rutas text[] := '{}';
begin
  if p_todas and not core.es_admin() then raise exception 'Solo un administrador borra la práctica de todos'; end if;
  if core.puede_escribir('operaciones') or operaciones.mi_nivel_autorizacion() is not null then
    select ordenes, revisiones, rutas into v_o, v_r, v_rutas from operaciones.borrar_pruebas(p_todas);
    delete from operaciones.asignaciones where es_prueba and (p_todas or asignada_por = auth.uid() or responsable_id = auth.uid());
  end if;
  delete from core.registros_prueba where p_todas or registrado_por = auth.uid();
  get diagnostics v_c = row_count;
  return jsonb_build_object('ordenes', v_o, 'revisiones', v_r, 'caseta', v_c, 'rutas', to_jsonb(coalesce(v_rutas, '{}')));
end $$;
grant execute on function operaciones.borrar_entrenamiento(boolean) to authenticated;

-- historial de Caseta: la práctica solo la ve quien está entrenando
create or replace function core.historial_movimientos(p_desde timestamp with time zone DEFAULT (now() - '1 day'::interval), p_hasta timestamp with time zone DEFAULT NULL::timestamp with time zone, p_patio smallint DEFAULT NULL::smallint, p_tipo text DEFAULT NULL::text, p_texto text DEFAULT NULL::text, p_limite integer DEFAULT 300)
 RETURNS TABLE(id uuid, equipo_id uuid, niv text, placa text, tipo_equipo text, tipo_mov text, fecha timestamp with time zone, creado_en timestamp with time zone, patio_id smallint, patio text, patio_destino_id smallint, patio_destino text, origen_tipo text, origen_nombre text, destino_tipo text, destino_nombre text, motivo_entrada text, operador text, placas_tractor text, carta_porte text, condicion text, adicionales jsonb, obs text, registrado_por uuid, registrado_nombre text, fotos integer)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'core', 'public'
AS $function$
declare
  q text := nullif(upper(btrim(coalesce(p_texto,''))), '');
  v_prueba boolean := operaciones.en_prueba();
begin
  if core.nivel_modulo('movimientos') is null then
    raise exception 'Sin acceso al módulo Entradas y Salidas' using errcode = '42501';
  end if;

  return query
  with todos as (
    select mm.id, mm.equipo_id, mm.tipo_mov, mm.fecha, mm.creado_en, mm.patio_id, mm.patio_destino_id,
           mm.origen_tipo, mm.origen_nombre, mm.destino_tipo, mm.destino_nombre, mm.motivo_entrada,
           mm.operador, mm.placas_tractor, mm.carta_porte, mm.condicion, mm.adicionales, mm.obs,
           mm.registrado_por, false as practica
    from core.movimientos mm
    union all
    select x.id, x.equipo_id, x.tipo_mov, x.fecha, x.creado_en, x.patio_id, x.patio_destino_id,
           x.origen_tipo, x.origen_nombre, x.destino_tipo, x.destino_nombre, x.motivo_entrada,
           x.operador, x.placas_tractor, x.carta_porte, x.condicion, x.adicionales, x.obs,
           x.registrado_por, true
    from core.registros_prueba rp,
         lateral jsonb_populate_record(null::core.movimientos, rp.fila) x
    where v_prueba and rp.tipo = 'movimiento'
  )
  select m.id, m.equipo_id, e.niv::text, e.placa::text, t.nombre::text,
         m.tipo_mov, m.fecha, m.creado_en,
         m.patio_id, p.nombre::text, m.patio_destino_id, pd.nombre::text,
         m.origen_tipo, m.origen_nombre, m.destino_tipo, m.destino_nombre,
         m.motivo_entrada, m.operador, m.placas_tractor, m.carta_porte, m.condicion,
         coalesce(m.adicionales, '[]'::jsonb),
         case when m.practica then '[PRÁCTICA] ' || coalesce(m.obs, '') else m.obs end,
         m.registrado_por, coalesce(pf.nombre::text, pf.correo::text, '—'),
         (select count(*)::int from core.fotos f
           where f.modulo_origen = 'movimientos' and f.etapa::text = m.id::text)
  from todos m
  left join core.equipos      e  on e.id  = m.equipo_id
  left join core.tipos_equipo t  on t.id  = e.tipo_id
  left join core.patios       p  on p.id  = m.patio_id
  left join core.patios       pd on pd.id = m.patio_destino_id
  left join core.perfiles     pf on pf.id = m.registrado_por
  where m.tipo_mov in ('entrada','salida','traspaso')
    and (p_desde is null or m.fecha >= p_desde)
    and (p_hasta is null or m.fecha <  p_hasta)
    and (p_patio is null or m.patio_id = p_patio or m.patio_destino_id = p_patio)
    and (p_tipo  is null or m.tipo_mov = p_tipo)
    and (q is null
         or upper(coalesce(e.niv,''))            like '%'||q||'%'
         or upper(coalesce(e.placa,''))          like '%'||q||'%'
         or upper(coalesce(m.origen_nombre,''))  like '%'||q||'%'
         or upper(coalesce(m.destino_nombre,'')) like '%'||q||'%'
         or upper(coalesce(m.operador,''))       like '%'||q||'%'
         or upper(coalesce(pf.nombre::text,''))  like '%'||q||'%')
  order by m.fecha desc
  limit least(greatest(coalesce(p_limite,300),1), 1000);
end $function$;

-- ============================ B) PUESTOS DEL TALLER ============================
create table if not exists operaciones.puestos(
  clave  text primary key,
  nombre text not null check (length(trim(nombre)) > 0),
  orden  smallint not null default 100,
  activo boolean not null default true
);
insert into operaciones.puestos(clave, nombre, orden) values
  ('mecanico','Mecánico',1), ('electrico','Eléctrico',2), ('carrocero','Carrocero',3),
  ('soldador','Soldador',4), ('pintor','Pintor',5)
on conflict (clave) do nothing;

create table if not exists operaciones.personal_puestos(
  perfil_id uuid not null references core.perfiles(id) on delete cascade,
  puesto    text not null references operaciones.puestos(clave) on update cascade,
  primary key (perfil_id, puesto)
);

alter table operaciones.orden_tareas add column if not exists puesto text references operaciones.puestos(clave) on update cascade;

alter table operaciones.puestos enable row level security;
alter table operaciones.personal_puestos enable row level security;
drop policy if exists leer on operaciones.puestos;
create policy leer on operaciones.puestos for select to authenticated using (core.puede_leer('operaciones') or core.puede_leer('taller'));
drop policy if exists configurar on operaciones.puestos;
create policy configurar on operaciones.puestos for all to authenticated using (operaciones.puede_configurar()) with check (operaciones.puede_configurar());
drop policy if exists leer on operaciones.personal_puestos;
create policy leer on operaciones.personal_puestos for select to authenticated using (core.puede_leer('operaciones') or core.puede_leer('taller'));
drop policy if exists configurar on operaciones.personal_puestos;
create policy configurar on operaciones.personal_puestos for all to authenticated
  using (operaciones.puede_configurar() or operaciones.es_encargado_taller())
  with check (operaciones.puede_configurar() or operaciones.es_encargado_taller());
grant select, insert, update, delete on operaciones.puestos, operaciones.personal_puestos to authenticated;

-- personal(): ahora con sus puestos del taller (incluye a quien tenga puesto aunque no tenga rol)
drop function if exists operaciones.personal();
create function operaciones.personal()
returns table(id uuid, nombre text, puesto text, roles text[], nivel_autorizacion text, autorizador_activo boolean, puestos text[])
language sql stable security definer set search_path to 'operaciones','core','public' as $$
  select p.id, p.nombre, p.puesto,
         array_agg(distinct pr.rol) filter (where pr.rol is not null),
         a.nivel, a.activo,
         coalesce((select array_agg(pp.puesto order by pu.orden) from operaciones.personal_puestos pp
                    join operaciones.puestos pu on pu.clave = pp.puesto where pp.perfil_id = p.id), '{}')
  from core.perfiles p
  left join core.perfil_roles pr on pr.perfil_id = p.id
  left join operaciones.autorizadores a on a.perfil_id = p.id
  where (core.puede_leer('operaciones') or core.puede_leer('taller')) and p.activo
    and (a.perfil_id is not null or pr.rol in ('operaciones','taller','admin','mecanico')
         or exists (select 1 from operaciones.personal_puestos pp where pp.perfil_id = p.id))
  group by p.id, p.nombre, p.puesto, a.nivel, a.activo
  order by p.nombre
$$;
grant execute on function operaciones.personal() to authenticated;

-- tarea_guardar(): con puesto
drop function if exists operaciones.tarea_guardar(uuid, uuid, text, uuid, numeric);
create function operaciones.tarea_guardar(
  p_id uuid, p_orden uuid, p_descripcion text, p_mecanico uuid default null, p_horas numeric default null, p_puesto text default null
) returns uuid
language plpgsql security definer set search_path to 'operaciones','core','public' as $$
declare o operaciones.ordenes; v_id uuid; v_pos smallint; v_ant operaciones.orden_tareas;
begin
  if not operaciones.es_encargado_taller() then raise exception 'Solo el encargado del taller u Operaciones arma las tareas'; end if;
  if coalesce(trim(p_descripcion),'') = '' then raise exception 'Escribe la tarea'; end if;
  if p_mecanico is not null and not exists (select 1 from core.perfiles where id = p_mecanico and activo) then
    raise exception 'La persona asignada no existe o está inactiva';
  end if;
  if p_puesto is not null and not exists (select 1 from operaciones.puestos where clave = p_puesto) then
    raise exception 'El puesto no existe';
  end if;

  if p_id is null then
    select * into o from operaciones.ordenes where id = p_orden;
    if o.id is null then raise exception 'La orden no existe'; end if;
    if o.estatus in ('entregada','cancelada') then raise exception 'La orden ya está %', o.estatus; end if;
    select coalesce(max(posicion), 0) + 1 into v_pos from operaciones.orden_tareas where orden_id = p_orden;
    insert into operaciones.orden_tareas(orden_id, posicion, descripcion, mecanico_id, horas_estimadas, puesto)
    values (p_orden, v_pos, trim(p_descripcion), p_mecanico, p_horas, p_puesto) returning id into v_id;
    insert into operaciones.bitacora(orden_id, tipo, texto)
    values (p_orden, 'tarea', 'Tarea agregada: ' || trim(p_descripcion)
            || coalesce(' · ' || (select nombre from operaciones.puestos where clave = p_puesto), '')
            || coalesce(' · ' || core.nombre_perfil(p_mecanico), ''));
    return v_id;
  end if;

  select * into v_ant from operaciones.orden_tareas where id = p_id for update;
  if v_ant.id is null then raise exception 'La tarea no existe'; end if;
  update operaciones.orden_tareas set descripcion = trim(p_descripcion), mecanico_id = p_mecanico,
         horas_estimadas = p_horas, puesto = p_puesto, actualizado_en = now()
   where id = p_id;
  if v_ant.mecanico_id is distinct from p_mecanico then
    insert into operaciones.bitacora(orden_id, tipo, texto)
    values (v_ant.orden_id, 'tarea', 'Tarea "' || trim(p_descripcion) || '" asignada a '
            || coalesce(core.nombre_perfil(p_mecanico), 'nadie'));
  end if;
  return p_id;
end $$;
grant execute on function operaciones.tarea_guardar(uuid, uuid, text, uuid, numeric, text) to authenticated;

create or replace view operaciones.v_tareas with (security_invoker = true) as
 SELECT t.id, t.orden_id, t.posicion, t.descripcion, t.mecanico_id, t.horas_estimadas, t.estatus, t.nota,
    t.iniciada_en, t.terminada_en, t.terminada_por, t.creado_por, t.creado_en, t.actualizado_en,
    core.nombre_perfil(t.mecanico_id) AS mecanico,
    core.nombre_perfil(t.terminada_por) AS terminada_por_nombre,
    o.estatus AS estatus_orden,
    o.es_prueba,
    t.puesto,
    (select pu.nombre from operaciones.puestos pu where pu.clave = t.puesto) as puesto_nombre
   FROM operaciones.orden_tareas t
     JOIN operaciones.ordenes o ON o.id = t.orden_id;

create or replace function operaciones.orden_para_taller(p_orden uuid)
returns jsonb language sql stable security definer
set search_path to 'operaciones','core','public' as $function$
  select jsonb_build_object(
    'id', o.id,
    'folio', case when o.es_prueba then 'PRUEBA-' else 'OT-' end || lpad(o.folio::text, 4, '0'),
    'es_prueba', o.es_prueba,
    'niv', e.niv, 'placa', e.placa, 'tipo_equipo', te.nombre, 'marca', m.nombre, 'anio', e.anio,
    'tipo', o.tipo, 'prioridad', o.prioridad, 'estatus', o.estatus,
    'descripcion', o.descripcion,
    'trabajos', coalesce((select jsonb_agg(coalesce(tt.nombre, x) order by tt.orden) from unnest(o.trabajos) x
                           left join operaciones.tipos_trabajo tt on tt.clave = x), '[]'::jsonb),
    'fecha_compromiso', o.fecha_compromiso, 'fecha_requerida', o.fecha_requerida,
    'fecha_inicio', o.fecha_inicio, 'fecha_termino', o.fecha_termino,
    'atrasada', (o.fecha_compromiso is not null and o.fecha_compromiso < current_date
                 and o.estatus not in ('terminada','entregada','cancelada')),
    'linea_id', o.linea_id, 'linea', l.nombre, 'linea_numero', l.numero,
    'taller', t.nombre, 'patio', pa.nombre, 'patio_id', o.patio_id,
    'responsable', coalesce(core.nombre_perfil(o.responsable_id), o.responsable_texto),
    'fotos', (select count(*) from operaciones.orden_fotos f where f.orden_id = o.id)
           + (select count(*) from operaciones.fotos_prueba f where f.orden_id = o.id),
    'tareas', coalesce((select jsonb_agg(jsonb_build_object(
                 'id', ta.id, 'posicion', ta.posicion, 'descripcion', ta.descripcion,
                 'estatus', ta.estatus, 'nota', ta.nota, 'horas', ta.horas_estimadas,
                 'mecanico_id', ta.mecanico_id, 'mecanico', core.nombre_perfil(ta.mecanico_id),
                 'puesto', ta.puesto, 'puesto_nombre', pu.nombre,
                 'iniciada_en', ta.iniciada_en, 'terminada_en', ta.terminada_en) order by ta.posicion)
               from operaciones.orden_tareas ta left join operaciones.puestos pu on pu.clave = ta.puesto
               where ta.orden_id = o.id), '[]'::jsonb)
  )
  from operaciones.ordenes o
  join core.equipos e on e.id = o.equipo_id
  left join core.tipos_equipo te on te.id = e.tipo_id
  left join core.marcas m on m.id = e.marca_id
  left join operaciones.lineas l on l.id = o.linea_id
  left join operaciones.talleres t on t.id = o.taller_id
  left join core.patios pa on pa.id = o.patio_id
  where o.id = p_orden
$function$;

notify pgrst, 'reload schema';
