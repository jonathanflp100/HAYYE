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
