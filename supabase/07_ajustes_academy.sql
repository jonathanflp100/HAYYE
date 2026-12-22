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
