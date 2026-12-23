-- Pedido do André, 22/12/2026: tirar nota pendente, pacote com mais de uma pessoa, ver e editar todos os pacotes.
alter table public.notas_fiscais add column if not exists removida_em timestamptz, add column if not exists removida_por text,
  add column if not exists valor_planilha numeric, add column if not exists pacote_ref text;
comment on column public.notas_fiscais.removida_em is 'Tirada pelo sistema web. O sync da planilha não traz de volta.';
comment on column public.notas_fiscais.valor_planilha is 'Valor que está na planilha quando o sistema mudou o valor da nota. Evita que o sync desfaça ou duplique.';
comment on column public.notas_fiscais.pacote_ref is 'Pacote a que a nota pertence, gravado quando o pacote é editado no sistema.';
alter table public.nf_pacotes add column if not exists pessoas jsonb;

-- Todas as notas que pertencem a um pacote, com a chave do pacote
create or replace view public.v_nf_pacote_itens with (security_invoker = true) as
with b as (
  select n.id, n.paciente_id, n.atendimento_id, n.fonte, n.fonte_ref, n.status, n.emissao_status, n.numero, n.tipo, n.valor, n.valor_total_pacote,
    n.parcela, n.prevista_para, n.emitida_em, n.obs, n.nfse_link, n.nome_planilha,
    coalesce(p.nome, n.nome_planilha) as paciente,
    coalesce(nullif(btrim(n.tomador), ''), tp.nome, p.nome, n.nome_planilha) as pessoa,
    regexp_replace(coalesce(n.cpf_tomador, case when n.tomador_paciente_id is not null then tp.cpf else p.cpf end, ''), '\D', '', 'g') as cpf,
    substring(n.parcela from '^(\d{1,3})/\d')::int as k, substring(n.parcela from '^\d{1,3}/(\d{1,3})')::int as de,
    case when n.pacote_ref is not null then n.pacote_ref
         when n.fonte_ref like 'pacote:%' then 'pacote:' || split_part(n.fonte_ref, ':', 2)
         when n.fonte_ref ~ '^app:[0-9a-f-]{36}' then substring(n.fonte_ref from 1 for 40) end as fixa,
    md5(concat_ws('|', n.fonte, coalesce(n.paciente_id::text, norm_nome(n.nome_planilha)), norm_nome(coalesce(n.tomador, '')),
        coalesce(n.valor_total_pacote, 0)::numeric(12,2), split_part(coalesce(n.parcela, ''), '/', 2))) as solta
  from public.notas_fiscais n
  left join public.pacientes p on p.id = n.paciente_id
  left join public.pacientes tp on tp.id = n.tomador_paciente_id
  where n.fonte in ('app', 'planilha_nf') and (n.status <> 'anulada' or n.pacote_ref is not null or n.fonte_ref like 'pacote:%' or n.fonte_ref like 'app:%')
), l as (
  select b.*, case when fixa is null and k <= lag(k) over (partition by fixa, solta order by prevista_para nulls first, id) then 1 else 0 end as quebra from b
), s as (
  select l.*, sum(quebra) over (partition by fixa, solta order by prevista_para nulls first, id) as seq from l
), c as (
  select s.*, coalesce(fixa, 'solto:' || solta || ':' || seq) as pacote from s
), g as (
  select pacote from c group by pacote
  having bool_or(pacote like 'pacote:%') or (bool_or(k is not null) and (max(de) > 1 or count(*) filter (where k is not null) > 1)) or bool_or(status = 'programada')
)
select c.id, c.pacote, c.paciente_id, c.atendimento_id, c.fonte, c.fonte_ref, c.status, c.emissao_status, c.numero, coalesce(c.tipo, 'consulta') as tipo, c.valor,
  c.valor_total_pacote, c.parcela, c.k, c.prevista_para, c.emitida_em, c.obs, c.nfse_link, c.nome_planilha, c.paciente, c.pessoa, c.cpf,
  (c.status in ('programada', 'pendente') and coalesce(c.emissao_status, '') not in ('aprovada', 'enviando', 'emitida')) as editavel
