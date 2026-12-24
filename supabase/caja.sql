-- Caja (cierres) y ventas a crédito con clientes registrados. Se puede ejecutar más de una vez, también si ya tenías la versión anterior.
-- Ejecutar DESPUÉS de actualizar.sql: Supabase > SQL Editor > pegar completo > Run
-- Solo el dueño puede dar créditos, registrar abonos y cerrar caja.

alter table orders add column if not exists on_credit boolean not null default false;

-- Clientes que compran a crédito (frecuentes): se registran una vez y luego solo se eligen
create table if not exists credit_customers (
  id bigint generated always as identity primary key,
  name text not null,
  phone text,
  id_number text,
  note text,
  created_at timestamptz not null default now()
);

-- Crédito de un pedido: a qué cliente se le fió y cuánto (se puede editar el monto)
create table if not exists credits (
  id bigint generated always as identity primary key,
  order_id uuid not null unique references orders on delete cascade,
  customer_id bigint not null references credit_customers on delete restrict,
  amount_usd numeric not null,
  due_date date,
  note text,
  granted_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  settled_at timestamptz                      -- cuando se terminó de pagar
);

-- Si ya tenías la versión anterior: pasa los datos al formato nuevo (clientes, monto) y quita las columnas viejas
alter table credits add column if not exists customer_id bigint references credit_customers on delete restrict;
alter table credits add column if not exists amount_usd numeric;
do $$ declare r record; cid bigint; begin
  if exists (select 1 from information_schema.columns where table_name = 'credits' and column_name = 'customer_name') then
    for r in select distinct on (lower(customer_name), coalesce(phone, '')) customer_name, phone, id_number
             from credits where customer_id is null order by lower(customer_name), coalesce(phone, ''), created_at loop
      insert into credit_customers (name, phone, id_number) values (r.customer_name, r.phone, r.id_number) returning id into cid;
      update credits set customer_id = cid where customer_id is null and lower(customer_name) = lower(r.customer_name) and coalesce(phone, '') = coalesce(r.phone, '');
    end loop;
  end if;
end $$;
update credits set amount_usd = (select total_usd from orders where orders.id = credits.order_id) where amount_usd is null;
alter table credits alter column customer_id set not null;
alter table credits alter column amount_usd set not null;
alter table credits drop column if exists customer_name;
alter table credits drop column if exists phone;
alter table credits drop column if exists id_number;

-- Abonos: cada pago parcial o total del crédito. "amount" va en la moneda del método de pago
create table if not exists credit_payments (
  id bigint generated always as identity primary key,
  credit_id bigint not null references credits on delete cascade,
  amount_usd numeric not null check (amount_usd > 0),
  method_id bigint references payment_methods on delete set null,
  currency text not null,
  amount numeric not null,
  note text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);

-- Cierres de caja: "lines" guarda por forma de pago lo esperado, lo contado y la diferencia
create table if not exists cash_closings (
  id bigint generated always as identity primary key,
  from_at timestamptz not null,
  to_at timestamptz not null,
  lines jsonb not null,
  credit_usd numeric not null default 0,      -- vendido a crédito en el período (no entra en caja)
  note text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);

-- Historial crediticio: cada crédito dado, abono y ajuste de monto. "amount_usd" suma a la deuda (+) o la baja (−)
create table if not exists credit_log (
  id bigint generated always as identity primary key,
  customer_id bigint not null references credit_customers on delete cascade,
  credit_id bigint references credits on delete set null,
  kind text not null check (kind in ('credito','abono','ajuste')),
  amount_usd numeric not null,
  balance numeric,                            -- lo que debía el cliente después de este movimiento
  note text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);
create index if not exists credit_log_customer on credit_log (customer_id, created_at desc);
do $$ begin
  if not exists (select 1 from credit_log) then
    insert into credit_log (customer_id, credit_id, kind, amount_usd, note, created_at)
      select c.customer_id, c.id, 'credito', c.amount_usd, 'Pedido #' || o.number, c.created_at from credits c join orders o on o.id = c.order_id;
    insert into credit_log (customer_id, credit_id, kind, amount_usd, note, created_at)
      select c.customer_id, p.credit_id, 'abono', -p.amount_usd, p.note, p.created_at from credit_payments p join credits c on c.id = p.credit_id;
  end if;
