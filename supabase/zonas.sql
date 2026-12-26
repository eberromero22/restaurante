-- Zonas de delivery con precio por zona. Se puede ejecutar más de una vez.
-- Ejecutar en Supabase > SQL Editor (pegar completo > Run). No reemplaza ni toca actualizar.sql.
-- Sin zonas activas, los pedidos siguen usando el costo único de delivery de siempre.

create table if not exists delivery_zones (
  id bigint generated always as identity primary key,
  name text not null,
  fee_usd numeric not null default 0 check (fee_usd >= 0),
  active boolean not null default true,
  position int not null default 0
);
alter table orders add column if not exists delivery_zone text;

alter table delivery_zones enable row level security;
drop policy if exists "ver zonas" on delivery_zones;
create policy "ver zonas" on delivery_zones for select to anon, authenticated using (active or is_owner());
drop policy if exists "dueño zonas" on delivery_zones;
create policy "dueño zonas" on delivery_zones for all to authenticated using (is_owner()) with check (is_owner());

-- Crear pedido: el servidor calcula el delivery según la zona elegida
drop function if exists create_order(text, text, text, text, text, jsonb, bigint, text, text, text);
create or replace function create_order(
  p_name text, p_phone text, p_type text, p_address text, p_notes text,
  p_items jsonb, p_method bigint, p_ref text, p_receipt text default null, p_table text default null, p_zone bigint default null
) returns uuid language plpgsql security definer set search_path = public as $$
declare
  it jsonb; prod products; opt product_options;
  line jsonb := '[]'; unit numeric; total numeric := 0; qty int;
  names text[]; oid uuid; req boolean; rcpt boolean; mcur text; v_bs numeric; v_rate numeric; st record;
  staff_user boolean := is_staff(); fee numeric := 0; zn delivery_zones; zname text;
begin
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
                      rate_bs, pay_currency, pay_amount, receipt_path, delivery_fee, delivery_zone, table_number, created_by, status)
  values (trim(p_name), trim(p_phone), p_type, p_address, p_notes, line, total, p_method, p_ref,
          v_bs, mcur, round(total * v_rate, 2), nullif(p_receipt,''), fee, zname, nullif(trim(p_table),''), auth.uid(),
          case when staff_user then 'preparando' else 'nuevo' end)   -- lo que toma el personal va directo a cocina
  returning id into oid;
  return oid;
end $$;

grant execute on function create_order(text, text, text, text, text, jsonb, bigint, text, text, text, bigint) to anon, authenticated;

-- Seguimiento del cliente
drop function if exists get_order(uuid);
create function get_order(p_id uuid)
returns table (number int, status text, items jsonb, total_usd numeric, customer_name text, delivery_type text, address text, delivery_fee numeric, delivery_zone text)
language sql security definer set search_path = public as $$
  select number, status, items, total_usd, customer_name, delivery_type, address, delivery_fee, delivery_zone from orders where id = p_id;
$$;
grant execute on function get_order(uuid) to anon, authenticated;

notify pgrst, 'reload schema';
