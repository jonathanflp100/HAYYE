-- HAYYE — Ajustes pedidos pelo Painel Admin (rodar depois do 01 e do 02)
-- Resgates de prêmios: código de rastreio e observação ao marcar como enviado
alter table public.reward_redemptions add column if not exists tracking_code text;
alter table public.reward_redemptions add column if not exists note text;
alter table public.reward_redemptions add column if not exists updated_at timestamptz not null default now();
