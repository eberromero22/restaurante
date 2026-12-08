-- Pegar completo en Supabase > SQL Editor > Run

create table categories (
  id bigint generated always as identity primary key,
  name text not null,
  position int not null default 0
);

create table products (
  id bigint generated always as identity primary key,
  category_id bigint references categories on delete set null,
  name text not null,
  description text,
  price_usd numeric(10,2) not null check (price_usd >= 0),
  stock int,                                   -- null = ilimitado
  available boolean not null default true,
  days smallint[],                             -- días de la semana disponible (0=domingo ... 6=sábado); null = todos
  image_url text                               -- foto del producto (se sube desde el panel)
);

create table product_options (
  id bigint generated always as identity primary key,
  product_id bigint not null references products on delete cascade,
  kind text not null check (kind in ('variante','extra')),
  name text not null,
  price_usd numeric(10,2) not null default 0   -- se SUMA al precio base
);

create table payment_methods (
  id bigint generated always as identity primary key,
  name text not null,
  currency text not null,
  requires_reference boolean not null default false,
  active boolean not null default true,
  details text,                                 -- datos para pagar (banco, teléfono, cédula...), los ve el cliente
  requires_receipt boolean not null default false  -- el cliente debe adjuntar el comprobante de pago
);

create table settings (key text primary key, value text not null);

create table business_hours (
  day smallint primary key check (day between 0 and 6),   -- 0=domingo ... 6=sábado
  enabled boolean not null default true,
  from_time time,                                        -- vacío = sin límite
  to_time time
);

create table promos (
  id bigint generated always as identity primary key,
  title text not null,
  description text,
  days smallint[],                                       -- null = todos los días
  active boolean not null default true
);

create table orders (
  id uuid primary key default gen_random_uuid(),
  number int generated always as identity,
  customer_name text not null,
  phone text not null,
  delivery_type text not null check (delivery_type in ('delivery','retiro')),
  address text,
  notes text,
  items jsonb not null,
  total_usd numeric(10,2) not null,
  payment_method_id bigint references payment_methods,
  payment_ref text,
  rate_bs numeric,                              -- tasa Bs por USD al momento del pedido
  pay_currency text,                            -- moneda en que paga el cliente (USD, Bs, USDT)
  pay_amount numeric,                           -- monto que debe pagar en esa moneda
  receipt_path text,                            -- comprobante de pago subido por el cliente (carpeta privada)
  paid boolean not null default false,          -- pago confirmado por el dueño
  paid_at timestamptz,
  status text not null default 'nuevo'
    check (status in ('nuevo','preparando','listo','en_camino','entregado','cancelado')),
  created_at timestamptz not null default now()
);

-- Datos iniciales
insert into settings values
  ('tasa_bs','1'),('negocio','Al Toque'),('whatsapp','584245854798'),('slogan',''),('tz','America/Caracas'),
  ('cat_bg','#017127'),('cat_accent','#f0ff24'),('cat_ink','#0b570d'),
  ('pan_bg','#017127'),('pan_accent','#f0ff24'),('pan_ink','#0b570d'),
  ('cat_theme','altoque'),('cat_deco',''),
  ('tasa_modo','bcv'),('tasa_bcv',''),('tasa_usdt_bs',''),('tasas_fecha','');
insert into business_hours (day, enabled) select d, d <> 2 from generate_series(0,6) d;   -- martes cerrado
insert into payment_methods (name, currency, requires_reference, requires_receipt) values
  ('Efectivo USD','USD',false,false), ('Efectivo Bs','Bs',false,false),
  ('Pago móvil','Bs',true,true), ('USDT','USDT',true,true);

-- Seguridad
alter table categories      enable row level security;
alter table products        enable row level security;
alter table product_options enable row level security;
alter table payment_methods enable row level security;
alter table settings        enable row level security;
alter table business_hours  enable row level security;
alter table promos          enable row level security;
alter table orders          enable row level security;

