-- Caja (cierres) y ventas a crédito. Se puede ejecutar más de una vez.
-- Ejecutar DESPUÉS de actualizar.sql: Supabase > SQL Editor > pegar completo > Run
-- Solo el dueño puede dar créditos, registrar abonos y cerrar caja.

alter table orders add column if not exists on_credit boolean not null default false;

-- Crédito de un pedido: a quién se le fió y datos para cobrarle
create table if not exists credits (
  id bigint generated always as identity primary key,
  order_id uuid not null unique references orders on delete cascade,
  customer_name text not null,
  phone text,
  id_number text,
  due_date date,
  note text,
  granted_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  settled_at timestamptz                      -- cuando se terminó de pagar
);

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

alter table credits enable row level security;
alter table credit_payments enable row level security;
alter table cash_closings enable row level security;
drop policy if exists "dueño" on credits;         create policy "dueño" on credits         for select to authenticated using (is_owner());
drop policy if exists "dueño" on credit_payments; create policy "dueño" on credit_payments for select to authenticated using (is_owner());
drop policy if exists "dueño" on cash_closings;   create policy "dueño" on cash_closings   for select to authenticated using (is_owner());
drop policy if exists "dueño crea" on cash_closings; create policy "dueño crea" on cash_closings for insert to authenticated with check (is_owner());

-- Dar crédito a un pedido (el pedido queda sin pagar y deja de pedir cobro)
create or replace function grant_credit(p_order uuid, p_name text, p_phone text, p_id text, p_due date, p_note text) returns void
language plpgsql security definer set search_path = public as $$
declare o orders;
begin
  if not is_owner() then raise exception 'Solo el dueño puede dar crédito'; end if;
  if nullif(trim(p_name), '') is null then raise exception 'Escribe el nombre de la persona'; end if;
  select * into o from orders where id = p_order for update;
  if not found then raise exception 'El pedido no existe'; end if;
  if o.status = 'cancelado' then raise exception 'El pedido está cancelado'; end if;
  if o.paid then raise exception 'El pedido ya está pagado'; end if;
  if o.on_credit then raise exception 'El pedido ya está a crédito'; end if;
  insert into credits (order_id, customer_name, phone, id_number, due_date, note)
    values (p_order, trim(p_name), nullif(trim(p_phone), ''), nullif(trim(p_id), ''), p_due, nullif(trim(p_note), ''));
  update orders set on_credit = true where id = p_order;
end $$;
grant execute on function grant_credit(uuid, text, text, text, date, text) to authenticated;

-- Registrar un abono. Al llegar a cero el pedido pasa a pagado
create or replace function pay_credit(p_credit bigint, p_usd numeric, p_method bigint, p_amount numeric, p_note text) returns void
language plpgsql security definer set search_path = public as $$
declare c credits; o orders; m payment_methods; debt numeric;
begin
  if not is_owner() then raise exception 'Solo el dueño puede registrar abonos'; end if;
  select * into c from credits where id = p_credit for update;
  if not found then raise exception 'El crédito no existe'; end if;
  if c.settled_at is not null then raise exception 'Este crédito ya está pagado'; end if;
  select * into m from payment_methods where id = p_method;
  if not found then raise exception 'Elige la forma de pago'; end if;
  select * into o from orders where id = c.order_id;
  debt := o.total_usd - coalesce((select sum(amount_usd) from credit_payments where credit_id = p_credit), 0);
  if p_usd is null or p_usd <= 0 then raise exception 'El abono debe ser mayor a 0'; end if;
  if p_usd > debt + 0.005 then raise exception 'El abono es mayor a lo que debe (%)', round(debt, 2); end if;
  insert into credit_payments (credit_id, amount_usd, method_id, currency, amount, note)
    values (p_credit, p_usd, p_method, m.currency, p_amount, nullif(trim(p_note), ''));
  if debt - p_usd < 0.005 then
    update credits set settled_at = now() where id = p_credit;
    update orders set paid = true, paid_at = now() where id = c.order_id;
  end if;
end $$;
grant execute on function pay_credit(bigint, numeric, bigint, numeric, text) to authenticated;

-- Anular un crédito (solo si todavía no tiene abonos)
create or replace function revoke_credit(p_order uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_owner() then raise exception 'Solo el dueño puede anular créditos'; end if;
  if exists (select 1 from credit_payments p join credits c on c.id = p.credit_id where c.order_id = p_order) then
    raise exception 'Este crédito ya tiene abonos y no se puede anular';
  end if;
  delete from credits where order_id = p_order;
  update orders set on_credit = false where id = p_order;
end $$;
grant execute on function revoke_credit(uuid) to authenticated;

notify pgrst, 'reload schema';
