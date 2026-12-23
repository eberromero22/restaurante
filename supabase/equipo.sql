-- Equipo: permite borrar la cuenta completa de un empleado (así su correo se puede volver a usar).
-- Se puede ejecutar más de una vez. Supabase > SQL Editor > pegar completo > Run

create or replace function delete_staff(p_user uuid) returns void
language plpgsql security definer set search_path = public, auth as $$
begin
  if not is_owner() then raise exception 'Solo el dueño puede quitar usuarios'; end if;
  if p_user = auth.uid() then raise exception 'No puedes quitarte a ti mismo'; end if;
  delete from auth.users where id = p_user;   -- también borra su fila en staff
end $$;
grant execute on function delete_staff(uuid) to authenticated;

-- Limpieza única: cuentas que quedaron creadas sin acceso al panel (por los intentos anteriores)
delete from auth.users
where email in ('ebercoin30@gmail.com', 'takumagiro@gmail.com')
  and id not in (select user_id from staff);

notify pgrst, 'reload schema';
