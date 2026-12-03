-- Open360 – Grundschema für Nutzerdaten
-- Konten liegen in Firebase Authentication. Supabase vertraut den Firebase-ID-Tokens
-- über „Third-Party Auth“. Die Nutzer-ID ist daher die Firebase-UID (auth.jwt()->>'sub', Text).
--
-- Wichtig: Firebase-Tokens tragen keine Rolle „authenticated“. Anfragen laufen deshalb mit der
-- Rolle „anon“ – die Regeln unten gelten bewusst für anon UND authenticated und prüfen
-- Aussteller (iss) und Zielgruppe (aud) des Tokens. Ohne gültiges Firebase-Token gibt es keine Zeile.

-- Hilfsfunktionen -----------------------------------------------------------

-- Ausgelagert, damit die Projekt-ID nur an einer Stelle steht.
create or replace function public.firebase_project_id()
returns text
language sql
immutable
set search_path = ''
as $$ select '__FIREBASE_PROJECT_ID__'::text $$;

-- Die Firebase-UID des aktuellen Aufrufs – nur, wenn das Token von unserem Firebase-Projekt stammt.
create or replace function public.firebase_uid()
returns text
language sql
stable
set search_path = ''
as $$
  select case
    when (auth.jwt() ->> 'iss') = 'https://securetoken.google.com/' || public.firebase_project_id()
     and (auth.jwt() ->> 'aud') = public.firebase_project_id()
    then auth.jwt() ->> 'sub'
  end
$$;

create or replace function public.touch_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end
$$;

-- Profile -------------------------------------------------------------------

create table public.profiles (
  id            text primary key,                       -- Firebase-UID
  email         text,
  display_name  text check (char_length(display_name) <= 120),
  plan          text not null default 'free' check (plan in ('free', 'plus', 'team')),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

comment on table public.profiles is 'Ein Eintrag pro Open360-Konto. id = Firebase-UID.';

create trigger profiles_touch before update on public.profiles
  for each row execute function public.touch_updated_at();

alter table public.profiles enable row level security;

create policy "Profil lesen: nur das eigene"
  on public.profiles for select
  to anon, authenticated
  using (id = public.firebase_uid());

create policy "Profil anlegen: nur das eigene"
  on public.profiles for insert
  to anon, authenticated
  with check (id = public.firebase_uid() and plan = 'free');

create policy "Profil ändern: nur das eigene"
  on public.profiles for update
  to anon, authenticated
  using (id = public.firebase_uid())
  with check (id = public.firebase_uid());

-- Den Tarif dürfen nur Server (service_role) ändern, nicht der Browser.
revoke update on public.profiles from anon, authenticated;
grant update (id, email, display_name) on public.profiles to anon, authenticated;
grant select, insert on public.profiles to anon, authenticated;
