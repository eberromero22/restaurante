-- Modo sin conexión + protección de datos + registro por dispositivo. Se puede ejecutar más de una vez.
-- Ejecutar en Supabase > SQL Editor (pegar completo > Run) ANTES de subir los archivos nuevos.
-- Requiere haber ejecutado antes: actualizar.sql, equipo.sql y zonas.sql (no los vuelvas a ejecutar).

-- 1) Pedidos sin duplicados y con la hora real (lo que se toma sin internet llega después con su hora)
alter table orders add column if not exists client_key uuid;
create unique index if not exists orders_client_key on orders (client_key) where client_key is not null;

drop function if exists create_order(text, text, text, text, text, jsonb, bigint, text, text, text, bigint);
create or replace function create_order(
  p_name text, p_phone text, p_type text, p_address text, p_notes text,
  p_items jsonb, p_method bigint, p_ref text, p_receipt text default null, p_table text default null, p_zone bigint default null,
  p_key uuid default null, p_at timestamptz default null
) returns uuid language plpgsql security definer set search_path = public as $$
declare
  it jsonb; prod products; opt product_options;
  line jsonb := '[]'; unit numeric; total numeric := 0; qty int;
  names text[]; oid uuid; req boolean; rcpt boolean; mcur text; v_bs numeric; v_rate numeric; st record;
  staff_user boolean := is_staff(); fee numeric := 0; zn delivery_zones; zname text;
begin
  if p_key is not null then                                   -- anti-duplicados: si este pedido ya se guardó, devuelve el mismo
    perform pg_advisory_xact_lock(hashtext(p_key::text));
    select id into oid from orders where client_key = p_key;
    if found then return oid; end if;
  end if;
  if jsonb_array_length(p_items) = 0 then raise exception 'Pedido vacío'; end if;
  if p_type not in ('delivery','retiro','mesa') then raise exception 'Tipo de pedido inválido'; end if;
  if p_type = 'mesa' and not staff_user then raise exception 'Los pedidos de mesa solo los toma el personal'; end if;
  if coalesce(trim(p_name),'') = '' then raise exception 'Falta el nombre'; end if;
  select * into st from store_state();
  if not st.is_open and not staff_user then raise exception 'Estamos cerrados en este momento'; end if;
  select requires_reference, requires_receipt, currency into req, rcpt, mcur from payment_methods where id = p_method and active;
  if not found then raise exception 'Método de pago inválido'; end if;
  if not staff_user then
    if req and coalesce(trim(p_ref),'') = '' then raise exception 'Falta la referencia de pago'; end if;
    if rcpt and coalesce(p_receipt,'') = '' then raise exception 'Falta el comprobante de pago'; end if;
  end if;

  for it in select * from jsonb_array_elements(p_items) loop
    qty := (it->>'qty')::int;
    if qty < 1 or qty > 50 then raise exception 'Cantidad inválida'; end if;
    select * into prod from products where id = (it->>'product_id')::bigint for update;
    if not found or not prod.available then raise exception 'Producto no disponible'; end if;
    if prod.days is not null and not (st.dow = any(prod.days)) then raise exception 'No disponible hoy: %', prod.name; end if;
    if prod.stock is not null then
      if prod.stock < qty then raise exception 'Agotado: %', prod.name; end if;
      update products set stock = stock - qty where id = prod.id;
    end if;
    unit := prod.price_usd; names := '{}';
    for opt in
      select * from product_options where product_id = prod.id and id in (
        select x::bigint from jsonb_array_elements_text(coalesce(it->'options','[]'::jsonb)) x)
    loop
      unit := unit + opt.price_usd; names := names || opt.name;
    end loop;
    line := line || jsonb_build_object('product_id', prod.id, 'name', prod.name, 'qty', qty,
      'options', to_jsonb(names), 'unit_usd', unit, 'note', it->>'note');
    total := total + unit * qty;
  end loop;

  if p_type = 'delivery' then
    if exists (select 1 from delivery_zones where active) then          -- con zonas configuradas, el precio sale de la zona elegida
      select * into zn from delivery_zones where id = p_zone and active;
      if not found then raise exception 'Elige tu zona de delivery'; end if;
      fee := zn.fee_usd; zname := zn.name;
    else
      fee := coalesce((select nullif(value,'')::numeric from settings where key = 'delivery_fee'), 0);
    end if;
    total := total + fee;
  end if;

  v_bs := coalesce((select nullif(value,'')::numeric from settings where key = 'tasa_bs'), 1);
  v_rate := case lower(mcur) when 'bs' then v_bs else 1 end;      -- USD y USDT se pagan 1 a 1

  insert into orders (customer_name, phone, delivery_type, address, notes, items, total_usd, payment_method_id, payment_ref,
                      rate_bs, pay_currency, pay_amount, receipt_path, delivery_fee, delivery_zone, table_number, created_by, status, client_key, created_at)
  values (trim(p_name), trim(p_phone), p_type, p_address, p_notes, line, total, p_method, p_ref,
          v_bs, mcur, round(total * v_rate, 2), nullif(p_receipt,''), fee, zname, nullif(trim(p_table),''), auth.uid(),
          case when staff_user then 'preparando' else 'nuevo' end,   -- lo que toma el personal va directo a cocina
          p_key, case when staff_user and p_at is not null then least(now(), greatest(p_at, now() - interval '3 days')) else now() end)
  returning id into oid;
  return oid;
