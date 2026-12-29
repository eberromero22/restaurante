-- Roles y inventario: rol "Cocina", cobro y cierre de caja por empleados, alerta y bloqueo por falta de stock.
-- Se puede ejecutar más de una vez. NO reemplaza a actualizar.sql ni a equipo.sql. Supabase > SQL Editor > pegar completo > Run

-- 1) Rol Cocina ---------------------------------------------------------------------------------
alter table staff drop constraint if exists staff_role_check;
alter table staff add constraint staff_role_check check (role in ('dueno','empleado','cocina'));

create or replace function is_kitchen() returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from staff where user_id = auth.uid() and role = 'cocina');
$$;
grant execute on function is_kitchen() to authenticated;

-- ¿El pago ya está verificado? (pagado, a crédito, o un método que no pide referencia ni comprobante)
create or replace function pay_ok(p_method bigint, p_paid boolean, p_credit boolean) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(p_paid, false) or coalesce(p_credit, false)
      or not exists (select 1 from payment_methods where id = p_method and (requires_reference or requires_receipt));
$$;
grant execute on function pay_ok(bigint, boolean, boolean) to authenticated;

-- Cocina solo ve lo que ya puede aceptar o está en cocina/listo
drop policy if exists "ver pedidos" on orders;
create policy "ver pedidos" on orders for select to authenticated using (
  is_owner() or created_by = auth.uid()
  or (is_kitchen() and (status in ('preparando','listo') or (status = 'nuevo' and pay_ok(payment_method_id, paid, on_credit))))
);

-- Los comprobantes de pago no los ve la cocina
drop policy if exists "comprobantes personal lee" on storage.objects;
create policy "comprobantes personal lee" on storage.objects for select to authenticated
  using (bucket_id = 'comprobantes' and is_staff() and not is_kitchen());

-- Cocina: aceptar (solo con pago verificado) y marcar listo
create or replace function kitchen_set_status(p_id uuid, p_status text) returns void
language plpgsql security definer set search_path = public as $$
declare o orders;
begin
  if not (is_kitchen() or is_owner()) then raise exception 'Sin permiso'; end if;
  select * into o from orders where id = p_id for update;
  if not found then raise exception 'El pedido no existe'; end if;
  if p_status = 'preparando' and o.status = 'nuevo' then
    if not pay_ok(o.payment_method_id, o.paid, o.on_credit) then raise exception 'Falta verificar el pago de este pedido'; end if;
  elsif not (p_status = 'listo' and o.status = 'preparando') then
    raise exception 'Cambio de estado no permitido';
  end if;
  update orders set status = p_status where id = p_id;
end $$;
grant execute on function kitchen_set_status(uuid, text) to authenticated;

-- 2) Empleados cobran y cierran caja (los créditos siguen siendo solo del dueño) ------------------
alter table orders add column if not exists paid_by uuid;

-- Quién confirmó cada pago (sirve para dueño, empleado y cualquier ruta que marque pagado)
create or replace function set_paid_by() returns trigger language plpgsql as $$
begin
  if new.paid and not coalesce(old.paid, false) then new.paid_by := auth.uid();
  elsif not new.paid then new.paid_by := null; end if;
  return new;
end $$;
drop trigger if exists orders_paid_by on orders;
create trigger orders_paid_by before update on orders for each row execute function set_paid_by();

-- El empleado confirma el pago de SUS pedidos (los del catálogo los verifica el dueño)
create or replace function confirm_payment(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare o orders;
begin
  if not is_staff() or is_kitchen() then raise exception 'Sin permiso'; end if;
  select * into o from orders where id = p_id for update;
  if not found then raise exception 'El pedido no existe'; end if;
  if not is_owner() and o.created_by is distinct from auth.uid() then raise exception 'Solo puedes confirmar el pago de tus pedidos'; end if;
  if o.status = 'cancelado' then raise exception 'El pedido está cancelado'; end if;
  if o.on_credit then raise exception 'El pedido está a crédito'; end if;
  if o.paid then return; end if;
  update orders set paid = true, paid_at = now() where id = p_id;
end $$;
grant execute on function confirm_payment(uuid) to authenticated;

-- Cierres de caja: el empleado crea y ve solo los suyos; el dueño ve todos
drop policy if exists "dueño" on cash_closings;
drop policy if exists "dueño crea" on cash_closings;
drop policy if exists "ver cierres" on cash_closings;
drop policy if exists "crear cierre" on cash_closings;
create policy "ver cierres" on cash_closings for select to authenticated using (is_owner() or created_by = auth.uid());
create policy "crear cierre" on cash_closings for insert to authenticated
  with check (is_staff() and not is_kitchen() and created_by = auth.uid() and (is_owner() or credit_usd = 0));

-- 3) Inventario: lo que necesita un pedido, bloqueo por falta de stock y capacidad por plato -------
-- Lo que gastan los platos de un pedido (items con "options" por nombre, como se guardan en orders.items)
create or replace function ingredient_needs(p_items jsonb) returns table (ingredient_id bigint, name text, unit text, amt numeric)
language sql stable security definer set search_path = public as $$
  select rc.ingredient_id, i.name, i.unit,
         sum(ing_conv(rc.qty, rc.unit, i.unit) * (it.j->>'qty')::numeric * case when po.kind = 'sin' then -1 else 1 end)
  from jsonb_array_elements(p_items) as it(j)
  join recipes rc on rc.product_id = (it.j->>'product_id')::bigint
  join ingredients i on i.id = rc.ingredient_id
  left join product_options po on po.id = rc.option_id
  where (rc.option_id is null or po.name in (select jsonb_array_elements_text(coalesce(it.j->'options', '[]'::jsonb))))
    and ing_family(rc.unit) = ing_family(i.unit)
  group by rc.ingredient_id, i.name, i.unit;