from c join g using (pacote);
revoke all on public.v_nf_pacote_itens from anon, authenticated;

-- Numeração k/N por pessoa e total, só nos pacotes criados no sistema
create or replace function public.nf_pacote_renumerar(p_pacote text) returns void language plpgsql security definer set search_path to 'public' as $f$
declare v_id bigint;
begin
  if p_pacote !~ '^pacote:\d+$' then return; end if;
  v_id := split_part(p_pacote, ':', 2)::bigint;
  with x as (
    select id, row_number() over w as k, count(*) over (partition by coalesce(cpf_tomador, ''), norm_nome(coalesce(tomador, ''))) as n,
           sum(valor) over () as t
    from notas_fiscais where fonte_ref like p_pacote || ':%' and status <> 'anulada'
    window w as (partition by coalesce(cpf_tomador, ''), norm_nome(coalesce(tomador, '')) order by prevista_para, id))
  update notas_fiscais n set parcela = x.k || '/' || x.n, valor_total_pacote = x.t from x
   where n.id = x.id and (n.parcela, n.valor_total_pacote) is distinct from (x.k || '/' || x.n, x.t);
  update nf_pacotes k set valor_total = coalesce(s.t, 0), n_parcelas = coalesce(s.n, 0)
    from (select sum(valor) t, count(*)::int n from notas_fiscais where fonte_ref like p_pacote || ':%' and status <> 'anulada') s where k.id = v_id;
end $f$;

-- Tirar uma nota que ainda não foi emitida (do sistema, do fechamento ou da planilha)
create or replace function public.sistema_nf_parcela_anular(p_id bigint, p_por text) returns jsonb language plpgsql security definer set search_path to 'public' as $f$
declare v_hoje date := (now() at time zone 'America/Sao_Paulo')::date; v record;
begin
  select * into v from notas_fiscais where id = p_id for update;
  if v.id is null then return jsonb_build_object('ok', false, 'erro', 'Nota não encontrada'); end if;
  if v.fonte not in ('app', 'planilha_nf') or v.status not in ('programada', 'pendente') or v.emissao_status in ('aprovada', 'enviando', 'emitida') then
    return jsonb_build_object('ok', false, 'erro', 'Essa nota já foi emitida, está sendo emitida ou já foi tirada');
  end if;
  update notas_fiscais set status = 'anulada', removida_em = now(), removida_por = p_por,
    obs = concat_ws('. ', obs, 'Tirada por ' || replace(p_por, 'sistema:', '') || ' em ' || to_char(v_hoje, 'DD/MM/YY'))
  where id = p_id;
  if v.fonte_ref like 'pacote:%' then perform nf_pacote_renumerar('pacote:' || split_part(v.fonte_ref, ':', 2)); end if;
  return jsonb_build_object('ok', true);
end $f$;

create or replace function public.sistema_nf_parcela_alterar(p_id bigint, p_data date, p_valor numeric, p_por text) returns jsonb language plpgsql security definer set search_path to 'public' as $f$
declare v_hoje date := (now() at time zone 'America/Sao_Paulo')::date; v record;
begin
  select * into v from notas_fiscais where id = p_id for update;
  if v.id is null then return jsonb_build_object('ok', false, 'erro', 'Nota não encontrada'); end if;
  if v.fonte not in ('app', 'planilha_nf') or v.status not in ('programada', 'pendente') or v.emissao_status in ('aprovada', 'enviando', 'emitida') then
    return jsonb_build_object('ok', false, 'erro', 'Essa nota já foi emitida, está sendo emitida ou foi tirada');
  end if;
  if p_data is not null and p_data is distinct from v.prevista_para and p_data < v_hoje then return jsonb_build_object('ok', false, 'erro', 'Data no passado'); end if;
  if p_valor is not null and p_valor <= 0 then return jsonb_build_object('ok', false, 'erro', 'Valor inválido'); end if;
  update notas_fiscais set
    prevista_planilha = case when p_data is not null and p_data is distinct from prevista_para then coalesce(prevista_planilha, prevista_para) else prevista_planilha end,
    valor_planilha = case when p_valor is not null and p_valor is distinct from valor then coalesce(valor_planilha, valor) else valor_planilha end,
    prevista_para = coalesce(p_data, prevista_para),
    valor = coalesce(p_valor, valor),
    status = case when coalesce(p_data, prevista_para, v_hoje) <= v_hoje then 'pendente' else 'programada' end,
    obs = concat_ws('. ', obs, 'Alterada por ' || replace(p_por, 'sistema:', '') || ' em ' || to_char(v_hoje, 'DD/MM/YY')
          || case when p_data is not null and p_data <> v.prevista_para then ' (data de ' || to_char(v.prevista_para, 'DD/MM/YY') || ')' else '' end
          || case when p_valor is not null and p_valor <> v.valor then ' (valor de R$ ' || replace(v.valor::text, '.', ',') || ')' else '' end)
  where id = p_id;
  if v.fonte_ref like 'pacote:%' then perform nf_pacote_renumerar('pacote:' || split_part(v.fonte_ref, ':', 2)); end if;
  return jsonb_build_object('ok', true);
