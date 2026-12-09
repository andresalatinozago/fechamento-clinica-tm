-- Advisor 0014 (extension_in_public): pg_net não é relocável, então é recriada no schema extensions.
-- As funções continuam em net.* (net.http_post etc.), então nada que chama net.http_* muda.
-- Efeito colateral: a fila net.http_request_queue e o histórico net._http_response (respostas das últimas horas)
-- são apagados. Nenhuma função do sistema lê essas tabelas. Aplicar fora dos minutos dos crons.
drop extension if exists pg_net;
create extension pg_net with schema extensions;
