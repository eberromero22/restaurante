-- Inventario de ingredientes, recetas e historial (versión 2).
-- Es seguro ejecutarlo más de una vez, también si ya habías ejecutado la versión anterior.
-- Ejecutar DESPUÉS de actualizar.sql: Supabase > SQL Editor > pegar completo > Run
-- No modifica ninguna tabla ni función de pedidos: solo agrega tablas, funciones y dos disparadores.

create table if not exists ingredients (
  id bigint generated always as identity primary key,
  name text not null,
  unit text not null,
  stock numeric not null default 0,
  min_stock numeric not null default 0,
  created_at timestamptz not null default now()
);

-- Lo que gasta UN plato. option_id vacío = receta base; con option_id = lo que suma (adicional/variante) o resta (quitar ingrediente)
create table if not exists recipes (
  id bigint generated always as identity primary key,
  product_id bigint not null references products on delete cascade,
  option_id bigint references product_options on delete cascade,
  ingredient_id bigint not null references ingredients on delete cascade,
  qty numeric not null check (qty > 0),
  unit text not null
);

-- Unidades permitidas: unidad, gramos, kilos, mililitros y litros
alter table ingredients drop constraint if exists ingredients_unit_check;
alter table ingredients add constraint ingredients_unit_check check (unit in ('unidad','g','kg','ml','l'));
alter table recipes drop constraint if exists recipes_unit_check;
alter table recipes add constraint recipes_unit_check check (unit in ('unidad','g','kg','ml','l'));

-- Historial: cada compra, gasto por pedido, devolución por cancelación y ajuste. "balance" = lo que debía quedar después
create table if not exists ingredient_log (
  id bigint generated always as identity primary key,
  ingredient_id bigint not null references ingredients on delete cascade,
  kind text not null check (kind in ('compra','venta','cancelacion','ajuste')),
  qty numeric not null,
  unit text not null,
  balance numeric,
  order_id uuid references orders on delete set null,
  note text,
  created_at timestamptz not null default now()
);
create index if not exists ingredient_log_date on ingredient_log (created_at desc);
create index if not exists ingredient_log_order on ingredient_log (order_id);

-- Versión anterior: pasa lo ya descontado al historial y elimina la tabla vieja
do $$ begin
  if to_regclass('public.ingredient_usage') is not null then
    insert into ingredient_log (ingredient_id, kind, qty, unit, order_id, created_at, note)
      select u.ingredient_id, 'venta', -u.qty, i.unit, u.order_id, u.created_at, 'Antes del historial'
      from ingredient_usage u join ingredients i on i.id = u.ingredient_id;
    drop table ingredient_usage;
  end if;
end $$;

alter table ingredients enable row level security;
alter table recipes enable row level security;
alter table ingredient_log enable row level security;
drop policy if exists "dueño" on ingredients;     create policy "dueño" on ingredients     for all to authenticated using (is_owner()) with check (is_owner());
drop policy if exists "dueño" on recipes;         create policy "dueño" on recipes         for all to authenticated using (is_owner()) with check (is_owner());
drop policy if exists "dueño" on ingredient_log;  create policy "dueño" on ingredient_log  for select to authenticated using (is_owner());

-- Familia de cada unidad (solo se pueden convertir unidades de la misma familia)
create or replace function ing_family(u text) returns text language sql immutable as $$
  select case when u in ('g','kg') then 'masa' when u in ('ml','l') then 'volumen' when u = 'unidad' then 'unidad' end;
$$;
create or replace function ing_conv(q numeric, f text, t text) returns numeric language sql immutable as $$
  select case when f = 'g' and t = 'kg' then q / 1000 when f = 'kg' and t = 'g' then q * 1000
              when f = 'ml' and t = 'l' then q / 1000 when f = 'l' and t = 'ml' then q * 1000 else q end;
$$;

-- Funciones de la versión anterior que ya no se usan
drop function if exists adjust_ingredient(bigint, numeric, boolean);

