-- =====================================================================
-- HAYYE — Compatibilidade com os apps gerados no AI Studio
-- O painel (HAYYE03) foi gerado com alguns nomes de campo diferentes dos
-- do banco. Este arquivo cria:
--   * campos novos que o painel grava (descrição, ativo, observações...)
--   * "apelidos" calculados que espelham campos reais (ex.: total_amount = total),
--     só para leitura, para os valores aparecerem na tela.
-- Nada muda nas regras de preço, comissão e segurança.
-- Rodar depois do 01 a 05. Pode rodar mais de uma vez.
-- =====================================================================

-- Perfis
alter table public.profiles add column if not exists avatar_url text;
alter table public.profiles add column if not exists cpf text;
alter table public.profiles add column if not exists updated_at timestamptz not null default now();
alter table public.profiles add column if not exists ref_code text generated always as (referral_code) stored;

-- Catálogo
alter table public.categories add column if not exists description text;
alter table public.categories add column if not exists active boolean not null default true;
alter table public.categories add column if not exists created_at timestamptz not null default now();
alter table public.products add column if not exists updated_at timestamptz not null default now();
alter table public.coupons add column if not exists created_at timestamptz not null default now();
alter table public.coupons add column if not exists uses_count int generated always as (uses) stored;

alter table public.product_price_history add column if not exists created_at timestamptz generated always as (changed_at) stored;
alter table public.product_price_history add column if not exists old_public_price numeric(12,2)
  generated always as (case when price_type = 'publico' then old_price end) stored;
alter table public.product_price_history add column if not exists new_public_price numeric(12,2)
  generated always as (case when price_type = 'publico' then new_price end) stored;
alter table public.product_price_history add column if not exists old_professional_price numeric(12,2)
  generated always as (case when price_type = 'profissional' then old_price end) stored;
alter table public.product_price_history add column if not exists new_professional_price numeric(12,2)
  generated always as (case when price_type = 'profissional' then new_price end) stored;

-- Pedidos (apelidos só de leitura; pedido e status continuam mudando só pelas funções do servidor)
alter table public.orders add column if not exists order_number text generated always as (number::text) stored;
alter table public.orders add column if not exists total_amount numeric(12,2) generated always as (total) stored;
alter table public.orders add column if not exists shipping_amount numeric(12,2) generated always as (shipping) stored;
alter table public.orders add column if not exists discount_amount numeric(12,2) generated always as (discount) stored;
alter table public.orders add column if not exists shipping_address jsonb generated always as (address) stored;
alter table public.orders add column if not exists payment_method text generated always as (payment_provider) stored;
alter table public.orders add column if not exists payment_status text
  generated always as (case when status in ('cancelado','devolvido') then status
                            when paid_at is not null then 'pago' else 'pendente' end) stored;
alter table public.orders add column if not exists updated_at timestamptz not null default now();

alter table public.order_items add column if not exists quantity int generated always as (qty) stored;
alter table public.order_items add column if not exists total_price numeric(12,2) generated always as (line_total) stored;

alter table public.order_status_history add column if not exists status text generated always as (to_status) stored;
alter table public.order_status_history add column if not exists created_at timestamptz generated always as (changed_at) stored;

-- Comissões
alter table public.commissions add column if not exists release_at timestamptz generated always as (available_at) stored;
alter table public.commissions add column if not exists note text;

-- Profissionais
alter table public.professional_applications add column if not exists council_type text generated always as (council) stored;
alter table public.professional_applications add column if not exists council_number text generated always as (registration) stored;
alter table public.professional_applications add column if not exists document_url text generated always as (document_path) stored;
alter table public.professional_applications add column if not exists rejection_reason text generated always as (reason) stored;
alter table public.professional_applications add column if not exists reviewed_by uuid generated always as (reviewer_id) stored;
alter table public.professional_applications add column if not exists specialty text generated always as (profession) stored;
alter table public.professional_applications add column if not exists council_uf text;
alter table public.professional_applications add column if not exists notes text;