create policy "lectura publica" on categories      for select using (true);
create policy "lectura publica" on products        for select using (true);
create policy "lectura publica" on product_options for select using (true);
create policy "lectura publica" on payment_methods for select using (active);
create policy "lectura publica" on settings        for select using (true);
create policy "lectura publica" on business_hours  for select using (true);
create policy "lectura publica" on promos          for select using (active);

create policy "dueño" on categories      for all to authenticated using (true) with check (true);
create policy "dueño" on products        for all to authenticated using (true) with check (true);
create policy "dueño" on product_options for all to authenticated using (true) with check (true);
create policy "dueño" on payment_methods for all to authenticated using (true) with check (true);
create policy "dueño" on settings        for all to authenticated using (true) with check (true);
create policy "dueño" on business_hours  for all to authenticated using (true) with check (true);
create policy "dueño" on promos          for all to authenticated using (true) with check (true);
create policy "dueño" on orders          for all to authenticated using (true) with check (true);

-- Estado del local según el horario (hora del servidor en la zona horaria 'tz')
create function store_state() returns table (is_open boolean, dow int)
language sql stable security definer set search_path = public as $$
  select coalesce(h.enabled and (h.from_time is null or h.to_time is null
           or case when h.from_time <= h.to_time then x.l::time between h.from_time and h.to_time
                   else x.l::time >= h.from_time or x.l::time <= h.to_time end), false),
         x.d
  from (select s.l, extract(dow from s.l)::int as d
        from (select now() at time zone (select value from settings where key = 'tz') as l) s) x
  left join business_hours h on h.day = x.d;
$$;

-- Crear pedido (el servidor calcula precios y descuenta stock)
create function create_order(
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

grant execute on function create_order(text,text,text,text,text,jsonb,bigint,text) to anon, authenticated;
grant execute on function get_order(uuid) to anon, authenticated;
grant execute on function store_state() to anon, authenticated;

-- Los 6 productos más pedidos en los últimos 30 días (para "Lo más pedido" del catálogo)
create function popular_products() returns table (product_id bigint)
language sql stable security definer set search_path = public as $$
  select (i->>'product_id')::bigint from orders o, jsonb_array_elements(o.items) i
  where o.status <> 'cancelado' and o.created_at > now() - interval '30 days'
  group by 1 order by sum((i->>'qty')::int) desc limit 6;
$$;
grant execute on function popular_products() to anon, authenticated;

-- Al cancelar un pedido, devuelve el stock
create function restore_stock() returns trigger language plpgsql security definer set search_path = public as $$
declare it jsonb;
begin
  if new.status = 'cancelado' and old.status <> 'cancelado' then
    for it in select * from jsonb_array_elements(new.items) loop
      update products set stock = stock + (it->>'qty')::int
      where id = (it->>'product_id')::bigint and stock is not null;
    end loop;
  end if;
  return new;
end $$;
create trigger orders_restore_stock after update on orders
  for each row execute function restore_stock();

-- Tiempo real
alter publication supabase_realtime add table orders, products, categories, product_options, promos, business_hours, settings;

-- Fotos de los productos: carpeta pública 'menu'; solo el dueño sube, cambia o borra
insert into storage.buckets (id, name, public) values ('menu', 'menu', true);
-- Comprobantes de pago: cualquier cliente puede subir uno; solo el dueño los ve
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('comprobantes', 'comprobantes', false, 5242880, array['image/jpeg','image/png','image/webp']);
create policy "comprobantes suben"      on storage.objects for insert to anon, authenticated with check (bucket_id = 'comprobantes');
create policy "comprobantes dueño lee"  on storage.objects for select to authenticated using (bucket_id = 'comprobantes');
create policy "comprobantes dueño borra" on storage.objects for delete to authenticated using (bucket_id = 'comprobantes');

create policy "menu lectura"     on storage.objects for select using (bucket_id = 'menu');
create policy "menu dueño sube"  on storage.objects for insert to authenticated with check (bucket_id = 'menu');
create policy "menu dueño edita" on storage.objects for update to authenticated using (bucket_id = 'menu');
create policy "menu dueño borra" on storage.objects for delete to authenticated using (bucket_id = 'menu');