end $$;

alter table credit_customers enable row level security;
alter table credit_log enable row level security;
alter table credits enable row level security;
alter table credit_payments enable row level security;
alter table cash_closings enable row level security;
drop policy if exists "dueño" on credit_customers; create policy "dueño" on credit_customers for all to authenticated using (is_owner()) with check (is_owner());
drop policy if exists "dueño" on credit_log;       create policy "dueño" on credit_log       for select to authenticated using (is_owner());
drop policy if exists "dueño" on credits;         create policy "dueño" on credits         for select to authenticated using (is_owner());
drop policy if exists "dueño" on credit_payments; create policy "dueño" on credit_payments for select to authenticated using (is_owner());
drop policy if exists "dueño" on cash_closings;   create policy "dueño" on cash_closings   for select to authenticated using (is_owner());
drop policy if exists "dueño crea" on cash_closings; create policy "dueño crea" on cash_closings for insert to authenticated with check (is_owner());

-- Lo que debe un cliente en total (créditos de pedidos no cancelados menos sus abonos)
create or replace function cust_debt(p_customer bigint) returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(c.amount_usd - coalesce((select sum(p.amount_usd) from credit_payments p where p.credit_id = c.id), 0)), 0)
  from credits c join orders o on o.id = c.order_id where c.customer_id = p_customer and o.status <> 'cancelado';
$$;
revoke execute on function cust_debt(bigint) from public, anon, authenticated;

-- Dar crédito a un pedido. Con p_customer se elige un cliente registrado; sin él se registra uno nuevo con p_name, p_phone y p_id
drop function if exists grant_credit(uuid, text, text, text, date, text);
create or replace function grant_credit(p_order uuid, p_customer bigint, p_name text, p_phone text, p_id text, p_due date, p_note text) returns void
language plpgsql security definer set search_path = public as $$
declare o orders; cid bigint := p_customer; cr bigint;
begin
  if not is_owner() then raise exception 'Solo el dueño puede dar crédito'; end if;
  select * into o from orders where id = p_order for update;
  if not found then raise exception 'El pedido no existe'; end if;
  if o.status = 'cancelado' then raise exception 'El pedido está cancelado'; end if;
  if o.paid then raise exception 'El pedido ya está pagado'; end if;
  if o.on_credit then raise exception 'El pedido ya está a crédito'; end if;
  if cid is null then
    if nullif(trim(p_name), '') is null then raise exception 'Elige un cliente o escribe su nombre'; end if;
    insert into credit_customers (name, phone, id_number) values (trim(p_name), nullif(trim(p_phone), ''), nullif(trim(p_id), '')) returning id into cid;
  elsif not exists (select 1 from credit_customers where id = cid) then raise exception 'El cliente no existe';
  end if;
  insert into credits (order_id, customer_id, amount_usd, due_date, note) values (p_order, cid, o.total_usd, p_due, nullif(trim(p_note), '')) returning id into cr;
  update orders set on_credit = true where id = p_order;
  insert into credit_log (customer_id, credit_id, kind, amount_usd, balance, note) values (cid, cr, 'credito', o.total_usd, cust_debt(cid), 'Pedido #' || o.number);
end $$;
grant execute on function grant_credit(uuid, bigint, text, text, text, date, text) to authenticated;

