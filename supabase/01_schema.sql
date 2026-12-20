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
