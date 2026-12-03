-- Orbit – Cloud-Speicher von Open360
-- Metadaten (Ordner, Dateien, Versionen, Freigaben) liegen hier, die Inhalte in Supabase Storage
-- (Bucket „orbit“, Pfad <firebase-uid>/<versions-id>). Jede Version ist ein eigenes, unveränderliches Objekt.
--
-- Ablauf beim Speichern (siehe orbit-client.js):
--   1. Browser lädt den Inhalt nach orbit/<uid>/<neue-uuid> hoch (Storage-Regel: nur in den eigenen Ordner).
--   2. Browser ruft orbit_create_file / orbit_commit_version auf. Die Funktion liest Größe und Typ aus
--      storage.objects (nicht vom Browser), prüft Konflikt und Speicherplatz und trägt die Version ein.
--   3. Liefert eine Funktion „deleteObjects“ zurück, löscht der Browser diese nicht mehr gebrauchten Objekte.
--
-- Tabellen sind für Browser nur lesbar (RLS: nur eigene Zeilen); alle Änderungen laufen über die
-- Funktionen unten (security definer), die selbst prüfen, wem was gehört.

-- ===========================================================================
-- Tabellen
-- ===========================================================================

create table public.orbit_nodes (
  id          uuid primary key default gen_random_uuid(),
  owner_id    text not null,                                   -- Firebase-UID
  parent_id   uuid references public.orbit_nodes(id) on delete cascade,
  kind        text not null check (kind in ('folder', 'file')),
  name        text not null check (char_length(name) between 1 and 255),
  mime        text,
  app         text check (app in ('scribe', 'grid', 'stage', 'folio')),
  size        bigint not null default 0,
  version_id  uuid,
  meta        jsonb not null default '{}' check (jsonb_typeof(meta) = 'object' and pg_column_size(meta) <= 65536),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  trashed_at  timestamptz,                                     -- gesetzt für den Knoten und alle Nachfahren
  trash_root  boolean not null default false                   -- selbst gelöscht → erscheint im Papierkorb
);
comment on table public.orbit_nodes is 'Orbit: Ordner und Dateien. Eine Wurzel („Meine Dateien“) pro Konto.';

create unique index orbit_nodes_root on public.orbit_nodes (owner_id) where parent_id is null;
create unique index orbit_nodes_name on public.orbit_nodes (parent_id, lower(name)) where trashed_at is null;
create index orbit_nodes_parent on public.orbit_nodes (parent_id);
create index orbit_nodes_owner_updated on public.orbit_nodes (owner_id, updated_at desc);
create index orbit_nodes_trash on public.orbit_nodes (owner_id, trashed_at) where trash_root;

create table public.orbit_versions (
  id           uuid primary key,
  node_id      uuid not null references public.orbit_nodes(id) on delete cascade,
  owner_id     text not null,
  n            integer not null,
  object_path  text not null,                                  -- Pfad im Bucket „orbit“
  size         bigint not null,
  mime         text,
  created_at   timestamptz not null default now(),
  unique (node_id, n)
);
create index orbit_versions_owner on public.orbit_versions (owner_id);
create index orbit_versions_object on public.orbit_versions (object_path);

create table public.orbit_shares (
  token       text primary key default replace(gen_random_uuid()::text, '-', ''),
  node_id     uuid not null references public.orbit_nodes(id) on delete cascade,
  owner_id    text not null,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz
);
create index orbit_shares_node on public.orbit_shares (node_id);

-- Änderungsprotokoll: Grundlage für Synchronisation und Live-Updates (Supabase Realtime).
create table public.orbit_changes (
  seq        bigint generated always as identity primary key,
  owner_id   text not null,
  node_id    uuid not null,
  parent_id  uuid,
  action     text not null,
  at         timestamptz not null default now()
);
create index orbit_changes_owner on public.orbit_changes (owner_id, seq);

alter table public.orbit_nodes    enable row level security;
alter table public.orbit_versions enable row level security;
alter table public.orbit_shares   enable row level security;
alter table public.orbit_changes  enable row level security;

create policy "Orbit: eigene Knoten lesen"    on public.orbit_nodes    for select to anon, authenticated using (owner_id = public.firebase_uid());
create policy "Orbit: eigene Versionen lesen" on public.orbit_versions for select to anon, authenticated using (owner_id = public.firebase_uid());
create policy "Orbit: eigene Freigaben lesen" on public.orbit_shares   for select to anon, authenticated using (owner_id = public.firebase_uid());
create policy "Orbit: eigene Änderungen lesen" on public.orbit_changes for select to anon, authenticated using (owner_id = public.firebase_uid());

revoke all on public.orbit_nodes, public.orbit_versions, public.orbit_shares, public.orbit_changes from anon, authenticated;
grant select on public.orbit_nodes, public.orbit_versions, public.orbit_shares, public.orbit_changes to anon, authenticated;

-- Live-Updates: Änderungen über Supabase Realtime verteilen (RLS gilt auch dort).
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.orbit_changes;
  end if;
end $$;

-- ===========================================================================
-- Interne Hilfsfunktionen (nicht von außen aufrufbar)
-- ===========================================================================

create function public.orbit_raise(p_code text, p_message text, p_detail jsonb default null)
returns void language plpgsql set search_path = '' as $$
begin
  raise exception using errcode = 'P0001', message = p_message, hint = 'orbit:' || p_code, detail = coalesce(p_detail::text, '');