-- Abono de un cliente: se descuenta de sus créditos más viejos primero. Cada crédito que llega a 0 queda pagado
drop function if exists pay_credit(bigint, numeric, bigint, numeric, text);
create or replace function pay_customer_credit(p_customer bigint, p_usd numeric, p_method bigint, p_amount numeric, p_note text) returns void
language plpgsql security definer set search_path = public as $$
declare m payment_methods; c record; debt numeric; take numeric; left_usd numeric := p_usd; left_amt numeric := p_amount; amt numeric;
begin
  if not is_owner() then raise exception 'Solo el dueño puede registrar abonos'; end if;
  select * into m from payment_methods where id = p_method;
  if not found then raise exception 'Elige la forma de pago'; end if;
  if p_usd is null or p_usd <= 0 then raise exception 'El abono debe ser mayor a 0'; end if;
  debt := cust_debt(p_customer);
  if p_usd > debt + 0.005 then raise exception 'El abono es mayor a lo que debe (%)', round(debt, 2); end if;
  for c in select cr.id, cr.order_id, cr.amount_usd - coalesce((select sum(p.amount_usd) from credit_payments p where p.credit_id = cr.id), 0) as owed
           from credits cr join orders o on o.id = cr.order_id
           where cr.customer_id = p_customer and cr.settled_at is null and o.status <> 'cancelado' order by cr.created_at, cr.id for update of cr loop
    exit when left_usd < 0.005;
    take := least(left_usd, c.owed);
    amt := case when left_usd - take < 0.005 then left_amt else round(p_amount * take / p_usd, 2) end;
    insert into credit_payments (credit_id, amount_usd, method_id, currency, amount, note) values (c.id, take, p_method, m.currency, amt, nullif(trim(p_note), ''));
    if c.owed - take < 0.005 then
      update credits set settled_at = now() where id = c.id;
      update orders set paid = true, paid_at = now() where id = c.order_id;
    end if;
    left_usd := left_usd - take; left_amt := left_amt - amt;
  end loop;
  insert into credit_log (customer_id, kind, amount_usd, balance, note) values (p_customer, 'abono', -p_usd, cust_debt(p_customer), nullif(trim(p_note), ''));
end $$;
grant execute on function pay_customer_credit(bigint, numeric, bigint, numeric, text) to authenticated;

-- Editar el monto de un crédito (queda en el historial con el monto anterior, el nuevo y el motivo)
create or replace function edit_credit(p_credit bigint, p_amount numeric, p_note text) returns void
language plpgsql security definer set search_path = public as $$
declare c credits; paid numeric;
begin
  if not is_owner() then raise exception 'Solo el dueño puede editar créditos'; end if;
  select * into c from credits where id = p_credit for update;
  if not found then raise exception 'El crédito no existe'; end if;
  if c.settled_at is not null then raise exception 'Este crédito ya está pagado'; end if;
  select coalesce(sum(amount_usd), 0) into paid from credit_payments where credit_id = p_credit;
  if p_amount is null or p_amount < paid - 0.005 or p_amount <= 0 then raise exception 'El monto no puede ser menor a lo ya abonado (%)', round(paid, 2); end if;
  update credits set amount_usd = p_amount where id = p_credit;
  if p_amount - paid < 0.005 then
    update credits set settled_at = now() where id = p_credit;
    update orders set paid = true, paid_at = now() where id = c.order_id;
  end if;
  insert into credit_log (customer_id, credit_id, kind, amount_usd, balance, note)
    values (c.customer_id, p_credit, 'ajuste', p_amount - c.amount_usd, cust_debt(c.customer_id),
            format('Monto editado de $%s a $%s', round(c.amount_usd, 2), round(p_amount, 2)) || coalesce(': ' || nullif(trim(p_note), ''), ''));
end $$;
grant execute on function edit_credit(bigint, numeric, text) to authenticated;

-- Anular un crédito (solo si todavía no tiene abonos)
create or replace function revoke_credit(p_order uuid) returns void
language plpgsql security definer set search_path = public as $$
declare c credits; n int;
begin
  if not is_owner() then raise exception 'Solo el dueño puede anular créditos'; end if;
  select * into c from credits where order_id = p_order;
  if not found then return; end if;
  if exists (select 1 from credit_payments where credit_id = c.id) then raise exception 'Este crédito ya tiene abonos y no se puede anular'; end if;
  select number into n from orders where id = p_order;
  delete from credits where id = c.id;
  update orders set on_credit = false where id = p_order;
  insert into credit_log (customer_id, kind, amount_usd, balance, note) values (c.customer_id, 'ajuste', -c.amount_usd, cust_debt(c.customer_id), 'Crédito anulado (pedido #' || n || ')');
end $$;
grant execute on function revoke_credit(uuid) to authenticated;

notify pgrst, 'reload schema';
