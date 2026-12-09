create or replace function public.norm_nome(t text) returns text language sql immutable as $$
  select btrim(regexp_replace(lower(translate(coalesce(t,''),
    'ÁÀÂÃÄáàâãäÉÈÊËéèêëÍÌÎÏíìîïÓÒÔÕÖóòôõöÚÙÛÜúùûüÇçÑñ',
    'AAAAAaaaaaEEEEeeeeIIIIiiiiOOOOOoooooUUUUuuuuCcNn')), '[^a-z]+', ' ', 'g'))
$$;

create or replace function public.parse_valor_br(t text) returns numeric language sql immutable as $$
  select case when t ~ '\d' then
    case when t ~ ',\d{1,2}\s*$' then replace(regexp_replace(t, '[^\d,]', '', 'g'), ',', '.')::numeric
         when t ~ '\.\d{3}' then regexp_replace(t, '[^\d]', '', 'g')::numeric
         else nullif(regexp_replace(t, '[^\d.]', '', 'g'), '')::numeric end
  end
$$;

-- Lê as abas "Notas fiscais 2026/2027" carregadas em staging.planilha e deixa o banco igual à planilha.
create or replace function public.sync_planilha_nf() returns jsonb
language plpgsql security definer set search_path = public, staging as $$
declare
  ab text; ano int; h1 jsonb; h2 jsonb; ncol int; i int; j int; mes int; ultimo int;
  meses text[] := array['JANEIRO','FEVEREIRO','MARCO','ABRIL','MAIO','JUNHO','JULHO','AGOSTO','SETEMBRO','OUTUBRO','NOVEMBRO','DEZEMBRO'];
  blocos jsonb; b jsonb; r record; c jsonb; nome text; emitir text; emitida text; prev date; emi date; dia int; st text;
  valor numeric; tot numeric; parc text; obs text; ult text; tipo text; ref text; ex record; pac bigint;
  hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  n_ins int := 0; n_upd int := 0; n_app int := 0; n_ign int := 0;