end $$;

create function public.orbit_uid()
returns text language plpgsql stable set search_path = '' as $$
declare v text := public.firebase_uid();
begin
  if v is null then perform public.orbit_raise('unauthenticated', 'Bitte anmelden.'); end if;
  return v;
end $$;

create function public.orbit_ms(t timestamptz)
returns bigint language sql immutable set search_path = '' as $$ select (extract(epoch from t) * 1000)::bigint $$;

create function public.orbit_json(n public.orbit_nodes)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'id', n.id, 'parentId', n.parent_id, 'kind', n.kind, 'name', n.name, 'size', n.size,
    'mime', n.mime, 'app', n.app, 'version', n.version_id, 'meta', n.meta,
    'createdAt', public.orbit_ms(n.created_at), 'updatedAt', public.orbit_ms(n.updated_at),
    'trashedAt', public.orbit_ms(n.trashed_at)))
$$;

-- Wie orbit_json, plus Anzahl Elemente (Ordner) und Name des Elternordners.
create function public.orbit_json_ext(n public.orbit_nodes)
returns jsonb language sql stable set search_path = '' as $$
  select public.orbit_json(n)
    || case when n.kind = 'folder' then jsonb_build_object('childCount',
         (select count(*) from public.orbit_nodes c where c.parent_id = n.id and c.trashed_at is null)) else '{}' end
    || coalesce((select jsonb_build_object('parentName', p.name) from public.orbit_nodes p where p.id = n.parent_id), '{}')
$$;

create function public.orbit_log(n public.orbit_nodes, p_action text)
returns void language sql set search_path = '' as $$
  insert into public.orbit_changes (owner_id, node_id, parent_id, action) values (n.owner_id, n.id, n.parent_id, p_action)
$$;

-- Namen prüfen – streng genug, dass sie später auch unter Windows synchronisierbar sind.
create function public.orbit_clean_name(p_raw text)
returns text language plpgsql immutable set search_path = '' as $$
declare v text := regexp_replace(btrim(normalize(coalesce(p_raw, ''), NFC)), '[. ]+$', '');
begin
  if v = '' then perform public.orbit_raise('invalid_name', 'Name darf nicht leer sein.'); end if;
  if char_length(v) > 255 then perform public.orbit_raise('invalid_name', 'Name ist zu lang (max. 255 Zeichen).'); end if;
  if v ~ '[\\/:*?"<>|]' or v ~ '[[:cntrl:]]' then
    perform public.orbit_raise('invalid_name', 'Name enthält unerlaubte Zeichen: \ / : * ? " < > |');
  end if;
  return v;
end $$;

create function public.orbit_ext(p_name text)
returns text language sql immutable set search_path = '' as $$
  select case when position('.' in p_name) > 1 then lower(substring(p_name from '\.([^.]+)$')) else '' end
$$;

create function public.orbit_guess_app(p_name text)
returns text language sql immutable set search_path = '' as $$
  select case public.orbit_ext(p_name)
    when 'scribe' then 'scribe' when 'docx' then 'scribe' when 'doc' then 'scribe' when 'odt' then 'scribe' when 'rtf' then 'scribe'
    when 'grid' then 'grid' when 'xlsx' then 'grid' when 'xls' then 'grid' when 'ods' then 'grid'
    when 'stage' then 'stage' when 'pptx' then 'stage' when 'ppt' then 'stage' when 'odp' then 'stage'
    when 'folio' then 'folio'
  end
$$;

create function public.orbit_guess_mime(p_name text, p_fallback text)
returns text language sql immutable set search_path = '' as $$
  select coalesce(case public.orbit_ext(p_name)
    when 'txt' then 'text/plain' when 'md' then 'text/markdown' when 'csv' then 'text/csv' when 'json' then 'application/json'
    when 'png' then 'image/png' when 'jpg' then 'image/jpeg' when 'jpeg' then 'image/jpeg' when 'gif' then 'image/gif'
    when 'webp' then 'image/webp' when 'avif' then 'image/avif' when 'heic' then 'image/heic' when 'svg' then 'image/svg+xml'
    when 'mp3' then 'audio/mpeg' when 'wav' then 'audio/wav' when 'ogg' then 'audio/ogg' when 'm4a' then 'audio/mp4'
    when 'mp4' then 'video/mp4' when 'webm' then 'video/webm' when 'mov' then 'video/quicktime'
    when 'pdf' then 'application/pdf' when 'zip' then 'application/zip' when 'html' then 'text/html'
    when 'docx' then 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'
    when 'xlsx' then 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
    when 'pptx' then 'application/vnd.openxmlformats-officedocument.presentationml.presentation'
    when 'odt' then 'application/vnd.oasis.opendocument.text'
    when 'ods' then 'application/vnd.oasis.opendocument.spreadsheet'
    when 'odp' then 'application/vnd.oasis.opendocument.presentation'
    when 'scribe' then 'application/vnd.open360.scribe+json' when 'grid' then 'application/vnd.open360.grid+json'
    when 'stage' then 'application/vnd.open360.stage+json' when 'folio' then 'application/vnd.open360.folio+json'
  end, nullif(nullif(p_fallback, ''), 'application/octet-stream'), 'application/octet-stream')
