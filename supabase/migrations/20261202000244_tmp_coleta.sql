create table if not exists ops.tmp_coleta (id bigserial primary key, parte int, conteudo text, criado_em timestamptz default now());
alter table ops.tmp_coleta enable row level security;
