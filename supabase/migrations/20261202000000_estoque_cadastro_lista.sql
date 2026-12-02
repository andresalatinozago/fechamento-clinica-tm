-- Cadastro dos itens da lista do André (01/12/2026) + 4 recorrentes do Mercado Livre aprovados.
-- Itens que já existiam (álcool, guardanapo, papel-toalha, papel higiênico, cápsulas de café) não foram duplicados.
-- Mínimo fica vazio (definido depois), exceto a Mescla Victa (1 caixa fechada, regra dada pelo André).

alter table public.estoque_produtos drop constraint if exists estoque_produtos_categoria_check;
alter table public.estoque_produtos add constraint estoque_produtos_categoria_check
  check (categoria in ('injetaveis','descartaveis','anestesicos','medicamentos','dermocosmeticos','insumos','escritorio'));

insert into public.estoque_produtos (nome, categoria, unidade, controla_lote, baixa_no_fechamento, minimo, obs) values
-- Limpeza e copa
('Saco de lixo para banheiro', 'insumos', 'pacote', false, false, null, null),
('Saco de lixo grande para consultório', 'insumos', 'pacote', false, false, null, null),
-- Descartáveis
('Luva nitrílica', 'descartaveis', 'caixa', false, false, null, null),
('Propé', 'descartaveis', 'pacote', false, false, null, null),
('Seringa 10 mL', 'descartaveis', 'caixa', false, false, null, null),
('Seringa 5 mL', 'descartaveis', 'caixa', false, false, null, null),
('Seringa 3 mL', 'descartaveis', 'caixa', false, false, null, null),
('Seringa 1 mL', 'descartaveis', 'caixa', false, false, null, null),
('Seringa para insulina 1 mL', 'descartaveis', 'caixa', false, false, null, null),
('Seringa para insulina com agulha 0,5 mL', 'descartaveis', 'caixa', false, false, null, null),
('Seringa para Botox 0,3 mL', 'descartaveis', 'caixa', false, false, null, null),
('Agulha hipodérmica amarela 30G x 1/2" (13 x 0,30 mm)', 'descartaveis', 'caixa', false, false, null, null),
('Agulha hipodérmica marrom 26G x 1/2" (13 x 0,45 mm)', 'descartaveis', 'caixa', false, false, null, null),
('Agulha hipodérmica rosa 18G (40 x 1,20 mm)', 'descartaveis', 'caixa', false, false, null, null),
('Algodão', 'descartaveis', 'pacote', false, false, null, null),
('Gaze', 'descartaveis', 'pacote', false, false, null, null),
('Atadura', 'descartaveis', 'rolo', false, false, null, null),
('Campo para esterilização', 'descartaveis', 'pacote', false, false, null, null),
('Envelope para esterilização', 'descartaveis', 'caixa', false, false, null, null),
('Micropore', 'descartaveis', 'rolo', false, false, null, null),
('Rolo para maca', 'descartaveis', 'rolo', false, false, null, null),
('Lençol de maca', 'descartaveis', 'unidade', false, false, null, null),
('Cânula 22G x 50 mm Rennova', 'descartaveis', 'unidade', false, false, null, 'Tratamentos faciais. Alto consumo.'),
('Cânula 18G x 70 mm Rennova (rosa)', 'descartaveis', 'unidade', false, false, null, 'Procedimentos corporais.'),
('Cânula 21G x 70 mm Rennova', 'descartaveis', 'unidade', false, false, null, 'Procedimentos corporais. Cor a confirmar (verde?).'),
('Caixa coletora de perfurocortante', 'descartaveis', 'unidade', false, false, null, null),
('Máscara descartável', 'descartaveis', 'caixa', false, false, null, null),
('Touca descartável', 'descartaveis', 'pacote', false, false, null, null),
-- Injetáveis (aparecem no app de fechamento, sem obrigatoriedade)
('Restylane Kysse (Galderma)', 'injetaveis', 'seringa', true, true, null, 'Preenchimento labial.'),
('Restylane (Galderma)', 'injetaveis', 'seringa', true, true, null, 'Preenchimento de olheiras e lábios.'),
('Restylane Lyft (Galderma)', 'injetaveis', 'seringa', true, true, null, 'Estruturação facial. Alto consumo, comprado em maior quantidade.'),
('Rennova Lift Plus', 'injetaveis', 'seringa', true, true, null, 'Estruturação facial.'),
('Rennova Shape Lido', 'injetaveis', 'seringa', true, true, null, 'Preenchimento corporal.'),
('Rennova Shape (embalagem laranja)', 'injetaveis', 'seringa', true, true, null, 'Preenchimento corporal. Modelo exato a confirmar.'),
('Rennova Club', 'injetaveis', 'unidade', true, true, null, null),
('Sculptra (Galderma)', 'injetaveis', 'frasco', true, true, null, 'Bioestimulador de colágeno.'),
('Rennova Elleva X', 'injetaveis', 'frasco', true, true, null, 'Bioestimulador de colágeno.'),
('Profhilo', 'injetaveis', 'seringa', true, true, null, 'Biorremodelador tecidual.'),
('NCTF', 'injetaveis', 'frasco', true, true, null, 'Tratamentos da região dos olhos.'),
('Hialuronidase', 'injetaveis', 'frasco', true, true, null, 'Hoje comprada de revendedora. Buscar contato comercial direto com a Toskani.'),
('Fosfocol (Toskani)', 'injetaveis', 'ampola', true, true, null, 'Buscar contato comercial direto com a Toskani.'),
('Dysport 300 U (Galderma)', 'injetaveis', 'frasco', true, true, null, 'Toxina botulínica comprada da Galderma.'),
-- Anestésicos
('Anestésico tópico', 'anestesicos', 'unidade', true, false, null, null),
('Lidocaína 20 mL', 'anestesicos', 'frasco', true, false, null, null),
('Hypocaína com epinefrina 20 mL', 'anestesicos', 'frasco', true, false, null, null),
-- Medicamentos e soluções
('Água para injeção 10 mL', 'medicamentos', 'ampola', false, false, null, 'Alto consumo.'),
('Soro fisiológico 0,9% 10 mL', 'medicamentos', 'ampola', false, false, null, 'Usado na preparação da toxina botulínica.'),
('Gliocort (hidrocortisona) 100 mg', 'medicamentos', 'frasco', false, false, null, null),
('Clorexidina', 'medicamentos', 'frasco', false, false, null, null),
-- Dermocosméticos
('Mescla Victa', 'dermocosmeticos', 'caixa', false, false, 1, 'Alto consumo. Pedir reposição quando restar só 1 caixa fechada, por causa do prazo de entrega.')
on conflict (nome) do nothing;