end $f$;

-- Criar pacote com uma ou mais pessoas (basta nome e CPF; não precisa ter cadastro)
create or replace function public.sistema_nf_pacote_criar(p jsonb, p_por text) returns jsonb language plpgsql security definer set search_path to 'public' as $f$
declare
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  v_pac record; v_at bigint; v_cpf text; v_tom text; v_tipo text; v_n int; v_seq int := 0; v_k int; v_tpac bigint;
  v_it jsonb; v_pe jsonb; v_pessoas jsonb; v_ok jsonb := '[]'; v_data date; v_valor numeric; v_total numeric := 0; v_qtd int := 0; v_id bigint; v_obs text;
begin
  if coalesce(p->>'chave', '') <> '' then
    select id into v_id from nf_pacotes where chave = p->>'chave';
    if v_id is not null then return jsonb_build_object('ok', true, 'pacote_id', v_id, 'repetido', true); end if;
  end if;
  select id, nome, cpf into v_pac from pacientes where id = (p->>'paciente_id')::bigint;
  if v_pac.id is null then return jsonb_build_object('ok', false, 'erro', 'Paciente não encontrada'); end if;
  v_at := nullif(p->>'atendimento_id', '')::bigint;
  if v_at is not null and not exists (select 1 from atendimentos where id = v_at and paciente_id = v_pac.id) then
    return jsonb_build_object('ok', false, 'erro', 'Atendimento não é dessa paciente');
  end if;
  v_tipo := p->>'tipo';
  if v_tipo is null or v_tipo not in ('consulta', 'imposto') then return jsonb_build_object('ok', false, 'erro', 'Tipo: consulta ou imposto'); end if;
  if jsonb_typeof(p->'whatsapp') is distinct from 'boolean' then
    return jsonb_build_object('ok', false, 'erro', 'Escolha se as notas vão no WhatsApp automaticamente (Sim ou Não)');
  end if;
  v_pessoas := case when jsonb_typeof(p->'pessoas') = 'array' and jsonb_array_length(p->'pessoas') > 0 then p->'pessoas'
    else jsonb_build_array(jsonb_build_object('tomador', p->>'tomador', 'cpf', p->>'cpf', 'frequencia', p->>'frequencia', 'parcelas', p->'parcelas')) end;
  if jsonb_array_length(v_pessoas) > 6 then return jsonb_build_object('ok', false, 'erro', 'Até 6 pessoas por pacote'); end if;
  for v_pe in select * from jsonb_array_elements(v_pessoas) loop
    v_tom := btrim(regexp_replace(coalesce(v_pe->>'tomador', ''), '\s+', ' ', 'g'));
    if length(v_tom) < 3 then return jsonb_build_object('ok', false, 'erro', 'Nome completo de quem recebe a nota'); end if;
    v_cpf := regexp_replace(coalesce(v_pe->>'cpf', ''), '\D', '', 'g');
    if v_cpf = '' and lower(v_tom) = lower(v_pac.nome) then v_cpf := regexp_replace(coalesce(v_pac.cpf, ''), '\D', '', 'g'); end if;
    if length(v_cpf) not in (11, 14) then return jsonb_build_object('ok', false, 'erro', 'CPF de ' || v_tom || ' (11 números)'); end if;
    if exists (select 1 from jsonb_array_elements(v_ok) o where o->>'cpf' = v_cpf) then return jsonb_build_object('ok', false, 'erro', 'O CPF de ' || v_tom || ' está repetido no pacote'); end if;
    v_n := jsonb_array_length(coalesce(v_pe->'parcelas', '[]'));
    if v_n < 1 or v_n > 36 then return jsonb_build_object('ok', false, 'erro', v_tom || ': de 1 a 36 notas'); end if;
    for v_it in select * from jsonb_array_elements(v_pe->'parcelas') loop
      v_data := (v_it->>'data')::date; v_valor := (v_it->>'valor')::numeric;
      if v_data is null or v_data < v_hoje then return jsonb_build_object('ok', false, 'erro', v_tom || ': tem nota com data no passado'); end if;
      if v_valor is null or v_valor <= 0 then return jsonb_build_object('ok', false, 'erro', v_tom || ': tem nota sem valor'); end if;
      v_total := v_total + v_valor; v_qtd := v_qtd + 1;
    end loop;
    v_ok := v_ok || jsonb_build_array(jsonb_build_object('tomador', v_tom, 'cpf', v_cpf, 'parcelas', v_pe->'parcelas',
      'frequencia', case when v_pe->>'frequencia' in ('Mensal', '30 dias', '15 dias') then v_pe->>'frequencia' else 'Mensal' end));
  end loop;
  v_obs := nullif(btrim(coalesce(p->>'obs', '')), '');

  insert into nf_pacotes (chave, paciente_id, atendimento_id, tomador, cpf, tipo, valor_total, n_parcelas, frequencia, com_recibo, whatsapp, obs, criado_por, pessoas)
  values (nullif(p->>'chave', ''), v_pac.id, v_at, v_ok->0->>'tomador', v_ok->0->>'cpf', v_tipo, v_total, v_qtd, v_ok->0->>'frequencia',
          coalesce((p->>'recibo')::boolean, v_tipo = 'consulta'), (p->>'whatsapp')::boolean, v_obs, p_por,
          (select jsonb_agg(o - 'parcelas') from jsonb_array_elements(v_ok) o))
  returning id into v_id;

  for v_pe in select * from jsonb_array_elements(v_ok) loop
    v_k := 0; v_n := jsonb_array_length(v_pe->'parcelas');
    -- outra pessoa que já tem cadastro: aponta para a ficha dela (mesma regra do app de fechamento)
    v_tpac := null;
    if v_pe->>'cpf' <> regexp_replace(coalesce(v_pac.cpf, ''), '\D', '', 'g') then
      select t.id into v_tpac from pacientes t where regexp_replace(coalesce(t.cpf, ''), '\D', '', 'g') = v_pe->>'cpf' and t.id <> v_pac.id
       order by t.amigo_id is null, t.id limit 1;
    end if;
    for v_it in select * from jsonb_array_elements(v_pe->'parcelas') order by (value->>'data')::date loop
      v_k := v_k + 1; v_seq := v_seq + 1; v_data := (v_it->>'data')::date;
      insert into notas_fiscais (paciente_id, atendimento_id, nome_planilha, tipo, valor, valor_total_pacote, parcela, prevista_para,
                                 status, obs, match, fonte, fonte_ref, tomador, cpf_tomador, tomador_paciente_id, com_recibo, entrega_auto)
      values (v_pac.id, v_at, v_pac.nome, v_tipo, (v_it->>'valor')::numeric, v_total, v_k || '/' || v_n, v_data,
              case when v_data <= v_hoje then 'pendente' else 'programada' end,
              concat_ws('. ', 'Pacote programado no sistema por ' || replace(p_por, 'sistema:', '') || ' em ' || to_char(v_hoje, 'DD/MM/YY'), v_obs),
              'sistema', 'app', 'pacote:' || v_id || ':' || v_seq, v_pe->>'tomador', v_pe->>'cpf', v_tpac,
              coalesce((p->>'recibo')::boolean, v_tipo = 'consulta'), (p->>'whatsapp')::boolean);
    end loop;
  end loop;
  begin perform nf_pacotes_planilha_disparar(); exception when others then null; end;
  return jsonb_build_object('ok', true, 'pacote_id', v_id, 'parcelas', v_qtd, 'pessoas', jsonb_array_length(v_ok), 'total', v_total);
