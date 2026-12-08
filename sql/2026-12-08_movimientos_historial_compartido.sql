-- =====================================================================
-- Entradas y Salidas · Historial compartido · 8-dic-2026
--
-- core.historial_movimientos(): devuelve los movimientos registrados por
-- TODOS los usuarios y dispositivos, con nombre de quien registró,
-- nombres de patio, NIV y número de fotos.
-- Solo lo ven quienes tienen acceso al módulo Entradas y Salidas
-- (cualquier nivel: lectura, escritura o admin), igual que la tabla.
-- Es de solo lectura: no cambia ninguna regla de captura ni de Inventario.
-- =====================================================================

create or replace function core.historial_movimientos(
  p_desde  timestamptz default now() - interval '1 day',
  p_hasta  timestamptz default null,
  p_patio  smallint    default null,
  p_tipo   text        default null,
  p_texto  text        default null,
  p_limite integer     default 300
)
returns table (
  id               uuid,
  equipo_id        uuid,
  niv              text,
  placa            text,
  tipo_equipo      text,
  tipo_mov         text,
  fecha            timestamptz,
  creado_en        timestamptz,
  patio_id         smallint,
  patio            text,
  patio_destino_id smallint,
  patio_destino    text,
  origen_tipo      text,
  origen_nombre    text,
  destino_tipo     text,
  destino_nombre   text,
  motivo_entrada   text,
  operador         text,
  placas_tractor   text,
  carta_porte      text,
  condicion        text,
  adicionales      jsonb,
  obs              text,
  registrado_por   uuid,
  registrado_nombre text,
  fotos            integer
)
language plpgsql stable security definer
set search_path to 'core', 'public'
as $$
declare
  q text := nullif(upper(btrim(coalesce(p_texto,''))), '');
begin
  if core.nivel_modulo('movimientos') is null then
    raise exception 'Sin acceso al módulo Entradas y Salidas' using errcode = '42501';
  end if;

  return query
  select m.id, m.equipo_id, e.niv::text, e.placa::text, t.nombre::text,
         m.tipo_mov, m.fecha, m.creado_en,
         m.patio_id, p.nombre::text, m.patio_destino_id, pd.nombre::text,
         m.origen_tipo, m.origen_nombre, m.destino_tipo, m.destino_nombre,
         m.motivo_entrada, m.operador, m.placas_tractor, m.carta_porte, m.condicion,
         coalesce(m.adicionales, '[]'::jsonb), m.obs,
         m.registrado_por, coalesce(pf.nombre, pf.correo, '—')::text,
         (select count(*)::int from core.fotos f
           where f.modulo_origen = 'movimientos' and f.etapa::text = m.id::text)
  from core.movimientos m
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
         or upper(coalesce(pf.nombre,''))        like '%'||q||'%')
  order by m.fecha desc
  limit least(greatest(coalesce(p_limite,300),1), 1000);
end $$;

revoke all on function core.historial_movimientos(timestamptz,timestamptz,smallint,text,text,integer) from public, anon;
grant execute on function core.historial_movimientos(timestamptz,timestamptz,smallint,text,text,integer) to authenticated;

comment on function core.historial_movimientos(timestamptz,timestamptz,smallint,text,text,integer) is
  'Historial compartido de Entradas y Salidas (todos los usuarios y dispositivos). Requiere acceso al módulo movimientos.';

-- Fotos de un movimiento (para verlas desde cualquier dispositivo)
create or replace function core.fotos_movimiento(p_mov uuid)
returns table (id uuid, angulo text, ruta_storage text, tomada_en timestamptz)
language plpgsql stable security definer
set search_path to 'core', 'public'
as $$
begin
  if core.nivel_modulo('movimientos') is null then
    raise exception 'Sin acceso al módulo Entradas y Salidas' using errcode = '42501';
  end if;
  return query
  select f.id, f.angulo::text, f.ruta_storage::text, f.tomada_en
  from core.fotos f
  where f.modulo_origen = 'movimientos' and f.etapa::text = p_mov::text
  order by f.tomada_en;
end $$;

revoke all on function core.fotos_movimiento(uuid) from public, anon;
grant execute on function core.fotos_movimiento(uuid) to authenticated;
