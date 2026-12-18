-- Familio – Familienplaner: Synchronisation über Supabase
--
-- Einmal im Supabase-Dashboard unter "SQL Editor" einfügen und "Run" drücken.
-- Das Skript kann gefahrlos noch einmal ausgeführt werden (z. B. nach einem Update).
--
-- Familio nutzt dasselbe Supabase-Projekt wie die App „Einkaufsliste“ und baut
-- auf deren Tabellen auf (supabase/sparkorb_familie.sql muss also schon
-- ausgeführt sein):
--
--   sk_families / sk_members   Kreise (Familien) und ihre Mitglieder – in Familio
--                              heißen sie „Kreise“, z. B. „Wir zwei“ oder „Großfamilie“.
--                              Ein Kreis hat EINEN Code, der für beide Apps gilt.
--   sk_lists / sk_items        Einkaufslisten – Familio zeigt dieselben Listen an.
--   fp_records  (neu)          alles andere aus Familio: Termine, Aufgaben,
--                              Projekte, Listen, Pinnwand, Geburtstage …
--                              (Inhalt als JSON von der App, je Eintrag eine Zeile)
--
-- An den Tabellen und Funktionen der Einkaufsliste ändert dieses Skript NICHTS.
--
-- Sicherheit: Auf fp_records gibt es KEINEN direkten Zugriff (RLS ohne Policies,
-- Rechte entzogen). Alles läuft über fp_sync(), das für jeden Kreis prüft, ob
-- das anfragende Gerät Mitglied ist. Wer in einem Kreis nicht Mitglied ist,
-- sieht dessen Einträge nicht.

do $$
begin
  if to_regclass('public.sk_families') is null
     or to_regprocedure('public.sk_is_member(uuid)') is null then
    raise exception 'Bitte zuerst supabase/sparkorb_familie.sql der Einkaufsliste ausführen.';
  end if;
end
$$;

-- ------------------------------------------------------------------ Tabelle

create table if not exists public.fp_records (
  id          text primary key,
  family_id   uuid not null references public.sk_families (id) on delete cascade,
  kind        text not null,
  data        jsonb not null,
  updated_at  bigint not null,          -- Zeitstempel der App (ms): neueste Änderung gewinnt
  changed_at  timestamptz not null default clock_timestamp()  -- Serverzeit für den Abgleich
);
create index if not exists fp_records_family_changed on public.fp_records (family_id, changed_at);

alter table public.fp_records enable row level security;
revoke all on public.fp_records from anon, authenticated;

-- ------------------------------------------------------------------ Teilen pro Eintrag
--
-- Ein Eintrag kann innerhalb seines Kreises eingeschränkt sein:
--   see = Personen-IDs, die ihn sehen (fehlt/leer = alle im Kreis)
--   ro  = true: nur ansehen – ändern darf nur, wem er gehört
--   op  = Person, der er gehört (alle ihre Geräte), ou = Gerät, das ihn eingeschränkt hat
-- Ein Gerät gehört zu einer Person, wenn deren "uids" es enthalten.

