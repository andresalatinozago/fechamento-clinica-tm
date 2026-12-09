
create or replace function public.nf_para_entrega(p_ids bigint[])
 returns table(id bigint, numero text, tipo text, valor numeric, parcela text, prevista_para date, emitida_em date, emissao_status text, emissao_erro text, pos_erro text, entrega_auto boolean, pagador_nome text, pagador_celular text, tomador_nome text, nota_em_outro_nome boolean, amigo_nf_link text, amigo_recibo_link text, whatsapp_enviado_em timestamp with time zone, planilha_atualizada_em timestamp with time zone, fechamento_id uuid, planilha_aba text, planilha_linha integer, nome_fechamento text, com_recibo boolean)
 language sql stable security definer
 set search_path to 'public'
as $function$
  select n.id, n.numero, n.tipo, n.valor, n.parcela, n.prevista_para, n.emitida_em,
         n.emissao_status, n.emissao_erro, n.pos_erro, n.entrega_auto,
         p.nome,
         regexp_replace(coalesce(nullif(regexp_replace(coalesce(p.celular, ''), '\D', '', 'g'), ''), a.telefone, ''), '\D', '', 'g'),
         coalesce(case when n.fonte = 'app' then nullif(trim(n.tomador), '') end, t.nome, p.nome),
         (n.tomador_paciente_id is not null and n.tomador_paciente_id <> n.paciente_id)
           or (n.fonte = 'app' and n.cpf_tomador is not null and regexp_replace(n.cpf_tomador, '\D', '', 'g') <> regexp_replace(coalesce(p.cpf, ''), '\D', '', 'g')),
         n.amigo_nf_link, n.amigo_recibo_link, n.whatsapp_enviado_em, n.planilha_atualizada_em,
         f.id, f.planilha_aba, f.planilha_linha, f.paciente_nome, coalesce(n.com_recibo, n.tipo = 'consulta')
  from notas_fiscais n
  left join pacientes p on p.id = n.paciente_id
  left join amigo.pacientes a on a.id = p.amigo_id
  left join pacientes t on t.id = n.tomador_paciente_id
  left join fechamentos f on f.id = (case when n.fonte_ref ~ '^app:[0-9a-f-]{36}' then substring(n.fonte_ref from 5 for 36)::uuid end)
  where n.id = any(p_ids)
  order by n.id;
$function$;

create or replace function public.paciente_celular_do_amigo()
 returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if coalesce(new.celular, '') = '' and new.amigo_id is not null then
    select nullif(a.telefone, '') into new.celular from amigo.pacientes a where a.id = new.amigo_id;
  end if;
  return new;
end $$;
drop trigger if exists trg_paciente_celular_do_amigo on public.pacientes;
create trigger trg_paciente_celular_do_amigo before insert or update of amigo_id, celular on public.pacientes
  for each row execute function public.paciente_celular_do_amigo();

create or replace function amigo.preencher_celular_paciente()
 returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if coalesce(new.telefone, '') <> '' then
    update public.pacientes set celular = new.telefone
     where amigo_id = new.id and coalesce(celular, '') = '';
  end if;
  return new;
end $$;
drop trigger if exists trg_amigo_preencher_celular on amigo.pacientes;
create trigger trg_amigo_preencher_celular after insert or update of telefone on amigo.pacientes
  for each row execute function amigo.preencher_celular_paciente();

update public.pacientes p set celular = a.telefone
  from amigo.pacientes a
 where a.id = p.amigo_id and coalesce(p.celular, '') = '' and coalesce(a.telefone, '') <> '';
