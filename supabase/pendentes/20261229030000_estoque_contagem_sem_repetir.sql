-- Contagem também pelo sistema (pedido do André em 28/12/2026). p_id evita gravar duas vezes.
drop function if exists public.estoque_registrar_contagem(jsonb, text, date);
create or replace function public.estoque_registrar_contagem(p_itens jsonb, p_obs text default null, p_data date default null, p_id uuid default null)
 returns uuid language plpgsql security definer set search_path to '' as $function$
declare cid uuid; it jsonb; esp numeric; cnt numeric; d date;
begin
  d := coalesce(p_data, (now() at time zone 'America/Sao_Paulo')::date);
  insert into public.estoque_contagens (id, data, obs) values (coalesce(p_id, gen_random_uuid()), d, p_obs) on conflict (id) do nothing returning id into cid;
  if cid is null then return p_id; end if;
  for it in select * from jsonb_array_elements(p_itens) loop
    cnt := (it->>'contado')::numeric;
    if cnt is null then continue; end if;
    select coalesce(sum(quantidade), 0) into esp from public.estoque_movimentos where produto_id = (it->>'produto_id')::int;
    insert into public.estoque_contagem_itens (contagem_id, produto_id, esperado, contado) values (cid, (it->>'produto_id')::int, esp, cnt);
    insert into public.estoque_movimentos (produto_id, tipo, quantidade, data, contagem_id, obs) values ((it->>'produto_id')::int, 'ajuste', cnt - esp, d, cid, 'contagem');
  end loop;
  return cid;
end $function$;
revoke all on function public.estoque_registrar_contagem(jsonb, text, date, uuid) from public, anon, authenticated;
grant execute on function public.estoque_registrar_contagem(jsonb, text, date, uuid) to service_role;