-- Stock inicial: queda anotado en el historial
create or replace function log_initial_stock() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.stock <> 0 then
    insert into ingredient_log (ingredient_id, kind, qty, unit, balance, note) values (new.id, 'ajuste', new.stock, new.unit, new.stock, 'Stock inicial');
  end if;
  return new;
end $$;
drop trigger if exists ingredients_initial_log on ingredients;
create trigger ingredients_initial_log after insert on ingredients for each row execute function log_initial_stock();

-- Compra: suma al inventario (puedes comprar en otra unidad de la misma familia, ej. kilos para un ingrediente en gramos)
create or replace function buy_ingredient(p_id bigint, p_qty numeric, p_unit text, p_note text default null) returns void
language plpgsql security definer set search_path = public as $$
declare i ingredients; q numeric; bal numeric;
begin
  if not is_owner() then raise exception 'Solo el dueño puede cambiar el inventario'; end if;
  if p_qty is null or p_qty <= 0 then raise exception 'La cantidad debe ser mayor a 0'; end if;
  select * into i from ingredients where id = p_id for update;
  if not found then raise exception 'El ingrediente no existe'; end if;
  if ing_family(p_unit) is distinct from ing_family(i.unit) then raise exception 'La unidad % no sirve para %', p_unit, i.name; end if;
  q := ing_conv(p_qty, p_unit, i.unit);
  update ingredients set stock = stock + q where id = p_id returning stock into bal;
  insert into ingredient_log (ingredient_id, kind, qty, unit, balance, note) values (p_id, 'compra', q, i.unit, bal, nullif(trim(p_note), ''));
end $$;
grant execute on function buy_ingredient(bigint, numeric, text, text) to authenticated;

-- Conteo físico: fija el total y anota la diferencia
create or replace function set_ingredient_stock(p_id bigint, p_qty numeric, p_note text default null) returns void
language plpgsql security definer set search_path = public as $$
declare i ingredients;
begin
  if not is_owner() then raise exception 'Solo el dueño puede cambiar el inventario'; end if;
  if p_qty is null or p_qty < 0 then raise exception 'La cantidad no puede ser negativa'; end if;
  select * into i from ingredients where id = p_id for update;
  if not found then raise exception 'El ingrediente no existe'; end if;
  update ingredients set stock = p_qty where id = p_id;
  insert into ingredient_log (ingredient_id, kind, qty, unit, balance, note) values (p_id, 'ajuste', p_qty - i.stock, i.unit, p_qty, nullif(trim(p_note), ''));
end $$;
grant execute on function set_ingredient_stock(bigint, numeric, text) to authenticated;

-- Cambio de unidad. Misma familia (kg↔g, L↔ml): convierte el stock y el mínimo. Otra familia: deja todo en 0 y borra sus líneas de receta
create or replace function change_ingredient_unit(p_id bigint, p_unit text) returns void
language plpgsql security definer set search_path = public as $$
declare i ingredients; s numeric; m numeric; note text;
begin
  if not is_owner() then raise exception 'Solo el dueño puede cambiar el inventario'; end if;
  if ing_family(p_unit) is null then raise exception 'Unidad inválida'; end if;
  select * into i from ingredients where id = p_id for update;
  if not found then raise exception 'El ingrediente no existe'; end if;
  if i.unit = p_unit then return; end if;
  if ing_family(i.unit) = ing_family(p_unit) then
    s := ing_conv(i.stock, i.unit, p_unit); m := ing_conv(i.min_stock, i.unit, p_unit);
    note := format('Cambio de unidad: %s %s pasaron a %s %s', i.stock, i.unit, s, p_unit);
  else
    s := 0; m := 0; delete from recipes where ingredient_id = p_id;
    note := format('Cambio de unidad de %s a %s: stock en 0 y recetas borradas', i.unit, p_unit);
  end if;
  update ingredients set unit = p_unit, stock = s, min_stock = m where id = p_id;
  insert into ingredient_log (ingredient_id, kind, qty, unit, balance, note) values (p_id, 'ajuste', 0, p_unit, s, note);
end $$;
grant execute on function change_ingredient_unit(bigint, text) to authenticated;