$$;
revoke execute on function ingredient_needs(jsonb) from public, anon, authenticated;

-- El descuento de inventario usa la misma cuenta (si algo falla, el pedido NO se bloquea)
create or replace function use_ingredients() returns trigger language plpgsql security definer set search_path = public as $$
declare r record; bal numeric;
begin
  begin
    for r in select * from ingredient_needs(new.items) loop
      update ingredients set stock = stock - r.amt where id = r.ingredient_id returning stock into bal;
      insert into ingredient_log (ingredient_id, kind, qty, unit, balance, order_id) values (r.ingredient_id, 'venta', -r.amt, r.unit, bal, new.id);
    end loop;
  exception when others then
    raise warning 'inventario: %', sqlerrm;
  end;
  return new;
end $$;

-- Rechaza el pedido si no alcanza el inventario (se puede apagar con settings.block_no_stock = '0')
create or replace function check_stock(p_items jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare r record; have numeric;
begin
  if coalesce((select value from settings where key = 'block_no_stock'), '1') = '0' then return; end if;
  for r in select * from ingredient_needs(p_items) where amt > 0 order by ingredient_id loop
    select stock into have from ingredients where id = r.ingredient_id for update;
    if have < r.amt then
      raise exception 'No hay suficiente % en inventario (quedan % %)', r.name, trim(to_char(greatest(have, 0), 'FM999999990.##')), r.unit;
    end if;
  end loop;
end $$;
revoke execute on function check_stock(jsonb) from public, anon, authenticated;

-- Cuántas unidades se pueden hacer hoy de cada plato con receta (para mostrar "Agotado" y limitar la cantidad)
create or replace function product_capacity() returns table (product_id bigint, cap int)
language sql stable security definer set search_path = public as $$
  select rc.product_id, min(floor(greatest(i.stock, 0) / nullif(ing_conv(rc.qty, rc.unit, i.unit), 0)))::int
  from recipes rc join ingredients i on i.id = rc.ingredient_id
  where rc.option_id is null and ing_family(rc.unit) = ing_family(i.unit)
    and coalesce((select value from settings where key = 'block_no_stock'), '1') <> '0'
  group by rc.product_id
  having min(floor(greatest(i.stock, 0) / nullif(ing_conv(rc.qty, rc.unit, i.unit), 0))) is not null;
$$;
grant execute on function product_capacity() to anon, authenticated;

-- create_order: igual que offline.sql, con la revisión de stock antes de guardar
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
  if p_key is not null then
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

  perform check_stock(line);          -- si falta inventario, se cancela todo (incluido el stock de platos descontado arriba)

  if p_type = 'delivery' then
    if exists (select 1 from delivery_zones where active) then
      select * into zn from delivery_zones where id = p_zone and active;
      if not found then raise exception 'Elige tu zona de delivery'; end if;
      fee := zn.fee_usd; zname := zn.name;
    else
      fee := coalesce((select nullif(value,'')::numeric from settings where key = 'delivery_fee'), 0);
    end if;
    total := total + fee;
  end if;

  v_bs := coalesce((select nullif(value,'')::numeric from settings where key = 'tasa_bs'), 1);
  v_rate := case lower(mcur) when 'bs' then v_bs else 1 end;

  insert into orders (customer_name, phone, delivery_type, address, notes, items, total_usd, payment_method_id, payment_ref,
                      rate_bs, pay_currency, pay_amount, receipt_path, delivery_fee, delivery_zone, table_number, created_by, status, client_key, created_at)
  values (trim(p_name), trim(p_phone), p_type, p_address, p_notes, line, total, p_method, p_ref,
          v_bs, mcur, round(total * v_rate, 2), nullif(p_receipt,''), fee, zname, nullif(trim(p_table),''), auth.uid(),
          case when staff_user then 'preparando' else 'nuevo' end,
          p_key, case when staff_user and p_at is not null then least(now(), greatest(p_at, now() - interval '3 days')) else now() end)
  returning id into oid;
  return oid;
end $$;
grant execute on function create_order(text, text, text, text, text, jsonb, bigint, text, text, text, bigint, uuid, timestamptz) to anon, authenticated;

notify pgrst, 'reload schema';
