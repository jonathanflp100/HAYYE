-- HAYYE — banco completo (01 a 06 juntos). Cole tudo no SQL Editor do Supabase e clique em Run. Pode rodar mais de uma vez.

-- ===================== 01_schema.sql =====================
-- =====================================================================
-- HAYYE — Banco de dados completo (Supabase / PostgreSQL)
-- Rode este arquivo INTEIRO no SQL Editor de um projeto Supabase novo.
--
-- Regras que vivem AQUI (e nunca no app):
--   * Preço profissional só para profissional aprovado (get_catalog / create_order)
--   * Comissão SÓ para o indicador direto, permanente, sem multinível
--     (gatilho ao marcar o pedido como pago; estorno ao cancelar/devolver)
--   * Campos sensíveis do perfil (papel, status, indicador) só mudam via admin
--   * Dados de saúde só com consentimento específico
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- 0. Configurações
-- ---------------------------------------------------------------------
create table if not exists public.app_settings (
  key        text primary key,
  value      jsonb not null,
  updated_at timestamptz not null default now()
);

insert into public.app_settings (key, value) values
  ('commission_release_days',              '30'),
  ('commission_on_professional_purchases', 'false'),  -- pendente de decisão: vem DESLIGADO
  ('default_commission_percent',           '10'),     -- usado só para criar a regra global inicial
  ('min_payout',                           '50'),
  ('shipping_flat',                        '0'),
  ('free_shipping_from',                   '0'),
  ('support_whatsapp',                     '""')
on conflict (key) do nothing;