-- Resumen por ingrediente en un período: lo que había, compras, gastos, ajustes y lo que debería quedar
create or replace function ingredient_summary(p_from timestamptz, p_to timestamptz)
returns table (id bigint, name text, unit text, stock numeric, since_all numeric, bought numeric, used numeric, adjusted numeric)
language plpgsql security definer set search_path = public as $$
begin
  if not is_owner() then raise exception 'Solo el dueño puede ver el inventario'; end if;
  return query
  select i.id, i.name, i.unit, i.stock,
    coalesce(sum(m.q), 0),
    coalesce(sum(m.q) filter (where m.kind = 'compra' and m.created_at < p_to), 0),
    coalesce(-sum(m.q) filter (where m.kind in ('venta','cancelacion') and m.created_at < p_to), 0),
    coalesce(sum(m.q) filter (where m.kind = 'ajuste' and m.created_at < p_to), 0)
  from ingredients i
  left join lateral (
    select l.kind, l.created_at, ing_conv(l.qty, l.unit, i.unit) as q
    from ingredient_log l
    where l.ingredient_id = i.id and l.created_at >= p_from and ing_family(l.unit) = ing_family(i.unit)
  ) m on true
  group by i.id order by i.name;
end $$;
grant execute on function ingredient_summary(timestamptz, timestamptz) to authenticated;

-- Al crear un pedido, descuenta lo que gastan sus platos. Si algo falla, el pedido NO se bloquea
create or replace function use_ingredients() returns trigger language plpgsql security definer set search_path = public as $$
declare r record; bal numeric;
begin
  begin
    for r in
      select rc.ingredient_id, i.unit,
             sum(ing_conv(rc.qty, rc.unit, i.unit) * (it.j->>'qty')::numeric * case when po.kind = 'sin' then -1 else 1 end) as amt
      from jsonb_array_elements(new.items) as it(j)
      join recipes rc on rc.product_id = (it.j->>'product_id')::bigint
      join ingredients i on i.id = rc.ingredient_id
      left join product_options po on po.id = rc.option_id
      where (rc.option_id is null or po.name in (select jsonb_array_elements_text(coalesce(it.j->'options', '[]'::jsonb))))
        and ing_family(rc.unit) = ing_family(i.unit)
      group by rc.ingredient_id, i.unit
    loop
      update ingredients set stock = stock - r.amt where id = r.ingredient_id returning stock into bal;
      insert into ingredient_log (ingredient_id, kind, qty, unit, balance, order_id) values (r.ingredient_id, 'venta', -r.amt, r.unit, bal, new.id);
    end loop;
  exception when others then
    raise warning 'inventario: %', sqlerrm;
  end;
  return new;
end $$;
drop trigger if exists orders_use_ingredients on orders;
create trigger orders_use_ingredients after insert on orders
  for each row execute function use_ingredients();

-- Al cancelar un pedido, devuelve los ingredientes (una sola vez)
create or replace function restore_ingredients() returns trigger language plpgsql security definer set search_path = public as $$
declare r record; i ingredients; back numeric; bal numeric;
begin
  begin
    if exists (select 1 from ingredient_log where order_id = new.id and kind = 'cancelacion') then return new; end if;
    for r in select ingredient_id, unit as lu, sum(qty) as q from ingredient_log where order_id = new.id and kind = 'venta' group by ingredient_id, unit loop
      select * into i from ingredients where id = r.ingredient_id;
      continue when not found;
      continue when ing_family(r.lu) is distinct from ing_family(i.unit);
      back := -ing_conv(r.q, r.lu, i.unit);
      update ingredients set stock = stock + back where id = i.id returning stock into bal;
      insert into ingredient_log (ingredient_id, kind, qty, unit, balance, order_id) values (i.id, 'cancelacion', back, i.unit, bal, new.id);
    end loop;
  exception when others then
    raise warning 'inventario: %', sqlerrm;
  end;
  return new;
end $$;
drop trigger if exists orders_restore_ingredients on orders;
create trigger orders_restore_ingredients after update on orders
  for each row when (new.status = 'cancelado' and old.status <> 'cancelado') execute function restore_ingredients();

notify pgrst, 'reload schema';
