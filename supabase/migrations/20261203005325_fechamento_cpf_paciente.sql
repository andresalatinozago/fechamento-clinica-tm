
alter table public.fechamentos add column if not exists paciente_cpf text;

create or replace function public.paciente_para_app(p_amigo_id bigint)
 returns jsonb language sql stable security definer set search_path to 'public' as $function$
  select jsonb_strip_nulls(jsonb_build_object(
    'nome', coalesce(p.nome, a.nome),
    'cpf', nullif(p.cpf, ''),
    'cpf_parcial', nullif(a.cpf_parcial, '')))
  from (select p_amigo_id as id) x
  left join pacientes p on p.amigo_id = x.id
  left join amigo.pacientes a on a.id = x.id
  limit 1;
$function$;

create or replace function public.paciente_gravar_cpf(p_fechamento uuid, p_cpf text)
 returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare v_cpf text := regexp_replace(coalesce(p_cpf, ''), '\D', '', 'g'); v_pac bigint; v_ok boolean := false;
begin
  if length(v_cpf) <> 11 then return jsonb_build_object('ok', false, 'erro', 'cpf inválido'); end if;
  select a.paciente_id into v_pac from atendimentos a where a.fonte_ref = 'app:' || p_fechamento;
  if v_pac is null then return jsonb_build_object('ok', false, 'erro', 'atendimento não encontrado'); end if;
  begin
    update pacientes set cpf = v_cpf, cpf_fonte = 'app', cpf_conferido_em = now()
     where id = v_pac and coalesce(cpf, '') is distinct from v_cpf;
    v_ok := true;
  exception when unique_violation then v_ok := false;
  end;
  return jsonb_build_object('ok', v_ok, 'paciente_id', v_pac);
end $$;
revoke all on function public.paciente_gravar_cpf(uuid, text) from public, anon, authenticated;
grant execute on function public.paciente_gravar_cpf(uuid, text) to service_role;