end $f$;

-- Lista de todos os pacotes. p_sit: abertos | concluidos | todos
create or replace function public.sistema_nf_pacotes(p_q text, p_sit text) returns jsonb language sql stable security definer set search_path to 'public' as $f$
  with g as (
    select pacote, min(paciente) paciente, min(paciente_id) paciente_id,
      case when pacote like 'pacote:%' then 'Sistema' when bool_or(fonte_ref like 'app:%') then 'Fechamento' when bool_or(fonte = 'planilha_nf') then 'Planilha' else 'Sistema' end origem,
      count(*) filter (where status <> 'anulada') notas,
      count(*) filter (where status in ('programada', 'pendente')) faltam,
      count(*) filter (where status = 'pendente') pendentes,
      coalesce(sum(valor) filter (where status <> 'anulada'), 0) total,
      coalesce(sum(valor) filter (where status in ('programada', 'pendente')), 0) falta_valor,
      min(prevista_para) filter (where status in ('programada', 'pendente')) proxima, max(prevista_para) ultima,
      jsonb_agg(distinct pessoa) filter (where status <> 'anulada') pessoas, string_agg(distinct pessoa, ' ') txt
    from v_nf_pacote_itens group by pacote)
  select coalesce(jsonb_agg(to_jsonb(r) - 'txt' order by r.proxima nulls last, r.ultima desc nulls last, r.paciente), '[]'::jsonb) from (
    select * from g where notas > 0
      and case p_sit when 'abertos' then faltam > 0 when 'concluidos' then faltam = 0 else true end
      and (norm_nome(p_q) = '' or norm_nome(paciente || ' ' || txt) like '%' || norm_nome(p_q) || '%')
    order by proxima nulls last, ultima desc nulls last, paciente limit 300) r;
