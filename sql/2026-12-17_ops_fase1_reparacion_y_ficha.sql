-- =====================================================================
-- Operaciones unificada · Fase 1 · 17-dic-2026
--
-- 1) La orden de REPARACIÓN mueve el "Estatus reparación" de Inventario
--    (inventario.tbl_equipos.status_reparacion_id), para que haya una
--    sola verdad:
--        abierta / cotizacion / por_autorizar / autorizada -> SIN REPARAR
--        en_proceso                                        -> EN REPARACION
--        terminada / entregada                             -> LISTO
--        cancelada -> regresa el valor que tenía Inventario antes de la
--                     orden (solo si nadie lo cambió a mano mientras tanto)
--    * Solo órdenes reales (no las de modo prueba) y de tipo reparación.
--    * No toca equipos marcados EN FABRICACION ni PERDIDA TOTAL.
--    * Inventario sigue permitiendo corregir el campo a mano.
--    * Cada cambio deja un evento en core.eventos_equipo (historial común).
-- 2) Ficha única por unidad: operaciones.buscar_unidad(texto) y
--    operaciones.ficha_unidad(equipo) juntan Inventario, movimientos de
--    caseta, inspecciones, órdenes, tareas, llantas e historial.
--    Sin costos ni montos.
--
-- Es aditivo. Deshacer:
--   drop trigger if exists zz_orden_a_inventario on operaciones.ordenes;
--   drop function if exists operaciones.tg_orden_a_inventario();
--   drop function if exists operaciones.ficha_unidad(uuid);
--   drop function if exists operaciones.buscar_unidad(text);
--   alter table operaciones.ordenes drop column if exists inv_reparacion_previo;
-- =====================================================================

alter table operaciones.ordenes add column if not exists inv_reparacion_previo uuid;

create or replace function operaciones.tg_orden_a_inventario()
returns trigger language plpgsql security definer
set search_path to 'operaciones','core','inventario','catalogos','public' as $$
declare
  v_niv text; v_inv uuid; v_actual uuid; v_actual_nom text; v_nuevo_nom text; v_nuevo uuid;
  v_folio text := 'OT-' || lpad(new.folio::text, 4, '0');
begin
  if new.es_prueba or new.tipo <> 'reparacion' then return new; end if;
  if tg_op = 'UPDATE' and new.estatus is not distinct from old.estatus then return new; end if;

  select e.niv into v_niv from core.equipos e where e.id = new.equipo_id;
  select t.id, t.status_reparacion_id into v_inv, v_actual
    from inventario.tbl_equipos t where upper(t.niv::text) = upper(v_niv) limit 1;
  if v_inv is null then return new; end if;   -- equipo que no está en Inventario
  select nombre into v_actual_nom from catalogos.tbl_status_reparacion where id = v_actual;

  if coalesce(v_actual_nom,'') in ('EN FABRICACION','PERDIDA TOTAL') then return new; end if;

  if new.estatus = 'cancelada' then
    -- solo regresa si Inventario sigue con lo que puso la orden
    if v_actual_nom in ('SIN REPARAR','EN REPARACION') then
      v_nuevo := new.inv_reparacion_previo;
      select nombre into v_nuevo_nom from catalogos.tbl_status_reparacion where id = v_nuevo;
    else
      return new;
    end if;
  else
    v_nuevo_nom := case
      when new.estatus in ('abierta','cotizacion','por_autorizar','autorizada') then 'SIN REPARAR'
      when new.estatus = 'en_proceso' then 'EN REPARACION'
      when new.estatus in ('terminada','entregada') then 'LISTO'
    end;
    if v_nuevo_nom is null then return new; end if;
    select id into v_nuevo from catalogos.tbl_status_reparacion where nombre = v_nuevo_nom and activo limit 1;
    if v_nuevo is null then return new; end if;
  end if;

  if tg_op = 'INSERT' then
    update operaciones.ordenes set inv_reparacion_previo = v_actual where id = new.id;
  end if;

  if v_nuevo is distinct from v_actual then
    update inventario.tbl_equipos set status_reparacion_id = v_nuevo where id = v_inv;
    insert into core.eventos_equipo(equipo_id, modulo, tipo, descripcion, datos, patio_id, registrado_por, ocurrido_en)
    values (new.equipo_id, 'operaciones', 'estatus_reparacion',
            v_folio || ': Estatus reparación en Inventario ' || coalesce(v_actual_nom,'(vacío)') || ' → ' || coalesce(v_nuevo_nom,'(vacío)'),
            jsonb_build_object('orden_id', new.id, 'estatus_orden', new.estatus, 'de', v_actual_nom, 'a', v_nuevo_nom),
            new.patio_id, auth.uid(), now());
  end if;
  return new;