begin
  foreach ab in array array['Notas fiscais 2026','Notas fiscais 2027'] loop
    ano := right(ab, 4)::int;
    select formatados into h1 from staging.planilha where aba = ab and linha = 1;
    select formatados into h2 from staging.planilha where aba = ab and linha = 2;
    if h2 is null then continue; end if;
    -- blocos: cada coluna "Nome" do cabeçalho abre um bloco; o mês vem da linha 1 (ou do bloco anterior + 1)
    blocos := '[]'; ultimo := 0; ncol := jsonb_array_length(h2);
    for i in 0..ncol-1 loop
      if btrim(h2->>i) = 'Nome' then
        mes := null;
        for j in i..least(i+2, ncol-1) loop
          mes := coalesce(mes, array_position(meses, upper(translate(coalesce(h1->>j,''), 'ÇçÃã', 'CcAa'))));
        end loop;
        mes := coalesce(mes, ultimo + 1); ultimo := mes;
        c := jsonb_build_object('mes', mes);
        for j in i..least(i+9, ncol-1) loop
          exit when j > i and btrim(h2->>j) = 'Nome';
          c := c || jsonb_build_object(btrim(h2->>j), j);
        end loop;
        blocos := blocos || jsonb_build_array(c);
      end if;
    end loop;

    for r in select linha, formatados f from staging.planilha where aba = ab and linha >= 3 loop
      for b in select * from jsonb_array_elements(blocos) loop
        nome := btrim(regexp_replace(coalesce(r.f->>(b->>'Nome')::int, ''), '\s+', ' ', 'g'));
        continue when nome = '';
        mes := (b->>'mes')::int;
        emitir := btrim(coalesce(r.f->>(b->>'Emitir NFS em')::int, ''));
        emitida := lower(btrim(coalesce(r.f->>(b->>'Emitida em')::int, '')));
        valor := parse_valor_br(r.f->>(b->>'Valor da Nota')::int);
        tot := parse_valor_br(r.f->>(b->>'Valor Total')::int);
        parc := nullif(btrim(coalesce(r.f->>(b->>'Parcela')::int, '')), '');
        obs := nullif(btrim(coalesce(r.f->>(b->>'Obs')::int, '')), '');
        ult := coalesce(r.f->>(b->>'Última NF emitida')::int, '');
        -- data prevista: dia de "Emitir NFS em" no mês do bloco
        dia := nullif(substring(emitir from '^(\d{1,2})'), '')::int;
        if dia is null or valor is null then n_ign := n_ign + 1; continue; end if;
        prev := make_date(ano, mes, 1) + (least(dia, extract(day from (make_date(ano, mes, 1) + interval '1 month - 1 day'))::int) - 1);
        -- emitida em
        emi := null;
        if emitida ~ '^\d{1,2}/\d{1,2}' then
          emi := make_date(ano, split_part(emitida,'/',2)::int, split_part(emitida,'/',1)::int);
          if emi < prev - 200 then emi := emi + interval '1 year'; end if;
          st := 'emitida';
        elsif emitida like 'não emitir%' or emitida like 'nao emitir%' or emitida like 'anulad%' then st := 'anulada';
        elsif emitida like 'não encontrad%' or emitida like 'nao encontrad%' then st := 'nao_encontrada';
        elsif prev <= hoje then st := 'pendente';
        else st := 'programada'; end if;
        tipo := case when coalesce(obs,'') ilike '%imposto%' then 'imposto'
                     when coalesce(obs,'') ilike 'consulta%' then 'consulta'
                     when ult ilike '%(imposto)%' then 'imposto' else 'consulta' end;
        ref := ab || '!' || mes || '!' || r.linha;
        select id into pac from pacientes where nome_norm = norm_nome(nome) limit 1;

        -- veio do app? (mesmo paciente, valor e data próxima): o app já é a fonte dessa nota
        if exists (select 1 from notas_fiscais a where a.fonte = 'app' and norm_nome(a.nome_planilha) = norm_nome(nome)
                     and a.valor = valor and abs(a.prevista_para - prev) <= 5
                     and (a.parcela is null or parc is null or a.parcela = parc)) then
          n_app := n_app + 1; continue;
        end if;

        -- linha já conhecida: mesma posição e mesmo nome, ou mesma nota que mudou de linha
        select id, fonte_ref into ex from notas_fiscais
         where fonte = 'planilha_nf' and (
               (fonte_ref = ref and norm_nome(nome_planilha) = norm_nome(nome))
            or (fonte_ref like ab || '!' || mes || '!%' and norm_nome(nome_planilha) = norm_nome(nome)
                and valor = parse_valor_br(r.f->>(b->>'Valor da Nota')::int) and coalesce(parcela,'') = coalesce(parc,'')))
         order by (fonte_ref = ref) desc limit 1;
        if ex.id is null then
          -- posição ocupada por outra nota antiga: libera a referência
          update notas_fiscais set fonte_ref = fonte_ref || '#mudou' || id where fonte = 'planilha_nf' and fonte_ref = ref;
          insert into notas_fiscais (fonte, fonte_ref, nome_planilha, paciente_id, match, tipo, valor, valor_total_pacote, parcela,
                                     prevista_para, emitida_em, status, obs, importado_em)
          values ('planilha_nf', ref, nome, pac, case when pac is null then 'sem_match' else 'nome_exato' end, tipo, valor, tot, parc,
                  prev, emi, st, obs, now());
          n_ins := n_ins + 1;
        else
          update notas_fiscais n set
            fonte_ref = ref, nome_planilha = nome, paciente_id = coalesce(n.paciente_id, pac), tipo = coalesce(n.tipo, tipo),
            valor = valor, valor_total_pacote = tot, parcela = parc, prevista_para = prev, obs = obs,
            emitida_em = coalesce(emi, n.emitida_em),
            -- não rebaixa o que o banco já sabe (conciliada ou emitida pela rotina)
            status = case when n.status in ('conciliada_prefeitura') or n.emissao_status in ('emitida','enviando','aprovada') then n.status else st end
          where n.id = ex.id
            and (n.nome_planilha, n.valor, n.parcela, n.prevista_para, n.status, n.obs, n.emitida_em, n.valor_total_pacote, n.fonte_ref)
                is distinct from (nome, valor, parc, prev, st, obs, coalesce(emi, n.emitida_em), tot, ref);
          if found then n_upd := n_upd + 1; end if;
        end if;
      end loop;
    end loop;
  end loop;
  perform ops_registrar_sync('planilha_nf', 'sync', true,
    jsonb_build_object('inseridas', n_ins, 'atualizadas', n_upd, 'do_app', n_app, 'ignoradas', n_ign), null, now());
  return jsonb_build_object('inseridas', n_ins, 'atualizadas', n_upd, 'do_app', n_app, 'ignoradas', n_ign);
end $$;

-- Carrega as abas na staging (assíncrono, pelo importador)
create or replace function public.sync_planilha_carregar() returns bigint
language sql security definer set search_path = '' as $$
  select net.http_get(
    url := 'https://iwhwuertqibtpocjhqnn.supabase.co/functions/v1/importador?acao=planilha&abas=' ||
           replace('Notas fiscais 2026,Notas fiscais 2027', ' ', '%20'),
    headers := jsonb_build_object('x-admin-key', (select decrypted_secret from vault.decrypted_secrets where name = 'ADMIN_KEY')),
    timeout_milliseconds := 120000)
$$;

revoke all on function public.sync_planilha_nf(), public.sync_planilha_carregar() from public, anon, authenticated;
grant execute on function public.sync_planilha_nf(), public.sync_planilha_carregar() to service_role;