create or replace function public.fp_is_owner(p_data jsonb, p_family uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select (p_data->>'op' is null and p_data->>'ou' is null)
      or p_data->>'ou' = auth.uid()::text
      or exists (select 1 from public.fp_records p
                  where p.family_id = p_family and p.kind = 'person'
                    and p.id = p_data->>'op'
                    and coalesce(p.data->'uids', '[]'::jsonb) ? auth.uid()::text);
$$;

create or replace function public.fp_can_see(p_kind text, p_data jsonb, p_family uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select p_kind = 'person'
      or jsonb_typeof(p_data->'see') is distinct from 'array'
      or jsonb_array_length(p_data->'see') = 0
      or public.fp_is_owner(p_data, p_family)
      or exists (select 1 from public.fp_records p
                  where p.family_id = p_family and p.kind = 'person'
                    and (p_data->'see') ? p.id
                    and coalesce(p.data->'uids', '[]'::jsonb) ? auth.uid()::text);
$$;

-- Darf das anfragende Gerät den gespeicherten Eintrag ändern?
create or replace function public.fp_can_write(p_kind text, p_data jsonb, p_family uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.fp_can_see(p_kind, p_data, p_family)
     and (coalesce((p_data->>'ro')::boolean, false) = false or public.fp_is_owner(p_data, p_family));
$$;

revoke all on function public.fp_is_owner(jsonb, uuid) from public, anon, authenticated;
revoke all on function public.fp_can_see(text, jsonb, uuid) from public, anon, authenticated;
revoke all on function public.fp_can_write(text, jsonb, uuid) from public, anon, authenticated;

-- ------------------------------------------------------------------ Abgleich
--
-- Ein einziger Aufruf pro Abgleich, für alle Kreise des Geräts zugleich:
--
-- p_req = {"families": [{"id": "<uuid>", "since": "<Serverzeit oder null>",
--                        "records": [...], "lists": [...], "items": [...]}]}
--
-- records = Familio-Einträge {id, k (Art), upd, del, …}
-- lists / items = Einkaufslisten im Format der Einkaufsliste (werden an
--                 sk_push weitergereicht, das selbst die Mitgliedschaft prüft)
--
-- Antwort: {"now": Serverzeit, "families": [{"id", "name", "join_code",
--           "members": [...], "records": [...], "lists": [...], "items": [...]}
--           oder {"id", "error": "SK_NO_MEMBER"}]}

create or replace function public.fp_sync(p_req jsonb)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_now    timestamptz := clock_timestamp();
  v_out    jsonb := '[]'::jsonb;
  v_fams   jsonb := coalesce(p_req->'families', '[]'::jsonb);
  f        jsonb;
  v_fam    uuid;
  v_since  timestamptz;
  v_recs   jsonb;
  v_lists  jsonb;
  v_items  jsonb;
  v_total  int := 0;
begin
  if auth.uid() is null then
    raise exception 'SK_NO_AUTH';
  end if;
  if jsonb_typeof(v_fams) <> 'array' then
    raise exception 'SK_BAD_DATA';
  end if;
  if jsonb_array_length(v_fams) > 30 then
    raise exception 'SK_TOO_MANY';
  end if;

  for f in select value from jsonb_array_elements(v_fams) loop
    if jsonb_typeof(f) <> 'object' then
      continue;
    end if;
    begin
      v_fam := (f->>'id')::uuid;
    exception when others then
      continue;
    end;
    if v_fam is null then
      continue;
    end if;

    if not public.sk_is_member(v_fam) then
      v_out := v_out || jsonb_build_array(jsonb_build_object('id', v_fam, 'error', 'SK_NO_MEMBER'));
      continue;
    end if;

    v_recs  := coalesce(f->'records', '[]'::jsonb);
    v_lists := coalesce(f->'lists', '[]'::jsonb);
    v_items := coalesce(f->'items', '[]'::jsonb);
    if jsonb_typeof(v_recs) <> 'array' or jsonb_typeof(v_lists) <> 'array'
       or jsonb_typeof(v_items) <> 'array' then
      raise exception 'SK_BAD_DATA';
    end if;
    v_total := v_total + jsonb_array_length(v_recs) + jsonb_array_length(v_lists)
               + jsonb_array_length(v_items);
    if v_total > 2000 then
      raise exception 'SK_TOO_MANY';
    end if;

    -- Familio-Einträge speichern: pro Eintrag gewinnt der neueste Zeitstempel.
    -- Ein Eintrag bleibt immer in seinem Kreis (family_id ändert sich nie).
    if jsonb_array_length(v_recs) > 0 then
      insert into public.fp_records as t (id, family_id, kind, data, updated_at)
      select distinct on (e->>'id') e->>'id', v_fam, left(e->>'k', 20), e, (e->>'upd')::bigint
        from jsonb_array_elements(v_recs) as e
       where jsonb_typeof(e) = 'object' and e ? 'id' and e ? 'k' and e ? 'upd'
         and jsonb_typeof(e->'upd') = 'number'
         and length(e->>'id') between 8 and 64
         and length(e::text) <= 32000
       order by e->>'id', (e->>'upd')::bigint desc
      on conflict (id) do update
         set data = excluded.data,
             kind = excluded.kind,
             updated_at = excluded.updated_at,
             changed_at = clock_timestamp()
       where t.family_id = excluded.family_id and t.updated_at < excluded.updated_at
         and public.fp_can_write(t.kind, t.data, t.family_id);
    end if;

    -- Einkaufslisten: über die Funktion der Einkaufsliste (gleiche Regeln).
    if jsonb_array_length(v_lists) + jsonb_array_length(v_items) > 0 then
      perform public.sk_push(v_fam, v_lists, v_items);
    end if;

    -- Änderungen seit dem letzten Abgleich holen.
    begin
      v_since := coalesce((f->>'since')::timestamptz, '-infinity'::timestamptz);
    exception when others then
      v_since := '-infinity'::timestamptz;
    end;

    v_out := v_out || jsonb_build_array(jsonb_build_object(
      'id', v_fam,
      'name', (select fam.name from public.sk_families fam where fam.id = v_fam),
      'join_code', (select fam.join_code from public.sk_families fam where fam.id = v_fam),
      'members', coalesce((select jsonb_agg(jsonb_build_object('id', m.user_id, 'name', m.display_name)
                                            order by m.joined_at)
                             from public.sk_members m where m.family_id = v_fam), '[]'::jsonb),
      -- Geheimes zu Wunschlisten ("gift": wer schenkt was, Anmerkungen) bekommt
      -- die beschenkte Person nie zu sehen – auch nicht auf ihren Geräten.
      -- Nicht für dieses Gerät geteilt: nur {id, hide} – das Gerät vergisst den Eintrag.
      'records', coalesce((select jsonb_agg(case when public.fp_can_see(r.kind, r.data, v_fam) then r.data
                                                 else jsonb_build_object('id', r.id, 'hide', true, 'upd', r.updated_at) end
                                            order by r.changed_at)
                             from public.fp_records r
                            where r.family_id = v_fam and r.changed_at > v_since
                              and not (r.kind = 'gift' and exists (
                                    select 1 from public.fp_records p
                                     where p.family_id = v_fam
                                       and p.id = r.data->>'forp'
                                       and coalesce(p.data->'uids', '[]'::jsonb) ? auth.uid()::text))),
                   '[]'::jsonb),
      'lists', coalesce((select jsonb_agg(l.data order by l.changed_at)
                           from public.sk_lists l
                          where l.family_id = v_fam and l.changed_at > v_since), '[]'::jsonb),
      'items', coalesce((select jsonb_agg(i.data order by i.changed_at)
                           from public.sk_items i
                          where i.family_id = v_fam and i.changed_at > v_since), '[]'::jsonb)
    ));

    -- Gelöschte Familio-Einträge nach 90 Tagen endgültig entfernen.
    delete from public.fp_records r
     where r.family_id = v_fam
       and coalesce((r.data->>'del')::boolean, false)
       and r.changed_at < now() - interval '90 days';
  end loop;

  -- share: Der Server prüft Teilen pro Eintrag (für den Hinweis in der App).
  return json_build_object('now', v_now, 'families', v_out, 'share', true);
end
$$;

-- Kreis umbenennen (nur Mitglieder). Der Name gilt auch in der Einkaufsliste.
create or replace function public.fp_rename_family(p_family uuid, p_name text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.sk_is_member(p_family) then
    raise exception 'SK_NO_MEMBER';
  end if;
  update public.sk_families f
     set name = left(coalesce(nullif(btrim(p_name), ''), f.name), 60)
   where f.id = p_family;
end
$$;

-- ------------------------------------------------------------------ Kalender-Abos
--
-- „Familio-Termine im Handy-Kalender“: Ein Gerät im Kreis erzeugt die
-- Kalenderdatei (.ics) und legt sie hier unter einem langen, zufälligen
-- Schlüssel ab. Die Supabase-Funktion fp-ics gibt sie unter
--   https://<projekt>.supabase.co/functions/v1/fp-ics/<schlüssel>.ics
-- an Google Kalender, Apple Kalender, Outlook … heraus. Wer den Link kennt,
-- sieht die Termine – den Link also nur in der Familie teilen. Löschen in
-- der App macht ihn sofort ungültig.

create table if not exists public.fp_feeds (
  token       text primary key,
  family_id   uuid not null references public.sk_families (id) on delete cascade,
  ics         text not null default '',
  updated_at  timestamptz not null default clock_timestamp()
);
alter table public.fp_feeds enable row level security;
revoke all on public.fp_feeds from anon, authenticated;

create or replace function public.fp_feed_put(p_token text, p_family uuid, p_ics text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_fam uuid;
begin
  if auth.uid() is null then
    raise exception 'SK_NO_AUTH';
  end if;
  if p_token is null or p_token !~ '^[A-Za-z0-9_-]{24,64}$' or p_ics is null
     or left(p_ics, 15) <> 'BEGIN:VCALENDAR' then
    raise exception 'SK_BAD_DATA';
  end if;
  if length(p_ics) > 3000000 then
    raise exception 'SK_TOO_MANY';
  end if;
  if not public.sk_is_member(p_family) then
    raise exception 'SK_NO_MEMBER';
  end if;
  select f.family_id into v_fam from public.fp_feeds f where f.token = p_token;
  if v_fam is not null and v_fam <> p_family then
    raise exception 'SK_NO_MEMBER';
  end if;
  insert into public.fp_feeds as f (token, family_id, ics, updated_at)
       values (p_token, p_family, p_ics, clock_timestamp())
  on conflict (token) do update set ics = excluded.ics, updated_at = excluded.updated_at
   where f.ics is distinct from excluded.ics;
end
$$;

create or replace function public.fp_feed_delete(p_token text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_fam uuid;
begin
  select f.family_id into v_fam from public.fp_feeds f where f.token = p_token;
  if v_fam is null then
    return;
  end if;
  if not public.sk_is_member(v_fam) then
    raise exception 'SK_NO_MEMBER';
  end if;
  delete from public.fp_feeds where token = p_token;
end
$$;

-- Nur für die Supabase-Funktion fp-ics (Dienstschlüssel), nicht für Geräte.
create or replace function public.fp_feed_get(p_token text)
returns text
language sql
stable
security definer
set search_path = ''
as $$ select f.ics from public.fp_feeds f where f.token = p_token $$;

-- Prüft, ob dieses Skript eingespielt ist (für die Einrichtung in der App).
create or replace function public.fp_version()
returns int
language sql
stable
set search_path = ''
as $$ select 2 $$;

-- ------------------------------------------------------------------ Wachhalten
-- Kostenlose Supabase-Projekte werden nach 7 Tagen ohne Aktivität pausiert.
-- Der GitHub-Workflow „Supabase wachhalten“ ruft fp_ping() zweimal pro Woche auf.

create table if not exists public.fp_keepalive (
  id        int primary key default 1 check (id = 1),
  last_ping timestamptz not null default now(),
  pings     bigint not null default 0
);
alter table public.fp_keepalive enable row level security;
revoke all on public.fp_keepalive from anon, authenticated;

create or replace function public.fp_ping()
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pings bigint;
begin
  insert into public.fp_keepalive as k (id, last_ping, pings)
       values (1, now(), 1)
  on conflict (id) do update set last_ping = now(), pings = k.pings + 1
  returning pings into v_pings;
  return json_build_object('ok', true, 'pings', v_pings, 'at', now());
end
$$;

-- Supabase gibt neuen Funktionen automatisch Rechte für alle Rollen; hier
-- ausdrücklich nur angemeldete Geräte zulassen.
revoke all on function public.fp_sync(jsonb) from public, anon;
revoke all on function public.fp_rename_family(uuid, text) from public, anon;
grant execute on function public.fp_sync(jsonb) to authenticated;
grant execute on function public.fp_rename_family(uuid, text) to authenticated;
revoke all on function public.fp_feed_put(text, uuid, text) from public, anon;
revoke all on function public.fp_feed_delete(text) from public, anon;
revoke all on function public.fp_feed_get(text) from public, anon, authenticated;
grant execute on function public.fp_feed_put(text, uuid, text) to authenticated;
grant execute on function public.fp_feed_delete(text) to authenticated;
grant execute on function public.fp_feed_get(text) to service_role;
grant execute on function public.fp_version() to anon, authenticated;
grant execute on function public.fp_ping() to anon, authenticated;