end $$;

drop trigger if exists zz_orden_a_inventario on operaciones.ordenes;
create trigger zz_orden_a_inventario
  after insert or update of estatus on operaciones.ordenes
  for each row execute function operaciones.tg_orden_a_inventario();

-- ---------------------------------------------------------------------
-- Ficha única por unidad
-- ---------------------------------------------------------------------
create or replace function operaciones.puede_ver_ficha() returns boolean
language sql stable security definer set search_path to 'core','public' as $$
  select core.es_usuario_activo() and (core.puede_leer('operaciones') or core.puede_leer('movimientos') or core.puede_leer('taller'))
$$;

create or replace function operaciones.buscar_unidad(p_texto text)
returns table(equipo_id uuid, niv text, placa text, tipo text, patio text, estatus_entrega text)
language sql stable security definer
set search_path to 'operaciones','core','inventario','catalogos','public' as $$
  with q as (select upper(regexp_replace(coalesce(p_texto,''), '\s', '', 'g')) t)
  select e.id, e.niv, e.placa, te.nombre, p.nombre, ee.nombre
  from q
  join core.equipos e on length(q.t) >= 4 and (upper(e.niv) like '%' || q.t || '%' or upper(replace(coalesce(e.placa,''),'-','')) = replace(q.t,'-',''))
  left join core.tipos_equipo te on te.id = e.tipo_id
  left join core.patios p on p.id = coalesce(e.patio_fisico_id, e.patio_id)
  left join inventario.tbl_equipos t on upper(t.niv::text) = upper(e.niv)
  left join catalogos.tbl_estatus_entrega ee on ee.id = t.estatus_entrega_id
  where operaciones.puede_ver_ficha() and e.activo
  order by 2 limit 25
$$;

