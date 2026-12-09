create or replace function public.nf_emitir_fechamento(p_fechamento uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_ids bigint[]; v_n int; v_req bigint; v_erro text;
begin
  if not exists (select 1 from vault.secrets where name = 'GITHUB_DISPATCH_TOKEN') then
    return jsonb_build_object('ok', false, 'erro', 'emissão automática ainda não ligada (falta o token do GitHub)');
  end if;
  v_ids := nf_do_fechamento(p_fechamento);
  if coalesce(array_length(v_ids, 1), 0) = 0 then return jsonb_build_object('ok', false, 'erro', 'nenhuma nota para hoje'); end if;
  update notas_fiscais set entrega_auto = true where id = any(v_ids);
  v_n := nf_aprovar(v_ids, 'app');
  begin
    v_req := nf_disparar(v_ids);
  exception when others then v_erro := sqlerrm; end;
  update fechamentos set nf_emitir_agora = true where id = p_fechamento;
  return jsonb_build_object('ok', v_erro is null, 'notas', to_jsonb(v_ids), 'aprovadas', v_n, 'req', v_req, 'erro', v_erro);
end $$;