$f$;

create or replace function public.sistema_nf_pacote(p_pacote text) returns jsonb language sql stable security definer set search_path to 'public' as $f$
  select jsonb_build_object('pacote', p_pacote, 'paciente', min(paciente), 'paciente_id', min(paciente_id),
    'notas', coalesce(jsonb_agg(jsonb_build_object('id', id, 'pessoa', pessoa, 'cpf', cpf, 'parcela', parcela, 'data', prevista_para, 'emitida_em', emitida_em, 'valor', valor,
      'tipo', tipo, 'status', status, 'numero', numero, 'link', nfse_link, 'editavel', editavel, 'obs', obs) order by pessoa, prevista_para nulls first, id), '[]'::jsonb))
  from v_nf_pacote_itens where pacote = p_pacote;
$f$;

-- Edita o pacote de uma vez: muda, tira e acrescenta notas. p_itens: [{id?, data, valor, tipo, tomador, cpf, tirar?}] só com o que mudou
create or replace function public.sistema_nf_pacote_editar(p_pacote text, p_itens jsonb, p_chave text, p_por text) returns jsonb language plpgsql security definer set search_path to 'public' as $f$
declare
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date; v_it jsonb; v notas_fiscais; v_base notas_fiscais; v_key text := p_pacote; v_quem text := replace(p_por, 'sistema:', '');
  v_ids bigint[]; v_data date; v_valor numeric; v_tom text; v_cpf text; v_pcpf text; v_tpac bigint; v_antes record; v_k int := 0; v_mud int := 0; v_tir int := 0; v_nov int := 0; v_ref text;