end $$;
grant execute on function create_order(text, text, text, text, text, jsonb, bigint, text, text, text, bigint, uuid, timestamptz) to anon, authenticated;

-- 2) Registro interno: qué hace cada dispositivo (solo el dueño lo puede ver; nadie lo puede editar ni borrar desde la app)
create table if not exists devices (
  device_id text primary key,
  label text,
  user_id uuid,
  user_name text,
  first_seen timestamptz not null default now(),
  last_seen timestamptz not null default now()
);
create table if not exists device_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  device_id text not null,
  device_label text,
  user_id uuid,
  user_name text,
  action text not null,          -- INSERT / UPDATE / DELETE
  table_name text not null,
  row_id text,
  detail jsonb                   -- en UPDATE: qué cambió (de → a); en DELETE: la fila completa que se borró
);
create index if not exists device_log_at on device_log (at desc);
create index if not exists device_log_dev on device_log (device_id, at desc);

alter table devices enable row level security;
alter table device_log enable row level security;
drop policy if exists "dueño ve dispositivos" on devices;
create policy "dueño ve dispositivos" on devices for select to authenticated using (is_owner());
drop policy if exists "dueño ve movimientos" on device_log;
create policy "dueño ve movimientos" on device_log for select to authenticated using (is_owner());
revoke insert, update, delete on devices, device_log from anon, authenticated;

-- Anota el cambio con el dispositivo que lo hizo (el panel manda su código en el encabezado x-device-id)
create or replace function log_change() returns trigger language plpgsql security definer set search_path = public as $$
declare h jsonb; dev text; lbl text; r jsonb; d jsonb; uname text;
begin
  if pg_trigger_depth() > 1 or current_setting('app.skip_log', true) = 'on' then return null; end if;   -- ignora cambios hechos por otros disparadores
  begin h := nullif(current_setting('request.headers', true), '')::jsonb; exception when others then h := null; end;
  dev := coalesce(nullif(h->>'x-device-id', ''), case when current_setting('role') in ('anon', 'authenticated') then 'sin-codigo' else 'sql-editor' end);
  lbl := nullif(h->>'x-device-name', '');
  select name into uname from staff where user_id = auth.uid();
  if tg_op = 'UPDATE' then
    select jsonb_object_agg(n.key, jsonb_build_object('de', o.value, 'a', n.value)) into d
      from jsonb_each(to_jsonb(new)) n join jsonb_each(to_jsonb(old)) o on o.key = n.key
      where n.value is distinct from o.value and n.key not in ('items', 'receipt_path');
    if d is null then return null; end if;
    r := to_jsonb(new);
  elsif tg_op = 'INSERT' then r := to_jsonb(new); d := r - 'items' - 'receipt_path';
  else r := to_jsonb(old); d := r - 'items' - 'receipt_path'; end if;
  insert into device_log (device_id, device_label, user_id, user_name, action, table_name, row_id, detail)
  values (dev, lbl, auth.uid(), uname, tg_op, tg_table_name, coalesce(r->>'id', r->>'key', r->>'dow', r->>'user_id'), d);
  return null;
