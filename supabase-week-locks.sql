-- Dynasty 8 Immo — verrouillage des semaines, sortie du total de paie et onglets partagés
-- À coller dans Supabase > SQL Editor, puis Run.
-- N'efface aucune donnée existante. L'application HTML ne peut activer ces fonctions
-- qu'après l'exécution de ce script.
-- Ce script est idempotent : il peut être réexécuté sans supprimer les données.

begin;

-- La table week_locks existe déjà dans ce projet. On y ajoute l'instantané de paie
-- qui sera utilisé ensuite pour conserver grade, commission et salaire de la semaine.
alter table public.week_locks
  add column if not exists payroll_snapshot jsonb not null default '{}'::jsonb;

create or replace function public.d8_close_week(
  p_agency uuid,
  p_week date,
  p_payroll_snapshot jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_today_week date := date_trunc('week', (now() at time zone 'Indian/Antananarivo')::date)::date;
  v_snapshot jsonb := coalesce(p_payroll_snapshot, '{}'::jsonb);
  v_employee_id text;
  v_employee jsonb;
  v_name text;
  v_pct numeric;
  v_fixed numeric;
  v_commission numeric;
  v_total numeric;
  v_match_count integer;
  v_entry_id uuid;
  v_original_payload jsonb;
  v_created boolean;
  v_salary_lines integer := 0;
begin
  if not public.is_agency_admin(p_agency) then
    return jsonb_build_object('ok', false, 'error', 'Accès réservé à l’Admin.');
  end if;

  if p_week is null or extract(isodow from p_week) <> 1 then
    return jsonb_build_object('ok', false, 'error', 'La semaine doit commencer un lundi.');
  end if;

  if p_week >= v_today_week then
    return jsonb_build_object('ok', false, 'error', 'Seules les semaines antérieures à la semaine en cours peuvent être clôturées.');
  end if;

  if jsonb_typeof(v_snapshot) <> 'object' then
    return jsonb_build_object('ok', false, 'error', 'L’instantané de paie est invalide.');
  end if;

  if exists (select 1 from public.week_locks where agency_id=p_agency and week=p_week) then
    return jsonb_build_object('ok', false, 'error', 'Cette semaine est déjà clôturée. Rouvrez-la avant de la clôturer à nouveau.');
  end if;

  -- Chaque salaire journalisé devient le total fixe + commissions.
  -- Les lignes déjà saisies sont mises à jour plutôt que dupliquées; plusieurs
  -- lignes pour un même employé bloquent la clôture pour éviter un mauvais total.
  for v_employee_id, v_employee in select key, value from jsonb_each(v_snapshot) loop
    if jsonb_typeof(v_employee) <> 'object' then
      raise exception 'Instantané de paie invalide pour un employé.';
    end if;

    v_name := coalesce(nullif(v_employee->>'name',''), 'Employé');
    v_pct := coalesce(nullif(v_employee->>'pct','')::numeric, 0);
    v_fixed := coalesce(nullif(v_employee->>'fixed','')::numeric, 0);

    if coalesce((v_employee->>'grade')::integer,0) not between 1 and 4
       or v_pct < 0 or v_pct > 100 or v_fixed < 0 then
      raise exception 'Grade, pourcentage ou salaire invalide pour %.', v_name;
    end if;

    select coalesce(sum(
      greatest(
        0,
        coalesce(nullif(r.payload->>'amount','')::numeric,0)
        - coalesce(nullif(r.payload->>'cost','')::numeric,0)
      ) * v_pct / 100
    ),0)
    into v_commission
    from public.records r
    where r.agency_id=p_agency
      and r.kind='entry'
      and r.deleted_at is null
      and r.payload->>'type'='in'
      and r.payload->>'agent'=v_employee_id
      and r.payload->>'bank' is distinct from 'true'
      and r.payload->>'date'>=p_week::text
      and r.payload->>'date'<(p_week+7)::text;

    v_total := v_fixed + v_commission;

    select count(*) into v_match_count
    from public.records r
    where r.agency_id=p_agency
      and r.kind='entry'
      and r.deleted_at is null
      and r.payload->>'cat'='Salaires'
      and r.payload->>'agent'=v_employee_id
      and r.payload->>'date'>=p_week::text
      and r.payload->>'date'<(p_week+7)::text;

    if v_match_count > 1 then
      raise exception 'Plusieurs sorties Salaire existent déjà pour % cette semaine. Supprime ou corrige les doublons avant de clôturer.', v_name;
    elsif v_match_count = 1 then
      select r.id, r.payload into v_entry_id, v_original_payload
      from public.records r
      where r.agency_id=p_agency
        and r.kind='entry'
        and r.deleted_at is null
        and r.payload->>'cat'='Salaires'
        and r.payload->>'agent'=v_employee_id
        and r.payload->>'date'>=p_week::text
        and r.payload->>'date'<(p_week+7)::text
      order by r.created_at, r.id
      limit 1;

      update public.records
      set payload = v_original_payload || jsonb_build_object(
            'type','out',
            'cat','Salaires',
            'label','Salaire total ' || v_name || ' · fixe + commissions',
            'amount',v_total,
            'agent',v_employee_id,
            'agentName',v_name,
            'd8PayrollTotalIncludesCommission',true,
            'd8PayrollWeek',p_week::text
          ),
          updated_at=now()
      where id=v_entry_id and agency_id=p_agency;
      v_created := false;
    else
      v_entry_id := null;
      v_original_payload := null;
      v_created := false;

      if v_total > 0 then
        insert into public.records (id,agency_id,kind,payload,created_at,updated_at)
        values (
          gen_random_uuid(),
          p_agency,
          'entry',
          jsonb_build_object(
            'date',p_week::text,
            'type','out',
            'cat','Salaires',
            'label','Salaire total ' || v_name || ' · fixe + commissions',
            'amount',v_total,
            'agent',v_employee_id,
            'agentName',v_name,
            'd8PayrollTotalIncludesCommission',true,
            'd8PayrollWeek',p_week::text
          ),
          now(),now()
        ) returning id into v_entry_id;
        v_created := true;
      end if;
    end if;

    v_employee := v_employee || jsonb_build_object(
      'salaryTotalIncludesCommission',true,
      '_salaryEntryId',v_entry_id::text,
      '_salaryEntryCreated',v_created,
      '_originalSalaryPayload',v_original_payload
    );
    v_snapshot := jsonb_set(v_snapshot, array[v_employee_id], v_employee, true);
    if v_entry_id is not null then v_salary_lines := v_salary_lines + 1; end if;
  end loop;

  insert into public.week_locks (agency_id, week, actor, payroll_snapshot)
  values (p_agency, p_week, auth.uid(), v_snapshot)
  on conflict (agency_id, week) do nothing;

  if not found then
    -- RAISE annule aussi les modifications/sorties Salaire réalisées plus haut.
    raise exception 'Cette semaine vient d’être clôturée par une autre session. Actualise la page.'
      using errcode = '23505';
  end if;

  return jsonb_build_object('ok', true, 'week', p_week, 'closed', true, 'salary_lines', v_salary_lines);
end;
$$;

create or replace function public.d8_reopen_week(
  p_agency uuid,
  p_week date
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_snapshot jsonb;
  v_employee_id text;
  v_employee jsonb;
  v_entry_id uuid;
  v_original_payload jsonb;
  v_changed integer;
  v_reopened boolean := false;
begin
  if not public.is_agency_admin(p_agency) then
    return jsonb_build_object('ok', false, 'error', 'Accès réservé à l’Admin.');
  end if;

  select payroll_snapshot into v_snapshot
  from public.week_locks
  where agency_id=p_agency and week=p_week
  for update;

  if not found then
    return jsonb_build_object('ok', true, 'week', p_week, 'reopened', false);
  end if;

  -- Retirer d'abord le verrou dans cette transaction, afin que le trigger autorise
  -- la restauration des anciennes lignes salaire. Toute erreur annule aussi ce DELETE.
  delete from public.week_locks where agency_id=p_agency and week=p_week;
  v_reopened := true;

  for v_employee_id, v_employee in select key, value from jsonb_each(coalesce(v_snapshot,'{}'::jsonb)) loop
    v_entry_id := nullif(v_employee->>'_salaryEntryId','')::uuid;
    if v_entry_id is null then continue; end if;

    if coalesce((v_employee->>'_salaryEntryCreated')::boolean,false) then
      update public.records
      set deleted_at=now(), updated_at=now()
      where id=v_entry_id and agency_id=p_agency and kind='entry' and deleted_at is null;
      get diagnostics v_changed = row_count;
      if v_changed <> 1 then
        raise exception 'La sortie Salaire créée lors de la clôture est introuvable; la réouverture a été annulée.';
      end if;
    else
      v_original_payload := v_employee->'_originalSalaryPayload';
      if jsonb_typeof(v_original_payload)='object' then
        update public.records
        set payload=v_original_payload, deleted_at=null, updated_at=now()
        where id=v_entry_id and agency_id=p_agency and kind='entry';
        get diagnostics v_changed = row_count;
        if v_changed <> 1 then
          raise exception 'La sortie Salaire initiale est introuvable; la réouverture a été annulée.';
        end if;
      end if;
    end if;
  end loop;

  return jsonb_build_object('ok', true, 'week', p_week, 'reopened', v_reopened);
end;
$$;

-- Barrière serveur : même un Admin doit rouvrir explicitement la semaine avant
-- toute création, modification, déplacement ou suppression d'une opération.
create or replace function public.d8_reject_locked_week_record_change()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_date text;
  v_week date;
begin
  if tg_op in ('UPDATE', 'DELETE') and old.kind = 'entry' then
    v_date := old.payload ->> 'date';
    if v_date ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
      v_week := date_trunc('week', v_date::date)::date;
      if exists (
        select 1 from public.week_locks l
        where l.agency_id = old.agency_id and l.week = v_week
      ) then
        raise exception 'Cette semaine est clôturée. L’Admin doit la rouvrir avant toute modification.'
          using errcode = '55000';
      end if;
    end if;
  end if;

  if tg_op in ('INSERT', 'UPDATE') and new.kind = 'entry' then
    v_date := new.payload ->> 'date';
    if v_date ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
      v_week := date_trunc('week', v_date::date)::date;
      if exists (
        select 1 from public.week_locks l
        where l.agency_id = new.agency_id and l.week = v_week
      ) then
        raise exception 'Cette semaine est clôturée. L’Admin doit la rouvrir avant toute modification.'
          using errcode = '55000';
      end if;
    end if;
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

drop trigger if exists d8_reject_locked_week_record_change on public.records;
create trigger d8_reject_locked_week_record_change
before insert or update or delete on public.records
for each row execute function public.d8_reject_locked_week_record_change();

revoke all on function public.d8_close_week(uuid, date, jsonb) from public, anon;
revoke all on function public.d8_reopen_week(uuid, date) from public, anon;
revoke all on function public.d8_reject_locked_week_record_change() from public, anon, authenticated;
grant execute on function public.d8_close_week(uuid, date, jsonb) to authenticated;
grant execute on function public.d8_reopen_week(uuid, date) to authenticated;

-- Inclure les onglets masqués par l’Admin, le thème publié, le branding et les données d’accueil dans le snapshot public.
create or replace function public.public_agency_snapshot()
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  s public.portal_snapshots%rowtype;
  v_dashboard jsonb;
  v_tabs text[];
  v_agency jsonb;
  v_hidden jsonb;
  v_hidden_arr text[];
  v_theme jsonb;
  v_public_branding jsonb;
  v_trajectory jsonb;
  v_week_locks jsonb;
begin
  select * into s from public.portal_snapshots order by updated_at desc limit 1;
  if not found then
    return jsonb_build_object('ok',false,'error','Aucun snapshot publié.');
  end if;

  select data->'hiddenAppTabs' into v_hidden
  from public.agency_settings where agency_id=s.agency_id;
  if jsonb_typeof(v_hidden) <> 'array' then v_hidden := '[]'::jsonb; end if;

  select coalesce(jsonb_agg(tab),'[]'::jsonb), coalesce(array_agg(tab),'{}'::text[])
  into v_hidden, v_hidden_arr
  from jsonb_array_elements_text(v_hidden) AS hidden_tab(tab)
  where tab = any(array['dash','ops','equipe','compta','synthese','banque','properties']::text[]);

  v_dashboard := coalesce(s.ledger_data #> '{publicHome,public}','{}'::jsonb);
  select coalesce(jsonb_agg(jsonb_build_object(
    'week',w->>'week',
    'income',coalesce(nullif(w->>'brut','')::numeric,0),
    'expenses',coalesce(nullif(w->>'out','')::numeric,0)+coalesce(nullif(w->>'comm','')::numeric,0),
    'profit',coalesce(nullif(w->>'profit','')::numeric,0)
  ) order by w->>'week'),'[]'::jsonb)
  into v_trajectory
  from jsonb_array_elements(coalesce(s.fisc_data->'weeks','[]'::jsonb)) as rows(w)
  where coalesce(w->>'hasActivity','false')='true'
    and coalesce(w->>'week','') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$';
  if jsonb_array_length(coalesce(v_trajectory,'[]'::jsonb)) = 0 then
    select coalesce(jsonb_agg(jsonb_build_object(
      'week',left(coalesce(t->>'week',''),10),
      'income',coalesce(nullif(t->>'income','')::numeric,0),
      'expenses',coalesce(nullif(t->>'expenses','')::numeric,0),
      'profit',coalesce(nullif(t->>'profit','')::numeric,0)
    ) order by t->>'week'),'[]'::jsonb)
    into v_trajectory
    from jsonb_array_elements(coalesce(v_dashboard->'trajectory','[]'::jsonb)) as traj(t);
  end if;

  select coalesce(array_agg(tab),array['dash']::text[]) into v_tabs
  from unnest(array['dash','ops','equipe','compta','synthese','banque','properties']::text[]) as tab
  where not (tab = any(v_hidden_arr));
  if not ('dash' = any(v_tabs)) then v_tabs := array_append(v_tabs,'dash'); end if;

  v_dashboard := jsonb_build_object(
    'week',v_dashboard->'week',
    'visibleTabs',to_jsonb(v_tabs),
    'trajectory',coalesce(v_trajectory,'[]'::jsonb)
  );
  v_agency := public.d8_safe_agency_data(s.ledger_data->'agencyData',v_tabs,'public',null,v_dashboard);

  select data->'publicTheme' into v_theme
  from public.branding where agency_id=s.agency_id;
  if v_theme is not null and jsonb_typeof(v_theme) <> 'object' then v_theme := null; end if;

  select jsonb_build_object(
    'headline',left(coalesce(data->>'headline',''),200),
    'description',left(coalesce(data->>'description',''),500),
    'photoLabel',left(coalesce(data->>'photoLabel',''),120),
    'photoSlogan',left(coalesce(data->>'photoSlogan',''),180),
    'imageTitle',left(coalesce(data->>'imageTitle',''),120),
    'imageSubtitle',left(coalesce(data->>'imageSubtitle',''),180),
    'zoom',greatest(1,least(3,coalesce(nullif(data->>'zoom','')::numeric,1))),
    'x',greatest(0,least(100,coalesce(nullif(data->>'x','')::numeric,50))),
    'y',greatest(0,least(100,coalesce(nullif(data->>'y','')::numeric,50))),
    'imagePublicData',case
      when data->>'imagePublicData' ~ '^data:image/(webp|png|jpeg);base64,'
       and length(data->>'imagePublicData') < 700000 then data->>'imagePublicData'
      else null end
  ) into v_public_branding
  from public.branding where agency_id=s.agency_id;
  if v_public_branding is null then v_public_branding := '{}'::jsonb; end if;

  select coalesce(jsonb_agg(jsonb_build_object('week', l.week, 'payroll_snapshot', l.payroll_snapshot) order by l.week),'[]'::jsonb)
  into v_week_locks
  from public.week_locks l where l.agency_id=s.agency_id;

  return jsonb_build_object(
    'ok',true,
    'agencyName',s.agency_name,
    'updatedAt',s.updated_at,
    'dashboard',v_dashboard,
    'agencyData',v_agency,
    'hiddenTabs',v_hidden,
    'publicTheme',v_theme,
    'publicBranding',v_public_branding,
    'weekLocks',v_week_locks
  );
end;
$function$;

grant execute on function public.public_agency_snapshot() to anon, authenticated;

-- Public visitors may poll the published theme without fetching financial snapshots.
create or replace function public.public_theme_snapshot()
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_agency uuid;
  v_theme jsonb;
begin
  select agency_id into v_agency
  from public.portal_snapshots
  order by updated_at desc
  limit 1;

  if v_agency is null then
    return jsonb_build_object('ok',false,'theme',null);
  end if;

  select data->'publicTheme' into v_theme
  from public.branding
  where agency_id=v_agency;

  if v_theme is not null and jsonb_typeof(v_theme) <> 'object' then v_theme := null; end if;
  return jsonb_build_object('ok',true,'theme',v_theme);
end;
$function$;
revoke all on function public.public_theme_snapshot() from public;
grant execute on function public.public_theme_snapshot() to anon, authenticated;

commit;