$$;

-- "Bericht.docx" → "Bericht (2).docx"
create function public.orbit_numbered(p_name text, p_n int)
returns text language sql immutable set search_path = '' as $$
  select case when public.orbit_ext(p_name) <> ''
    then left(p_name, char_length(p_name) - char_length(public.orbit_ext(p_name)) - 1) || ' (' || p_n || ').' || substring(p_name from '\.([^.]+)$')
    else p_name || ' (' || p_n || ')' end
$$;

create function public.orbit_sibling(p_parent uuid, p_name text, p_except uuid default null)
returns public.orbit_nodes language sql stable set search_path = '' as $$
  select * from public.orbit_nodes
  where parent_id = p_parent and lower(name) = lower(p_name) and trashed_at is null and id is distinct from p_except
  limit 1
$$;

create function public.orbit_free_name(p_parent uuid, p_name text)
returns text language plpgsql stable set search_path = '' as $$
declare i int := 2;
begin
  if (public.orbit_sibling(p_parent, p_name)).id is null then return p_name; end if;
  while i < 10000 loop
    if (public.orbit_sibling(p_parent, public.orbit_numbered(p_name, i))).id is null then return public.orbit_numbered(p_name, i); end if;
    i := i + 1;
  end loop;
  perform public.orbit_raise('name_taken', 'Kein freier Name gefunden.');
end $$;

create function public.orbit_ancestors(p_id uuid)
returns jsonb language sql stable set search_path = '' as $$
  with recursive a as (
    select id, parent_id, name, 0 as depth from public.orbit_nodes where id = p_id
    union all
    select n.id, n.parent_id, n.name, a.depth + 1 from public.orbit_nodes n join a on n.id = a.parent_id
  ) select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name) order by depth desc), '[]') from a
$$;

create function public.orbit_is_within(p_id uuid, p_ancestor uuid)
returns boolean language sql stable set search_path = '' as $$
  with recursive a as (
    select id, parent_id from public.orbit_nodes where id = p_id
    union all
    select n.id, n.parent_id from public.orbit_nodes n join a on n.id = a.parent_id
  ) select exists (select 1 from a where id = p_ancestor)
$$;

create function public.orbit_subtree(p_id uuid)
returns setof uuid language sql stable set search_path = '' as $$
  with recursive d as (
    select id from public.orbit_nodes where id = p_id
    union all
    select n.id from public.orbit_nodes n join d on n.parent_id = d.id
  ) select id from d
$$;

-- Wurzelordner holen, beim ersten Mal anlegen.
create function public.orbit_root_row()
returns public.orbit_nodes language plpgsql set search_path = '' as $$
declare v_uid text := public.orbit_uid(); r public.orbit_nodes;
begin
  select * into r from public.orbit_nodes where owner_id = v_uid and parent_id is null;
  if not found then
    insert into public.orbit_nodes (owner_id, kind, name) values (v_uid, 'folder', 'Meine Dateien')
    on conflict do nothing;
    select * into r from public.orbit_nodes where owner_id = v_uid and parent_id is null;
  end if;
  return r;
end $$;

-- Eigenen Knoten holen – oder „nicht gefunden“ (auch bei fremden, damit nichts verraten wird).
create function public.orbit_own(p_id uuid, p_kind text default null, p_trashed boolean default false)
returns public.orbit_nodes language plpgsql set search_path = '' as $$
declare r public.orbit_nodes;
begin
  if p_id is null then r := public.orbit_root_row();
  else
    select * into r from public.orbit_nodes where id = p_id and owner_id = public.orbit_uid();
    if not found or (r.trashed_at is not null and not p_trashed) then perform public.orbit_raise('not_found', 'Nicht gefunden.'); end if;
  end if;
  if p_kind is not null and r.kind <> p_kind then
    perform public.orbit_raise('wrong_kind', case p_kind when 'folder' then 'Das ist kein Ordner.' else 'Das ist keine Datei.' end);
  end if;
  return r;
end $$;

create function public.orbit_quota(p_uid text)
returns bigint language sql stable set search_path = '' as $$
  select case coalesce((select plan from public.profiles where id = p_uid), 'free')
    when 'team' then 1024::bigint * 1024 * 1024 * 1024
    when 'plus' then 200::bigint * 1024 * 1024 * 1024
    else 15::bigint * 1024 * 1024 * 1024 end
$$;

-- Alles, was im eigenen Storage-Ordner liegt (auch noch nicht eingetragene Uploads).
create function public.orbit_stored_bytes(p_uid text)
returns bigint language sql stable set search_path = '' as $$
  select coalesce(sum((o.metadata ->> 'size')::bigint), 0)::bigint
  from storage.objects o where o.bucket_id = 'orbit' and o.name like p_uid || '/%'
$$;

-- Storage-Regel: Hochladen nur, solange der Speicherplatz nicht voll ist.
create function public.orbit_can_upload()
returns boolean language sql stable security definer set search_path = '' as $$
  select public.firebase_uid() is not null
     and public.orbit_stored_bytes(public.firebase_uid()) < public.orbit_quota(public.firebase_uid())
$$;

create function public.orbit_usage(p_uid text)
returns bigint language sql stable set search_path = '' as $$
  select coalesce(sum(size), 0)::bigint from public.orbit_versions where owner_id = p_uid
