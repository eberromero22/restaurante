-- Cuentas de mesa (se cobra al final del servicio) y número de referencia al confirmar pagos.
-- Se puede ejecutar más de una vez. Requiere haber ejecutado roles.sql antes. Supabase > SQL Editor > pegar completo > Run

alter table orders add column if not exists on_tab boolean not null default false;

-- Un pedido de mesa en cuenta abierta ya puede pasar a cocina: se cobra al final
drop policy if exists "ver pedidos" on orders;
create policy "ver pedidos" on orders for select to authenticated using (
  is_owner() or created_by = auth.uid()
  or (is_kitchen() and (status in ('preparando','listo') or (status = 'nuevo' and pay_ok(payment_method_id, paid, on_credit or on_tab))))
);

create or replace function kitchen_set_status(p_id uuid, p_status text) returns void
language plpgsql security definer set search_path = public as $$
declare o orders;
begin
  if not (is_kitchen() or is_owner()) then raise exception 'Sin permiso'; end if;
  select * into o from orders where id = p_id for update;
  if not found then raise exception 'El pedido no existe'; end if;
  if p_status = 'preparando' and o.status = 'nuevo' then
    if not pay_ok(o.payment_method_id, o.paid, o.on_credit or o.on_tab) then raise exception 'Falta verificar el pago de este pedido'; end if;
  elsif not (p_status = 'listo' and o.status = 'preparando') then
    raise exception 'Cambio de estado no permitido';
  end if;
  update orders set status = p_status where id = p_id;
end $$;

-- Confirmar pago de un pedido: si el método pide referencia, hay que escribirla
drop function if exists confirm_payment(uuid);
create or replace function confirm_payment(p_id uuid, p_ref text default null) returns void
language plpgsql security definer set search_path = public as $$
declare o orders; req boolean;
begin
  if not is_staff() or is_kitchen() then raise exception 'Sin permiso'; end if;
  select * into o from orders where id = p_id for update;
  if not found then raise exception 'El pedido no existe'; end if;
  if not is_owner() and o.created_by is distinct from auth.uid() then raise exception 'Solo puedes confirmar el pago de tus pedidos'; end if;
  if o.status = 'cancelado' then raise exception 'El pedido está cancelado'; end if;
  if o.on_credit then raise exception 'El pedido está a crédito'; end if;
  if o.paid then return; end if;
  if coalesce(trim(p_ref), '') <> '' and trim(p_ref) !~ '^[0-9]+$' then raise exception 'La referencia debe ser solo números'; end if;
  select requires_reference into req from payment_methods where id = o.payment_method_id;
  if coalesce(req, false) and coalesce(trim(p_ref), '') = '' and coalesce(o.payment_ref, '') = '' then raise exception 'Escribe el número de referencia del pago'; end if;
  update orders set paid = true, paid_at = now(), payment_ref = coalesce(nullif(trim(p_ref), ''), payment_ref) where id = p_id;
end $$;
grant execute on function confirm_payment(uuid, text) to authenticated;

-- Cobrar una mesa completa: todos sus pedidos pendientes con una sola forma de pago y referencia
create or replace function settle_table(p_ids uuid[], p_method bigint, p_ref text default null) returns void
language plpgsql security definer set search_path = public as $$
declare m payment_methods; o orders; n int := 0;
begin
  if not is_staff() or is_kitchen() then raise exception 'Sin permiso'; end if;
  select * into m from payment_methods where id = p_method and active;
  if not found then raise exception 'Forma de pago inválida'; end if;
  if coalesce(trim(p_ref), '') <> '' and trim(p_ref) !~ '^[0-9]+$' then raise exception 'La referencia debe ser solo números'; end if;
  if m.requires_reference and coalesce(trim(p_ref), '') = '' then raise exception 'Escribe el número de referencia del pago'; end if;
  for o in select * from orders where id = any(p_ids) order by id for update loop
    if not is_owner() and o.created_by is distinct from auth.uid() then raise exception 'Solo puedes cobrar tus pedidos'; end if;
    if o.delivery_type <> 'mesa' or o.paid or o.on_credit or o.status = 'cancelado' then raise exception 'El pedido #% no se puede cobrar en la cuenta', o.number; end if;
    update orders set paid = true, paid_at = now(), payment_method_id = p_method, payment_ref = nullif(trim(p_ref), ''),
      pay_currency = m.currency, pay_amount = round(total_usd * case lower(m.currency) when 'bs' then rate_bs else 1 end, 2) where id = o.id;
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'No hay pedidos para cobrar'; end if;
end $$;
grant execute on function settle_table(uuid[], bigint, text) to authenticated;

-- create_order: igual que roles.sql; los pedidos de mesa quedan en cuenta abierta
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
                      rate_bs, pay_currency, pay_amount, receipt_path, delivery_fee, delivery_zone, table_number, created_by, status, client_key, created_at, on_tab)
  values (trim(p_name), trim(p_phone), p_type, p_address, p_notes, line, total, p_method, p_ref,
          v_bs, mcur, round(total * v_rate, 2), nullif(p_receipt,''), fee, zname, nullif(trim(p_table),''), auth.uid(),
          case when staff_user then 'preparando' else 'nuevo' end,
          p_key, case when staff_user and p_at is not null then least(now(), greatest(p_at, now() - interval '3 days')) else now() end,
          p_type = 'mesa')
  returning id into oid;
  return oid;
end $$;
grant execute on function create_order(text, text, text, text, text, jsonb, bigint, text, text, text, bigint, uuid, timestamptz) to anon, authenticated;

notify pgrst, 'reload schema';
