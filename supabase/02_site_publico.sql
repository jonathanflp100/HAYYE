-- =====================================================================
-- HAYYE — Patch do SITE PÚBLICO
-- Rode no SQL Editor DEPOIS do hayye_schema.sql.
-- Libera para visitantes sem login apenas o que o site precisa mostrar.
-- Pode rodar mais de uma vez sem problema.
-- =====================================================================

-- Níveis, campanhas e prêmios do Rewards visíveis no site
drop policy if exists tiers_read_public on public.reward_tiers;
create policy tiers_read_public on public.reward_tiers for select to anon using (true);

drop policy if exists campaigns_read_public on public.reward_campaigns;
create policy campaigns_read_public on public.reward_campaigns for select to anon using (active);

drop policy if exists rewards_read_public on public.rewards;
create policy rewards_read_public on public.rewards for select to anon using (active);

drop policy if exists achievements_read_public on public.achievements;
create policy achievements_read_public on public.achievements for select to anon using (true);

-- Equipe de saúde (Dra. Maryanne e profissionais) visível no site
drop policy if exists care_pros_read_public on public.care_professionals;
create policy care_pros_read_public on public.care_professionals for select to anon using (active);

-- Prêmios agrupados por nível, prontos para o site
create or replace function public.public_rewards()
returns table (tier_id uuid, tier_name text, tier_order int, tier_icon text,
               min_purchases numeric, min_new_buyers int, min_repurchase_clients int,
               rewards jsonb)
language sql stable security definer set search_path = public as $$
  select t.id, t.name, t.sort_order, t.icon,
         t.min_purchases, t.min_new_buyers, t.min_repurchase_clients,
         coalesce((select jsonb_agg(jsonb_build_object(
                     'id', r.id, 'name', r.name, 'description', r.description, 'image_url', r.image_url)
                     order by r.name)
                     from rewards r where r.active and r.min_tier_id = t.id), '[]'::jsonb)
    from reward_tiers t
   order by t.sort_order
$$;
grant execute on function public.public_rewards() to anon, authenticated;

-- Histórias no site: SÓ as que têm autorização de publicidade externa (consent_ads)
create or replace view public.testimonials_site as
  select t.id, t.title, t.body, t.product_id, p.name as product_name, t.category, t.period,
         t.media_paths, t.media_type, t.display_name, t.is_featured, t.created_at
    from public.testimonials t left join public.products p on p.id = t.product_id
   where t.status = 'aprovado' and t.consent_ads and not t.removal_requested;
grant select on public.testimonials_site to anon, authenticated;

drop policy if exists "site testimonial media" on storage.objects;
create policy "site testimonial media" on storage.objects for select to anon
  using (bucket_id = 'testimonials'
         and exists (select 1 from public.testimonials t
                      where t.status = 'aprovado' and t.consent_ads and not t.removal_requested
                        and storage.objects.name = any(t.media_paths)));

-- Formulário de contato / "quero ser profissional" do site
create table if not exists public.site_leads (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  email      text,
  phone      text,
  interest   text not null default 'contato'
               check (interest in ('contato','profissional','parceria','consulta')),
  message    text,
  ref_code   text,
  status     text not null default 'novo' check (status in ('novo','em_contato','convertido','descartado')),
  created_at timestamptz not null default now()
);
alter table public.site_leads enable row level security;

drop policy if exists admin_all on public.site_leads;
create policy admin_all on public.site_leads for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists leads_insert_public on public.site_leads;
create policy leads_insert_public on public.site_leads for insert to anon, authenticated
  with check (status = 'novo' and length(name) between 2 and 120);

-- Textos editáveis do site (hero, sobre, Dra. Maryanne) sem mexer no código
insert into public.app_settings (key, value) values
  ('site_hero_title',    '"Saúde integrativa. Vida plena."'),
  ('site_hero_subtitle', '"Produtos, conteúdo e acompanhamento para cuidar de você de dentro para fora."'),
  ('site_about',         '""'),
  ('site_doctor_bio',    '""'),
  ('app_url',            '""')
on conflict (key) do nothing;

drop policy if exists site_settings_read on public.app_settings;
create policy site_settings_read on public.app_settings for select to anon, authenticated
  using (key like 'site_%' or key in ('app_url', 'support_whatsapp'));