$$;

-- Von den übergebenen Objektpfaden nur die, auf die keine Version mehr zeigt.
create function public.orbit_unreferenced(p_paths text[])
returns text[] language sql stable set search_path = '' as $$
  select coalesce(array_agg(distinct p), '{}') from unnest(p_paths) p
  where p is not null and not exists (select 1 from public.orbit_versions v where v.object_path = p)
$$;

-- Hochgeladenes Objekt als neue Version eintragen. Gibt freigewordene Objektpfade zurück.
create function public.orbit_add_version(p_node public.orbit_nodes, p_version uuid)
returns text[] language plpgsql set search_path = '' as $$
declare
  v_path text := p_node.owner_id || '/' || p_version;
  v_size bigint; v_mime text; v_n int; v_pruned text[];
begin
  select coalesce((o.metadata ->> 'size')::bigint, 0), o.metadata ->> 'mimetype' into v_size, v_mime
  from storage.objects o where o.bucket_id = 'orbit' and o.name = v_path;
  if not found then perform public.orbit_raise('upload_missing', 'Der Upload wurde nicht gefunden.'); end if;
  if exists (select 1 from public.orbit_versions where id = p_version or object_path = v_path) then
    perform public.orbit_raise('version_exists', 'Diese Version gibt es schon.');
  end if;
  if public.orbit_usage(p_node.owner_id) + v_size > public.orbit_quota(p_node.owner_id) then
    perform public.orbit_raise('quota_exceeded', 'Dein Speicherplatz ist voll.');
  end if;

  select coalesce(max(n), 0) + 1 into v_n from public.orbit_versions where node_id = p_node.id;
  v_mime := public.orbit_guess_mime(p_node.name, btrim(split_part(v_mime, ';', 1)));
  insert into public.orbit_versions (id, node_id, owner_id, n, object_path, size, mime)
  values (p_version, p_node.id, p_node.owner_id, v_n, v_path, v_size, v_mime);
  update public.orbit_nodes set size = v_size, version_id = p_version, mime = v_mime, updated_at = now() where id = p_node.id;

  -- Nur die letzten 50 Versionen behalten.
  with old as (
    delete from public.orbit_versions where id in (
      select id from public.orbit_versions where node_id = p_node.id order by n desc offset 50
    ) returning object_path
  ) select array_agg(object_path) into v_pruned from old;
  return public.orbit_unreferenced(coalesce(v_pruned, '{}'));
end $$;

create function public.orbit_name_taken(p_name text)
returns void language sql set search_path = '' as $$
  select public.orbit_raise('name_taken', '„' || p_name || '“ gibt es hier schon.')
$$;

-- ===========================================================================
-- Öffentliche Funktionen (RPC)
-- ===========================================================================

create function public.orbit_me()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes := public.orbit_root_row();
begin
  return jsonb_build_object('uid', r.owner_id, 'rootId', r.id,
    'usage', jsonb_build_object('used', public.orbit_usage(r.owner_id), 'quota', public.orbit_quota(r.owner_id)));
end $$;

