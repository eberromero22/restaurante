-- Actualiza una base de datos ya creada con versiones anteriores. Es seguro ejecutarlo más de una vez.

-- Estados del pedido (incluye "En camino")
alter table orders drop constraint if exists orders_status_check;
alter table orders add constraint orders_status_check
  check (status in ('nuevo','preparando','listo','en_camino','entregado','cancelado'));

-- Fotos, datos de pago, montos, comprobantes y pagos confirmados
alter table products add column if not exists image_url text;
alter table payment_methods add column if not exists details text;
alter table orders add column if not exists rate_bs numeric;
alter table orders add column if not exists pay_currency text;
alter table orders add column if not exists pay_amount numeric;
alter table orders add column if not exists receipt_path text;
alter table orders add column if not exists paid boolean not null default false;
alter table orders add column if not exists paid_at timestamptz;
do $$ begin
  if not exists (select 1 from information_schema.columns where table_name = 'payment_methods' and column_name = 'requires_receipt') then
    alter table payment_methods add column requires_receipt boolean not null default false;
    update payment_methods set requires_receipt = requires_reference;   -- por defecto, los pagos con referencia piden comprobante
  end if;
end $$;
insert into settings values ('cat_theme','altoque'),('cat_deco',''),('tasa_modo','bcv'),('tasa_bcv',''),('tasa_usdt_bs',''),('tasas_fecha','') on conflict do nothing;

-- Crear pedido (calcula el monto a pagar y guarda el comprobante)
drop function if exists create_order(text, text, text, text, text, jsonb, bigint, text);
create or replace function create_order(
  p_name text, p_phone text, p_type text, p_address text, p_notes text,
  p_items jsonb, p_method bigint, p_ref text, p_receipt text default null
) returns uuid language plpgsql security definer set search_path = public as $$
declare
  it jsonb; prod products; opt product_options;
  line jsonb := '[]'; unit numeric; total numeric := 0; qty int;
  names text[]; oid uuid; req boolean; rcpt boolean; mcur text; v_bs numeric; v_rate numeric; st record;
begin
  if jsonb_array_length(p_items) = 0 then raise exception 'Pedido vacío'; end if;
  select * into st from store_state();
  if not st.is_open then raise exception 'Estamos cerrados en este momento'; end if;
  select requires_reference, requires_receipt, currency into req, rcpt, mcur from payment_methods where id = p_method and active;
  if not found then raise exception 'Método de pago inválido'; end if;
  if req and coalesce(trim(p_ref),'') = '' then raise exception 'Falta la referencia de pago'; end if;
  if rcpt and coalesce(p_receipt,'') = '' then raise exception 'Falta el comprobante de pago'; end if;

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

  v_bs := coalesce((select nullif(value,'')::numeric from settings where key = 'tasa_bs'), 1);
  v_rate := case lower(mcur) when 'bs' then v_bs else 1 end;      -- USD y USDT se pagan 1 a 1

  insert into orders (customer_name, phone, delivery_type, address, notes, items, total_usd, payment_method_id, payment_ref,
                      rate_bs, pay_currency, pay_amount, receipt_path)
  values (trim(p_name), trim(p_phone), p_type, p_address, p_notes, line, total, p_method, p_ref,
          v_bs, mcur, round(total * v_rate, 2), nullif(p_receipt,''))
  returning id into oid;
  return oid;
end $$;

-- Seguimiento del cliente (solo con el código del pedido)
create function get_order(p_id uuid)
returns table (number int, status text, items jsonb, total_usd numeric, customer_name text, delivery_type text, address text)
language sql security definer set search_path = public as $$
  select number, status, items, total_usd, customer_name, delivery_type, address from orders where id = p_id;
$$;

-- Lo más pedido
create or replace function popular_products() returns table (product_id bigint)
language sql stable security definer set search_path = public as $$
  select (i->>'product_id')::bigint from orders o, jsonb_array_elements(o.items) i
  where o.status <> 'cancelado' and o.created_at > now() - interval '30 days'
  group by 1 order by sum((i->>'qty')::int) desc limit 6;
$$;
grant execute on function popular_products() to anon, authenticated;

-- Seguimiento del cliente
drop function if exists get_order(uuid);
create function get_order(p_id uuid)
returns table (number int, status text, items jsonb, total_usd numeric, customer_name text, delivery_type text, address text)
language sql security definer set search_path = public as $$
  select number, status, items, total_usd, customer_name, delivery_type, address from orders where id = p_id;
$$;
grant execute on function get_order(uuid) to anon, authenticated;

-- Carpetas de fotos (menu: pública) y de comprobantes (privada)
insert into storage.buckets (id, name, public) values ('menu','menu',true) on conflict do nothing;
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('comprobantes','comprobantes',false,5242880,array['image/jpeg','image/png','image/webp']) on conflict do nothing;
drop policy if exists "menu lectura" on storage.objects;
drop policy if exists "menu dueño sube" on storage.objects;
drop policy if exists "menu dueño edita" on storage.objects;
drop policy if exists "menu dueño borra" on storage.objects;
drop policy if exists "comprobantes suben" on storage.objects;
drop policy if exists "comprobantes dueño lee" on storage.objects;
drop policy if exists "comprobantes dueño borra" on storage.objects;
create policy "menu lectura"     on storage.objects for select using (bucket_id = 'menu');
create policy "menu dueño sube"  on storage.objects for insert to authenticated with check (bucket_id = 'menu');
create policy "menu dueño edita" on storage.objects for update to authenticated using (bucket_id = 'menu');
create policy "menu dueño borra" on storage.objects for delete to authenticated using (bucket_id = 'menu');
create policy "comprobantes suben"       on storage.objects for insert to anon, authenticated with check (bucket_id = 'comprobantes');
create policy "comprobantes dueño lee"   on storage.objects for select to authenticated using (bucket_id = 'comprobantes');
create policy "comprobantes dueño borra" on storage.objects for delete to authenticated using (bucket_id = 'comprobantes');

-- Tiempo real
do $$ declare t text; begin
  foreach t in array array['orders','products','categories','product_options','promos','business_hours','settings'] loop
    begin execute format('alter publication supabase_realtime add table %I', t);
    exception when duplicate_object then null; end;
  end loop;
end $$;