create or replace function public.setting_num(p_key text, p_default numeric)
returns numeric language sql stable set search_path = public as $$
  select coalesce((select (value #>> '{}')::numeric from app_settings where key = p_key), p_default)
$$;

create or replace function public.setting_bool(p_key text, p_default boolean)
returns boolean language sql stable set search_path = public as $$
  select coalesce((select (value #>> '{}')::boolean from app_settings where key = p_key), p_default)
$$;

create or replace function public.safe_date(p text)
returns date language plpgsql immutable as $$
begin
  return nullif(trim(p), '')::date;
exception when others then
  return null;
end $$;

-- ---------------------------------------------------------------------
-- 1. Perfis e indicação direta
-- ---------------------------------------------------------------------
create table if not exists public.profiles (
  id                  uuid primary key references auth.users(id) on delete cascade,
  email               text,
  full_name           text,
  phone               text,
  birth_date          date,
  country             text,
  city                text,
  role                text not null default 'avulso'
                        check (role in ('profissional','indicado','avulso')),
  professional_status text not null default 'nenhum'
                        check (professional_status in ('nenhum','pendente','aprovado','recusado')),
  is_admin            boolean not null default false,
  account_status      text not null default 'ativo'
                        check (account_status in ('ativo','suspenso')),
  referral_code       text unique not null,
  referred_by         uuid references public.profiles(id),   -- ÚNICO indicador direto
  signup_ref_code     text,                                  -- evidência de atribuição
  terms_accepted_at   timestamptz,
  notification_prefs  jsonb not null default '{"pedidos":true,"comissoes":true,"conteudos":true,"promocoes":false}',
  created_at          timestamptz not null default now(),
  constraint no_self_referral check (referred_by is null or referred_by <> id)
);
create index if not exists profiles_referred_by_idx on public.profiles(referred_by);

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select is_admin from profiles where id = auth.uid()), false)
$$;

create or replace function public.is_approved_professional(p_uid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select role = 'profissional' and professional_status = 'aprovado'
                   from profiles where id = p_uid), false)
$$;

-- Permite que funções confiáveis alterem campos protegidos
create or replace function public.trusted_bypass() returns boolean
language sql stable as $$
  select coalesce(current_setting('hayye.bypass', true), '') = 'on'
$$;

create table if not exists public.audit_logs (
  id         bigserial primary key,
  actor_id   uuid,
  action     text not null,
  entity     text not null,
  entity_id  text,
  details    jsonb,
  created_at timestamptz not null default now()
);

create or replace function public.log_audit(p_action text, p_entity text, p_entity_id text, p_details jsonb)
returns void language sql security definer set search_path = public as $$
  insert into audit_logs (actor_id, action, entity, entity_id, details)
  values (auth.uid(), p_action, p_entity, p_entity_id, p_details)
$$;

create or replace function public.gen_referral_code()
returns text language plpgsql set search_path = public as $$
declare
  v_code text;
  v_chars text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
begin
  loop
    v_code := 'HY';
    for i in 1..6 loop
      v_code := v_code || substr(v_chars, 1 + floor(random() * length(v_chars))::int, 1);
    end loop;
    exit when not exists (select 1 from profiles where referral_code = v_code);
  end loop;
  return v_code;
end $$;

-- Cria o perfil e o vínculo de indicação quando alguém se cadastra
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  v_code text  := upper(nullif(trim(v_meta->>'ref_code'), ''));
  v_ref  uuid;
begin
  if v_code is not null then
    select id into v_ref from profiles where referral_code = v_code;
  end if;

  insert into profiles (id, email, full_name, phone, birth_date, country, city,
                        referral_code, referred_by, signup_ref_code, role, terms_accepted_at)
  values (new.id, new.email,
          v_meta->>'full_name', v_meta->>'phone', safe_date(v_meta->>'birth_date'),
          v_meta->>'country', v_meta->>'city',
          gen_referral_code(), v_ref, v_code,
          case when v_ref is not null then 'indicado' else 'avulso' end,
          case when v_meta ? 'terms_accepted_at' then now() end);

  if v_ref is not null then
    insert into audit_logs (actor_id, action, entity, entity_id, details)
    values (new.id, 'referral_attributed', 'profiles', new.id::text,
            jsonb_build_object('referred_by', v_ref, 'code', v_code));
  end if;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Usuário comum não altera papel, status, admin, código nem indicador
create or replace function public.protect_profile_fields()
returns trigger language plpgsql set search_path = public as $$
begin
  if trusted_bypass() or auth.uid() is null or is_admin() then
    return new;
  end if;
  new.role                := old.role;
  new.professional_status := old.professional_status;
  new.is_admin            := old.is_admin;
  new.account_status      := old.account_status;
  new.referral_code       := old.referral_code;
  new.referred_by         := old.referred_by;
  new.signup_ref_code     := old.signup_ref_code;
  new.email               := old.email;
  return new;
end $$;

drop trigger if exists protect_profile_fields on public.profiles;
create trigger protect_profile_fields
  before update on public.profiles
  for each row execute function public.protect_profile_fields();

-- Loga qualquer mudança de indicador (só admin consegue)
create or replace function public.log_referrer_change()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.referred_by is distinct from old.referred_by then
    insert into audit_logs (actor_id, action, entity, entity_id, details)
    values (auth.uid(), 'referrer_changed', 'profiles', new.id::text,
            jsonb_build_object('from', old.referred_by, 'to', new.referred_by));
  end if;
  return new;
end $$;

drop trigger if exists log_referrer_change on public.profiles;
create trigger log_referrer_change
  after update of referred_by on public.profiles
  for each row execute function public.log_referrer_change();

-- Correção administrativa documentada de indicador
create or replace function public.admin_change_referrer(p_user_id uuid, p_new_referrer uuid, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Acesso negado'; end if;
  if coalesce(trim(p_reason), '') = '' then raise exception 'Motivo obrigatório'; end if;
  if p_new_referrer = p_user_id then raise exception 'Autoindicação não permitida'; end if;
  update profiles set referred_by = p_new_referrer where id = p_user_id;
  perform log_audit('referrer_correction', 'profiles', p_user_id::text,
                    jsonb_build_object('new_referrer', p_new_referrer, 'reason', p_reason));
end $$;

-- ---------------------------------------------------------------------
-- 2. Profissionais
-- ---------------------------------------------------------------------
create table if not exists public.professional_applications (
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid not null references public.profiles(id) on delete cascade,
  profession    text not null,
  council       text,
  registration  text,
  document_path text,
  status        text not null default 'pendente' check (status in ('pendente','aprovado','recusado')),
  reviewer_id   uuid references public.profiles(id),
  reason        text,
  created_at    timestamptz not null default now(),
  reviewed_at   timestamptz
);

create or replace function public.request_professional(
  p_profession text, p_council text, p_registration text, p_document_path text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if auth.uid() is null then raise exception 'Faça login'; end if;
  if exists (select 1 from professional_applications where user_id = auth.uid() and status = 'pendente') then
    raise exception 'Você já tem uma solicitação em análise';
  end if;
  insert into professional_applications (user_id, profession, council, registration, document_path)
  values (auth.uid(), p_profession, p_council, p_registration, p_document_path)
  returning id into v_id;

  perform set_config('hayye.bypass', 'on', true);
  update profiles set professional_status = 'pendente'
   where id = auth.uid() and professional_status <> 'aprovado';
  perform set_config('hayye.bypass', 'off', true);
  return v_id;
end $$;

create or replace function public.admin_review_professional(p_user_id uuid, p_approve boolean, p_reason text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Acesso negado'; end if;
  update professional_applications
     set status = case when p_approve then 'aprovado' else 'recusado' end,
         reviewer_id = auth.uid(), reason = p_reason, reviewed_at = now()
   where user_id = p_user_id and status = 'pendente';

  perform set_config('hayye.bypass', 'on', true);
  if p_approve then
    update profiles set role = 'profissional', professional_status = 'aprovado' where id = p_user_id;
  else
    update profiles set professional_status = 'recusado' where id = p_user_id;
  end if;
  perform set_config('hayye.bypass', 'off', true);

  perform log_audit(case when p_approve then 'professional_approved' else 'professional_rejected' end,
                    'profiles', p_user_id::text, jsonb_build_object('reason', p_reason));
end $$;

-- ---------------------------------------------------------------------
-- 3. Catálogo e preços
-- ---------------------------------------------------------------------
create table if not exists public.categories (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  slug       text unique not null,
  sort_order int not null default 0
);

create table if not exists public.products (
  id                  uuid primary key default gen_random_uuid(),
  sku                 text unique not null,
  name                text not null,
  slug                text unique not null,
  description         text,
  ingredients         text,
  usage_info          text,
  category_id         uuid references public.categories(id),
  images              text[] not null default '{}',
  badge               text,               -- ex.: 'Mais vendido', 'Lançamento'
  is_featured         boolean not null default false,
  is_new              boolean not null default false,
  active              boolean not null default true,
  stock               int not null default 0 check (stock >= 0),
  public_price        numeric(12,2) not null check (public_price >= 0),
  commission_eligible boolean not null default true,
  created_at          timestamptz not null default now()
);

-- Preço profissional separado: só admin e profissional aprovado enxergam
create table if not exists public.product_prices (
  product_id         uuid primary key references public.products(id) on delete cascade,
  professional_price numeric(12,2) not null check (professional_price >= 0),
  updated_at         timestamptz not null default now()
);

create table if not exists public.product_price_history (
  id          bigserial primary key,
  product_id  uuid not null references public.products(id) on delete cascade,
  price_type  text not null check (price_type in ('publico','profissional')),
  old_price   numeric(12,2),
  new_price   numeric(12,2),
  changed_by  uuid,
  changed_at  timestamptz not null default now()
);

create or replace function public.track_public_price()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' or new.public_price is distinct from old.public_price then
    insert into product_price_history (product_id, price_type, old_price, new_price, changed_by)
    values (new.id, 'publico', case when tg_op = 'UPDATE' then old.public_price end, new.public_price, auth.uid());
  end if;
  return new;
end $$;
drop trigger if exists track_public_price on public.products;
create trigger track_public_price after insert or update on public.products
  for each row execute function public.track_public_price();

create or replace function public.track_professional_price()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' or new.professional_price is distinct from old.professional_price then
    insert into product_price_history (product_id, price_type, old_price, new_price, changed_by)
    values (new.product_id, 'profissional', case when tg_op = 'UPDATE' then old.professional_price end,
            new.professional_price, auth.uid());
  end if;
  return new;
end $$;
drop trigger if exists track_professional_price on public.product_prices;
create trigger track_professional_price after insert or update on public.product_prices
  for each row execute function public.track_professional_price();

-- Catálogo com o preço certo para quem está logado
create or replace function public.get_catalog(p_category uuid default null, p_search text default null)
returns table (
  id uuid, sku text, name text, slug text, description text, ingredients text, usage_info text,
  category_id uuid, category_name text, images text[], badge text, is_featured boolean, is_new boolean,
  stock int, public_price numeric, effective_price numeric, is_professional_price boolean)
language plpgsql stable security definer set search_path = public as $$
declare v_pro boolean := is_approved_professional(auth.uid());
begin
  return query
  select p.id, p.sku, p.name, p.slug, p.description, p.ingredients, p.usage_info,
         p.category_id, c.name, p.images, p.badge, p.is_featured, p.is_new, p.stock,
         p.public_price,
         case when v_pro and pp.professional_price is not null then pp.professional_price else p.public_price end,
         (v_pro and pp.professional_price is not null)
    from products p
    left join categories c on c.id = p.category_id
    left join product_prices pp on pp.product_id = p.id
   where p.active
     and (p_category is null or p.category_id = p_category)
     and (p_search is null or p.name ilike '%' || p_search || '%' or p.description ilike '%' || p_search || '%')
   order by p.is_featured desc, p.created_at desc;
end $$;

-- ---------------------------------------------------------------------
-- 4. Pedidos
-- ---------------------------------------------------------------------
create table if not exists public.addresses (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references public.profiles(id) on delete cascade,
  label      text,
  cep        text, street text, number text, complement text, district text, city text, state text,
  is_default boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.coupons (
  id          uuid primary key default gen_random_uuid(),
  code        text unique not null,
  percent_off numeric(5,2) check (percent_off between 0 and 100),
  amount_off  numeric(12,2) check (amount_off >= 0),
  valid_until timestamptz,
  max_uses    int,
  uses        int not null default 0,
  active      boolean not null default true
);

create table if not exists public.orders (
  id             uuid primary key default gen_random_uuid(),
  number         bigserial unique,
  user_id        uuid not null references public.profiles(id),
  status         text not null default 'pagamento_pendente'
                   check (status in ('pagamento_pendente','pago','em_separacao','enviado',
                                     'entregue','cancelado','devolvido')),
  price_tier     text not null check (price_tier in ('publico','profissional')),
  subtotal       numeric(12,2) not null default 0,
  discount       numeric(12,2) not null default 0,
  shipping       numeric(12,2) not null default 0,
  total          numeric(12,2) not null default 0,
  coupon_code    text,
  address        jsonb,
  payment_provider text,
  payment_id     text,
  tracking_code  text,
  paid_at        timestamptz,
  created_at     timestamptz not null default now()
);
create index if not exists orders_user_idx on public.orders(user_id);

create table if not exists public.order_items (
  id                  uuid primary key default gen_random_uuid(),
  order_id            uuid not null references public.orders(id) on delete cascade,
  product_id          uuid references public.products(id),
  product_name        text not null,
  sku                 text,
  category_id         uuid,
  qty                 int not null check (qty > 0),
  unit_price          numeric(12,2) not null,
  line_total          numeric(12,2) not null,
  commission_eligible boolean not null default true
);

create table if not exists public.order_status_history (
  id         bigserial primary key,
  order_id   uuid not null references public.orders(id) on delete cascade,
  from_status text, to_status text, note text,
  changed_by uuid,
  changed_at timestamptz not null default now()
);

-- Cria o pedido recalculando TUDO no servidor
create or replace function public.create_order(p_items jsonb, p_address jsonb, p_coupon text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid      uuid := auth.uid();
  v_pro      boolean;
  v_order    uuid;
  v_item     jsonb;
  v_qty      int;
  v_p        record;
  v_price    numeric;
  v_subtotal numeric := 0;
  v_discount numeric := 0;
  v_shipping numeric;
  v_coupon   record;
begin
  if v_uid is null then raise exception 'Faça login'; end if;
  if (select account_status from profiles where id = v_uid) <> 'ativo' then
    raise exception 'Conta suspensa';
  end if;
  if p_items is null or jsonb_array_length(p_items) = 0 then raise exception 'Carrinho vazio'; end if;

  v_pro := is_approved_professional(v_uid);

  insert into orders (user_id, price_tier, address)
  values (v_uid, case when v_pro then 'profissional' else 'publico' end, p_address)
  returning id into v_order;

  for v_item in select * from jsonb_array_elements(p_items) loop
    v_qty := (v_item->>'qty')::int;
    if v_qty is null or v_qty < 1 or v_qty > 99 then raise exception 'Quantidade inválida'; end if;

    select p.*, pp.professional_price into v_p
      from products p left join product_prices pp on pp.product_id = p.id
     where p.id = (v_item->>'product_id')::uuid and p.active;
    if not found then raise exception 'Produto indisponível'; end if;
    if v_p.stock < v_qty then raise exception 'Estoque insuficiente para %', v_p.name; end if;

    v_price := case when v_pro and v_p.professional_price is not null
                    then v_p.professional_price else v_p.public_price end;

    insert into order_items (order_id, product_id, product_name, sku, category_id, qty,
                             unit_price, line_total, commission_eligible)
    values (v_order, v_p.id, v_p.name, v_p.sku, v_p.category_id, v_qty,
            v_price, v_price * v_qty, v_p.commission_eligible);
    v_subtotal := v_subtotal + v_price * v_qty;
  end loop;

  if nullif(trim(p_coupon), '') is not null then
    select * into v_coupon from coupons
     where upper(code) = upper(trim(p_coupon)) and active
       and (valid_until is null or valid_until > now())
       and (max_uses is null or uses < max_uses);
    if found then
      v_discount := least(v_subtotal,
                          coalesce(v_subtotal * v_coupon.percent_off / 100, 0) + coalesce(v_coupon.amount_off, 0));
      update coupons set uses = uses + 1 where id = v_coupon.id;
    end if;
  end if;

  v_shipping := setting_num('shipping_flat', 0);
  if setting_num('free_shipping_from', 0) > 0 and (v_subtotal - v_discount) >= setting_num('free_shipping_from', 0) then
    v_shipping := 0;
  end if;

  update orders
     set subtotal = round(v_subtotal, 2), discount = round(v_discount, 2), shipping = v_shipping,
         total = round(v_subtotal - v_discount + v_shipping, 2),
         coupon_code = case when v_discount > 0 then upper(trim(p_coupon)) end
   where id = v_order;

  insert into order_status_history (order_id, from_status, to_status, changed_by)
  values (v_order, null, 'pagamento_pendente', v_uid);

  return jsonb_build_object('order_id', v_order, 'total', (select total from orders where id = v_order));
end $$;

-- ---------------------------------------------------------------------
-- 5. Comissões (SÓ indicador direto)
-- ---------------------------------------------------------------------
create table if not exists public.commission_rules (
  id          uuid primary key default gen_random_uuid(),
  scope       text not null check (scope in ('global','category','product')),
  category_id uuid references public.categories(id) on delete cascade,
  product_id  uuid references public.products(id) on delete cascade,
  percent     numeric(5,2) not null check (percent between 0 and 100),
  starts_at   timestamptz,
  ends_at     timestamptz,
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  constraint rule_target check (
    (scope = 'global'   and category_id is null and product_id is null) or
    (scope = 'category' and category_id is not null) or
    (scope = 'product'  and product_id  is not null))
);

insert into public.commission_rules (scope, percent)
select 'global', setting_num('default_commission_percent', 10)
where not exists (select 1 from public.commission_rules where scope = 'global');

create table if not exists public.commission_payouts (
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid not null references public.profiles(id),
  amount        numeric(12,2) not null,
  pix_key_type  text,
  pix_key       text,
  status        text not null default 'solicitado' check (status in ('solicitado','pago','recusado')),
  note          text,
  created_at    timestamptz not null default now(),
  processed_at  timestamptz
);

create table if not exists public.commissions (
  id             uuid primary key default gen_random_uuid(),
  order_id       uuid not null references public.orders(id),
  beneficiary_id uuid not null references public.profiles(id),   -- indicador DIRETO
  buyer_id       uuid not null references public.profiles(id),
  kind           text not null default 'venda' check (kind in ('venda','estorno','ajuste')),
  base_amount    numeric(12,2) not null,
  percent        numeric(5,2),
  amount         numeric(12,2) not null,
  details        jsonb,
  status         text not null default 'pendente'
                   check (status in ('pendente','aprovada','disponivel','paga','estornada')),
  available_at   timestamptz,
  payout_id      uuid references public.commission_payouts(id),
  created_at     timestamptz not null default now(),
  constraint no_self_commission check (beneficiary_id <> buyer_id)
);
create unique index if not exists commissions_one_sale_per_order
  on public.commissions(order_id) where kind = 'venda';
create index if not exists commissions_beneficiary_idx on public.commissions(beneficiary_id);

create or replace function public.resolve_commission_percent(p_product uuid, p_category uuid, p_at timestamptz)
returns numeric language sql stable set search_path = public as $$
  select coalesce(
    (select percent from commission_rules r
      where r.active and r.scope = 'product' and r.product_id = p_product
        and (r.starts_at is null or r.starts_at <= p_at) and (r.ends_at is null or r.ends_at > p_at)
      order by r.created_at desc limit 1),
    (select percent from commission_rules r
      where r.active and r.scope = 'category' and r.category_id = p_category
        and (r.starts_at is null or r.starts_at <= p_at) and (r.ends_at is null or r.ends_at > p_at)
      order by r.created_at desc limit 1),
    (select percent from commission_rules r
      where r.active and r.scope = 'global'
        and (r.starts_at is null or r.starts_at <= p_at) and (r.ends_at is null or r.ends_at > p_at)
      order by r.created_at desc limit 1),
    0)
$$;

-- Gera a comissão do pedido pago. Consulta APENAS profiles.referred_by do comprador.
-- Não existe laço, recursão ou subida na árvore: multinível é impossível por construção.
create or replace function public.generate_commission(p_order uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_o        orders%rowtype;
  v_buyer    profiles%rowtype;
  v_factor   numeric;
  v_base     numeric := 0;
  v_amount   numeric := 0;
  v_details  jsonb := '[]'::jsonb;
  v_it       record;
  v_pct      numeric;
  v_line     numeric;
begin
  select * into v_o from orders where id = p_order;
  select * into v_buyer from profiles where id = v_o.user_id;

  if v_buyer.referred_by is null or v_buyer.referred_by = v_buyer.id then return; end if;
  if v_o.price_tier = 'profissional' and not setting_bool('commission_on_professional_purchases', false) then
    return;
  end if;
  if exists (select 1 from commissions where order_id = p_order and kind = 'venda') then return; end if;

  v_factor := case when v_o.subtotal > 0 then (v_o.subtotal - v_o.discount) / v_o.subtotal else 0 end;

  for v_it in select * from order_items where order_id = p_order and commission_eligible loop
    v_pct  := resolve_commission_percent(v_it.product_id, v_it.category_id, coalesce(v_o.paid_at, now()));
    v_line := v_it.line_total * v_factor;
    v_base   := v_base + v_line;
    v_amount := v_amount + v_line * v_pct / 100;
    v_details := v_details || jsonb_build_object('product', v_it.product_name, 'base', round(v_line, 2), 'percent', v_pct);
  end loop;

  if round(v_amount, 2) <= 0 then return; end if;

  insert into commissions (order_id, beneficiary_id, buyer_id, kind, base_amount, percent, amount,
                           details, status, available_at)
  values (p_order, v_buyer.referred_by, v_buyer.id, 'venda', round(v_base, 2),
          round(v_amount / nullif(v_base, 0) * 100, 2), round(v_amount, 2),
          v_details, 'pendente',
          now() + make_interval(days => setting_num('commission_release_days', 30)::int));

  insert into notifications (user_id, kind, title, body)
  values (v_buyer.referred_by, 'comissao', 'Nova comissão registrada',
          'Uma compra de um indicado seu gerou ' || to_char(round(v_amount, 2), 'FM999G999G990D00') || ' de comissão (pendente).');
end $$;

create or replace function public.reverse_commission(p_order uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_c commissions%rowtype;
begin
  for v_c in select * from commissions where order_id = p_order and kind = 'venda' loop
    if v_c.status in ('pendente','aprovada','disponivel') and v_c.payout_id is null then
      update commissions set status = 'estornada' where id = v_c.id;
    elsif not exists (select 1 from commissions where order_id = p_order and kind = 'estorno') then
      -- já sacada: lança valor negativo que abate do próximo saque
      insert into commissions (order_id, beneficiary_id, buyer_id, kind, base_amount, percent, amount, status, available_at)
      values (p_order, v_c.beneficiary_id, v_c.buyer_id, 'estorno', -v_c.base_amount, v_c.percent, -v_c.amount,
              'disponivel', now());
    end if;
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 6. Mudança de status do pedido (único caminho)
-- ---------------------------------------------------------------------
create or replace function public.set_order_status(p_order uuid, p_status text, p_note text default null,
                                                   p_payment_id text default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_old  text;
  v_paid boolean;
  v_it   record;
begin
  select status into v_old from orders where id = p_order for update;
  if not found then raise exception 'Pedido não encontrado'; end if;
  if v_old = p_status then return; end if;
  if v_old in ('cancelado','devolvido') then raise exception 'Pedido já encerrado'; end if;

  v_paid := v_old in ('pago','em_separacao','enviado','entregue');

  update orders set status = p_status,
         paid_at = case when p_status = 'pago' and paid_at is null then now() else paid_at end,
         payment_id = coalesce(p_payment_id, payment_id)
   where id = p_order;

  insert into order_status_history (order_id, from_status, to_status, note, changed_by)
  values (p_order, v_old, p_status, p_note, auth.uid());

  if p_status = 'pago' and not v_paid then
    for v_it in select * from order_items where order_id = p_order loop
      update products set stock = greatest(stock - v_it.qty, 0) where id = v_it.product_id;
    end loop;
    perform generate_commission(p_order);
  end if;

  if p_status in ('cancelado','devolvido') then
    if v_paid then
      for v_it in select * from order_items where order_id = p_order loop
        update products set stock = stock + v_it.qty where id = v_it.product_id;
      end loop;
    end if;
    perform reverse_commission(p_order);
  end if;

  insert into notifications (user_id, kind, title, body)
  select user_id, 'pedido', 'Pedido #' || number || ' atualizado', 'Novo status: ' || replace(p_status, '_', ' ')
    from orders where id = p_order;
end $$;

-- Só o servidor (Edge Function com service role) chama set_order_status direto
revoke execute on function public.set_order_status(uuid, text, text, text) from public, anon, authenticated;
revoke execute on function public.generate_commission(uuid) from public, anon, authenticated;
revoke execute on function public.reverse_commission(uuid) from public, anon, authenticated;

create or replace function public.admin_set_order_status(p_order_id uuid, p_status text, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Acesso negado'; end if;
  perform set_order_status(p_order_id, p_status, p_note, null);
  perform log_audit('order_status', 'orders', p_order_id::text, jsonb_build_object('status', p_status, 'note', p_note));
end $$;

-- ---------------------------------------------------------------------
-- 7. Funções de indicação para o app
-- ---------------------------------------------------------------------
create or replace function public.my_referral_summary()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'referral_code',        (select referral_code from profiles where id = auth.uid()),
    'total_referrals',      (select count(*) from profiles where referred_by = auth.uid()),
    'buyers',               (select count(distinct o.user_id) from orders o join profiles p on p.id = o.user_id
                              where p.referred_by = auth.uid() and o.paid_at is not null),
    'commission_pending',   coalesce((select sum(amount) from commissions where beneficiary_id = auth.uid()
                              and status in ('pendente','aprovada')), 0),
    'commission_available', coalesce((select sum(amount) from commissions where beneficiary_id = auth.uid()
                              and status = 'disponivel' and payout_id is null), 0),
    'commission_paid',      coalesce((select sum(amount) from commissions where beneficiary_id = auth.uid()
                              and status = 'paga'), 0))
$$;

-- Só indicados DIRETOS, só primeiro nome
create or replace function public.my_referrals()
returns table (first_name text, joined_at timestamptz, has_purchased boolean, orders_count bigint)
language sql stable security definer set search_path = public as $$
  select split_part(coalesce(p.full_name, 'Usuário'), ' ', 1), p.created_at,
         exists (select 1 from orders o where o.user_id = p.id and o.paid_at is not null),
         (select count(*) from orders o where o.user_id = p.id and o.paid_at is not null)
    from profiles p
   where p.referred_by = auth.uid()
   order by p.created_at desc
$$;

create or replace function public.request_payout(p_pix_key_type text, p_pix_key text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_amount numeric; v_id uuid;
begin
  if auth.uid() is null then raise exception 'Faça login'; end if;
  select coalesce(sum(amount), 0) into v_amount from commissions
   where beneficiary_id = auth.uid() and status = 'disponivel' and payout_id is null;
  if v_amount < setting_num('min_payout', 50) then
    raise exception 'Saldo mínimo para saque: %', setting_num('min_payout', 50);
  end if;
  insert into commission_payouts (user_id, amount, pix_key_type, pix_key)
  values (auth.uid(), v_amount, p_pix_key_type, p_pix_key) returning id into v_id;
  update commissions set payout_id = v_id
   where beneficiary_id = auth.uid() and status = 'disponivel' and payout_id is null;
  return v_id;
end $$;

create or replace function public.admin_release_commissions()
returns int language plpgsql security definer set search_path = public as $$
declare v_count int;
begin
  if not is_admin() then raise exception 'Acesso negado'; end if;
  update commissions c set status = 'disponivel'
    from orders o
   where o.id = c.order_id and c.kind = 'venda'
     and c.status in ('pendente','aprovada') and c.available_at <= now()
     and o.status in ('pago','em_separacao','enviado','entregue');
  get diagnostics v_count = row_count;
  perform log_audit('commissions_released', 'commissions', null, jsonb_build_object('count', v_count));
  return v_count;
end $$;

create or replace function public.admin_adjust_commission(p_id uuid, p_amount numeric, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare v_old numeric;
begin
  if not is_admin() then raise exception 'Acesso negado'; end if;
  if coalesce(trim(p_reason), '') = '' then raise exception 'Motivo obrigatório'; end if;
  select amount into v_old from commissions where id = p_id;
  update commissions set amount = p_amount where id = p_id;
  perform log_audit('commission_adjusted', 'commissions', p_id::text,
                    jsonb_build_object('from', v_old, 'to', p_amount, 'reason', p_reason));
end $$;

create or replace function public.admin_mark_payout(p_id uuid, p_status text, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Acesso negado'; end if;
  if p_status not in ('pago','recusado') then raise exception 'Status inválido'; end if;
  update commission_payouts set status = p_status, note = p_note, processed_at = now() where id = p_id;
  if p_status = 'pago' then
    update commissions set status = 'paga' where payout_id = p_id;
  else
    update commissions set payout_id = null where payout_id = p_id;
  end if;
  perform log_audit('payout_' || p_status, 'commission_payouts', p_id::text, jsonb_build_object('note', p_note));
end $$;

-- ---------------------------------------------------------------------
-- 8. HAYYE Rewards (só profissionais)
-- ---------------------------------------------------------------------
create table if not exists public.reward_tiers (
  id                     uuid primary key default gen_random_uuid(),
  name                   text not null,
  sort_order             int not null,
  min_purchases          numeric(12,2) not null default 0,
  min_new_buyers         int not null default 0,
  min_repurchase_clients int not null default 0,
  icon                   text
);

insert into public.reward_tiers (name, sort_order, min_purchases, min_new_buyers, min_repurchase_clients, icon)
select * from (values
  ('Bronze',   1,     0::numeric,  0, 0, 'medal'),
  ('Prata',    2,  1000::numeric,  3, 1, 'medal'),
  ('Ouro',     3,  3000::numeric,  8, 3, 'trophy'),
  ('Diamante', 4,  8000::numeric, 20, 8, 'gem')) v
where not exists (select 1 from public.reward_tiers);   -- metas de exemplo: ajuste no painel

create table if not exists public.reward_campaigns (
  id        uuid primary key default gen_random_uuid(),
  name      text not null,
  starts_at timestamptz not null,
  ends_at   timestamptz not null,
  active    boolean not null default true
);

create table if not exists public.achievements (
  id          uuid primary key default gen_random_uuid(),
  code        text unique not null,
  name        text not null,
  description text,
  icon        text
);

create table if not exists public.user_achievements (
  user_id        uuid references public.profiles(id) on delete cascade,
  achievement_id uuid references public.achievements(id) on delete cascade,
  earned_at      timestamptz not null default now(),
  primary key (user_id, achievement_id)
);

create table if not exists public.rewards (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  description text,
  image_url   text,
  min_tier_id uuid references public.reward_tiers(id),
  stock       int not null default 0,
  active      boolean not null default true
);

create table if not exists public.reward_redemptions (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references public.profiles(id),
  reward_id  uuid not null references public.rewards(id),
  status     text not null default 'solicitado' check (status in ('solicitado','aprovado','enviado','entregue','recusado')),
  created_at timestamptz not null default now()
);

create or replace function public.rewards_metrics(p_uid uuid, p_from timestamptz, p_to timestamptz)
returns jsonb language sql stable security definer set search_path = public as $$
  with paid as (
    select o.* from orders o
     where o.paid_at is not null and o.status not in ('cancelado','devolvido')
  ),
  referred as (select id from profiles where referred_by = p_uid),
  first_buy as (
    select user_id, min(paid_at) first_paid from paid where user_id in (select id from referred) group by user_id
  )
  select jsonb_build_object(
    'compras',    coalesce((select sum(total) from paid where user_id = p_uid and paid_at between p_from and p_to), 0),
    'indicacoes', (select count(*) from first_buy where first_paid between p_from and p_to),
    'recompras',  (select count(distinct p.user_id) from paid p join first_buy f on f.user_id = p.user_id
                    where p.paid_at between p_from and p_to and p.paid_at > f.first_paid))
$$;

create or replace function public.my_rewards_progress()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_c   reward_campaigns%rowtype;
  v_m   jsonb;
  v_cur reward_tiers%rowtype;
  v_nxt reward_tiers%rowtype;
  v_t   reward_tiers%rowtype;
  p1 numeric; p2 numeric; p3 numeric;
begin
  if not is_approved_professional(v_uid) then raise exception 'Exclusivo para profissionais aprovados'; end if;

  select * into v_c from reward_campaigns
   where active and now() between starts_at and ends_at order by starts_at desc limit 1;
  if not found then
    v_c.name := 'Mês atual';
    v_c.starts_at := date_trunc('month', now());
    v_c.ends_at := date_trunc('month', now()) + interval '1 month';
  end if;

  v_m := rewards_metrics(v_uid, v_c.starts_at, v_c.ends_at);

  for v_t in select * from reward_tiers order by sort_order loop
    if (v_m->>'compras')::numeric >= v_t.min_purchases
       and (v_m->>'indicacoes')::int >= v_t.min_new_buyers
       and (v_m->>'recompras')::int >= v_t.min_repurchase_clients then
      v_cur := v_t;
    elsif v_nxt.id is null then
      v_nxt := v_t;
    end if;
  end loop;

  if v_nxt.id is null then v_nxt := v_cur; end if;

  p1 := least(100, case when v_nxt.min_purchases > 0 then (v_m->>'compras')::numeric / v_nxt.min_purchases * 100 else 100 end);
  p2 := least(100, case when v_nxt.min_new_buyers > 0 then (v_m->>'indicacoes')::numeric / v_nxt.min_new_buyers * 100 else 100 end);
  p3 := least(100, case when v_nxt.min_repurchase_clients > 0 then (v_m->>'recompras')::numeric / v_nxt.min_repurchase_clients * 100 else 100 end);

  return jsonb_build_object(
    'campaign_name', v_c.name, 'period_start', v_c.starts_at, 'period_end', v_c.ends_at,
    'current_tier', v_cur.name, 'current_tier_id', v_cur.id,
    'next_tier', case when v_nxt.id = v_cur.id then null else v_nxt.name end,
    'overall_percent', round((p1 + p2 + p3) / 3),
    'pillars', jsonb_build_array(
      jsonb_build_object('key','compras','label','Cota de compras','value',(v_m->>'compras')::numeric,'target',v_nxt.min_purchases,'percent',round(p1)),
      jsonb_build_object('key','indicacoes','label','Novos indicados compradores','value',(v_m->>'indicacoes')::int,'target',v_nxt.min_new_buyers,'percent',round(p2)),
      jsonb_build_object('key','recompras','label','Clientes que recompraram','value',(v_m->>'recompras')::int,'target',v_nxt.min_repurchase_clients,'percent',round(p3))));
end $$;

create or replace function public.redeem_reward(p_reward_id uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_r rewards%rowtype; v_prog jsonb; v_cur_order int; v_min_order int; v_id uuid;
begin
  v_prog := my_rewards_progress();
  select * into v_r from rewards where id = p_reward_id and active for update;
  if not found or v_r.stock <= 0 then raise exception 'Prêmio indisponível'; end if;
  select sort_order into v_cur_order from reward_tiers where id = (v_prog->>'current_tier_id')::uuid;
  select sort_order into v_min_order from reward_tiers where id = v_r.min_tier_id;
  if coalesce(v_cur_order, 0) < coalesce(v_min_order, 0) then raise exception 'Nível insuficiente'; end if;
  update rewards set stock = stock - 1 where id = p_reward_id;
  insert into reward_redemptions (user_id, reward_id) values (auth.uid(), p_reward_id) returning id into v_id;
  return v_id;
end $$;

-- ---------------------------------------------------------------------
-- 9. Saúde (dados sensíveis)
-- ---------------------------------------------------------------------
create table if not exists public.consent_records (
  id           bigserial primary key,
  user_id      uuid not null references public.profiles(id) on delete cascade,
  consent_type text not null,      -- 'dados_saude', 'termos', 'imagem_voz', ...
  granted      boolean not null,
  version      text,
  created_at   timestamptz not null default now()
);

create or replace function public.has_health_consent(p_uid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select granted from consent_records
                    where user_id = p_uid and consent_type = 'dados_saude'
                    order by created_at desc limit 1), false)
$$;

create table if not exists public.questionnaires (
  id         uuid primary key default gen_random_uuid(),
  title      text not null,
  questions  jsonb not null default '[]',
  version    int not null default 1,
  active     boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.questionnaire_responses (
  id               uuid primary key default gen_random_uuid(),
  user_id          uuid not null references public.profiles(id) on delete cascade,
  questionnaire_id uuid not null references public.questionnaires(id),
  answers          jsonb not null,
  created_at       timestamptz not null default now()
);

create table if not exists public.health_profiles (
  user_id    uuid primary key references public.profiles(id) on delete cascade,
  data       jsonb not null default '{}',
  updated_at timestamptz not null default now()
);

create table if not exists public.care_plans (
  id             uuid primary key default gen_random_uuid(),
  user_id        uuid not null references public.profiles(id) on delete cascade,
  title          text not null default 'Seu plano personalizado',
  description    text,
  status         text not null default 'ativo' check (status in ('rascunho','ativo','encerrado')),
  next_review_at date,
  created_by     uuid references public.profiles(id),
  created_at     timestamptz not null default now()
);

create table if not exists public.care_plan_items (
  id         uuid primary key default gen_random_uuid(),
  plan_id    uuid not null references public.care_plans(id) on delete cascade,
  title      text not null,
  icon       text,
  target     numeric,
  unit       text,
  frequency  text default 'diario',
  sort_order int not null default 0
);

create table if not exists public.habit_logs (
  id                uuid primary key default gen_random_uuid(),
  user_id           uuid not null references public.profiles(id) on delete cascade,
  care_plan_item_id uuid not null references public.care_plan_items(id) on delete cascade,
  value             numeric not null default 1,
  logged_at         timestamptz not null default now()
);

create table if not exists public.reminders (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references public.profiles(id) on delete cascade,
  title      text not null,
  time       time not null,
  days       int[] not null default '{0,1,2,3,4,5,6}',
  active     boolean not null default true
);

-- ---------------------------------------------------------------------
-- 10. Conteúdos e Histórias
-- ---------------------------------------------------------------------
create table if not exists public.contents (
  id           uuid primary key default gen_random_uuid(),
  title        text not null,
  cover_url    text,
  description  text,
  category     text,
  kind         text not null default 'video' check (kind in ('video','aula','receita','material')),
  duration_min int,
  youtube_url  text,
  body         text,
  published    boolean not null default false,
  created_at   timestamptz not null default now()
);

create table if not exists public.testimonials (
  id                uuid primary key default gen_random_uuid(),
  user_id           uuid not null references public.profiles(id) on delete cascade,
  title             text not null,
  body              text not null,
  product_id        uuid references public.products(id),
  category          text,
  period            text,
  media_paths       text[] not null default '{}',
  media_type        text check (media_type in ('foto','video')),
  display_mode      text not null default 'iniciais' check (display_mode in ('nome','iniciais','anonimo')),
  display_name      text,
  consent_app       boolean not null,
  consent_ads       boolean not null default false,
  status            text not null default 'pendente' check (status in ('pendente','aprovado','reprovado','ajuste')),
  moderation_note   text,
  is_featured       boolean not null default false,
  removal_requested boolean not null default false,
  moderated_by      uuid references public.profiles(id),
  moderated_at      timestamptz,
  created_at        timestamptz not null default now(),
  constraint consent_app_required check (consent_app)
);

-- O que a galeria pública pode ver (sem user_id)
create or replace view public.testimonials_public as
  select t.id, t.title, t.body, t.product_id, p.name as product_name, t.category, t.period,
         t.media_paths, t.media_type, t.display_name, t.is_featured, t.created_at
    from public.testimonials t left join public.products p on p.id = t.product_id
   where t.status = 'aprovado' and not t.removal_requested;
grant select on public.testimonials_public to authenticated;

create table if not exists public.testimonial_reports (
  id             uuid primary key default gen_random_uuid(),
  testimonial_id uuid not null references public.testimonials(id) on delete cascade,
  reporter_id    uuid not null references public.profiles(id),
  reason         text not null,
  status         text not null default 'aberta' check (status in ('aberta','resolvida')),
  created_at     timestamptz not null default now()
);

create or replace function public.admin_moderate_testimonial(p_id uuid, p_status text, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_name text; v_mode text;
begin
  if not is_admin() then raise exception 'Acesso negado'; end if;
  select p.full_name, t.display_mode into v_name, v_mode
    from testimonials t join profiles p on p.id = t.user_id where t.id = p_id;
  update testimonials set status = p_status, moderation_note = p_note,
         moderated_by = auth.uid(), moderated_at = now(),
         display_name = case v_mode
           when 'nome' then v_name
           when 'iniciais' then (select string_agg(left(w, 1) || '.', ' ') from unnest(string_to_array(coalesce(v_name, ''), ' ')) w where w <> '')
           else 'Cliente HAYYE' end
   where id = p_id;
  perform log_audit('testimonial_' || p_status, 'testimonials', p_id::text, jsonb_build_object('note', p_note));
end $$;

-- ---------------------------------------------------------------------
-- 11. Assistente IA
-- ---------------------------------------------------------------------
create table if not exists public.kb_documents (
  id             uuid primary key default gen_random_uuid(),
  title          text not null,
  doc_type       text,
  file_path      text,
  approved       boolean not null default false,
  version        int not null default 1,
  gemini_file_id text,
  created_at     timestamptz not null default now()
);

create table if not exists public.conversations (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references public.profiles(id) on delete cascade,
  title      text,
  created_at timestamptz not null default now()
);

create table if not exists public.messages (
  id              uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.conversations(id) on delete cascade,
  role            text not null check (role in ('user','assistant')),
  content         text not null,
  sources         jsonb,
  unanswered      boolean not null default false,
  created_at      timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- 12. HAYYE Care (consultas)
-- ---------------------------------------------------------------------
create table if not exists public.care_professionals (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid references public.profiles(id),
  name        text not null,
  photo_url   text,
  specialty   text,
  credentials text,
  bio         text,
  rating      numeric(2,1),
  modes       text[] not null default '{online}',
  active      boolean not null default true
);

create table if not exists public.care_slots (
  id              uuid primary key default gen_random_uuid(),
  professional_id uuid not null references public.care_professionals(id) on delete cascade,
  starts_at       timestamptz not null,
  ends_at         timestamptz not null,
  mode            text not null default 'online',
  is_booked       boolean not null default false
);

create table if not exists public.appointments (
  id                uuid primary key default gen_random_uuid(),
  user_id           uuid not null references public.profiles(id) on delete cascade,
  professional_id   uuid not null references public.care_professionals(id),
  slot_id           uuid references public.care_slots(id),
  mode              text not null,
  reason            text,
  share_health_data boolean not null default false,
  status            text not null default 'solicitada' check (status in ('solicitada','confirmada','cancelada','realizada')),
  created_at        timestamptz not null default now()
);

create or replace function public.book_appointment(p_slot_id uuid, p_mode text, p_reason text default null,
                                                   p_share_health_data boolean default false)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_s care_slots%rowtype; v_id uuid;
begin
  if auth.uid() is null then raise exception 'Faça login'; end if;
  select * into v_s from care_slots where id = p_slot_id for update;
  if not found or v_s.is_booked or v_s.starts_at <= now() then raise exception 'Horário indisponível'; end if;
  update care_slots set is_booked = true where id = p_slot_id;
  insert into appointments (user_id, professional_id, slot_id, mode, reason, share_health_data)
  values (auth.uid(), v_s.professional_id, p_slot_id, p_mode, p_reason, p_share_health_data)
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.cancel_appointment(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_slot uuid;
begin
  update appointments set status = 'cancelada'
   where id = p_id and (user_id = auth.uid() or is_admin()) and status in ('solicitada','confirmada')
  returning slot_id into v_slot;
  if v_slot is not null then update care_slots set is_booked = false where id = v_slot; end if;
end $$;

-- ---------------------------------------------------------------------
-- 13. Notificações e dashboard
-- ---------------------------------------------------------------------
create table if not exists public.notifications (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references public.profiles(id) on delete cascade,
  kind       text,
  title      text not null,
  body       text,
  read_at    timestamptz,
  created_at timestamptz not null default now()
);

create or replace function public.admin_dashboard(p_from date default (current_date - 30), p_to date default current_date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Acesso negado'; end if;
  return jsonb_build_object(
    'users_total',           (select count(*) from profiles),
    'new_users',             (select count(*) from profiles where created_at::date between p_from and p_to),
    'orders_paid',           (select count(*) from orders where paid_at::date between p_from and p_to and status not in ('cancelado','devolvido')),
    'revenue',               coalesce((select sum(total) from orders where paid_at::date between p_from and p_to and status not in ('cancelado','devolvido')), 0),
    'avg_ticket',            coalesce((select round(avg(total), 2) from orders where paid_at::date between p_from and p_to and status not in ('cancelado','devolvido')), 0),
    'commissions_pending',   coalesce((select sum(amount) from commissions where status in ('pendente','aprovada')), 0),
    'commissions_available', coalesce((select sum(amount) from commissions where status = 'disponivel'), 0),
    'pending_professionals', (select count(*) from professional_applications where status = 'pendente'),
    'pending_testimonials',  (select count(*) from testimonials where status = 'pendente'),
    'low_stock',             (select count(*) from products where active and stock <= 5),
    'sales_by_day',          coalesce((select jsonb_agg(jsonb_build_object('day', d, 'revenue', r) order by d) from (
                               select paid_at::date d, sum(total) r from orders
                                where paid_at::date between p_from and p_to and status not in ('cancelado','devolvido')
                                group by 1) s), '[]'),
    'top_products',          coalesce((select jsonb_agg(jsonb_build_object('name', n, 'qty', q) order by q desc) from (
                               select oi.product_name n, sum(oi.qty) q from order_items oi join orders o on o.id = oi.order_id
                                where o.paid_at::date between p_from and p_to and o.status not in ('cancelado','devolvido')
                                group by 1 order by 2 desc limit 10) s), '[]'));
end $$;

-- ---------------------------------------------------------------------
-- 14. RLS — ninguém vê dado de outra pessoa
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array[
    'app_settings','profiles','audit_logs','professional_applications','categories','products','product_prices',
    'product_price_history','addresses','coupons','orders','order_items','order_status_history',
    'commission_rules','commission_payouts','commissions','reward_tiers','reward_campaigns','achievements',
    'user_achievements','rewards','reward_redemptions','consent_records','questionnaires',
    'questionnaire_responses','health_profiles','care_plans','care_plan_items','habit_logs','reminders',
    'contents','testimonials','testimonial_reports','kb_documents','conversations','messages',
    'care_professionals','care_slots','appointments','notifications']
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists admin_all on public.%I', t);
    execute format('create policy admin_all on public.%I for all to authenticated using (public.is_admin()) with check (public.is_admin())', t);
  end loop;
end $$;

-- Leitura pública do catálogo e conteúdos
drop policy if exists categories_read on public.categories;
create policy categories_read on public.categories for select using (true);
drop policy if exists products_read on public.products;
create policy products_read on public.products for select using (active);
drop policy if exists product_prices_read on public.product_prices;
create policy product_prices_read on public.product_prices for select to authenticated
  using (public.is_approved_professional(auth.uid()));
drop policy if exists contents_read on public.contents;
create policy contents_read on public.contents for select using (published);
drop policy if exists tiers_read on public.reward_tiers;
create policy tiers_read on public.reward_tiers for select to authenticated using (true);
drop policy if exists campaigns_read on public.reward_campaigns;
create policy campaigns_read on public.reward_campaigns for select to authenticated using (true);
drop policy if exists achievements_read on public.achievements;
create policy achievements_read on public.achievements for select to authenticated using (true);
drop policy if exists rewards_read on public.rewards;
create policy rewards_read on public.rewards for select to authenticated using (active);
drop policy if exists questionnaires_read on public.questionnaires;
create policy questionnaires_read on public.questionnaires for select to authenticated using (active);
drop policy if exists care_pros_read on public.care_professionals;
create policy care_pros_read on public.care_professionals for select to authenticated using (active);
drop policy if exists care_slots_read on public.care_slots;
create policy care_slots_read on public.care_slots for select to authenticated using (not is_booked and starts_at > now());

-- Dono do registro
drop policy if exists profiles_own_read on public.profiles;
create policy profiles_own_read   on public.profiles for select to authenticated using (id = auth.uid());
drop policy if exists profiles_own_update on public.profiles;
create policy profiles_own_update on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists apps_own_read on public.professional_applications;
create policy apps_own_read on public.professional_applications for select to authenticated using (user_id = auth.uid());

drop policy if exists addresses_own on public.addresses;
create policy addresses_own on public.addresses for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists orders_own_read on public.orders;
create policy orders_own_read on public.orders for select to authenticated using (user_id = auth.uid());
drop policy if exists order_items_own_read on public.order_items;
create policy order_items_own_read on public.order_items for select to authenticated
  using (exists (select 1 from public.orders o where o.id = order_id and o.user_id = auth.uid()));
drop policy if exists order_hist_own_read on public.order_status_history;
create policy order_hist_own_read on public.order_status_history for select to authenticated
  using (exists (select 1 from public.orders o where o.id = order_id and o.user_id = auth.uid()));

drop policy if exists commissions_own_read on public.commissions;
create policy commissions_own_read on public.commissions for select to authenticated using (beneficiary_id = auth.uid());
drop policy if exists payouts_own_read on public.commission_payouts;
create policy payouts_own_read on public.commission_payouts for select to authenticated using (user_id = auth.uid());

drop policy if exists user_ach_own_read on public.user_achievements;
create policy user_ach_own_read on public.user_achievements for select to authenticated using (user_id = auth.uid());
drop policy if exists redemptions_own_read on public.reward_redemptions;
create policy redemptions_own_read on public.reward_redemptions for select to authenticated using (user_id = auth.uid());

drop policy if exists consent_own_read on public.consent_records;
create policy consent_own_read   on public.consent_records for select to authenticated using (user_id = auth.uid());
drop policy if exists consent_own_insert on public.consent_records;
create policy consent_own_insert on public.consent_records for insert to authenticated with check (user_id = auth.uid());

drop policy if exists qresp_own_read on public.questionnaire_responses;
create policy qresp_own_read   on public.questionnaire_responses for select to authenticated using (user_id = auth.uid());
drop policy if exists qresp_own_insert on public.questionnaire_responses;
create policy qresp_own_insert on public.questionnaire_responses for insert to authenticated
  with check (user_id = auth.uid() and public.has_health_consent(auth.uid()));

drop policy if exists health_own on public.health_profiles;
create policy health_own on public.health_profiles for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid() and public.has_health_consent(auth.uid()));

drop policy if exists plans_own_read on public.care_plans;
create policy plans_own_read on public.care_plans for select to authenticated using (user_id = auth.uid());
drop policy if exists plan_items_own_read on public.care_plan_items;
create policy plan_items_own_read on public.care_plan_items for select to authenticated
  using (exists (select 1 from public.care_plans p where p.id = plan_id and p.user_id = auth.uid()));
drop policy if exists habits_own on public.habit_logs;
create policy habits_own on public.habit_logs for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists reminders_own on public.reminders;
create policy reminders_own on public.reminders for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists testimonials_own_read on public.testimonials;
create policy testimonials_own_read on public.testimonials for select to authenticated using (user_id = auth.uid());
drop policy if exists testimonials_own_insert on public.testimonials;
create policy testimonials_own_insert on public.testimonials for insert to authenticated
  with check (user_id = auth.uid() and status = 'pendente' and not is_featured);
drop policy if exists reports_insert on public.testimonial_reports;
create policy reports_insert on public.testimonial_reports for insert to authenticated with check (reporter_id = auth.uid());

drop policy if exists convo_own on public.conversations;
create policy convo_own on public.conversations for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists msgs_own on public.messages;
create policy msgs_own on public.messages for all to authenticated
  using (exists (select 1 from public.conversations c where c.id = conversation_id and c.user_id = auth.uid()))
  with check (exists (select 1 from public.conversations c where c.id = conversation_id and c.user_id = auth.uid()));

drop policy if exists appts_own_read on public.appointments;
create policy appts_own_read on public.appointments for select to authenticated using (user_id = auth.uid());

drop policy if exists notif_own_read on public.notifications;
create policy notif_own_read   on public.notifications for select to authenticated using (user_id = auth.uid());
drop policy if exists notif_own_update on public.notifications;
create policy notif_own_update on public.notifications for update to authenticated using (user_id = auth.uid());

-- Pedido de retirada de história pelo próprio autor
create or replace function public.request_testimonial_removal(p_id uuid)
returns void language sql security definer set search_path = public as $$
  update testimonials set removal_requested = true where id = p_id and user_id = auth.uid()
$$;

-- ---------------------------------------------------------------------
-- 15. Storage
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public) values
  ('product-images',    'product-images',    true),
  ('content-covers',    'content-covers',    true),
  ('professional-docs', 'professional-docs', false),
  ('testimonials',      'testimonials',      false),
  ('knowledge-base',    'knowledge-base',    false)
on conflict (id) do nothing;

drop policy if exists "public read images" on storage.objects;
create policy "public read images" on storage.objects for select
  using (bucket_id in ('product-images','content-covers'));

drop policy if exists "admin manage storage" on storage.objects;
create policy "admin manage storage" on storage.objects for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists "own folder upload" on storage.objects;
create policy "own folder upload" on storage.objects for insert to authenticated
  with check (bucket_id in ('professional-docs','testimonials')
              and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists "own folder read" on storage.objects;
create policy "own folder read" on storage.objects for select to authenticated
  using (bucket_id in ('professional-docs','testimonials')
         and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists "approved testimonial media" on storage.objects;
create policy "approved testimonial media" on storage.objects for select to authenticated
  using (bucket_id = 'testimonials'
         and exists (select 1 from public.testimonials t
                      where t.status = 'aprovado' and not t.removal_requested
                        and storage.objects.name = any(t.media_paths)));

-- =====================================================================
-- Depois de rodar: crie sua conta pelo app e promova a admin:
--   update public.profiles set is_admin = true where email = 'seu@email.com';
-- =====================================================================

-- ===================== 02_site_publico.sql =====================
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

-- ===================== 03_ajustes_painel.sql =====================
-- HAYYE — Ajustes pedidos pelo Painel Admin (rodar depois do 01 e do 02)
-- Resgates de prêmios: código de rastreio e observação ao marcar como enviado
alter table public.reward_redemptions add column if not exists tracking_code text;
alter table public.reward_redemptions add column if not exists note text;
alter table public.reward_redemptions add column if not exists updated_at timestamptz not null default now();

-- ===================== 04_rewards_premios_conquistas.sql =====================
-- =====================================================================
-- HAYYE — Rewards ampliado: tipos de prêmio, conquistas automáticas
-- e fechamento de campanha (para premiar viagens, troféus e placas).
-- Rodar depois do 01, 02 e 03. Pode rodar mais de uma vez.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Tipos de prêmio
-- ---------------------------------------------------------------------
alter table public.rewards add column if not exists kind text not null default 'produto';
alter table public.rewards drop constraint if exists rewards_kind_check;
alter table public.rewards add constraint rewards_kind_check check (kind in (
  'produto','kit','cupom','placa','trofeu','certificado','treinamento','evento','experiencia','viagem'));

-- 'resgate'  = o profissional resgata no app quando atinge o nível (kits, cupons, produtos)
-- 'campanha' = entregue pela empresa no fim da campanha a quem fechou no nível (viagens, troféus, placas)
alter table public.rewards add column if not exists delivery_mode text not null default 'resgate';
alter table public.rewards drop constraint if exists rewards_delivery_mode_check;
alter table public.rewards add constraint rewards_delivery_mode_check check (delivery_mode in ('resgate','campanha'));

alter table public.rewards add column if not exists campaign_id uuid references public.reward_campaigns(id) on delete set null;
alter table public.rewards add column if not exists highlight boolean not null default false;   -- destaque no site
alter table public.rewards add column if not exists sort_order int not null default 0;

alter table public.reward_redemptions add column if not exists shipping_address jsonb;
alter table public.reward_redemptions add column if not exists campaign_id uuid references public.reward_campaigns(id);
alter table public.reward_redemptions drop constraint if exists reward_redemptions_status_check;
alter table public.reward_redemptions add constraint reward_redemptions_status_check check (status in (
  'solicitado','aprovado','enviado','entregue','recusado','agendado'));

-- Campanhas com descrição e banner (ex.: "Viagem Gramado 2027")
alter table public.reward_campaigns add column if not exists description text;
alter table public.reward_campaigns add column if not exists banner_url text;
alter table public.reward_campaigns add column if not exists closed_at timestamptz;

-- Resgate: só prêmios de modo 'resgate'; guarda o endereço de entrega
create or replace function public.redeem_reward(p_reward_id uuid, p_shipping_address jsonb default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_r rewards%rowtype; v_prog jsonb; v_cur_order int; v_min_order int; v_id uuid;
begin
  v_prog := my_rewards_progress();
  select * into v_r from rewards where id = p_reward_id and active for update;
  if not found or v_r.stock <= 0 then raise exception 'Prêmio indisponível'; end if;
  if v_r.delivery_mode <> 'resgate' then
    raise exception 'Este prêmio é entregue no fim da campanha a quem alcançar o nível';
  end if;
  select sort_order into v_cur_order from reward_tiers where id = (v_prog->>'current_tier_id')::uuid;
  select sort_order into v_min_order from reward_tiers where id = v_r.min_tier_id;
  if coalesce(v_cur_order, 0) < coalesce(v_min_order, 0) then raise exception 'Nível insuficiente'; end if;
  update rewards set stock = stock - 1 where id = p_reward_id;
  insert into reward_redemptions (user_id, reward_id, shipping_address)
  values (auth.uid(), p_reward_id, p_shipping_address) returning id into v_id;
  return v_id;
end $$;
drop function if exists public.redeem_reward(uuid);

-- ---------------------------------------------------------------------
-- 2. Conquistas automáticas (selos)
-- ---------------------------------------------------------------------
alter table public.achievements add column if not exists criteria_type text;
alter table public.achievements drop constraint if exists achievements_criteria_check;
alter table public.achievements add constraint achievements_criteria_check check (criteria_type is null or criteria_type in (
  'primeira_compra','compras_valor','indicados_compradores','recompras','nivel_alcancado','profissionais_indicados',
  'cursos_concluidos','manual'));
alter table public.achievements add column if not exists threshold numeric;               -- ex.: 10 indicados, R$ 5000
alter table public.achievements add column if not exists tier_id uuid references public.reward_tiers(id);
alter table public.achievements add column if not exists active boolean not null default true;
alter table public.achievements add column if not exists sort_order int not null default 0;

insert into public.achievements (code, name, description, icon, criteria_type, threshold, sort_order) values
  ('primeira-compra',  'Primeiro passo',        'Fez a primeira compra como profissional',          'sparkles', 'primeira_compra',        1,     1),
  ('primeiro-cliente', 'Primeiro cliente',      'Primeiro indicado direto que comprou',             'user-plus','indicados_compradores',  1,     2),
  ('10-clientes',      'Rede de confiança',     '10 indicados diretos compradores',                 'users',    'indicados_compradores',  10,    3),
  ('50-clientes',      'Referência HAYYE',      '50 indicados diretos compradores',                 'award',    'indicados_compradores',  50,    4),
  ('fidelidade-5',     'Clientes fiéis',        '5 clientes indicados que voltaram a comprar',      'repeat',   'recompras',              5,     5),
  ('compras-5000',     'Parceiro de peso',      'R$ 5.000 em compras próprias acumuladas',          'gem',      'compras_valor',          5000,  6)
on conflict (code) do nothing;

-- Métricas acumuladas (desde sempre) de um profissional
create or replace function public.lifetime_metrics(p_uid uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  with paid as (
    select * from orders where paid_at is not null and status not in ('cancelado','devolvido')
  ),
  referred_buyers as (
    select p.user_id, count(*) n from paid p join profiles r on r.id = p.user_id
     where r.referred_by = p_uid group by p.user_id
  )
  select jsonb_build_object(
    'compras_qtd',   (select count(*) from paid where user_id = p_uid),
    'compras_valor', coalesce((select sum(total) from paid where user_id = p_uid), 0),
    'indicados_compradores', (select count(*) from referred_buyers),
    'recompras',     (select count(*) from referred_buyers where n >= 2))
$$;

-- Concede as conquistas que o profissional já alcançou (idempotente)
create or replace function public.check_achievements(p_uid uuid)
returns int language plpgsql security definer set search_path = public as $$
declare
  v_m     jsonb;
  v_a     achievements%rowtype;
  v_ok    boolean;
  v_count int := 0;
  v_tier  int;
begin
  if not is_approved_professional(p_uid) then return 0; end if;
  v_m := lifetime_metrics(p_uid);

  select max(t.sort_order) into v_tier
    from campaign_results cr join reward_tiers t on t.id = cr.tier_id
   where cr.user_id = p_uid;

  for v_a in select * from achievements where active and criteria_type is not null and criteria_type <> 'manual' loop
    v_ok := case v_a.criteria_type
      when 'primeira_compra'       then (v_m->>'compras_qtd')::int >= 1
      when 'compras_valor'         then (v_m->>'compras_valor')::numeric >= coalesce(v_a.threshold, 0)
      when 'indicados_compradores' then (v_m->>'indicados_compradores')::int >= coalesce(v_a.threshold, 1)
      when 'recompras'             then (v_m->>'recompras')::int >= coalesce(v_a.threshold, 1)
      when 'nivel_alcancado'       then coalesce(v_tier, 0) >= coalesce((select sort_order from reward_tiers where id = v_a.tier_id), 999)
      else false end;

    if v_ok and not exists (select 1 from user_achievements where user_id = p_uid and achievement_id = v_a.id) then
      insert into user_achievements (user_id, achievement_id) values (p_uid, v_a.id);
      insert into notifications (user_id, kind, title, body)
      values (p_uid, 'conquista', 'Nova conquista: ' || v_a.name, coalesce(v_a.description, ''));
      v_count := v_count + 1;
    end if;
  end loop;
  return v_count;
end $$;

-- Ao pagar um pedido: confere conquistas do comprador e do indicador direto
create or replace function public.on_order_paid_achievements()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_ref uuid;
begin
  if new.status = 'pago' and old.status is distinct from 'pago' then
    perform check_achievements(new.user_id);
    select referred_by into v_ref from profiles where id = new.user_id;
    if v_ref is not null then perform check_achievements(v_ref); end if;
  end if;
  return new;
end $$;

drop trigger if exists order_paid_achievements on public.orders;
create trigger order_paid_achievements
  after update of status on public.orders
  for each row execute function public.on_order_paid_achievements();

-- Concessão manual (ex.: "Destaque do mês")
create or replace function public.admin_grant_achievement(p_user_id uuid, p_achievement_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_name text;
begin
  if not is_admin() then raise exception 'Acesso negado'; end if;
  insert into user_achievements (user_id, achievement_id) values (p_user_id, p_achievement_id)
  on conflict do nothing;
  select name into v_name from achievements where id = p_achievement_id;
  insert into notifications (user_id, kind, title, body)
  values (p_user_id, 'conquista', 'Nova conquista: ' || v_name, 'Concedida pela equipe HAYYE');
  perform log_audit('achievement_granted', 'user_achievements', p_user_id::text,
                    jsonb_build_object('achievement', p_achievement_id));
end $$;

-- ---------------------------------------------------------------------
-- 3. Fechamento de campanha (quem ganha viagem, troféu, placa)
-- ---------------------------------------------------------------------
create table if not exists public.campaign_results (
  campaign_id    uuid not null references public.reward_campaigns(id) on delete cascade,
  user_id        uuid not null references public.profiles(id) on delete cascade,
  tier_id        uuid references public.reward_tiers(id),
  purchases      numeric(12,2) not null default 0,
  new_buyers     int not null default 0,
  repurchase_clients int not null default 0,
  ranking        int,
  closed_at      timestamptz not null default now(),
  primary key (campaign_id, user_id)
);
alter table public.campaign_results enable row level security;
drop policy if exists admin_all on public.campaign_results;
create policy admin_all on public.campaign_results for all to authenticated
  using (public.is_admin()) with check (public.is_admin());
drop policy if exists campaign_results_own on public.campaign_results;
create policy campaign_results_own on public.campaign_results for select to authenticated
  using (user_id = auth.uid());

-- Fecha a campanha: grava o nível final de cada profissional, cria as entregas
-- dos prêmios de modo 'campanha' (viagem, troféu, placa) e notifica os ganhadores.
create or replace function public.admin_close_campaign(p_campaign_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_c     reward_campaigns%rowtype;
  v_pro   record;
  v_m     jsonb;
  v_tier  reward_tiers%rowtype;
  v_t     reward_tiers%rowtype;
  v_r     rewards%rowtype;
  v_pros  int := 0;
  v_prizes int := 0;
begin
  if not is_admin() then raise exception 'Acesso negado'; end if;
  select * into v_c from reward_campaigns where id = p_campaign_id for update;
  if not found then raise exception 'Campanha não encontrada'; end if;
  if v_c.closed_at is not null then raise exception 'Campanha já foi fechada'; end if;

  for v_pro in select id from profiles where role = 'profissional' and professional_status = 'aprovado' loop
    v_m := rewards_metrics(v_pro.id, v_c.starts_at, v_c.ends_at);
    v_tier := null;
    for v_t in select * from reward_tiers order by sort_order loop
      if (v_m->>'compras')::numeric >= v_t.min_purchases
         and (v_m->>'indicacoes')::int >= v_t.min_new_buyers
         and (v_m->>'recompras')::int >= v_t.min_repurchase_clients then
        v_tier := v_t;
      end if;
    end loop;

    insert into campaign_results (campaign_id, user_id, tier_id, purchases, new_buyers, repurchase_clients)
    values (p_campaign_id, v_pro.id, v_tier.id, (v_m->>'compras')::numeric,
            (v_m->>'indicacoes')::int, (v_m->>'recompras')::int)
    on conflict (campaign_id, user_id) do update
      set tier_id = excluded.tier_id, purchases = excluded.purchases,
          new_buyers = excluded.new_buyers, repurchase_clients = excluded.repurchase_clients, closed_at = now();
    v_pros := v_pros + 1;

    if v_tier.id is not null then
      for v_r in
        select r.* from rewards r join reward_tiers mt on mt.id = r.min_tier_id
         where r.active and r.delivery_mode = 'campanha'
           and (r.campaign_id is null or r.campaign_id = p_campaign_id)
           and mt.sort_order <= v_tier.sort_order
      loop
        insert into reward_redemptions (user_id, reward_id, status, campaign_id)
        values (v_pro.id, v_r.id, 'aprovado', p_campaign_id);
        v_prizes := v_prizes + 1;
        insert into notifications (user_id, kind, title, body)
        values (v_pro.id, 'premio', 'Você ganhou: ' || v_r.name,
                'Parabéns! Você fechou a campanha ' || v_c.name || ' no nível ' || v_tier.name || '.');
      end loop;
    end if;

    perform check_achievements(v_pro.id);
  end loop;

  -- ranking por compras + indicações (desempate)
  update campaign_results cr set ranking = s.rk
    from (select user_id, rank() over (order by purchases desc, new_buyers desc, repurchase_clients desc) rk
            from campaign_results where campaign_id = p_campaign_id) s
   where cr.campaign_id = p_campaign_id and cr.user_id = s.user_id;

  update reward_campaigns set closed_at = now(), active = false where id = p_campaign_id;
  perform log_audit('campaign_closed', 'reward_campaigns', p_campaign_id::text,
                    jsonb_build_object('professionals', v_pros, 'prizes', v_prizes));
  return jsonb_build_object('professionals', v_pros, 'prizes', v_prizes);
end $$;

-- Histórico do próprio profissional (para a tela "Minhas campanhas")
create or replace function public.my_campaign_history()
returns table (campaign_name text, starts_at timestamptz, ends_at timestamptz, tier_name text, ranking int,
               purchases numeric, new_buyers int, repurchase_clients int)
language sql stable security definer set search_path = public as $$
  select c.name, c.starts_at, c.ends_at, t.name, cr.ranking, cr.purchases, cr.new_buyers, cr.repurchase_clients
    from campaign_results cr
    join reward_campaigns c on c.id = cr.campaign_id
    left join reward_tiers t on t.id = cr.tier_id
   where cr.user_id = auth.uid()
   order by c.ends_at desc
$$;

-- ---------------------------------------------------------------------
-- 4. Site: prêmios com tipo, modo e destaque
-- ---------------------------------------------------------------------
drop function if exists public.public_rewards();
create function public.public_rewards()
returns table (tier_id uuid, tier_name text, tier_order int, tier_icon text,
               min_purchases numeric, min_new_buyers int, min_repurchase_clients int,
               rewards jsonb)
language sql stable security definer set search_path = public as $$
  select t.id, t.name, t.sort_order, t.icon,
         t.min_purchases, t.min_new_buyers, t.min_repurchase_clients,
         coalesce((select jsonb_agg(jsonb_build_object(
                     'id', r.id, 'name', r.name, 'description', r.description, 'image_url', r.image_url,
                     'kind', r.kind, 'delivery_mode', r.delivery_mode, 'highlight', r.highlight)
                     order by r.sort_order, r.name)
                     from rewards r where r.active and r.min_tier_id = t.id), '[]'::jsonb)
    from reward_tiers t
   order by t.sort_order
$$;
grant execute on function public.public_rewards() to anon, authenticated;

create or replace function public.public_campaign()
returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb(c) - 'closed_at' from (
    select id, name, description, banner_url, starts_at, ends_at
      from reward_campaigns where active and now() between starts_at and ends_at
     order by starts_at desc limit 1) c
$$;
grant execute on function public.public_campaign() to anon, authenticated;

-- ===================== 05_academy_cursos.sql =====================
-- =====================================================================
-- HAYYE — HAYYE Academy (cursos) e aprovação de profissional por ser aluno
-- Rodar depois do 01 a 04. Pode rodar mais de uma vez.
--
-- Regras (decididas pela sócia em 07/12/2026):
--   * Profissional aprovado = aluno de qualquer curso da Dra. Maryanne
--   * Alunos atuais entram por uma lista importada (e-mail) e são aprovados sozinhos
--   * Quem ainda não é aluno pode comprar um curso no app e vira profissional
--   * Cursos já gravados são liberados conforme o profissional sobe de nível
--   * Também haverá cursos de outros assuntos e professores (vendas, marketing...)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Cursos, módulos e aulas
-- ---------------------------------------------------------------------
create table if not exists public.courses (
  id                 uuid primary key default gen_random_uuid(),
  title              text not null,
  slug               text unique not null,
  subtitle           text,
  description        text,
  cover_url          text,
  instructor_name    text,
  instructor_bio     text,
  category           text not null default 'saude_integrativa',  -- saude_integrativa, terapias, vendas, marketing, gestao...
  is_free            boolean not null default false,             -- liberado a todo usuário logado
  min_tier_id        uuid references public.reward_tiers(id),    -- liberado ao profissional que ALCANÇAR este nível
  product_id         uuid references public.products(id),        -- à venda: comprar este produto dá a matrícula
  grants_professional boolean not null default true,             -- ser aluno deste curso aprova como profissional
  published          boolean not null default false,
  sort_order         int not null default 0,
  created_at         timestamptz not null default now()
);

create table if not exists public.course_modules (
  id         uuid primary key default gen_random_uuid(),
  course_id  uuid not null references public.courses(id) on delete cascade,
  title      text not null,
  sort_order int not null default 0
);

create table if not exists public.course_lessons (
  id           uuid primary key default gen_random_uuid(),
  module_id    uuid not null references public.course_modules(id) on delete cascade,
  title        text not null,
  description  text,
  video_url    text,          -- YouTube não listado, Vimeo ou Panda Video
  duration_min int,
  material_url text,          -- PDF de apoio (bucket course-materials)
  is_preview   boolean not null default false,  -- aula de amostra, aberta a todos
  sort_order   int not null default 0
);

create table if not exists public.enrollments (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  course_id  uuid not null references public.courses(id) on delete cascade,
  source     text not null check (source in ('compra','aluno_importado','nivel','admin','gratis')),
  order_id   uuid references public.orders(id),
  created_at timestamptz not null default now(),
  primary key (user_id, course_id)
);

create table if not exists public.lesson_progress (
  user_id      uuid not null references public.profiles(id) on delete cascade,
  lesson_id    uuid not null references public.course_lessons(id) on delete cascade,
  completed_at timestamptz not null default now(),
  primary key (user_id, lesson_id)
);

-- Lista dos alunos atuais (vinda da plataforma de cursos de hoje)
create table if not exists public.student_roster (
  email           text primary key,          -- sempre minúsculo
  full_name       text,
  course_title    text,
  course_id       uuid references public.courses(id),
  imported_at     timestamptz not null default now(),
  matched_user_id uuid references public.profiles(id)
);

alter table public.professional_applications add column if not exists source text not null default 'manual';

-- ---------------------------------------------------------------------
-- 2. Virar aluno (e profissional)
-- ---------------------------------------------------------------------
create or replace function public.grant_student(p_user_id uuid, p_course_id uuid, p_source text, p_order_id uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_grants boolean := true; v_title text; v_was boolean;
begin
  if p_course_id is not null then
    insert into enrollments (user_id, course_id, source, order_id)
    values (p_user_id, p_course_id, p_source, p_order_id)
    on conflict (user_id, course_id) do nothing;
    select grants_professional, title into v_grants, v_title from courses where id = p_course_id;
  end if;

  if coalesce(v_grants, true) and p_source in ('compra','aluno_importado','admin') then
    v_was := is_approved_professional(p_user_id);
    if not v_was then
      perform set_config('hayye.bypass', 'on', true);
      update profiles set role = 'profissional', professional_status = 'aprovado' where id = p_user_id;
      perform set_config('hayye.bypass', 'off', true);
      insert into professional_applications (user_id, profession, status, source, reviewed_at, reason)
      values (p_user_id, 'Aluno HAYYE', 'aprovado', p_source, now(),
              'Aprovado automaticamente por ser aluno' || coalesce(' do curso ' || v_title, ''));
      insert into notifications (user_id, kind, title, body)
      values (p_user_id, 'profissional', 'Você agora é profissional HAYYE',
              'Seu preço profissional e o HAYYE Rewards já estão liberados.');
      insert into audit_logs (actor_id, action, entity, entity_id, details)
      values (auth.uid(), 'professional_auto_approved', 'profiles', p_user_id::text,
              jsonb_build_object('source', p_source, 'course', p_course_id));
    end if;
  end if;
end $$;
revoke execute on function public.grant_student(uuid, uuid, text, uuid) from public, anon, authenticated;

-- Confere a lista de alunos para um usuário (cadastro novo ou importação)
create or replace function public.apply_roster(p_user_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_r student_roster%rowtype; v_email text;
begin
  select lower(email) into v_email from profiles where id = p_user_id;
  select * into v_r from student_roster where email = v_email;
  if not found then return false; end if;
  update student_roster set matched_user_id = p_user_id where email = v_email;
  perform grant_student(p_user_id, v_r.course_id, 'aluno_importado');
  return true;
end $$;
revoke execute on function public.apply_roster(uuid) from public, anon, authenticated;

create or replace function public.on_profile_created_roster()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  perform apply_roster(new.id);
  return new;
end $$;
drop trigger if exists profile_roster on public.profiles;
create trigger profile_roster after insert on public.profiles
  for each row execute function public.on_profile_created_roster();

-- Importar alunos: [{ "email": "...", "full_name": "...", "course_title": "...", "course_id": "uuid|null" }]
create or replace function public.admin_import_students(p_rows jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_row jsonb; v_email text; v_uid uuid; v_imported int := 0; v_approved int := 0;
begin
  if not is_admin() then raise exception 'Acesso negado'; end if;
  for v_row in select * from jsonb_array_elements(p_rows) loop
    v_email := lower(trim(v_row->>'email'));
    continue when v_email is null or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$';
    insert into student_roster (email, full_name, course_title, course_id)
    values (v_email, v_row->>'full_name', v_row->>'course_title', nullif(v_row->>'course_id','')::uuid)
    on conflict (email) do update
      set full_name = coalesce(excluded.full_name, student_roster.full_name),
          course_title = coalesce(excluded.course_title, student_roster.course_title),
          course_id = coalesce(excluded.course_id, student_roster.course_id);
    v_imported := v_imported + 1;
    select id into v_uid from profiles where lower(email) = v_email;
    if v_uid is not null and not is_approved_professional(v_uid) then
      perform apply_roster(v_uid);
      v_approved := v_approved + 1;
    elsif v_uid is not null then
      perform apply_roster(v_uid);
    end if;
  end loop;
  perform log_audit('students_imported', 'student_roster', null,
                    jsonb_build_object('imported', v_imported, 'approved_now', v_approved));
  return jsonb_build_object('imported', v_imported, 'approved_now', v_approved);
end $$;

-- Matrícula manual pelo painel
create or replace function public.admin_enroll(p_user_id uuid, p_course_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Acesso negado'; end if;
  perform grant_student(p_user_id, p_course_id, 'admin');
end $$;

-- Comprou o produto de um curso: matrícula (e profissional, se o curso aprova)
create or replace function public.on_order_paid_courses()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_c record;
begin
  if new.status = 'pago' and old.status is distinct from 'pago' then
    for v_c in select distinct c.id from order_items oi join courses c on c.product_id = oi.product_id
                where oi.order_id = new.id loop
      perform grant_student(new.user_id, v_c.id, 'compra', new.id);
    end loop;
  end if;
  return new;
end $$;
drop trigger if exists order_paid_courses on public.orders;
create trigger order_paid_courses after update of status on public.orders
  for each row execute function public.on_order_paid_courses();

-- ---------------------------------------------------------------------
-- 3. Liberação por nível (o maior nível já alcançado vale para sempre)
-- ---------------------------------------------------------------------
create or replace function public.highest_tier_order(p_uid uuid)
returns int language plpgsql stable security definer set search_path = public as $$
declare v_best int; v_c reward_campaigns%rowtype; v_m jsonb; v_t reward_tiers%rowtype; v_now int;
begin
  if not is_approved_professional(p_uid) then return 0; end if;
  select coalesce(max(t.sort_order), 0) into v_best
    from campaign_results cr join reward_tiers t on t.id = cr.tier_id where cr.user_id = p_uid;

  select * into v_c from reward_campaigns where active and now() between starts_at and ends_at
   order by starts_at desc limit 1;
  if not found then
    v_c.starts_at := date_trunc('month', now()); v_c.ends_at := date_trunc('month', now()) + interval '1 month';
  end if;
  v_m := rewards_metrics(p_uid, v_c.starts_at, v_c.ends_at);
  v_now := 0;
  for v_t in select * from reward_tiers order by sort_order loop
    if (v_m->>'compras')::numeric >= v_t.min_purchases and (v_m->>'indicacoes')::int >= v_t.min_new_buyers
       and (v_m->>'recompras')::int >= v_t.min_repurchase_clients then
      v_now := v_t.sort_order;
    end if;
  end loop;
  return greatest(v_best, v_now);
end $$;

create or replace function public.course_unlocked(p_uid uuid, p_course_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from courses c where c.id = p_course_id and (
           c.is_free
        or exists (select 1 from enrollments e where e.user_id = p_uid and e.course_id = c.id)
        or (c.min_tier_id is not null and is_approved_professional(p_uid)
            and highest_tier_order(p_uid) >= (select sort_order from reward_tiers where id = c.min_tier_id))))
    or is_admin()
$$;

-- ---------------------------------------------------------------------
-- 4. Funções para o app
-- ---------------------------------------------------------------------
create or replace function public.my_courses()
returns table (id uuid, title text, slug text, subtitle text, cover_url text, instructor_name text, category text,
               unlocked boolean, lock_reason text, min_tier_name text, price numeric, product_id uuid,
               lessons_total int, lessons_done int)
language sql stable security definer set search_path = public as $$
  select c.id, c.title, c.slug, c.subtitle, c.cover_url, c.instructor_name, c.category,
         course_unlocked(auth.uid(), c.id),
         case when course_unlocked(auth.uid(), c.id) then null
              when c.min_tier_id is not null and c.product_id is not null then 'nivel_ou_compra'
              when c.min_tier_id is not null then 'nivel'
              when c.product_id is not null then 'compra'
              else 'indisponivel' end,
         t.name,
         p.public_price,
         c.product_id,
         (select count(*)::int from course_lessons l join course_modules m on m.id = l.module_id where m.course_id = c.id),
         (select count(*)::int from lesson_progress lp join course_lessons l on l.id = lp.lesson_id
            join course_modules m on m.id = l.module_id where m.course_id = c.id and lp.user_id = auth.uid())
    from courses c
    left join reward_tiers t on t.id = c.min_tier_id
    left join products p on p.id = c.product_id
   where c.published
   order by c.sort_order, c.title
$$;

-- Curso com módulos e aulas; o link do vídeo só vai se estiver liberado (ou for aula de amostra)
create or replace function public.get_course(p_course_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_ok boolean := course_unlocked(auth.uid(), p_course_id); v_c courses%rowtype;
begin
  select * into v_c from courses where id = p_course_id and (published or is_admin());
  if not found then raise exception 'Curso não encontrado'; end if;
  return jsonb_build_object(
    'id', v_c.id, 'title', v_c.title, 'subtitle', v_c.subtitle, 'description', v_c.description,
    'cover_url', v_c.cover_url, 'instructor_name', v_c.instructor_name, 'instructor_bio', v_c.instructor_bio,
    'category', v_c.category, 'unlocked', v_ok,
    'modules', coalesce((select jsonb_agg(jsonb_build_object(
        'id', m.id, 'title', m.title,
        'lessons', coalesce((select jsonb_agg(jsonb_build_object(
            'id', l.id, 'title', l.title, 'description', l.description, 'duration_min', l.duration_min,
            'is_preview', l.is_preview,
            'video_url', case when v_ok or l.is_preview then l.video_url end,
            'material_url', case when v_ok then l.material_url end,
            'done', exists (select 1 from lesson_progress lp where lp.lesson_id = l.id and lp.user_id = auth.uid()))
            order by l.sort_order) from course_lessons l where l.module_id = m.id), '[]'::jsonb))
        order by m.sort_order) from course_modules m where m.course_id = v_c.id), '[]'::jsonb));
end $$;

create or replace function public.complete_lesson(p_lesson_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_course uuid;
begin
  select m.course_id into v_course from course_lessons l join course_modules m on m.id = l.module_id where l.id = p_lesson_id;
  if v_course is null or not course_unlocked(auth.uid(), v_course) then raise exception 'Aula bloqueada'; end if;
  insert into lesson_progress (user_id, lesson_id) values (auth.uid(), p_lesson_id) on conflict do nothing;
end $$;

-- Site: vitrine de cursos (sem links de vídeo)
create or replace function public.public_courses()
returns table (id uuid, title text, slug text, subtitle text, cover_url text, instructor_name text, category text,
               min_tier_name text, price numeric, lessons_total int)
language sql stable security definer set search_path = public as $$
  select c.id, c.title, c.slug, c.subtitle, c.cover_url, c.instructor_name, c.category, t.name, p.public_price,
         (select count(*)::int from course_lessons l join course_modules m on m.id = l.module_id where m.course_id = c.id)
    from courses c left join reward_tiers t on t.id = c.min_tier_id left join products p on p.id = c.product_id
   where c.published order by c.sort_order, c.title
$$;
grant execute on function public.public_courses() to anon, authenticated;

-- ---------------------------------------------------------------------
-- 5. RLS e storage
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['courses','course_modules','course_lessons','enrollments','lesson_progress','student_roster'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists admin_all on public.%I', t);
    execute format('create policy admin_all on public.%I for all to authenticated using (public.is_admin()) with check (public.is_admin())', t);
  end loop;
end $$;

drop policy if exists courses_read on public.courses;
create policy courses_read on public.courses for select using (published);
drop policy if exists modules_read on public.course_modules;
create policy modules_read on public.course_modules for select
  using (exists (select 1 from public.courses c where c.id = course_id and c.published));
-- course_lessons: sem leitura direta (os links de vídeo saem só por get_course)
drop policy if exists enrollments_own on public.enrollments;
create policy enrollments_own on public.enrollments for select to authenticated using (user_id = auth.uid());
drop policy if exists progress_own on public.lesson_progress;
create policy progress_own on public.lesson_progress for select to authenticated using (user_id = auth.uid());

insert into storage.buckets (id, name, public) values ('course-materials', 'course-materials', false)
on conflict (id) do nothing;

-- Conquista de quem traz outro profissional (reconhecimento, sem desconto extra)
alter table public.achievements drop constraint if exists achievements_criteria_check;
alter table public.achievements add constraint achievements_criteria_check check (criteria_type is null or criteria_type in (
  'primeira_compra','compras_valor','indicados_compradores','recompras','nivel_alcancado','profissionais_indicados',
  'cursos_concluidos','manual'));

insert into public.achievements (code, name, description, icon, criteria_type, threshold, sort_order) values
  ('mentora-1',     'Mentora',              'Indicou um profissional que se tornou aluno HAYYE', 'graduation-cap', 'profissionais_indicados', 1, 7),
  ('mentora-5',     'Formadora de equipe',  '5 profissionais indicados que se tornaram alunos',  'users',          'profissionais_indicados', 5, 8),
  ('primeiro-curso','Aluna dedicada',       'Concluiu todas as aulas de um curso',              'book-open',      'cursos_concluidos',       1, 9)
on conflict (code) do nothing;

create or replace function public.lifetime_metrics(p_uid uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  with paid as (
    select * from orders where paid_at is not null and status not in ('cancelado','devolvido')
  ),
  referred_buyers as (
    select p.user_id, count(*) n from paid p join profiles r on r.id = p.user_id
     where r.referred_by = p_uid group by p.user_id
  )
  select jsonb_build_object(
    'compras_qtd',   (select count(*) from paid where user_id = p_uid),
    'compras_valor', coalesce((select sum(total) from paid where user_id = p_uid), 0),
    'indicados_compradores', (select count(*) from referred_buyers),
    'recompras',     (select count(*) from referred_buyers where n >= 2),
    'profissionais_indicados', (select count(*) from profiles where referred_by = p_uid
                                   and role = 'profissional' and professional_status = 'aprovado'),
    'cursos_concluidos', (select count(*) from courses c where exists (select 1 from course_modules m
                             join course_lessons l on l.module_id = m.id where m.course_id = c.id)
                             and not exists (select 1 from course_modules m join course_lessons l on l.module_id = m.id
                               where m.course_id = c.id and not exists (select 1 from lesson_progress lp
                                 where lp.lesson_id = l.id and lp.user_id = p_uid))))
$$;

create or replace function public.check_achievements(p_uid uuid)
returns int language plpgsql security definer set search_path = public as $$
declare v_m jsonb; v_a achievements%rowtype; v_ok boolean; v_count int := 0; v_tier int;
begin
  if not is_approved_professional(p_uid) then return 0; end if;
  v_m := lifetime_metrics(p_uid);
  select max(t.sort_order) into v_tier from campaign_results cr join reward_tiers t on t.id = cr.tier_id where cr.user_id = p_uid;
  for v_a in select * from achievements where active and criteria_type is not null and criteria_type <> 'manual' loop
    v_ok := case v_a.criteria_type
      when 'primeira_compra'         then (v_m->>'compras_qtd')::int >= 1
      when 'compras_valor'           then (v_m->>'compras_valor')::numeric >= coalesce(v_a.threshold, 0)
      when 'indicados_compradores'   then (v_m->>'indicados_compradores')::int >= coalesce(v_a.threshold, 1)
      when 'recompras'               then (v_m->>'recompras')::int >= coalesce(v_a.threshold, 1)
      when 'profissionais_indicados' then (v_m->>'profissionais_indicados')::int >= coalesce(v_a.threshold, 1)
      when 'cursos_concluidos'       then (v_m->>'cursos_concluidos')::int >= coalesce(v_a.threshold, 1)
      when 'nivel_alcancado'         then coalesce(v_tier, 0) >= coalesce((select sort_order from reward_tiers where id = v_a.tier_id), 999)
      else false end;
    if v_ok and not exists (select 1 from user_achievements where user_id = p_uid and achievement_id = v_a.id) then
      insert into user_achievements (user_id, achievement_id) values (p_uid, v_a.id);
      insert into notifications (user_id, kind, title, body)
      values (p_uid, 'conquista', 'Nova conquista: ' || v_a.name, coalesce(v_a.description, ''));
      v_count := v_count + 1;
    end if;
  end loop;
  return v_count;
end $$;

-- Ao virar profissional, confere a conquista de quem a indicou; ao concluir aula, confere a da própria
create or replace function public.on_professional_approved()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.professional_status = 'aprovado' and old.professional_status is distinct from 'aprovado' then
    perform check_achievements(new.id);
    if new.referred_by is not null then perform check_achievements(new.referred_by); end if;
  end if;
  return new;
end $$;
drop trigger if exists professional_approved_achievements on public.profiles;
create trigger professional_approved_achievements after update of professional_status on public.profiles
  for each row execute function public.on_professional_approved();

create or replace function public.on_lesson_completed()
returns trigger language plpgsql security definer set search_path = public as $$
begin perform check_achievements(new.user_id); return new; end $$;
drop trigger if exists lesson_completed_achievements on public.lesson_progress;
create trigger lesson_completed_achievements after insert on public.lesson_progress
  for each row execute function public.on_lesson_completed();

-- ---------------------------------------------------------------------
-- 6. Compra de curso não conta na cota de compras do Rewards
-- ---------------------------------------------------------------------
create or replace function public.rewards_metrics(p_uid uuid, p_from timestamptz, p_to timestamptz)
returns jsonb language sql stable security definer set search_path = public as $$
  with paid as (
    select o.* from orders o
     where o.paid_at is not null and o.status not in ('cancelado','devolvido')
  ),
  product_items as (   -- itens que não são cursos
    select oi.order_id, oi.line_total from order_items oi
     where not exists (select 1 from courses c where c.product_id = oi.product_id)
  ),
  referred as (select id from profiles where referred_by = p_uid),
  first_buy as (
    select user_id, min(paid_at) first_paid from paid where user_id in (select id from referred) group by user_id
  )
  select jsonb_build_object(
    'compras',    coalesce((select sum(pi.line_total) from paid p join product_items pi on pi.order_id = p.id
                             where p.user_id = p_uid and p.paid_at between p_from and p_to), 0),
    'indicacoes', (select count(*) from first_buy where first_paid between p_from and p_to),
    'recompras',  (select count(distinct p.user_id) from paid p join first_buy f on f.user_id = p.user_id
                    where p.paid_at between p_from and p_to and p.paid_at > f.first_paid))
$$;

-- ===================== 06_ajustes_apps.sql =====================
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

-- ===================== 07_ajustes_academy.sql =====================
-- =====================================================================
-- HAYYE — Campos que o painel (Academy) usa
-- Rodar depois do 01 a 06. Pode rodar mais de uma vez.
-- =====================================================================
alter table public.course_modules add column if not exists description text;
alter table public.course_modules add column if not exists created_at timestamptz not null default now();
alter table public.course_lessons add column if not exists created_at timestamptz not null default now();
alter table public.student_roster add column if not exists created_at timestamptz generated always as (imported_at) stored;
alter table public.courses add column if not exists updated_at timestamptz not null default now();

notify pgrst, 'reload schema';