begin
  if coalesce(p_chave, '') !~ '^[0-9a-zA-Z-]{8,64}$' then return jsonb_build_object('ok', false, 'erro', 'chave inválida'); end if;
  if exists (select 1 from notas_fiscais where fonte_ref like '%:x' || p_chave || ':%') then return jsonb_build_object('ok', true, 'repetido', true); end if;
  select array_agg(id) into v_ids from v_nf_pacote_itens where pacote = p_pacote;
  if v_ids is null then return jsonb_build_object('ok', false, 'erro', 'Esse pacote mudou. Abra de novo'); end if;
  perform 1 from notas_fiscais where id = any(v_ids) for update;
  select * into v_base from notas_fiscais where id = any(v_ids) order by (status = 'anulada'), id limit 1;
  select regexp_replace(coalesce(cpf, ''), '\D', '', 'g') into v_pcpf from pacientes where id = v_base.paciente_id;

  -- confere tudo antes de gravar
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v := null;
    if v_it->>'id' is not null then
      select * into v from notas_fiscais where id = (v_it->>'id')::bigint and id = any(v_ids);
      if v.id is null then return jsonb_build_object('ok', false, 'erro', 'Tem nota que não é desse pacote. Abra de novo'); end if;
      if v.status not in ('programada', 'pendente') or v.emissao_status in ('aprovada', 'enviando', 'emitida') then
        return jsonb_build_object('ok', false, 'erro', 'A nota ' || coalesce(v.parcela, '') || ' já foi emitida, está sendo emitida ou foi tirada');
      end if;
      continue when coalesce((v_it->>'tirar')::boolean, false);
    end if;
    v_data := nullif(v_it->>'data', '')::date; v_valor := (v_it->>'valor')::numeric;
    if v_data is null or (v_data < v_hoje and v_data is distinct from v.prevista_para) then return jsonb_build_object('ok', false, 'erro', 'Tem nota com data vazia ou no passado'); end if;
    if v_valor is null or v_valor <= 0 then return jsonb_build_object('ok', false, 'erro', 'Tem nota sem valor'); end if;
    if coalesce(v_it->>'tipo', '') not in ('consulta', 'imposto') then return jsonb_build_object('ok', false, 'erro', 'Tipo: consulta ou imposto'); end if;
    if v.id is null or v_it ? 'tomador' then
      if length(btrim(coalesce(v_it->>'tomador', ''))) < 3 then return jsonb_build_object('ok', false, 'erro', 'Nome completo de quem recebe a nota'); end if;
      if length(regexp_replace(coalesce(v_it->>'cpf', ''), '\D', '', 'g')) not in (11, 14) then return jsonb_build_object('ok', false, 'erro', 'CPF de ' || (v_it->>'tomador') || ' (11 números)'); end if;
    end if;
  end loop;

  -- prende as notas ao mesmo pacote, para a edição não separar o grupo
  if p_pacote like 'solto:%' then v_key := 'plan:' || (select min(x) from unnest(v_ids) x); end if;
  if v_key not like 'pacote:%' then update notas_fiscais set pacote_ref = v_key where id = any(v_ids) and pacote_ref is distinct from v_key; end if;

  for v_it in select * from jsonb_array_elements(p_itens) loop
    if coalesce((v_it->>'tirar')::boolean, false) then
      continue when v_it->>'id' is null;
      update notas_fiscais set status = 'anulada', removida_em = now(), removida_por = p_por,
        obs = concat_ws('. ', obs, 'Tirada por ' || v_quem || ' em ' || to_char(v_hoje, 'DD/MM/YY')) where id = (v_it->>'id')::bigint;
      v_tir := v_tir + 1; continue;
    end if;
    v_data := (v_it->>'data')::date; v_valor := (v_it->>'valor')::numeric;
    v_tom := null; v_cpf := null; v_tpac := null;
    if v_it ? 'tomador' then
      v_tom := btrim(regexp_replace(v_it->>'tomador', '\s+', ' ', 'g')); v_cpf := regexp_replace(v_it->>'cpf', '\D', '', 'g');
      if v_cpf <> coalesce(v_pcpf, '') then
        select t.id into v_tpac from pacientes t where regexp_replace(coalesce(t.cpf, ''), '\D', '', 'g') = v_cpf and t.id is distinct from v_base.paciente_id
         order by t.amigo_id is null, t.id limit 1;
      end if;
    end if;
    if v_it->>'id' is not null then
      select * into v from notas_fiscais where id = (v_it->>'id')::bigint;
      update notas_fiscais n set
        prevista_planilha = case when v_data is distinct from n.prevista_para then coalesce(n.prevista_planilha, n.prevista_para) else n.prevista_planilha end,
        valor_planilha = case when v_valor is distinct from n.valor then coalesce(n.valor_planilha, n.valor) else n.valor_planilha end,
        prevista_para = v_data, valor = v_valor,
        com_recibo = case when v_it->>'tipo' is distinct from n.tipo then v_it->>'tipo' = 'consulta' else n.com_recibo end,
        tipo = v_it->>'tipo',
        tomador = coalesce(v_tom, n.tomador), cpf_tomador = coalesce(v_cpf, n.cpf_tomador),
        tomador_paciente_id = case when v_tom is not null then v_tpac else n.tomador_paciente_id end,
        status = case when v_data <= v_hoje then 'pendente' else 'programada' end,
        obs = concat_ws('. ', n.obs, 'Alterada por ' || v_quem || ' em ' || to_char(v_hoje, 'DD/MM/YY')
          || case when v_data is distinct from v.prevista_para then ' (data de ' || coalesce(to_char(v.prevista_para, 'DD/MM/YY'), 'sem data') || ')' else '' end
          || case when v_valor is distinct from v.valor then ' (valor de R$ ' || replace(coalesce(v.valor::text, 'vazio'), '.', ',') || ')' else '' end
          || case when v_tom is not null then ' (nota passou para ' || v_tom || ')' else '' end)
      where n.id = v.id;
      v_mud := v_mud + 1;
    else
      v_k := v_k + 1;
      v_ref := case when v_key like 'pacote:%' then v_key else 'extra' end || ':x' || p_chave || ':' || v_k;
      insert into notas_fiscais (paciente_id, atendimento_id, nome_planilha, tipo, valor, valor_total_pacote, parcela, prevista_para, status, obs, match, fonte, fonte_ref,
                                 pacote_ref, tomador, cpf_tomador, tomador_paciente_id, com_recibo, entrega_auto)
      values (v_base.paciente_id, v_base.atendimento_id, v_base.nome_planilha, v_it->>'tipo', v_valor, v_base.valor_total_pacote, null, v_data,
              case when v_data <= v_hoje then 'pendente' else 'programada' end, 'Acrescentada ao pacote por ' || v_quem || ' em ' || to_char(v_hoje, 'DD/MM/YY'),
              'sistema', 'app', v_ref, case when v_key like 'pacote:%' then null else v_key end, v_tom, v_cpf, v_tpac, v_it->>'tipo' = 'consulta', coalesce(v_base.entrega_auto, false));
      v_nov := v_nov + 1;
    end if;
  end loop;
  perform nf_pacote_renumerar(v_key);
  return jsonb_build_object('ok', true, 'pacote', v_key, 'alteradas', v_mud, 'tiradas', v_tir, 'novas', v_nov);