end $$;

-- Freno: un dispositivo no puede borrar de golpe más de 15 filas de una misma tabla en 10 minutos
create or replace function guard_mass_delete() returns trigger language plpgsql security definer set search_path = public as $$
declare n bigint;
begin
  if current_setting('role') not in ('anon', 'authenticated') or current_setting('app.skip_log', true) = 'on' then return null; end if;   -- el SQL Editor no se frena
  select count(*) into n from device_log
    where table_name = tg_table_name and action = 'DELETE' and at > now() - interval '10 minutes'
      and (user_id is not distinct from auth.uid());
  if n > 15 then
    raise exception 'Protección: se intentaron borrar demasiados registros de "%" en poco tiempo. Si es intencional, hazlo desde el SQL Editor de Supabase.', tg_table_name;
  end if;
  return null;
end $$;

do $$ declare t text; begin
  foreach t in array array['orders','products','categories','product_options','ingredients','recipes','settings','payment_methods',
                           'delivery_zones','business_hours','promos','staff','credit_customers','credits','cash_closings']
  loop
    if to_regclass('public.' || t) is null then continue; end if;
    execute format('drop trigger if exists zz_log_change on %I', t);
    execute format('create trigger zz_log_change after insert or update or delete on %I for each row execute function log_change()', t);
    execute format('drop trigger if exists zz_guard_delete on %I', t);
    execute format('create trigger zz_guard_delete after delete on %I for each statement execute function guard_mass_delete()', t);
  end loop;
end $$;

-- Cada dispositivo se anota al abrir el panel (nombre, usuario y última vez conectado)
create or replace function ping_device() returns void language plpgsql security definer set search_path = public as $$
declare h jsonb; dev text;
begin
  if not is_staff() then return; end if;
  begin h := nullif(current_setting('request.headers', true), '')::jsonb; exception when others then return; end;
  dev := nullif(h->>'x-device-id', '');
  if dev is null then return; end if;
  insert into devices (device_id, label, user_id, user_name) values (dev, nullif(h->>'x-device-name', ''), auth.uid(), (select name from staff where user_id = auth.uid()))
  on conflict (device_id) do update set label = coalesce(excluded.label, devices.label), user_id = excluded.user_id, user_name = excluded.user_name, last_seen = now();
end $$;
grant execute on function ping_device() to authenticated;

-- Resumen para el dueño (Ajustes > Dispositivos)
drop function if exists device_summary();
create function device_summary()
returns table (device_id text, label text, user_name text, first_seen timestamptz, last_seen timestamptz, moves_24h bigint, deletes_24h bigint)
language plpgsql security definer set search_path = public as $$
begin
  if not is_owner() then raise exception 'Solo el dueño'; end if;
  return query select d.device_id, d.label, d.user_name, d.first_seen, d.last_seen,
    (select count(*) from device_log l where l.device_id = d.device_id and l.at > now() - interval '24 hours'),
    (select count(*) from device_log l where l.device_id = d.device_id and l.action = 'DELETE' and l.at > now() - interval '24 hours')
    from devices d order by d.last_seen desc;
end $$;
grant execute on function device_summary() to authenticated;

notify pgrst, 'reload schema';