create or replace function operaciones.ficha_unidad(p_equipo uuid)
returns jsonb language plpgsql stable security definer
set search_path to 'operaciones','core','inventario','catalogos','public' as $$
declare e core.equipos; r jsonb;
begin
  if not operaciones.puede_ver_ficha() then raise exception 'No tienes acceso a la ficha de unidades'; end if;
  select * into e from core.equipos where id = p_equipo;
  if e.id is null then raise exception 'La unidad no existe'; end if;

  select jsonb_build_object(
    'equipo', (
      select jsonb_build_object(
        'id', e.id, 'niv', e.niv, 'placa', coalesce(t.placas, e.placa), 'anio', coalesce(t.anio, e.anio),
        'tipo', coalesce(pr.nombre, te.nombre), 'marca', coalesce(ma.nombre, m.nombre),
        'condicion', co.nombre, 'ejes', coalesce(t.num_ejes, e.n_ejes), 'llantas', t.llantas,
        'ubicacion_inventario', ub.nombre, 'patio', pa.nombre, 'patio_fisico', pf.nombre,
        'estatus_entrega', ee.nombre, 'estatus_asignacion', ea.nombre,
        'estatus_reparacion', sr.nombre, 'cliente', coalesce(t.cliente_asignado, e.cliente_actual),
        'comentarios_operaciones', t.comentarios_operaciones,
        'gps_direccion', e.gps_direccion, 'gps_fecha', e.gps_fecha,
        'en_inventario', t.id is not null)
      from (select 1) x
      left join inventario.tbl_equipos t on upper(t.niv::text) = upper(e.niv)
      left join catalogos.tbl_productos pr on pr.id = t.producto_id
      left join catalogos.tbl_marcas ma on ma.id = t.marca_id
      left join catalogos.tbl_condiciones co on co.id = t.condicion_id
      left join catalogos.tbl_ubicaciones ub on ub.id = t.ubicacion_id
      left join catalogos.tbl_estatus_entrega ee on ee.id = t.estatus_entrega_id
      left join catalogos.tbl_estatus_asignacion ea on ea.id = t.estatus_asignacion_id
      left join catalogos.tbl_status_reparacion sr on sr.id = t.status_reparacion_id
      left join core.tipos_equipo te on te.id = e.tipo_id
      left join core.marcas m on m.id = e.marca_id
      left join core.patios pa on pa.id = e.patio_id
      left join core.patios pf on pf.id = e.patio_fisico_id),
    'bloqueo_salida', (
      select jsonb_build_object('orden_id', o.id, 'folio', 'OT-' || lpad(o.folio::text,4,'0'), 'estatus', o.estatus)
      from operaciones.ordenes o
      where o.equipo_id = e.id and not o.es_prueba and o.estatus not in ('entregada','cancelada')
      order by o.creado_en desc limit 1),
    'ordenes', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', o.id, 'folio', 'OT-' || lpad(o.folio::text,4,'0'), 'tipo', o.tipo, 'estatus', o.estatus,
        'descripcion', o.descripcion, 'trabajos', o.trabajos, 'patio', p.nombre,
        'responsable', coalesce(core.nombre_perfil(o.responsable_id), o.responsable_texto),
        'fecha_compromiso', o.fecha_compromiso, 'creado_en', o.creado_en,
        'fecha_termino', o.fecha_termino) order by o.creado_en desc)
      from operaciones.ordenes o left join core.patios p on p.id = o.patio_id
      where o.equipo_id = e.id and not o.es_prueba), '[]'::jsonb),
    'revisiones', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', rv.id, 'creado_en', rv.creado_en, 'resultado', rv.resultado, 'condicion', rv.condicion,
        'motivo', rv.motivo, 'patio', p.nombre, 'por', core.nombre_perfil(rv.creado_por),
        'observaciones', rv.observaciones) order by rv.creado_en desc)
      from operaciones.revisiones rv left join core.patios p on p.id = rv.patio_id
      where rv.equipo_id = e.id and not rv.es_prueba), '[]'::jsonb),
    'tareas', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', a.id, 'titulo', a.titulo, 'estatus', a.estatus, 'responsable', core.nombre_perfil(a.responsable_id),
        'fecha_compromiso', a.fecha_compromiso) order by a.creado_en desc)
      from operaciones.asignaciones a
      where a.equipo_id = e.id and not a.es_prueba and a.estatus <> 'cancelada'), '[]'::jsonb),
    'movimientos', coalesce((
      select jsonb_agg(x order by x->>'fecha' desc) from (
        select jsonb_build_object(
          'id', mv.id, 'tipo', mv.tipo_mov, 'fecha', mv.fecha, 'patio', p.nombre, 'patio_destino', pd.nombre,
          'origen', nullif(concat_ws(' · ', mv.origen_tipo, mv.origen_nombre), ''),
          'destino', nullif(concat_ws(' · ', mv.destino_tipo, mv.destino_nombre), ''),
          'condicion', mv.condicion, 'motivo_entrada', mv.motivo_entrada, 'obs', mv.obs,
          'por', core.nombre_perfil(mv.registrado_por),
          'fotos', (select count(*) from core.fotos f where f.modulo_origen = 'movimientos' and f.etapa = mv.id::text)) x
        from core.movimientos mv
        left join core.patios p on p.id = mv.patio_id
        left join core.patios pd on pd.id = mv.patio_destino_id
        where mv.equipo_id = e.id
        order by mv.fecha desc limit 40) s), '[]'::jsonb),
    'llantas_pendiente', exists (
      select 1 from core.cambios_llantas c where c.equipo_da_id = e.id and c.pendiente_reponer and c.repuesto_en is null),
    'historial', coalesce((
      select jsonb_agg(x order by x->>'en' desc) from (
        select jsonb_build_object('en', ev.ocurrido_en, 'modulo', ev.modulo, 'tipo', ev.tipo,
                                  'texto', ev.descripcion, 'por', core.nombre_perfil(ev.registrado_por)) x
        from core.eventos_equipo ev
        where ev.equipo_id = e.id
          and ev.modulo not in ('gastos','admin')
          and ev.tipo not in ('CARGA_INICIAL','CORRECCION_VENTANA_VERIFICACION')
        order by ev.ocurrido_en desc limit 60) s), '[]'::jsonb),
    'fotos', (select count(*) from core.fotos f where f.equipo_id = e.id)
  ) into r;
  return r;
end $$;

revoke all on function operaciones.tg_orden_a_inventario() from public, anon, authenticated;
revoke all on function operaciones.buscar_unidad(text), operaciones.ficha_unidad(uuid), operaciones.puede_ver_ficha() from public, anon;
grant execute on function operaciones.buscar_unidad(text), operaciones.ficha_unidad(uuid), operaciones.puede_ver_ficha() to authenticated;