end $f$;

-- Planilha NFs Fracionadas: uma linha por pessoa do pacote
create or replace function public.nf_pacotes_para_planilha() returns jsonb language sql stable security definer set search_path to 'public' as $f$
  with x as (
    select k.id, k.criado_em, k.criado_por, k.obs, k.tipo, k.com_recibo, k.frequencia, k.pessoas, p.nome paciente, n.tomador, n.cpf_tomador, min(n.id) ordem, count(*) n, sum(n.valor) total,
      jsonb_agg(jsonb_build_object('data', n.prevista_para, 'valor', n.valor) order by n.prevista_para, n.id) parcelas
    from nf_pacotes k join pacientes p on p.id = k.paciente_id join notas_fiscais n on n.fonte_ref like 'pacote:' || k.id || ':%' and n.status <> 'anulada'
    where k.planilha_em is null group by k.id, p.nome, n.tomador, n.cpf_tomador)
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'paciente', paciente, 'tomador', tomador, 'tipo', tipo, 'valor_total', total, 'n', n,
    'frequencia', coalesce((select o->>'frequencia' from jsonb_array_elements(pessoas) o where o->>'cpf' = cpf_tomador limit 1), frequencia),
    'obs', obs, 'criado_por', criado_por, 'criado_em', criado_em, 'parcelas', parcelas) order by id, ordem), '[]'::jsonb) from x;