-- Rewards
alter table public.reward_tiers add column if not exists created_at timestamptz not null default now();
alter table public.reward_campaigns add column if not exists created_at timestamptz not null default now();
alter table public.rewards add column if not exists created_at timestamptz not null default now();
alter table public.achievements add column if not exists points int;
alter table public.achievements add column if not exists criteria text;
alter table public.achievements add column if not exists created_at timestamptz not null default now();

-- Conteúdos e histórias
alter table public.contents add column if not exists slug text;
alter table public.contents add column if not exists sort_order int not null default 0;
alter table public.testimonials add column if not exists content text generated always as (body) stored;
alter table public.testimonials add column if not exists featured boolean generated always as (is_featured) stored;
alter table public.testimonials add column if not exists media_path text generated always as (media_paths[1]) stored;
alter table public.testimonials add column if not exists consent_terms boolean generated always as (consent_app) stored;
alter table public.testimonials add column if not exists consent_marketing boolean generated always as (consent_ads) stored;
alter table public.testimonials add column if not exists consent_image boolean;
alter table public.testimonials add column if not exists consent_health_data boolean;
alter table public.testimonial_reports add column if not exists details text;

-- Meu cuidado
alter table public.questionnaires add column if not exists description text;
alter table public.care_plans add column if not exists notes text;
alter table public.care_plan_items add column if not exists care_plan_id uuid references public.care_plans(id) on delete cascade;
alter table public.care_plan_items add column if not exists product_id uuid references public.products(id);
alter table public.care_plan_items add column if not exists dosage text;
alter table public.care_plan_items add column if not exists notes text;

-- O painel usa care_plan_id; o banco usa plan_id. Os dois ficam sempre iguais.
create or replace function public.sync_care_plan_ids()
returns trigger language plpgsql as $$
begin
  new.plan_id := coalesce(new.plan_id, new.care_plan_id);
  new.care_plan_id := coalesce(new.care_plan_id, new.plan_id);
  return new;
end $$;
drop trigger if exists sync_care_plan_ids on public.care_plan_items;
create trigger sync_care_plan_ids before insert or update on public.care_plan_items
  for each row execute function public.sync_care_plan_ids();
update public.care_plan_items set care_plan_id = plan_id where care_plan_id is null;

-- HAYYE Care
alter table public.care_professionals add column if not exists registration_number text;
alter table public.care_professionals add column if not exists avatar_url text;
alter table public.care_professionals add column if not exists created_at timestamptz not null default now();
alter table public.care_slots add column if not exists active boolean not null default true;
alter table public.appointments add column if not exists scheduled_at timestamptz;
alter table public.appointments add column if not exists notes text;
alter table public.appointments add column if not exists meeting_url text;

create or replace function public.fill_appointment_time()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.scheduled_at is null and new.slot_id is not null then
    select starts_at into new.scheduled_at from care_slots where id = new.slot_id;
  end if;
  return new;
end $$;
drop trigger if exists fill_appointment_time on public.appointments;
create trigger fill_appointment_time before insert or update on public.appointments
  for each row execute function public.fill_appointment_time();

-- Assistente IA
alter table public.kb_documents add column if not exists file_url text generated always as (file_path) stored;
alter table public.conversations add column if not exists status text not null default 'aberta';
alter table public.messages add column if not exists needs_review boolean generated always as (unanswered) stored;

-- Auditoria
alter table public.audit_logs add column if not exists entity_type text generated always as (entity) stored;
alter table public.audit_logs add column if not exists metadata jsonb generated always as (details) stored;
alter table public.audit_logs add column if not exists old_data jsonb;
alter table public.audit_logs add column if not exists new_data jsonb;
alter table public.audit_logs add column if not exists actor_email text;

create or replace function public.fill_audit_actor_email()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.actor_email is null and new.actor_id is not null then
    select email into new.actor_email from profiles where id = new.actor_id;
  end if;
  return new;
end $$;
drop trigger if exists fill_audit_actor_email on public.audit_logs;
create trigger fill_audit_actor_email before insert on public.audit_logs
  for each row execute function public.fill_audit_actor_email();

-- Garante que as colunas novas fiquem visíveis para os apps
notify pgrst, 'reload schema';