create function public.orbit_get(p_id uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes := public.orbit_own(p_id, null, true);
begin
  return public.orbit_json_ext(r) || jsonb_build_object('path', case when r.trashed_at is null then public.orbit_ancestors(r.id) else '[]' end);
end $$;

create function public.orbit_list(p_folder uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare f public.orbit_nodes := public.orbit_own(p_folder, 'folder');
begin
  return jsonb_build_object(
    'folder', public.orbit_json(f) || jsonb_build_object('path', public.orbit_ancestors(f.id)),
    'items', coalesce((
      select jsonb_agg(public.orbit_json_ext(n) - 'parentName' order by n.kind <> 'folder', lower(n.name))
      from public.orbit_nodes n where n.parent_id = f.id and n.trashed_at is null), '[]'));
end $$;

create function public.orbit_create_folder(p_parent uuid, p_name text, p_on_conflict text default 'error')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  p public.orbit_nodes := public.orbit_own(p_parent, 'folder');
  v_name text := public.orbit_clean_name(p_name);
  e public.orbit_nodes := public.orbit_sibling(p.id, v_name);
  r public.orbit_nodes;
begin
  if e.id is not null then
    if p_on_conflict = 'reuse' and e.kind = 'folder' then return public.orbit_json(e); end if;
    if p_on_conflict <> 'rename' then perform public.orbit_name_taken(v_name); end if;
    v_name := public.orbit_free_name(p.id, v_name);
  end if;
  insert into public.orbit_nodes (owner_id, parent_id, kind, name) values (p.owner_id, p.id, 'folder', v_name) returning * into r;
  perform public.orbit_log(r, 'created');
  return public.orbit_json(r);
end $$;

-- Neue Datei aus einem bereits hochgeladenen Objekt (<uid>/<p_version>).
-- p_on_conflict: 'rename' (Standard) | 'replace' (neue Version der vorhandenen Datei) | 'error'
create function public.orbit_create_file(
  p_parent uuid, p_name text, p_version uuid,
  p_app text default null, p_meta jsonb default null, p_on_conflict text default 'rename')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  p public.orbit_nodes := public.orbit_own(p_parent, 'folder');
  v_name text := public.orbit_clean_name(p_name);
  e public.orbit_nodes := public.orbit_sibling(p.id, v_name);
  r public.orbit_nodes;
  v_pruned text[];
begin
  if e.id is not null then
    if p_on_conflict = 'replace' and e.kind = 'file' then
      v_pruned := public.orbit_add_version(e, p_version);
      select * into r from public.orbit_nodes where id = e.id;
      perform public.orbit_log(r, 'content');
      return jsonb_build_object('node', public.orbit_json(r), 'deleteObjects', to_jsonb(v_pruned));
    end if;
    if p_on_conflict = 'error' then perform public.orbit_name_taken(v_name); end if;
    v_name := public.orbit_free_name(p.id, v_name);
  end if;
  if p_app is not null and p_app not in ('scribe', 'grid', 'stage', 'folio') then
    perform public.orbit_raise('invalid_app', 'Unbekannte App.');
  end if;
  insert into public.orbit_nodes (owner_id, parent_id, kind, name, app, meta)
  values (p.owner_id, p.id, 'file', v_name, coalesce(p_app, public.orbit_guess_app(v_name)), coalesce(p_meta, '{}'))
  returning * into r;
  perform public.orbit_add_version(r, p_version);
  select * into r from public.orbit_nodes where id = r.id;
  perform public.orbit_log(r, 'created');
  return jsonb_build_object('node', public.orbit_json(r), 'deleteObjects', '[]'::jsonb);
end $$;

-- Neue Version speichern. p_if_match = Versions-ID, auf der die Änderung beruht (sonst Konflikt).
create function public.orbit_commit_version(p_id uuid, p_version uuid, p_if_match uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes; v_pruned text[];
begin
  select * into r from public.orbit_nodes where id = p_id and owner_id = public.orbit_uid() for update;
  r := public.orbit_own(p_id, 'file');
  if p_if_match is not null and p_if_match is distinct from r.version_id then
    perform public.orbit_raise('version_conflict', 'Die Datei wurde inzwischen geändert.', jsonb_build_object('current', public.orbit_json(r)));
  end if;
  v_pruned := public.orbit_add_version(r, p_version);
  select * into r from public.orbit_nodes where id = p_id;
  perform public.orbit_log(r, 'content');
  return jsonb_build_object('node', public.orbit_json(r), 'deleteObjects', to_jsonb(v_pruned));
end $$;

-- Wo liegt der Inhalt einer (oder der aktuellen) Version?
create function public.orbit_content(p_id uuid, p_version uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes := public.orbit_own(p_id, 'file'); v public.orbit_versions;
begin
  select * into v from public.orbit_versions where node_id = r.id and id = coalesce(p_version, r.version_id);
  if not found then perform public.orbit_raise('not_found', 'Nicht gefunden.'); end if;
  return jsonb_build_object('path', v.object_path, 'version', v.id, 'size', v.size, 'mime', v.mime, 'name', r.name);
end $$;

create function public.orbit_versions_of(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes := public.orbit_own(p_id, 'file', true);
begin
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', v.id, 'number', v.n, 'size', v.size, 'mime', v.mime, 'createdAt', public.orbit_ms(v.created_at),
      'current', v.id = r.version_id) order by v.n desc)
    from public.orbit_versions v where v.node_id = r.id), '[]');
end $$;

create function public.orbit_restore_version(p_id uuid, p_version uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes := public.orbit_own(p_id, 'file'); v public.orbit_versions; v_new uuid := gen_random_uuid(); v_n int; v_pruned text[];
begin
  select * into v from public.orbit_versions where node_id = r.id and id = p_version;
  if not found then perform public.orbit_raise('not_found', 'Nicht gefunden.'); end if;
  if v.id = r.version_id then return jsonb_build_object('node', public.orbit_json(r), 'deleteObjects', '[]'::jsonb); end if;
  select max(n) + 1 into v_n from public.orbit_versions where node_id = r.id;
  -- Die neue Version zeigt auf dasselbe Objekt – kein erneuter Upload nötig.
  insert into public.orbit_versions (id, node_id, owner_id, n, object_path, size, mime)
  values (v_new, r.id, r.owner_id, v_n, v.object_path, v.size, v.mime);
  update public.orbit_nodes set size = v.size, version_id = v_new, mime = v.mime, updated_at = now() where id = r.id returning * into r;
  with old as (
    delete from public.orbit_versions where id in (select id from public.orbit_versions where node_id = r.id order by n desc offset 50)
    returning object_path
  ) select array_agg(object_path) into v_pruned from old;
  perform public.orbit_log(r, 'content');
  return jsonb_build_object('node', public.orbit_json(r), 'deleteObjects', to_jsonb(public.orbit_unreferenced(coalesce(v_pruned, '{}'))));
end $$;

-- Umbenennen, verschieben, meta (wird zusammengeführt; null löscht einen Schlüssel) oder App setzen.
create function public.orbit_update(p_id uuid, p_patch jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  r public.orbit_nodes := public.orbit_own(p_id);
  v_parent uuid := r.parent_id; v_name text := r.name; v_meta jsonb := r.meta; v_app text := r.app;
  v_action text; t public.orbit_nodes; k text; val jsonb;
begin
  if r.parent_id is null then perform public.orbit_raise('is_root', 'Der oberste Ordner kann nicht verändert werden.'); end if;

  if p_patch ? 'parentId' and (p_patch ->> 'parentId')::uuid is distinct from r.parent_id then
    t := public.orbit_own((p_patch ->> 'parentId')::uuid, 'folder');
    if public.orbit_is_within(t.id, r.id) then
      perform public.orbit_raise('invalid_move', 'Ein Ordner kann nicht in sich selbst verschoben werden.');
    end if;
    v_parent := t.id; v_action := 'moved';
  end if;
  if p_patch ? 'name' then
    v_name := public.orbit_clean_name(p_patch ->> 'name');
    if v_name <> r.name then v_action := coalesce(v_action, 'renamed'); end if;
  end if;
  if (v_parent <> r.parent_id or lower(v_name) <> lower(r.name)) and (public.orbit_sibling(v_parent, v_name, r.id)).id is not null then
    perform public.orbit_name_taken(v_name);
  end if;
  if p_patch ? 'meta' then
    if jsonb_typeof(p_patch -> 'meta') <> 'object' then perform public.orbit_raise('invalid_meta', 'meta muss ein Objekt sein.'); end if;
    for k, val in select * from jsonb_each(p_patch -> 'meta') loop
      v_meta := case when jsonb_typeof(val) = 'null' then v_meta - k else jsonb_set(v_meta, array[k], val) end;
    end loop;
    if pg_column_size(v_meta) > 65536 then perform public.orbit_raise('meta_too_large', 'meta ist zu groß (max. 64 KB).'); end if;
    v_action := coalesce(v_action, 'updated');
  end if;
  if p_patch ? 'app' and r.kind = 'file' then
    v_app := p_patch ->> 'app';
    if v_app is not null and v_app not in ('scribe', 'grid', 'stage', 'folio') then perform public.orbit_raise('invalid_app', 'Unbekannte App.'); end if;
    v_action := coalesce(v_action, 'updated');
  end if;
  if v_action is null then return public.orbit_json(r); end if;

  if v_parent <> r.parent_id then perform public.orbit_log(r, 'moved_out'); end if;
  update public.orbit_nodes set parent_id = v_parent, name = v_name, meta = v_meta, app = v_app, updated_at = now()
  where id = r.id returning * into r;
  perform public.orbit_log(r, v_action);
  return public.orbit_json(r);
end $$;

-- Papierkorb -----------------------------------------------------------------

create function public.orbit_trash(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes := public.orbit_own(p_id);
begin
  if r.parent_id is null then perform public.orbit_raise('is_root', 'Der oberste Ordner kann nicht gelöscht werden.'); end if;
  update public.orbit_nodes set trashed_at = now() where id in (select public.orbit_subtree(r.id)) and trashed_at is null;
  update public.orbit_nodes set trash_root = true where id = r.id returning * into r;
  perform public.orbit_log(r, 'trashed');
  return public.orbit_json(r);
end $$;

create function public.orbit_list_trash()
returns jsonb language sql security definer set search_path = '' as $$
  select coalesce(jsonb_agg(public.orbit_json_ext(n) order by n.trashed_at desc), '[]')
  from public.orbit_nodes n where n.owner_id = public.orbit_uid() and n.trash_root and n.trashed_at is not null
$$;

create function public.orbit_restore(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes := public.orbit_own(p_id, null, true); p public.orbit_nodes; v_parent uuid; v_at timestamptz := r.trashed_at;
begin
  if r.trashed_at is null or not r.trash_root then perform public.orbit_raise('not_trashed', 'Liegt nicht im Papierkorb.'); end if;
  select * into p from public.orbit_nodes where id = r.parent_id;
  v_parent := case when p.id is not null and p.trashed_at is null then p.id else (public.orbit_root_row()).id end;
  update public.orbit_nodes set trash_root = false, trashed_at = null, parent_id = v_parent, name = public.orbit_free_name(v_parent, r.name)
  where id = r.id returning * into r;
  update public.orbit_nodes set trashed_at = null where id in (select public.orbit_subtree(r.id)) and id <> r.id and trashed_at = v_at;
  perform public.orbit_log(r, 'restored');
  return public.orbit_json(r);
end $$;

create function public.orbit_purge_row(r public.orbit_nodes)
returns text[] language plpgsql set search_path = '' as $$
declare v_paths text[];
begin
  select array_agg(v.object_path) into v_paths from public.orbit_versions v where v.node_id in (select public.orbit_subtree(r.id));
  delete from public.orbit_nodes where id = r.id;  -- Unterordner, Versionen und Freigaben fallen mit
  perform public.orbit_log(r, 'deleted');
  return public.orbit_unreferenced(coalesce(v_paths, '{}'));
end $$;

-- Endgültig löschen (nur aus dem Papierkorb). Gibt die zu löschenden Storage-Objekte zurück.
create function public.orbit_purge(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes := public.orbit_own(p_id, null, true);
begin
  if r.trashed_at is null then perform public.orbit_raise('not_trashed', 'Nur Elemente im Papierkorb können endgültig gelöscht werden.'); end if;
  return jsonb_build_object('deleteObjects', to_jsonb(public.orbit_purge_row(r)));
end $$;

create function public.orbit_empty_trash()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes; v_all text[] := '{}';
begin
  for r in select * from public.orbit_nodes where owner_id = public.orbit_uid() and trash_root and trashed_at is not null loop
    v_all := v_all || public.orbit_purge_row(r);
  end loop;
  return jsonb_build_object('deleteObjects', to_jsonb(v_all));
end $$;

-- Suchen, zuletzt, Pfade ------------------------------------------------------

create function public.orbit_search(p_q text, p_limit int default 100)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_q text := btrim(coalesce(p_q, ''));
begin
  if v_q = '' then return '[]'; end if;
  return coalesce((select jsonb_agg(j) from (
    select public.orbit_json_ext(n) j from public.orbit_nodes n
    where n.owner_id = public.orbit_uid() and n.trashed_at is null and n.parent_id is not null
      and n.name ilike '%' || replace(replace(replace(v_q, '\', '\\'), '%', '\%'), '_', '\_') || '%'
    order by n.kind <> 'folder', n.updated_at desc limit least(greatest(p_limit, 1), 500)) s), '[]');
end $$;

create function public.orbit_recent(p_app text default null, p_limit int default 50)
returns jsonb language sql security definer set search_path = '' as $$
  select coalesce(jsonb_agg(j), '[]') from (
    select public.orbit_json_ext(n) j from public.orbit_nodes n
    where n.owner_id = public.orbit_uid() and n.kind = 'file' and n.trashed_at is null and (p_app is null or n.app = p_app)
    order by n.updated_at desc limit least(greatest(p_limit, 1), 200)) s
$$;

-- Pfad wie 'Apps/Scribe' auflösen, optional fehlende Ordner anlegen. Für die anderen Open360-Apps.
create function public.orbit_resolve_path(p_path text, p_create boolean default false)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cur public.orbit_nodes := public.orbit_root_row(); nxt public.orbit_nodes; part text; v_name text;
begin
  foreach part in array coalesce(string_to_array(p_path, '/'), '{}') loop
    if btrim(part) = '' then continue; end if;
    v_name := public.orbit_clean_name(part);
    nxt := public.orbit_sibling(cur.id, v_name);
    if nxt.id is null then
      if not p_create then perform public.orbit_raise('not_found', 'Nicht gefunden.'); end if;
      insert into public.orbit_nodes (owner_id, parent_id, kind, name) values (cur.owner_id, cur.id, 'folder', v_name) returning * into nxt;
      perform public.orbit_log(nxt, 'created');
    end if;
    if nxt.kind <> 'folder' then perform public.orbit_raise('not_a_folder', '„' || v_name || '“ ist eine Datei, kein Ordner.'); end if;
    cur := nxt;
  end loop;
  return public.orbit_json(cur) || jsonb_build_object('path', public.orbit_ancestors(cur.id));
end $$;

-- Änderungen seit p_since. Ohne p_since: nur den aktuellen Stand (cursor).
create function public.orbit_changes_since(p_since bigint default null, p_limit int default 500)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_uid text := public.orbit_uid(); v_max int := least(greatest(p_limit, 1), 1000); v_rows jsonb; v_count int;
begin
  if p_since is null then
    return jsonb_build_object('cursor', coalesce((select max(seq) from public.orbit_changes where owner_id = v_uid), 0), 'changes', '[]'::jsonb, 'hasMore', false);
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('seq', seq, 'nodeId', node_id, 'parentId', parent_id, 'action', action, 'at', public.orbit_ms(at)) order by seq), '[]'), count(*)
  into v_rows, v_count
  from (select * from public.orbit_changes where owner_id = v_uid and seq > p_since order by seq limit v_max + 1) c;
  if v_count > v_max then v_rows := v_rows - v_max; end if;
  return jsonb_build_object(
    'cursor', coalesce((v_rows -> -1 ->> 'seq')::bigint, p_since),
    'changes', v_rows, 'hasMore', v_count > v_max);
end $$;

-- Freigaben ------------------------------------------------------------------

create function public.orbit_share_json(s public.orbit_shares)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_strip_nulls(jsonb_build_object('token', s.token, 'nodeId', s.node_id,
    'createdAt', public.orbit_ms(s.created_at), 'expiresAt', public.orbit_ms(s.expires_at)))
$$;

create function public.orbit_share_create(p_id uuid, p_days int default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes := public.orbit_own(p_id); s public.orbit_shares;
begin
  insert into public.orbit_shares (node_id, owner_id, expires_at)
  values (r.id, r.owner_id, case when p_days > 0 then now() + make_interval(days => least(p_days, 3650)) end)
  returning * into s;
  return public.orbit_share_json(s);
end $$;

create function public.orbit_share_list(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes := public.orbit_own(p_id);
begin
  return coalesce((select jsonb_agg(public.orbit_share_json(s) order by s.created_at desc) from public.orbit_shares s where s.node_id = r.id), '[]');
end $$;

create function public.orbit_share_revoke(p_token text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  delete from public.orbit_shares where token = p_token and owner_id = public.orbit_uid();
  if not found then perform public.orbit_raise('not_found', 'Nicht gefunden.'); end if;
end $$;

-- Öffentlich (ohne Anmeldung): Inhalt einer Freigabe ansehen.
create function public.orbit_share_target(p_token text, p_node uuid)
returns public.orbit_nodes language plpgsql stable set search_path = '' as $$
declare s public.orbit_shares; r public.orbit_nodes;
begin
  select * into s from public.orbit_shares where token = p_token and (expires_at is null or expires_at > now());
  if not found then perform public.orbit_raise('share_not_found', 'Dieser Link ist ungültig oder abgelaufen.'); end if;
  select * into r from public.orbit_nodes where id = coalesce(p_node, s.node_id) and trashed_at is null;
  if not found or not public.orbit_is_within(r.id, s.node_id) then
    perform public.orbit_raise(case when p_node is null then 'share_not_found' else 'not_found' end,
      case when p_node is null then 'Dieser Link ist ungültig oder abgelaufen.' else 'Nicht gefunden.' end);
  end if;
  return r;
end $$;

create function public.orbit_public_view(p_token text, p_node uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes := public.orbit_share_target(p_token, p_node); s public.orbit_shares; v_path jsonb; v_cut int;
begin
  select * into s from public.orbit_shares where token = p_token;
  v_path := public.orbit_ancestors(r.id);
  -- Pfad erst ab der freigegebenen Wurzel zeigen – nichts darüber verraten.
  select i - 1 into v_cut from jsonb_array_elements(v_path) with ordinality e(x, i) where (x ->> 'id')::uuid = s.node_id;
  select coalesce(jsonb_agg(x order by i), '[]') into v_path from jsonb_array_elements(v_path) with ordinality e(x, i) where i > v_cut;
  return jsonb_build_object(
    'share', jsonb_build_object('token', s.token, 'expiresAt', public.orbit_ms(s.expires_at),
      'owner', coalesce((select display_name from public.profiles where id = s.owner_id), '')),
    'node', public.orbit_json(r) - 'meta',
    'path', v_path,
    'items', case when r.kind = 'folder' then coalesce((
      select jsonb_agg(public.orbit_json_ext(n) - 'meta' - 'parentName' order by n.kind <> 'folder', lower(n.name))
      from public.orbit_nodes n where n.parent_id = r.id and n.trashed_at is null), '[]') end);
end $$;

create function public.orbit_public_content(p_token text, p_node uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.orbit_nodes := public.orbit_share_target(p_token, p_node); v public.orbit_versions;
begin
  if r.kind <> 'file' then perform public.orbit_raise('wrong_kind', 'Das ist keine Datei.'); end if;
  select * into v from public.orbit_versions where id = r.version_id;
  return jsonb_build_object('path', v.object_path, 'version', v.id, 'size', v.size, 'mime', v.mime, 'name', r.name);
end $$;

-- Darf ein Objekt öffentlich gelesen werden? (aktuelle Version einer freigegebenen Datei)
-- Der Objektpfad enthält eine zufällige Versions-ID und wird nur über orbit_public_content verraten.
create function public.orbit_object_shared(p_name text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.orbit_versions v
    join public.orbit_nodes n on n.version_id = v.id and n.trashed_at is null
    join public.orbit_shares s on s.owner_id = n.owner_id and (s.expires_at is null or s.expires_at > now())
    where v.object_path = p_name and public.orbit_is_within(n.id, s.node_id)
  )
$$;

-- Wird ein Objekt noch von einer Version gebraucht? (dann darf es nicht gelöscht werden)
create function public.orbit_object_in_use(p_name text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.orbit_versions where object_path = p_name)
$$;

-- ===========================================================================
-- Rechte: interne Funktionen sperren, öffentliche freigeben
-- ===========================================================================

do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig, p.proname from pg_proc p
    where p.pronamespace = 'public'::regnamespace and p.proname like 'orbit\_%'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.proname in ('orbit_me', 'orbit_get', 'orbit_list', 'orbit_create_folder', 'orbit_create_file', 'orbit_commit_version',
                     'orbit_content', 'orbit_versions_of', 'orbit_restore_version', 'orbit_update', 'orbit_trash', 'orbit_list_trash',
                     'orbit_restore', 'orbit_purge', 'orbit_empty_trash', 'orbit_search', 'orbit_recent', 'orbit_resolve_path',
                     'orbit_changes_since', 'orbit_share_create', 'orbit_share_list', 'orbit_share_revoke',
                     'orbit_public_view', 'orbit_public_content', 'orbit_object_shared', 'orbit_object_in_use', 'orbit_can_upload') then
      execute format('grant execute on function %s to anon, authenticated', f.sig);
    end if;
  end loop;
end $$;

-- ===========================================================================
-- Storage: Bucket „orbit“ (privat) und Regeln
-- ===========================================================================

-- 50 MB pro Datei (Grenze des Supabase-Free-Tarifs; bei größerem Tarif hier und in web/config.js anheben).
insert into storage.buckets (id, name, public, file_size_limit) values ('orbit', 'orbit', false, 52428800) on conflict (id) do nothing;

create policy "Orbit: in den eigenen Ordner hochladen"
  on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'orbit' and (storage.foldername(name))[1] = public.firebase_uid() and public.orbit_can_upload());

create policy "Orbit: eigene oder freigegebene Inhalte lesen"
  on storage.objects for select to anon, authenticated
  using (bucket_id = 'orbit' and ((storage.foldername(name))[1] = public.firebase_uid() or public.orbit_object_shared(name)));

create policy "Orbit: nicht mehr gebrauchte eigene Objekte löschen"
  on storage.objects for delete to anon, authenticated
  using (bucket_id = 'orbit' and (storage.foldername(name))[1] = public.firebase_uid() and not public.orbit_object_in_use(name));