$f$;
create or replace function public.nf_pacote_planilha_gravar(p_id bigint, p_planilha_id text, p_erro text) returns void language sql security definer set search_path to 'public' as $f$
  update nf_pacotes set planilha_id = case when p_planilha_id is null then planilha_id else concat_ws(', ', planilha_id, p_planilha_id) end,
    planilha_em = case when p_planilha_id is not null then now() else planilha_em end, planilha_erro = p_erro
  where id = p_id;
$f$;

-- Ajustes pontuais em funções que já existem: para tudo se algum trecho não for achado
do $do$
declare d text; o text;
begin
  d := pg_get_functiondef('public.sync_planilha_nf()'::regprocedure);
  o := d; d := replace(d, 'and a.valor = v_valor and', 'and (a.valor = v_valor or a.valor_planilha = v_valor) and'); if d = o then raise exception 'sync 1'; end if;
  o := d; d := replace(d, 'and n.valor = v_valor and coalesce(n.parcela', 'and coalesce(n.valor_planilha, n.valor) = v_valor and coalesce(n.parcela'); if d = o then raise exception 'sync 2'; end if;
  o := d; d := replace(d, 'valor = v_valor, valor_total_pacote = v_tot,', 'valor = case when n.valor_planilha = v_valor then n.valor else v_valor end, valor_planilha = case when n.valor_planilha = v_valor then n.valor_planilha end, valor_total_pacote = v_tot,'); if d = o then raise exception 'sync 3'; end if;
  o := d; d := replace(d, 'is distinct from (v_nome, v_valor, v_parc', 'is distinct from (v_nome, case when n.valor_planilha = v_valor then n.valor else v_valor end, v_parc'); if d = o then raise exception 'sync 4'; end if;
  o := d; d := replace(d, 'case when n.status = ''conciliada_prefeitura'' or', 'case when n.removida_em is not null or n.status = ''conciliada_prefeitura'' or'); if d = o then raise exception 'sync 5'; end if;
  execute d;

  d := pg_get_functiondef('public.sistema_nf_aprovar(jsonb,text)'::regprocedure);
  o := d; d := replace(d, 'update notas_fiscais set valor = (v_it->>''valor'')::numeric', 'update notas_fiscais set valor_planilha = case when valor is distinct from (v_it->>''valor'')::numeric then coalesce(valor_planilha, valor) else valor_planilha end, valor = (v_it->>''valor'')::numeric'); if d = o then raise exception 'aprovar'; end if;
  execute d;

  d := pg_get_functiondef('public.sistema_notas(date)'::regprocedure);
  o := d; d := replace(d, '''editavel'', n.fonte = ''app'',', '''editavel'', true, ''pacote'', v.pacote,'); if d = o then raise exception 'notas 1'; end if;
  o := d; d := regexp_replace(d, '''grupo'', concat_ws\(.*?split_part\(coalesce\(n\.parcela, ''''\), ''/'', 2\)\)\)', '''grupo'', coalesce(v.pacote, ''nota:'' || n.id) || ''|'' || norm_nome(coalesce(v.pessoa, '''')))'); if d = o then raise exception 'notas 2'; end if;
  o := d; d := replace(d, 'left join pacientes p on p.id = n.paciente_id
      where n.status = ''programada''', 'left join pacientes p on p.id = n.paciente_id left join v_nf_pacote_itens v on v.id = n.id
      where n.status = ''programada'''); if d = o then raise exception 'notas 3'; end if;
  execute d;
end $do$;

revoke all on function public.nf_pacote_renumerar(text), public.sistema_nf_pacotes(text, text), public.sistema_nf_pacote(text), public.sistema_nf_pacote_editar(text, jsonb, text, text) from public, anon, authenticated;
grant execute on function public.nf_pacote_renumerar(text), public.sistema_nf_pacotes(text, text), public.sistema_nf_pacote(text), public.sistema_nf_pacote_editar(text, jsonb, text, text) to service_role;
