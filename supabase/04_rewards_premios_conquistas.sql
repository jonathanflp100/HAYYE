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
