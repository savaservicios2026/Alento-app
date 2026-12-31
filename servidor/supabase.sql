-- Alento Reservas · base de datos en Supabase
-- Pégalo entero en Supabase → SQL Editor → New query y pulsa «Run». Se puede volver a ejecutar sin perder datos.
--
-- Todo el acceso pasa por funciones (rpc) que comprueban quién llama: las tablas tienen RLS activado
-- y ninguna política, así que nadie puede leerlas ni escribirlas directamente desde la app.
-- Preparado para varios centros: cada fila lleva center_id.

-- ---------- tablas ----------
create table if not exists centers (
  id text primary key,
  name text not null,
  cfg jsonb not null default '{}',          -- cupo, espera, cancelación, unidad, equipo, bonos (plans), códigos (codes), prueba (trial), apertura (open)
  week jsonb not null default '{}',         -- plantilla semanal: {"1":[["08:00","Reformer","laura","Inicial",8],...],...}
  test_payments boolean not null default true,  -- true: los pagos de la app son de prueba y suman clases
  created_at timestamptz not null default now()
);

create table if not exists profiles (
  id uuid primary key default gen_random_uuid(),
  auth_id uuid unique references auth.users(id) on delete set null,
  center_id text not null references centers(id),
  role text not null default 'socio' check (role in ('socio','admin')),
  email text not null default '',
  ficha jsonb not null default '{}',
  credits int not null default 0 check (credits >= 0),
  wallet jsonb not null default '{"cards":[],"iban":null}',
  subs jsonb,
  created_at timestamptz not null default now()
);
create unique index if not exists profiles_email on profiles (center_id, lower(email)) where email <> '';

create table if not exists classes (
  id uuid primary key default gen_random_uuid(),
  center_id text not null references centers(id),
  date date not null,
  time text not null,
  type text not null,
  instr text not null default '',
  level text not null default '',
  cap int not null default 8,
  starts_at timestamptz not null,
  unique (center_id, date, time, type)
);

create table if not exists bookings (
  class_id uuid not null references classes(id) on delete cascade,
  profile_id uuid not null references profiles(id) on delete cascade,
  status text not null check (status in ('booked','wait')),
  attended boolean not null default false,
  created_at timestamptz not null default clock_timestamp(),
  primary key (class_id, profile_id)
);

create table if not exists notifs (
  id bigserial primary key,
  center_id text not null references centers(id),
  profile_id uuid references profiles(id) on delete cascade,
  to_admin boolean not null default false,
  text text not null,
  read boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists messages (
  id bigserial primary key,
  center_id text not null references centers(id),
  thread uuid not null references profiles(id) on delete cascade,
  from_center boolean not null,
  text text not null,
  kind text not null default 'chat',
  cat text,
  read boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists payments (
  id bigserial primary key,
  center_id text not null references centers(id),
  profile_id uuid references profiles(id) on delete set null,
  concept text not null,
  amount numeric(10,2) not null,
  method text not null default '',
  created_at timestamptz not null default now()
);

alter table payments add column if not exists plan_id text;   -- bono comprado desde la app (para los bonos con plazas limitadas)
alter table payments add column if not exists code text;      -- código promocional usado

create table if not exists access_logs (
  id bigserial primary key,
  center_id text not null references centers(id),
  profile_id uuid references profiles(id) on delete set null,
  ok boolean not null,
  title text not null,
  manual boolean not null default false,
  created_at timestamptz not null default now()
);

-- Equipo: role 'staff' = monitor con acceso para fichar; staff_key = su nombre en el horario.
alter table profiles add column if not exists staff_key text;
alter table profiles add column if not exists worker jsonb not null default '{}';   -- ficha del trabajador (datos personales y laborales)
alter table profiles drop constraint if exists profiles_role_check;
alter table profiles add constraint profiles_role_check check (role in ('socio','admin','staff'));

-- Registro de jornada (fichajes). No se borra nunca: las correcciones se añaden como fichaje manual con motivo.
-- La ubicación se guarda solo en el momento de fichar.
create table if not exists clock_events (
  id bigserial primary key,
  center_id text not null references centers(id),
  profile_id uuid references profiles(id) on delete set null,
  kind text not null check (kind in ('in','pause','resume','out')),
  at timestamptz not null default now(),
  lat double precision, lng double precision, acc real,
  manual boolean not null default false,
  note text,
  created_by uuid references profiles(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists clock_events_by_person on clock_events (profile_id, at);

-- Premios por objetivos conseguidos (cfg.rewards). Uno por persona, objetivo y periodo ('total' o el mes 'AAAA-MM').
create table if not exists rewards_won (
  id bigserial primary key,
  center_id text not null references centers(id),
  profile_id uuid not null references profiles(id) on delete cascade,
  goal_id text not null,
  period text not null,
  label text not null,
  credits int not null default 0,
  delivered boolean not null default false,
  created_at timestamptz not null default now(),
  unique (profile_id, goal_id, period)
);

-- Gastos que apunta recepción (contabilidad). Los ingresos salen de payments.
create table if not exists expenses (
  id bigserial primary key,
  center_id text not null references centers(id),
  date date not null,
  concept text not null,
  category text not null default 'Otros',
  amount numeric(10,2) not null check (amount >= 0),
  created_by uuid references profiles(id) on delete set null,
  created_at timestamptz not null default now()
);

-- Pedidos de la tienda. Los productos y precios están en cfg.products; las fotos, en el bucket público 'tienda'.
create table if not exists orders (
  id bigserial primary key,
  center_id text not null references centers(id),
  profile_id uuid references profiles(id) on delete set null,
  items jsonb not null,               -- [{"id":"p1","name":"Calcetines","size":"M","qty":2,"price":12}]
  total numeric(10,2) not null,
  method text not null default '',
  status text not null default 'pendiente' check (status in ('pendiente','listo','entregado','cancelado')),
  created_at timestamptz not null default now()
);

-- Contador de cambios por centro: la app pregunta solo este número y descarga todo únicamente cuando cambia.
create table if not exists center_rev (
  center_id text primary key references centers(id) on delete cascade,
  rev bigint not null default 0
);

do $$ declare t text; begin
  foreach t in array array['centers','profiles','classes','bookings','notifs','messages','payments','access_logs','center_rev','clock_events','rewards_won','expenses','orders'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on %I from anon, authenticated', t);
  end loop;
end $$;

-- ---------- utilidades ----------
create or replace function bump_rev() returns trigger
language plpgsql security definer set search_path = public as $$
declare cid text;
begin
  if tg_table_name = 'bookings' then
    select k.center_id into cid from classes k where k.id = (case when tg_op = 'DELETE' then old.class_id else new.class_id end);
  elsif tg_table_name = 'centers' then
    cid := case when tg_op = 'DELETE' then null else new.id end;
  else
    cid := case when tg_op = 'DELETE' then old.center_id else new.center_id end;
  end if;
  if cid is not null then
    insert into center_rev (center_id, rev) values (cid, 1) on conflict (center_id) do update set rev = center_rev.rev + 1;
  end if;
  return null;
end $$;
do $$ declare t text; begin
  foreach t in array array['centers','profiles','classes','bookings','notifs','messages','payments','access_logs','clock_events','rewards_won','orders'] loop
    execute format('drop trigger if exists bump_rev on %I', t);
    execute format('create trigger bump_rev after insert or update or delete on %I for each row execute function bump_rev()', t);
  end loop;
end $$;

-- Ficha ligera: la foto y la firma se sustituyen por "@" + huella; la app las pide aparte (client_media) solo si no las tiene ya.
create or replace function lite_ficha(f jsonb) returns jsonb
language sql immutable as $$
  select f - 'foto' - 'firma' || jsonb_strip_nulls(jsonb_build_object(
    'foto',  case when length(f->>'foto')  > 200 then '@' || md5(f->>'foto')  else f->>'foto'  end,
    'firma', case when length(f->>'firma') > 200 then '@' || md5(f->>'firma') else f->>'firma' end))
$$;

create or replace function me_profile() returns profiles
language sql stable security definer set search_path = public as $$
  select * from profiles where auth_id = auth.uid() limit 1
$$;

create or replace function ms(t timestamptz) returns bigint
language sql immutable as $$ select (extract(epoch from t) * 1000)::bigint $$;

create or replace function today_es() returns date
language sql stable as $$ select (now() at time zone 'Europe/Madrid')::date $$;

-- Crea las clases de los próximos 14 días a partir de la plantilla semanal del centro.
-- Primer día con clases: hoy, o la fecha de apertura si todavía no se ha abierto (preventa).
create or replace function start_day(c centers) returns date
language plpgsql stable set search_path = public as $$
begin
  return greatest(today_es(), coalesce(nullif(c.cfg->>'open', '')::date, today_es()));
exception when others then return today_es();
end $$;

create or replace function ensure_classes(p_center text) returns void
language plpgsql security definer set search_path = public as $$
declare w jsonb; d date; e jsonb; c centers;
begin
  select * into c from centers where id = p_center;
  w := c.week;
  if w is null or w = '{}'::jsonb then return; end if;
  for i in 0..27 loop
    d := start_day(c) + i;
    for e in select * from jsonb_array_elements(coalesce(w -> (extract(dow from d)::int)::text, '[]'::jsonb)) loop
      insert into classes (center_id, date, time, type, instr, level, cap, starts_at)
      values (p_center, d, e->>0, e->>1, coalesce(e->>2,''), coalesce(e->>3,''), coalesce((e->>4)::int, 8),
              (d + (e->>0)::time) at time zone 'Europe/Madrid')
      on conflict (center_id, date, time, type) do nothing;
    end loop;
  end loop;
end $$;

-- Quien se registra en la app: si recepción ya le dio de alta con ese email, se enlaza; si no, se crea su ficha.
create or replace function handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare cid text := coalesce(new.raw_user_meta_data->>'center', 'alento'); pid uuid; trial int;
begin
  if not exists (select 1 from centers where id = cid) then return new; end if;
  update profiles set auth_id = new.id,
    ficha = case when coalesce(ficha->>'nombre', '') = '' then ficha || jsonb_build_object(
      'nombre', coalesce(new.raw_user_meta_data->>'nombre', ''), 'apellidos', coalesce(new.raw_user_meta_data->>'apellidos', '')) else ficha end
   where center_id = cid and lower(email) = lower(new.email) and auth_id is null
  returning id into pid;
  if pid is null then
    select least(10, greatest(0, coalesce((cfg->>'trial')::int, 0))) into trial from centers where id = cid;
    insert into profiles (auth_id, center_id, email, credits, ficha)
    values (new.id, cid, lower(new.email), trial, jsonb_build_object(
      'nombre', coalesce(new.raw_user_meta_data->>'nombre', ''),
      'apellidos', coalesce(new.raw_user_meta_data->>'apellidos', ''),
      'email', new.email, 'alta', ms(now()), 'origen', 'App'))
    returning id into pid;
    if trial > 0 then
      insert into notifs (center_id, profile_id, text)
      values (cid, pid, 'Tienes ' || trial || case when trial = 1 then ' clase de prueba gratis' else ' clases de prueba gratis' end || ' en tu bono. Reserva desde Horario.');
    end if;
  end if;
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users for each row execute function handle_new_user();

create or replace function notify_user(p_center text, p_profile uuid, p_text text) returns void
language sql security definer set search_path = public as $$
  insert into notifs (center_id, profile_id, text) values (p_center, p_profile, p_text)
$$;

create or replace function class_label(k classes) returns text
language sql immutable as $$ select k.type || ' del ' || to_char(k.date, 'DD/MM') || ' a las ' || k.time $$;

-- ---------- lectura: todo lo que la app necesita en una sola llamada ----------
-- Ventas por bono. Recepción ve las cifras reales; los demás solo saben si un bono con límite está
-- agotado o en sus últimas 10 plazas (la cifra se fija en límite - 11 cuando quedan más), para no mostrar
-- cuánta gente se ha apuntado.
create or replace function plan_sold(c centers, full_counts boolean) returns jsonb
language sql stable set search_path = public as $$
  select coalesce(jsonb_object_agg(s.plan_id, case when full_counts then s.n
           else greatest(0, (pl.x->>'limit')::int - least((pl.x->>'limit')::int - s.n, 11)) end), '{}'::jsonb)
  from (select y.plan_id, count(*)::int n from payments y where y.center_id = c.id and y.plan_id is not null group by y.plan_id) s
  left join lateral (select x from jsonb_array_elements(case when jsonb_typeof(c.cfg->'plans') = 'array' then c.cfg->'plans' else '[]'::jsonb end) x
                     where x->>'id' = s.plan_id limit 1) pl on true
  where full_counts or nullif(pl.x->>'limit', '') is not null
$$;

create or replace function hydrate() returns jsonb
language plpgsql security definer set search_path = public as $$
declare p profiles; c centers; adm boolean;
begin
  p := me_profile();
  if p.id is null then return jsonb_build_object('profile', null); end if;
  select * into c from centers where id = p.center_id;
  perform ensure_classes(c.id);
  adm := p.role = 'admin';
  if p.role = 'socio' then perform award_rewards(p.id); perform fixed_book(p.id); select * into p from profiles where id = p.id; end if;
  return jsonb_build_object(
    'rev', (select coalesce((select r.rev from center_rev r where r.center_id = c.id), 0)),
    'staff', case when adm then (select coalesce(jsonb_object_agg(x.id, jsonb_build_object('email', x.email, 'key', x.staff_key, 'role', x.role, 'cuenta', x.auth_id is not null, 'worker', x.worker,
                 'name', trim(coalesce(x.ficha->>'nombre', '') || ' ' || coalesce(x.ficha->>'apellidos', '')))), '{}'::jsonb)
                 from profiles x where x.center_id = c.id and (x.role = 'staff' or x.staff_key is not null)) end,
    'clock', (select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'uid', e.profile_id, 'kind', e.kind, 'at', ms(e.at), 'manual', e.manual) order by e.at, e.id), '[]'::jsonb)
              from clock_events e where e.profile_id = p.id and e.at > now() - interval '36 hours'),
    'rewards', case when p.role = 'socio' then reward_progress(p) end,
    'mail', case when adm then mail_info(c.id) end,
    'stripe', stripe_info(c.id, adm),
    'recov', case when p.role = 'socio' then recov_list(p.id) end,
    'slots_taken', (select coalesce(jsonb_agg(jsonb_build_object('d', y->>'d', 't', y->>'t', 'k', y->>'k')), '[]'::jsonb)
                    from profiles x, jsonb_array_elements(coalesce(x.subs->'slots', '[]'::jsonb)) y where x.center_id = c.id and x.subs is not null and x.id <> p.id),
    'pay_open', (select count(*) from stripe_sessions x where x.profile_id = p.id and x.status = 'open' and x.created_at > now() - interval '2 days'),
    'orders', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'uid', o.profile_id, 'items', o.items, 'total', o.total, 'method', o.method, 'status', o.status, 'ts', ms(o.created_at)) order by o.created_at desc), '[]'::jsonb)
               from orders o where o.center_id = c.id and (adm or o.profile_id = p.id) and (o.status in ('pendiente','listo') or o.created_at > now() - interval '60 days')),
    'profile', jsonb_build_object('id', p.id, 'role', p.role, 'staff_key', p.staff_key, 'worker', case when adm then p.worker else p.worker - 'notas' end, 'email', p.email, 'credits', p.credits,
                                  'tcredits', p.tcredits, 'family', p.family, 'wallet', p.wallet, 'subs', p.subs, 'ficha', lite_ficha(p.ficha)),
    'center', jsonb_build_object('id', c.id, 'name', c.name, 'week', c.week, 'test_payments', c.test_payments,
      'cfg', case when adm then c.cfg else (c.cfg - 'codes') || jsonb_build_object('has_codes', jsonb_typeof(c.cfg->'codes') = 'array' and jsonb_array_length(c.cfg->'codes') > 0) end),
    'sold', plan_sold(c, adm),
    'classes', (select coalesce(jsonb_agg(t.j order by t.d, t.tm), '[]'::jsonb) from (
      select k.date d, k.time tm, jsonb_build_object(
        'id', k.id, 'date', k.date, 'time', k.time, 'type', k.type, 'instr', k.instr, 'level', k.level, 'cap', k.cap, 'extra', k.extra, 'for', k.for_profile,
        'guests', case when adm then (select coalesce(jsonb_agg(b.profile_id), '[]'::jsonb) from bookings b where b.class_id = k.id and b.status = 'booked' and b.guests > 0) end,
        'guest', (select b.guests > 0 from bookings b where b.class_id = k.id and b.profile_id = p.id),
        'booked', case when adm then (select coalesce(jsonb_agg(b.profile_id order by b.created_at), '[]'::jsonb) from bookings b where b.class_id = k.id and b.status = 'booked') end,
        'wait',   case when adm then (select coalesce(jsonb_agg(b.profile_id order by b.created_at), '[]'::jsonb) from bookings b where b.class_id = k.id and b.status = 'wait') end,
        'attended', case when adm then (select coalesce(jsonb_agg(b.profile_id), '[]'::jsonb) from bookings b where b.class_id = k.id and b.attended) end,
        'nb', seats(k.id),
        'nw', (select count(*) from bookings b where b.class_id = k.id and b.status = 'wait'),
        'mine', (select b.status from bookings b where b.class_id = k.id and b.profile_id = p.id),
        'fixed', (select b.src = 'fixed' from bookings b where b.class_id = k.id and b.profile_id = p.id),
        'pos', (select count(*) from bookings b where b.class_id = k.id and b.status = 'wait'
                 and b.created_at <= (select m.created_at from bookings m where m.class_id = k.id and m.profile_id = p.id and m.status = 'wait'))
      ) j from classes k where k.center_id = c.id and k.date between today_es() - 1 and start_day(c) + 28
             and (k.for_profile is null or adm or k.for_profile = p.id)) t),
    'clients', (select coalesce(jsonb_object_agg(x.id, lite_ficha(x.ficha) || jsonb_build_object('_credits', x.credits, '_tcredits', x.tcredits, '_family', x.family, '_cuenta', x.auth_id is not null, '_subs', x.subs)), '{}'::jsonb)
                from profiles x where x.center_id = c.id and x.role = 'socio' and (adm or x.id = p.id)),
    'messages', (select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'thread', m.thread, 'from_center', m.from_center, 'text', m.text, 'kind', m.kind, 'cat', m.cat, 'read', m.read, 'ts', ms(m.created_at)) order by m.created_at), '[]'::jsonb)
                 from messages m where m.center_id = c.id and (adm or m.thread = p.id) and m.created_at > now() - interval '120 days'),
    'notifs', (select coalesce(jsonb_agg(jsonb_build_object('id', n.id, 'text', n.text, 'read', n.read, 'ts', ms(n.created_at)) order by n.created_at desc), '[]'::jsonb)
               from (select * from notifs n where n.center_id = c.id and (case when adm then n.to_admin else n.profile_id = p.id end) order by n.created_at desc limit 80) n),
    'payments', (select coalesce(jsonb_agg(jsonb_build_object('id', y.id, 'uid', y.profile_id, 'concept', y.concept, 'amount', y.amount, 'method', y.method, 'ts', ms(y.created_at))), '[]'::jsonb)
                 from payments y where y.center_id = c.id and (adm or y.profile_id = p.id)),
    'access', case when adm then (select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'uid', a.profile_id, 'ok', a.ok, 'title', a.title, 'manual', a.manual, 'ts', ms(a.created_at)) order by a.created_at desc), '[]'::jsonb)
                 from access_logs a where a.center_id = c.id and a.created_at > now() - interval '2 days') else '[]'::jsonb end
  );
end $$;

-- ---------- reservas ----------
-- Pasa a los de la lista de espera mientras haya plaza. Sin clases en el bono, la plaza pasa al siguiente.
create or replace function promote(p_class uuid) returns void
language plpgsql security definer set search_path = public as $$
declare k classes; nb int; w bookings; src text; unit text; i int := 0;
begin
  select * into k from classes where id = p_class;
  select coalesce(cfg->>'unit', 'clase') into unit from centers where id = k.center_id;
  loop
    nb := seats(k.id);
    exit when nb >= k.cap;
    select * into w from bookings where class_id = k.id and status = 'wait' order by created_at limit 1;
    exit when not found;
    src := take_credit(w.profile_id, k.id);
    if src is not null then
      update bookings set status = 'booked', src = promote.src where class_id = k.id and profile_id = w.profile_id;
      perform notify_user(k.center_id, w.profile_id, 'Se ha liberado una plaza y ya la tienes: ' || class_label(k) || case when src = 'recov' then '. Has usado una clase recuperable.' else '. Se ha descontado 1 ' || unit || ' de tu bono.' end);
    else
      delete from bookings where class_id = k.id and profile_id = w.profile_id;
      perform notify_user(k.center_id, w.profile_id, 'Se liberó una plaza en ' || class_label(k) || ', pero no te quedaban ' || unit || 's en el bono y pasó a la siguiente persona.');
    end if;
  end loop;
  for w in select * from bookings where class_id = k.id and status = 'wait' order by created_at loop
    i := i + 1;
    perform notify_user(k.center_id, w.profile_id, 'Subes al puesto ' || i || '.º de la lista de espera de ' || class_label(k) || '.');
  end loop;
end $$;

-- p_guest: reserva para 2 (el socio y un acompañante sin cuenta) en una sesión dúo o en pareja. Ocupa 2 plazas y gasta 2 clases.
drop function if exists book_class(uuid);
create or replace function book_class(p_class uuid, p_guest boolean default false) returns text
language plpgsql security definer set search_path = public as $$
declare p profiles; k classes; nb int; nw int; waitmax int; n int := case when p_guest then 2 else 1 end;
begin
  p := me_profile();
  if p.id is null then raise exception 'NO_SESSION'; end if;
  select * into k from classes where id = p_class and center_id = p.center_id for update;
  if not found or (k.for_profile is not null and k.for_profile <> p.id) then raise exception 'NOT_FOUND'; end if;
  if k.starts_at <= now() then raise exception 'STARTED'; end if;
  if exists (select 1 from bookings where class_id = k.id and profile_id = p.id) then raise exception 'ALREADY'; end if;
  if p_guest and k.type !~* '(d[uú]o|pareja)' then raise exception 'NO_GUEST'; end if;
  select coalesce((cfg->>'wait')::int, 2) into waitmax from centers where id = p.center_id;
  perform 1 from profiles where id = p.id for update;
  if not has_credit(p.id, k.id, n) then raise exception 'NO_CREDITS'; end if;
  nb := seats(k.id);
  select count(*) into nw from bookings where class_id = k.id and status = 'wait';
  if nb + n <= k.cap then
    insert into bookings (class_id, profile_id, status, src, guests) values (k.id, p.id, 'booked', take_credit(p.id, k.id, n), n - 1);
    return 'booked';
  elsif p_guest then raise exception 'FULL';
  elsif nw < waitmax then
    insert into bookings (class_id, profile_id, status) values (k.id, p.id, 'wait');
    return 'wait:' || (nw + 1);
  end if;
  raise exception 'FULL';
end $$;

create or replace function cancel_booking(p_class uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p profiles; k classes; b bookings; hours int; refund boolean := false; exp date;
begin
  p := me_profile();
  if p.id is null then raise exception 'NO_SESSION'; end if;
  select * into k from classes where id = p_class and center_id = p.center_id for update;
  if not found then raise exception 'NOT_FOUND'; end if;
  select * into b from bookings where class_id = k.id and profile_id = p.id;
  if not found then return jsonb_build_object('refund', false); end if;
  delete from bookings where class_id = k.id and profile_id = p.id;
  if b.status = 'booked' then
    select coalesce((cfg->>'cancel')::int, 20) into hours from centers where id = p.center_id;
    refund := k.starts_at - now() >= make_interval(hours => hours);
    if refund then
      if b.src = 'fixed' then exp := give_recovery(p, k, false);
      else perform give_back(p.id, k, b); end if;
    end if;
    perform promote(k.id);
  end if;
  return jsonb_build_object('refund', refund and b.src <> 'fixed', 'fixed', b.src = 'fixed', 'guests', b.guests, 'recov', exp, 'recov_ok', refund and b.src = 'fixed' and exp is not null, 'late', b.status = 'booked' and not refund);
end $$;

-- ---------- pagos de prueba ----------
-- Bonos del centro: los de Ajustes (cfg.plans) o, si no hay, los de ejemplo.
create or replace function plan_of(c centers, p_plan text) returns jsonb
language sql stable set search_path = public as $$
  select x from jsonb_array_elements(case when jsonb_typeof(c.cfg->'plans') = 'array' then c.cfg->'plans' else
    '[{"id":"p1","name":"Clase suelta","classes":1,"price":15},{"id":"p4","name":"Bono 4","classes":4,"price":55},
      {"id":"p10","name":"Bono 10","classes":10,"price":120},{"id":"p20","name":"Bono 20","classes":20,"price":210},
      {"id":"m1","name":"Reformer 1 día","classes":0,"days":1,"price":45,"recurring":true},
      {"id":"m2","name":"Reformer 2 días","classes":0,"days":2,"price":80,"recurring":true}]'::jsonb end) x
  where x->>'id' = p_plan limit 1
$$;

-- Descuento (%) de un código promocional activo, o null si no existe, ha caducado, ya no le quedan usos
-- o no vale para ese bono. Opcionales en cada código: plan (solo para ese bono) y uses (usos máximos, p. ej. 1 en una tarjeta regalo).
drop function if exists code_pct(centers, text);
create or replace function code_pct(c centers, p_code text, p_plan text default null) returns int
language sql stable set search_path = public as $$
  select least(100, greatest(0, (x->>'pct')::int)) from jsonb_array_elements(case when jsonb_typeof(c.cfg->'codes') = 'array' then c.cfg->'codes' else '[]'::jsonb end) x
  where upper(x->>'code') = upper(trim(p_code)) and coalesce(x->>'on', 'true') <> 'false'
    and (nullif(x->>'until', '') is null or today_es() <= (x->>'until')::date)
    and (p_plan is null or nullif(x->>'plan', '') is null or x->>'plan' = p_plan)
    and (nullif(x->>'uses', '') is null or (select count(*) from payments y where y.center_id = c.id and y.code = upper(x->>'code')) < (x->>'uses')::int)
  limit 1
$$;

-- Comprueba un código antes de comprar: devuelve el descuento y, si solo vale para un bono, cuál.
drop function if exists check_code(text);
create or replace function check_code(p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p profiles; c centers; pct int; pl text;
begin
  p := me_profile();
  if p.id is null then raise exception 'NO_SESSION'; end if;
  select * into c from centers where id = p.center_id;
  pct := code_pct(c, p_code);
  if pct is null then raise exception 'BAD_CODE'; end if;
  select nullif(x->>'plan', '') into pl from jsonb_array_elements(case when jsonb_typeof(c.cfg->'codes') = 'array' then c.cfg->'codes' else '[]'::jsonb end) x
  where upper(x->>'code') = upper(trim(p_code)) limit 1;
  return jsonb_build_object('pct', pct, 'plan', pl);
end $$;

drop function if exists buy_plan(text, text);
drop function if exists buy_plan(text, text, text);
create or replace function buy_plan(p_plan text, p_method text, p_code text default null, p_slots jsonb default null) returns int
language plpgsql security definer set search_path = public as $$
declare p profiles; c centers; pl jsonb; n int; price numeric; pname text; rec boolean; pct int; code text; slots jsonb; ptype text;
begin
  p := me_profile();
  if p.id is null then raise exception 'NO_SESSION'; end if;
  select * into c from centers where id = p.center_id;
  pl := plan_of(c, p_plan);
  if pl is null or pl->>'on' = 'false' then raise exception 'NOT_FOUND'; end if;
  if nullif(pl->>'until', '') is not null and today_es() > (pl->>'until')::date then raise exception 'PLAN_ENDED'; end if;
  if nullif(pl->>'start', '') is not null and (now() at time zone 'Europe/Madrid') < (pl->>'start')::timestamp then raise exception 'PLAN_NOT_YET'; end if;
  if nullif(pl->>'limit', '') is not null then
    perform pg_advisory_xact_lock(hashtext(c.id || ':' || p_plan));
    if (select count(*) from payments y where y.center_id = c.id and y.plan_id = p_plan) >= (pl->>'limit')::int then raise exception 'SOLD_OUT'; end if;
  end if;
  n := (pl->>'classes')::int; price := (pl->>'price')::numeric; pname := pl->>'name';
  rec := coalesce((pl->>'recurring')::boolean, false);
  if rec then
    n := 0; slots := slots_check(c, pl, p_slots, p.id);
    if nullif(pl->>'intro', '') is not null then price := (pl->>'intro')::numeric; end if;
  end if;
  if nullif(trim(coalesce(p_code, '')), '') is not null then
    code := upper(trim(p_code));
    perform pg_advisory_xact_lock(hashtext(c.id || ':code:' || code));
    pct := code_pct(c, p_code, p_plan);
    if pct is null then raise exception 'BAD_CODE'; end if;
    price := round(price * (100 - pct) / 100.0, 2);
  end if;
  price := fam_price(c, p, price);
  ptype := case when not rec then nullif(pl->>'type', '') end;
  -- Con Stripe conectado, lo que cuesta dinero se paga en Stripe (stripe_checkout); aquí solo lo gratis (tarjeta regalo).
  if (not c.test_payments or stripe_on(c.id)) and price > 0 then raise exception 'PAYMENTS_OFF'; end if;
  -- Bono de una actividad concreta (p. ej. «Privada dúo»): sus clases van aparte y solo valen para esa actividad.
  update profiles set credits = credits + case when ptype is null then n else 0 end,
    tcredits = case when ptype is null then tcredits else jsonb_set(tcredits, array[ptype], to_jsonb(coalesce((tcredits->>ptype)::int, 0) + n)) end,
    subs = case when rec then jsonb_build_object('plan', p_plan, 'since', ms(now()), 'next', ms(now() + interval '1 month'), 'method', p_method,
                                                  'price', fam_price(c, p, (pl->>'price')::numeric), 'intro', fam_price(c, p, nullif(pl->>'intro', '')::numeric),
                                                  'days', plan_days(pl), 'slots', slots, 'classes', 0) else subs end
  where id = p.id returning case when ptype is null then credits else (tcredits->>ptype)::int end into n;
  if rec then perform fixed_book(p.id); end if;
  insert into payments (center_id, profile_id, concept, amount, method, plan_id, code)
  values (c.id, p.id, case when rec then pname || ' (primer mes)' else pname end || coalesce(' · código ' || code, '') || case when p.family and price > 0 then ' · descuento familiar' else '' end, price, p_method, p_plan, code);
  perform notify_user(c.id, p.id, 'Pago recibido: ' || pname || ' (' || price || ' €). ' ||
    case when rec then 'Tus clases fijas: ' || slots_text(slots) || '.' else 'Se han añadido clases a tu bono.' end);
  return n;
end $$;

-- ---------- escrituras sueltas de la app (mensajes, avisos, fichas, lecturas…) ----------
-- Devuelve los id nuevos en el mismo orden en que llegan.
create or replace function push(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles; adm boolean; x jsonb; uid uuid; ids_m jsonb := '[]'; ids_n jsonb := '[]'; ids_p jsonb := '[]'; ids_a jsonb := '[]'; nid bigint; k text;
begin
  me := me_profile();
  if me.id is null then raise exception 'NO_SESSION'; end if;
  adm := me.role = 'admin';

  for x in select * from jsonb_array_elements(coalesce(p->'msgs', '[]')) loop
    uid := (x->>'thread')::uuid;
    if adm then
      if not exists (select 1 from profiles where id = uid and center_id = me.center_id) then raise exception 'FORBIDDEN'; end if;
    elsif uid <> me.id or (x->>'from_center')::boolean then raise exception 'FORBIDDEN'; end if;
    insert into messages (center_id, thread, from_center, text, kind, cat)
    values (me.center_id, uid, adm and (x->>'from_center')::boolean, left(x->>'text', 4000), coalesce(x->>'kind', 'chat'), x->>'cat')
    returning id into nid;
    ids_m := ids_m || to_jsonb(nid);
  end loop;

  for x in select * from jsonb_array_elements(coalesce(p->'notifs', '[]')) loop
    if x->>'uid' = 'admin' then
      insert into notifs (center_id, to_admin, text) values (me.center_id, true, left(x->>'text', 1000)) returning id into nid;
    else
      uid := (x->>'uid')::uuid;
      if not (uid = me.id or (adm and exists (select 1 from profiles where id = uid and center_id = me.center_id))) then raise exception 'FORBIDDEN'; end if;
      insert into notifs (center_id, profile_id, text) values (me.center_id, uid, left(x->>'text', 1000)) returning id into nid;
    end if;
    ids_n := ids_n || to_jsonb(nid);
  end loop;

  -- Pedidos de la tienda (pago de prueba o en recepción). No suman clases.
  for x in select * from jsonb_array_elements(coalesce(p->'payments', '[]')) loop
    insert into payments (center_id, profile_id, concept, amount, method)
    values (me.center_id, me.id, left(x->>'concept', 200), (x->>'amount')::numeric, left(coalesce(x->>'method', ''), 100))
    returning id into nid;
    ids_p := ids_p || to_jsonb(nid);
  end loop;

  if adm then
    for x in select * from jsonb_array_elements(coalesce(p->'access', '[]')) loop
      insert into access_logs (center_id, profile_id, ok, title, manual)
      values (me.center_id, nullif(x->>'uid', '')::uuid, (x->>'ok')::boolean, left(x->>'title', 300), coalesce((x->>'manual')::boolean, false))
      returning id into nid;
      ids_a := ids_a || to_jsonb(nid);
    end loop;
    for x in select * from jsonb_array_elements(coalesce(p->'attended', '[]')) loop
      update bookings b set attended = true from classes k
       where b.class_id = (x->>'cls')::uuid and b.profile_id = (x->>'uid')::uuid and k.id = b.class_id and k.center_id = me.center_id;
    end loop;
  end if;

  update messages set read = true where id in (select (v #>> '{}')::bigint from jsonb_array_elements(coalesce(p->'read_msgs', '[]')) v)
    and center_id = me.center_id and (case when adm then not from_center else thread = me.id and from_center end);
  update notifs set read = true where id in (select (v #>> '{}')::bigint from jsonb_array_elements(coalesce(p->'read_notifs', '[]')) v)
    and center_id = me.center_id and (case when adm then to_admin else profile_id = me.id end);

  -- Fichas: cada socio la suya; recepción, las de su centro.
  for k, x in select * from jsonb_each(coalesce(p->'fichas', '{}')) loop
    uid := k::uuid;
    if not (uid = me.id or adm) then raise exception 'FORBIDDEN'; end if;
    -- "@huella" en foto o firma = sin cambios: se conserva la guardada
    update profiles set ficha = (x - '_credits' - '_cuenta' - '_subs')
        || case when left(x->>'foto', 1) = '@' then jsonb_build_object('foto', ficha->'foto') else '{}'::jsonb end
        || case when left(x->>'firma', 1) = '@' then jsonb_build_object('firma', ficha->'firma') else '{}'::jsonb end,
      email = case when x ? 'email' then lower(coalesce(x->>'email', '')) else email end
     where id = uid and center_id = me.center_id and role = 'socio';
  end loop;

  if p ? 'wallet' then update profiles set wallet = p->'wallet' where id = me.id; end if;
  -- Las cuotas de Stripe solo las cambia el servidor.
  if p ? 'subs' and nullif(me.subs->>'stripe', '') is null then update profiles set subs = case when jsonb_typeof(p->'subs') = 'null' then null else p->'subs' - 'stripe' end where id = me.id; end if;
  -- …salvo la marca de «baja solicitada», que pone el propio socio.
  if p ? 'subs' and nullif(me.subs->>'stripe', '') is not null and (p->'subs'->>'askedBaja') ~ '^\d+$' then
    update profiles set subs = subs || jsonb_build_object('askedBaja', (p->'subs'->>'askedBaja')::bigint) where id = me.id;
  end if;

  return jsonb_build_object('msgs', ids_m, 'notifs', ids_n, 'payments', ids_p, 'access', ids_a);
end $$;

-- ---------- solo recepción ----------
create or replace function require_admin() returns profiles
language plpgsql stable security definer set search_path = public as $$
declare p profiles;
begin
  p := me_profile();
  if p.id is null or p.role <> 'admin' then raise exception 'FORBIDDEN'; end if;
  return p;
end $$;

-- Alta en recepción: crea la ficha sin cuenta; cuando el cliente se registre con ese email, se enlaza.
create or replace function admin_create_client(p_ficha jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare a profiles; pid uuid;
begin
  a := require_admin();
  insert into profiles (center_id, email, ficha) values (a.center_id, lower(coalesce(p_ficha->>'email', '')), p_ficha) returning id into pid;
  return pid;
end $$;

-- p_type: bono de una actividad concreta (p. ej. «Privada dúo»): las clases van a ese bono.
drop function if exists admin_add_credits(uuid, int, numeric, text, text);
create or replace function admin_add_credits(p_uid uuid, p_n int, p_amount numeric, p_method text, p_concept text, p_type text default null) returns int
language plpgsql security definer set search_path = public as $$
declare a profiles; n int;
begin
  a := require_admin();
  if nullif(p_type, '') is not null then
    update profiles set tcredits = jsonb_set(tcredits, array[p_type], to_jsonb(greatest(0, coalesce((tcredits->>p_type)::int, 0) + p_n)))
     where id = p_uid and center_id = a.center_id returning (tcredits->>p_type)::int into n;
  else
    update profiles set credits = greatest(0, credits + p_n) where id = p_uid and center_id = a.center_id returning credits into n;
  end if;
  if n is null then raise exception 'NOT_FOUND'; end if;
  if p_amount > 0 then insert into payments (center_id, profile_id, concept, amount, method) values (a.center_id, p_uid, p_concept, p_amount, p_method); end if;
  if p_n > 0 then perform notify_user(a.center_id, p_uid, 'Recepción ha añadido ' || p_n || ' a tu bono' || coalesce(' de ' || nullif(p_type, ''), '') || '. Ya tienes ' || n || '.'); end if;
  return n;
end $$;

-- Baja y anonimización: cancela sus reservas (pasando la plaza a la lista de espera), borra mensajes y avisos
-- y desvincula la cuenta. La ficha anonimizada la guarda la app con push().
create or replace function admin_baja(p_uid uuid) returns void
language plpgsql security definer set search_path = public as $$
declare a profiles; b record;
begin
  a := require_admin();
  if not exists (select 1 from profiles where id = p_uid and center_id = a.center_id and role = 'socio') then raise exception 'NOT_FOUND'; end if;
  -- Si tiene cuota en Stripe, se cancela ya para que no se le vuelva a cobrar.
  if exists (select 1 from profiles where id = p_uid and nullif(subs->>'stripe', '') is not null) then
    begin perform stripe_api(a.center_id, 'DELETE', 'subscriptions/' || (select subs->>'stripe' from profiles where id = p_uid));
    exception when others then
      insert into notifs (center_id, to_admin, text) values (a.center_id, true, 'No se ha podido cancelar en Stripe la cuota de un cliente dado de baja. Cancélala a mano en Stripe → Suscripciones.');
    end;
  end if;
  for b in select bk.class_id, bk.status from bookings bk join classes k on k.id = bk.class_id where bk.profile_id = p_uid and k.starts_at > now() loop
    delete from bookings where class_id = b.class_id and profile_id = p_uid;
    if b.status = 'booked' then perform promote(b.class_id); end if;
  end loop;
  delete from messages where thread = p_uid;
  delete from notifs where profile_id = p_uid;
  update profiles set auth_id = null, email = '', credits = 0, tcredits = '{}', family = false, wallet = '{"cards":[],"iban":null}', subs = null where id = p_uid;
end $$;

-- Ajustes del centro y plantilla semanal. Las clases futuras sin reservas se regeneran; a las demás se les ajusta el cupo.
create or replace function save_config(p_name text, p_cfg jsonb, p_week jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare a profiles;
begin
  a := require_admin();
  -- Las tarjetas regalo compradas en la app mientras recepción tenía Ajustes abierto no se pierden al guardar.
  update centers set name = coalesce(nullif(p_name, ''), name), week = p_week,
    cfg = case when jsonb_typeof(p_cfg->'codes') = 'array' then jsonb_set(p_cfg, '{codes}', (p_cfg->'codes') || coalesce((
            select jsonb_agg(o) from jsonb_array_elements(case when jsonb_typeof(cfg->'codes') = 'array' then cfg->'codes' else '[]'::jsonb end) o
            where o ? 'bought' and not exists (select 1 from jsonb_array_elements(p_cfg->'codes') n where upper(n->>'code') = upper(o->>'code'))), '[]'::jsonb))
          else p_cfg end
  where id = a.center_id;
  delete from classes k where k.center_id = a.center_id and k.starts_at > now() and not k.extra
    and not exists (select 1 from bookings b where b.class_id = k.id);
  perform ensure_classes(a.center_id);
  update classes k set cap = coalesce((select (e->>4)::int from jsonb_array_elements(p_week -> (extract(dow from k.date)::int)::text) e
                                        where e->>0 = k.time and e->>1 = k.type limit 1), k.cap)
   where k.center_id = a.center_id and k.starts_at > now() and not k.extra;
end $$;

-- ---------- estadísticas, historial y premios ----------
-- Clases hechas = reservas confirmadas de clases que ya han empezado (con o sin lectura del QR en la entrada).
create or replace function done_count(p_profile uuid, p_from timestamptz, p_to timestamptz) returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from bookings b join classes k on k.id = b.class_id
   where b.profile_id = p_profile and b.status = 'booked' and k.starts_at < least(now(), p_to) and k.starts_at >= p_from
$$;

-- Da los premios que la persona ya ha ganado y aún no tiene. Las clases de regalo se suman al bono al momento.
create or replace function award_rewards(p_profile uuid) returns void
language plpgsql security definer set search_path = public as $$
declare p profiles; c centers; g jsonb; per text; f timestamptz; t timestamptz; n int; nid bigint; cr int; lbl text;
begin
  select * into p from profiles where id = p_profile;
  if p.id is null or p.role <> 'socio' then return; end if;
  select * into c from centers where id = p.center_id;
  for g in select * from jsonb_array_elements(case when jsonb_typeof(c.cfg->'rewards') = 'array' then c.cfg->'rewards' else '[]'::jsonb end) loop
    continue when coalesce((g->>'on')::boolean, true) = false or coalesce((g->>'n')::int, 0) < 1 or coalesce(g->>'id', '') = '';
    if g->>'period' = 'mes' then
      per := to_char(now() at time zone 'Europe/Madrid', 'YYYY-MM');
      f := date_trunc('month', now() at time zone 'Europe/Madrid') at time zone 'Europe/Madrid'; t := now();
    else
      per := 'total'; f := '-infinity'; t := now();
    end if;
    n := done_count(p.id, f, t);
    continue when n < (g->>'n')::int;
    cr := greatest(coalesce((g->>'credits')::int, 0), 0);
    lbl := left(coalesce(nullif(g->>'name', ''), 'Premio'), 120);
    insert into rewards_won (center_id, profile_id, goal_id, period, label, credits, delivered)
    values (p.center_id, p.id, g->>'id', per, lbl, cr, coalesce(nullif(g->>'gift', ''), '') = '')
    on conflict (profile_id, goal_id, period) do nothing returning id into nid;
    continue when nid is null;
    if cr > 0 then update profiles set credits = credits + cr where id = p.id; end if;
    perform notify_user(p.center_id, p.id, '¡Premio conseguido! ' || lbl || ': ' ||
      concat_ws(' y ', case when cr > 0 then cr || case when cr = 1 then ' clase de regalo ya en tu bono' else ' clases de regalo ya en tu bono' end end,
                       case when coalesce(g->>'gift', '') <> '' then left(g->>'gift', 120) || ' (recógelo en recepción)' end) || '.');
    if coalesce(g->>'gift', '') <> '' then
      insert into notifs (center_id, to_admin, text) values (p.center_id, true,
        'Premio para ' || trim(coalesce(p.ficha->>'nombre', '') || ' ' || coalesce(p.ficha->>'apellidos', '')) || ': entregar ' || left(g->>'gift', 120) || '.');
    end if;
  end loop;
end $$;

-- Progreso de cada objetivo para la persona (lo que ve en la app).
create or replace function reward_progress(p profiles) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', g->>'id', 'name', g->>'name', 'n', (g->>'n')::int, 'period', coalesce(g->>'period', 'total'),
    'credits', coalesce((g->>'credits')::int, 0), 'gift', coalesce(g->>'gift', ''),
    'done', case when g->>'period' = 'mes' then done_count(p.id, date_trunc('month', now() at time zone 'Europe/Madrid') at time zone 'Europe/Madrid', now())
                 else done_count(p.id, '-infinity', now()) end,
    'won', exists (select 1 from rewards_won w where w.profile_id = p.id and w.goal_id = g->>'id'
                   and w.period = case when g->>'period' = 'mes' then to_char(now() at time zone 'Europe/Madrid', 'YYYY-MM') else 'total' end))), '[]'::jsonb)
  from centers c, jsonb_array_elements(case when jsonb_typeof(c.cfg->'rewards') = 'array' then c.cfg->'rewards' else '[]'::jsonb end) g
  where c.id = p.center_id and coalesce((g->>'on')::boolean, true) and coalesce((g->>'n')::int, 0) > 0
$$;

-- Historial de clases de una persona: la propia, o cualquiera del centro para recepción.
create or replace function client_history(p_uid uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare me profiles; t profiles;
begin
  me := me_profile();
  select * into t from profiles where id = p_uid;
  if me.id is null or t.id is null or t.center_id <> me.center_id or not (me.role = 'admin' or me.id = t.id) then raise exception 'FORBIDDEN'; end if;
  return jsonb_build_object(
    'classes', (select coalesce(jsonb_agg(jsonb_build_object('date', k.date, 'time', k.time, 'type', k.type, 'instr', k.instr, 'attended', b.attended) order by k.starts_at desc), '[]'::jsonb)
                from bookings b join classes k on k.id = b.class_id where b.profile_id = t.id and b.status = 'booked' and k.starts_at < now()),
    'rewards', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'label', w.label, 'credits', w.credits, 'delivered', w.delivered, 'period', w.period, 'ts', ms(w.created_at)) order by w.created_at desc), '[]'::jsonb)
                from rewards_won w where w.profile_id = t.id));
end $$;

-- Estadísticas del centro para recepción. p_months: cuántos meses hacia atrás.
create or replace function admin_stats(p_months int default 6) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a profiles; f date; x uuid;
begin
  a := require_admin();
  for x in select id from profiles where center_id = a.center_id and role = 'socio' loop perform award_rewards(x); end loop;
  f := (date_trunc('month', today_es()) - make_interval(months => greatest(least(coalesce(p_months, 6), 24), 1) - 1))::date;
  return jsonb_build_object(
    'from', f,
    -- una fila por clase pasada: fecha, hora, actividad, monitor, cupo, reservas y entradas leídas
    'classes', (select coalesce(jsonb_agg(jsonb_build_array(k.date, k.time, k.type, k.instr, k.cap,
                  (select count(*) from bookings b where b.class_id = k.id and b.status = 'booked'),
                  (select count(*) from bookings b where b.class_id = k.id and b.attended)) order by k.starts_at), '[]'::jsonb)
                from classes k where k.center_id = a.center_id and k.date >= f and k.starts_at < now()),
    -- por cliente: clases hechas en total, entradas leídas, primera, última y clases por mes
    'clients', (select coalesce(jsonb_object_agg(s.pid, jsonb_build_array(s.total, s.att, s.first, s.last,
                  (select jsonb_object_agg(mm.m, mm.n) from (select to_char(k2.date, 'YYYY-MM') m, count(*) n from bookings b2 join classes k2 on k2.id = b2.class_id
                    where b2.profile_id = s.pid and b2.status = 'booked' and k2.starts_at < now() group by 1) mm))), '{}'::jsonb) from (
                  select b.profile_id pid, count(*) total, count(*) filter (where b.attended) att, min(k.date) first, max(k.date) last
                  from bookings b join classes k on k.id = b.class_id
                  where k.center_id = a.center_id and b.status = 'booked' and k.starts_at < now() group by b.profile_id) s),
    'signups', (select coalesce(jsonb_agg(to_char(p.created_at at time zone 'Europe/Madrid', 'YYYY-MM-DD')), '[]'::jsonb)
                from profiles p where p.center_id = a.center_id and p.role = 'socio' and p.created_at >= f),
    -- cobros: fecha, importe, ¿tienda?, concepto, forma de pago, cliente
    'payments', (select coalesce(jsonb_agg(jsonb_build_array(to_char(y.created_at at time zone 'Europe/Madrid', 'YYYY-MM-DD'), y.amount, y.concept like 'Tienda%', y.concept, y.method, y.profile_id) order by y.created_at), '[]'::jsonb)
                 from payments y where y.center_id = a.center_id and y.created_at >= f),
    'expenses', (select coalesce(jsonb_agg(jsonb_build_array(e.id, e.date, e.concept, e.category, e.amount) order by e.date, e.id), '[]'::jsonb)
                 from expenses e where e.center_id = a.center_id and e.date >= f),
    'rewards', (select coalesce(jsonb_agg(jsonb_build_object('id', w.id, 'uid', w.profile_id, 'label', w.label, 'credits', w.credits, 'delivered', w.delivered, 'ts', ms(w.created_at)) order by w.created_at desc), '[]'::jsonb)
                from rewards_won w where w.center_id = a.center_id and w.created_at >= f));
end $$;

create or replace function admin_reward_delivered(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
declare a profiles;
begin
  a := require_admin();
  update rewards_won set delivered = true where id = p_id and center_id = a.center_id;
end $$;

create or replace function admin_expense(p_date date, p_concept text, p_category text, p_amount numeric) returns bigint
language plpgsql security definer set search_path = public as $$
declare a profiles; nid bigint;
begin
  a := require_admin();
  if coalesce(trim(p_concept), '') = '' or p_amount is null or p_amount < 0 or p_date is null then raise exception 'BAD_EXPENSE'; end if;
  insert into expenses (center_id, date, concept, category, amount, created_by)
  values (a.center_id, p_date, left(trim(p_concept), 200), left(coalesce(nullif(trim(p_category), ''), 'Otros'), 60), round(p_amount, 2), a.id) returning id into nid;
  return nid;
end $$;

-- Cobro apuntado a mano en recepción (venta en mostrador, clase suelta en efectivo…). No suma clases.
create or replace function admin_income(p_date date, p_concept text, p_amount numeric, p_method text) returns bigint
language plpgsql security definer set search_path = public as $$
declare a profiles; nid bigint;
begin
  a := require_admin();
  if coalesce(trim(p_concept), '') = '' or p_amount is null or p_amount <= 0 or p_date is null or p_date > today_es() then raise exception 'BAD_INCOME'; end if;
  insert into payments (center_id, profile_id, concept, amount, method, created_at)
  values (a.center_id, null, left(trim(p_concept), 200), round(p_amount, 2), left(coalesce(p_method, ''), 100),
          case when p_date = today_es() then now() else (p_date + time '12:00') at time zone 'Europe/Madrid' end) returning id into nid;
  return nid;
end $$;

create or replace function admin_expense_del(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
declare a profiles;
begin
  a := require_admin();
  delete from expenses where id = p_id and center_id = a.center_id;
end $$;

-- Pedido de la tienda: el precio lo pone el servidor a partir de cfg.products (no se fía del que manda la app).
create or replace function shop_order(p_items jsonb, p_method text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles; c centers;
begin
  me := me_profile();
  if me.id is null then raise exception 'FORBIDDEN'; end if;
  select * into c from centers where id = me.center_id;
  -- Con Stripe conectado, aquí solo entran los pedidos que se pagan en recepción.
  if stripe_on(c.id) and coalesce(p_method, '') not like 'En recepción%' then raise exception 'PAYMENTS_OFF'; end if;
  return shop_place(me, shop_lines(c, p_items), p_method);
end $$;

create or replace function admin_order_status(p_id bigint, p_status text) returns void
language plpgsql security definer set search_path = public as $$
declare a profiles; o orders;
begin
  a := require_admin();
  if p_status not in ('pendiente','listo','entregado','cancelado') then raise exception 'BAD_STATUS'; end if;
  update orders set status = p_status where id = p_id and center_id = a.center_id returning * into o;
  if o.id is null then raise exception 'NOT_FOUND'; end if;
  if p_status = 'listo' and o.profile_id is not null then perform notify_user(o.center_id, o.profile_id, 'Tu pedido ya está listo. Recógelo en recepción.'); end if;
end $$;

-- Fotos de la tienda: bucket público; solo recepción sube o borra en la carpeta de su centro.
create or replace function tienda_access(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles p where p.auth_id = auth.uid() and p.role = 'admin' and split_part(p_name, '/', 1) = p.center_id)
$$;

-- Página pública (QR de la pegatina): nombre, horario, tarifas, prueba gratis, apertura y contacto. Sin datos de clientes ni códigos.
create or replace function public_info(p_center text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('name', c.name, 'week', c.week,
    'cfg', jsonb_strip_nulls(jsonb_build_object('sector', c.cfg->'sector', 'unit', c.cfg->'unit', 'cap', c.cfg->'cap', 'staff', c.cfg->'staff', 'plans', c.cfg->'plans',
                                                 'trial', c.cfg->'trial', 'open', c.cfg->'open', 'contact', c.cfg->'contact')),
    'sold', plan_sold(c, false))
  from centers c where c.id = p_center
$$;

-- Número de cambios del centro (la app lo consulta cada 20 s).
create or replace function my_rev() returns bigint
language plpgsql stable security definer set search_path = public as $$
declare p profiles;
begin
  p := me_profile();
  if p.id is null then return -1; end if;
  return coalesce((select r.rev from center_rev r where r.center_id = p.center_id), 0);
end $$;

-- Foto y firma completas de las fichas indicadas (las propias o, para recepción, las del centro).
create or replace function client_media(p_ids uuid[]) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare p profiles;
begin
  p := me_profile();
  if p.id is null then raise exception 'NO_SESSION'; end if;
  return (select coalesce(jsonb_object_agg(x.id, jsonb_build_object('foto', x.ficha->'foto', 'firma', x.ficha->'firma')), '{}'::jsonb)
          from profiles x where x.id = any(p_ids) and x.center_id = p.center_id and (p.role = 'admin' or x.id = p.id));
end $$;

-- ---------- fichajes ----------
create or replace function clock(p_kind text, p_lat double precision, p_lng double precision, p_acc real) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p profiles; last text; e clock_events;
begin
  p := me_profile();
  if p.id is null then raise exception 'NO_SESSION'; end if;
  if p.role not in ('staff', 'admin') then raise exception 'FORBIDDEN'; end if;
  perform pg_advisory_xact_lock(hashtext(p.id::text));
  select k.kind into last from clock_events k where k.profile_id = p.id and k.at > now() - interval '20 hours' order by k.at desc, k.id desc limit 1;
  last := coalesce(last, 'out');
  if not ((p_kind = 'in' and last = 'out') or (p_kind = 'pause' and last in ('in','resume')) or (p_kind = 'resume' and last = 'pause')
          or (p_kind = 'out' and last in ('in','resume','pause'))) then raise exception 'CLOCK_STATE'; end if;
  insert into clock_events (center_id, profile_id, kind, lat, lng, acc, created_by)
  values (p.center_id, p.id, p_kind, p_lat, p_lng, p_acc, p.id) returning * into e;
  return jsonb_build_object('id', e.id, 'at', ms(e.at));
end $$;

-- Fichajes de un mes ('2026-11'): cada monitor los suyos; recepción, los de todo el equipo (o de una persona).
create or replace function clock_month(p_month text, p_uid uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare p profiles; d0 timestamptz; d1 timestamptz;
begin
  p := me_profile();
  if p.id is null then raise exception 'NO_SESSION'; end if;
  d0 := (p_month || '-01')::date::timestamp at time zone 'Europe/Madrid';
  d1 := ((p_month || '-01')::date + interval '1 month')::timestamp at time zone 'Europe/Madrid';
  return (select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'uid', e.profile_id, 'kind', e.kind, 'at', ms(e.at), 'lat', e.lat, 'lng', e.lng, 'acc', e.acc,
            'manual', e.manual, 'note', e.note) order by e.at, e.id), '[]'::jsonb)
          from clock_events e where e.center_id = p.center_id and e.at >= d0 and e.at < d1
            and (case when p.role = 'admin' then (p_uid is null or e.profile_id = p_uid) else e.profile_id = p.id end));
end $$;

-- Recepción añade un fichaje olvidado (queda marcado como manual, con motivo y quién lo hizo).
create or replace function admin_clock_add(p_uid uuid, p_kind text, p_at timestamptz, p_note text) returns void
language plpgsql security definer set search_path = public as $$
declare a profiles;
begin
  a := require_admin();
  if p_kind not in ('in','pause','resume','out') then raise exception 'NOT_FOUND'; end if;
  if nullif(trim(coalesce(p_note, '')), '') is null then raise exception 'NOTE_REQUIRED'; end if;
  if p_at > now() + interval '5 minutes' then raise exception 'FUTURE'; end if;
  if not exists (select 1 from profiles where id = p_uid and center_id = a.center_id and (role in ('staff','admin'))) then raise exception 'NOT_FOUND'; end if;
  insert into clock_events (center_id, profile_id, kind, at, manual, note, created_by) values (a.center_id, p_uid, p_kind, p_at, true, left(p_note, 500), a.id);
end $$;

-- Recepción da (o quita, con p_key vacío) acceso para fichar a un email. Si esa persona aún no tiene cuenta, la crea al registrarse.
create or replace function admin_set_staff(p_email text, p_key text) returns uuid
language plpgsql security definer set search_path = public as $$
declare a profiles; e text := lower(trim(coalesce(p_email, ''))); pid uuid; r text;
begin
  a := require_admin();
  if nullif(p_key, '') is null then
    update profiles set role = case when role = 'staff' then 'socio' else role end, staff_key = null where center_id = a.center_id and lower(email) = e;
    return null;
  end if;
  if e !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then raise exception 'BAD_EMAIL'; end if;
  update profiles set staff_key = null, role = case when role = 'staff' then 'socio' else role end
   where center_id = a.center_id and staff_key = p_key and lower(email) <> e;
  select id, role into pid, r from profiles where center_id = a.center_id and lower(email) = e;
  if pid is null then
    insert into profiles (center_id, email, role, staff_key, ficha) values (a.center_id, e, 'staff', p_key, jsonb_build_object('email', e, 'alta', ms(now()), 'origen', 'Equipo'))
    returning id into pid;
  else
    update profiles set staff_key = p_key, role = case when r = 'admin' then 'admin' else 'staff' end where id = pid;
  end if;
  return pid;
end $$;

-- ---------- ficha y documentos del equipo ----------
-- Recepción edita todo; cada trabajador solo sus datos personales (no puesto, contrato, alta, jornada ni notas internas).
create or replace function save_worker(p_uid uuid, p_data jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare me profiles;
begin
  me := me_profile();
  if me.id is null then raise exception 'NO_SESSION'; end if;
  if me.role = 'admin' then
    if not exists (select 1 from profiles where id = p_uid and center_id = me.center_id and (role = 'staff' or staff_key is not null)) then raise exception 'NOT_FOUND'; end if;
    update profiles set worker = p_data where id = p_uid;
  elsif me.role = 'staff' and me.id = p_uid then
    update profiles set worker = (p_data - array['puesto','contrato','alta','jornada','notas'])
      || jsonb_strip_nulls(jsonb_build_object('puesto', worker->'puesto', 'contrato', worker->'contrato', 'alta', worker->'alta', 'jornada', worker->'jornada', 'notas', worker->'notas'))
     where id = me.id;
  else raise exception 'FORBIDDEN'; end if;
end $$;

-- Archivos del equipo en Supabase Storage (carpeta privada «equipo»): centro/trabajador/carpeta/archivo.
-- Recepción puede todo en su centro; cada trabajador solo ve lo suyo y solo sube o borra en «personal».
create or replace function equipo_access(p_name text, p_write boolean) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare me profiles; parts text[] := string_to_array(p_name, '/'); target uuid;
begin
  me := me_profile();
  if me.id is null or coalesce(array_length(parts, 1), 0) < 4 or parts[1] <> me.center_id then return false; end if;
  if parts[3] not in ('contratos', 'nominas', 'personal') then return false; end if;
  begin target := parts[2]::uuid; exception when others then return false; end;
  if not exists (select 1 from profiles where id = target and center_id = me.center_id and (role = 'staff' or staff_key is not null)) then return false; end if;
  if me.role = 'admin' then return true; end if;
  return target = me.id and (not p_write or parts[3] = 'personal');
end $$;

do $$ begin
  if exists (select 1 from information_schema.schemata where schema_name = 'storage') then
    execute $q$insert into storage.buckets (id, name, public, file_size_limit) values ('equipo', 'equipo', false, 10485760) on conflict (id) do nothing$q$;
    execute 'drop policy if exists "equipo leer" on storage.objects';
    execute 'drop policy if exists "equipo subir" on storage.objects';
    execute 'drop policy if exists "equipo borrar" on storage.objects';
    execute $q$create policy "equipo leer" on storage.objects for select to authenticated using (bucket_id = 'equipo' and public.equipo_access(name, false))$q$;
    execute $q$create policy "equipo subir" on storage.objects for insert to authenticated with check (bucket_id = 'equipo' and public.equipo_access(name, true))$q$;
    execute $q$create policy "equipo borrar" on storage.objects for delete to authenticated using (bucket_id = 'equipo' and public.equipo_access(name, true))$q$;
    execute $q$insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('tienda', 'tienda', true, 2097152, array['image/jpeg','image/png','image/webp']) on conflict (id) do nothing$q$;
    execute 'drop policy if exists "tienda leer" on storage.objects';
    execute $q$create policy "tienda leer" on storage.objects for select using (bucket_id = 'tienda')$q$;
    execute 'drop policy if exists "tienda subir" on storage.objects';
    execute 'drop policy if exists "tienda borrar" on storage.objects';
    execute $q$create policy "tienda subir" on storage.objects for insert to authenticated with check (bucket_id = 'tienda' and public.tienda_access(name))$q$;
    execute $q$create policy "tienda borrar" on storage.objects for delete to authenticated using (bucket_id = 'tienda' and public.tienda_access(name))$q$;
  end if;
end $$;

-- ---------- recordatorio de clases el día anterior (aviso en la app + correo) ----------
-- Cada hora (minuto 5) se mira si en Madrid ya es la hora elegida en Ajustes (cfg.remind.hour, 18 por defecto).
-- Si lo es, a cada reserva confirmada de mañana que aún no tenga recordatorio se le manda un aviso en la app y,
-- si el centro tiene configurado el correo (Brevo) y la persona no lo ha desactivado en Mi ficha, un correo.
-- Quien entra desde la lista de espera más tarde también lo recibe en la siguiente hora.
create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron with schema pg_catalog;

alter table bookings add column if not exists reminded boolean not null default false;

-- Correo de salida del centro. La clave de Brevo se guarda aquí y nunca se envía a la app.
create table if not exists mail_settings (
  center_id text primary key references centers(id) on delete cascade,
  api_key text not null default '',
  sender text not null default '',      -- remitente: un email de un dominio verificado en Brevo
  reply_to text not null default '',    -- a dónde llegan las respuestas
  updated_at timestamptz not null default now()
);
alter table mail_settings enable row level security;
revoke all on mail_settings from anon, authenticated;

-- Manda un correo con Brevo. Devuelve el id de la petición (la respuesta queda en net._http_response unas horas) o null si no hay correo configurado.
create or replace function send_mail(p_center text, p_to text, p_name text, p_subject text, p_html text, p_text text) returns bigint
language plpgsql security definer set search_path = public, extensions as $$
declare m mail_settings; c centers;
begin
  select * into m from mail_settings where center_id = p_center;
  if m.center_id is null or m.api_key = '' or m.sender = '' or coalesce(p_to, '') !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then return null; end if;
  select * into c from centers where id = p_center;
  return net.http_post(
    url := 'https://api.brevo.com/v3/smtp/email',
    headers := jsonb_build_object('api-key', m.api_key, 'content-type', 'application/json', 'accept', 'application/json'),
    body := jsonb_build_object(
      'sender', jsonb_build_object('name', c.name, 'email', m.sender),
      'to', jsonb_build_array(jsonb_build_object('email', p_to) || case when coalesce(p_name, '') <> '' then jsonb_build_object('name', p_name) else '{}'::jsonb end),
      'subject', p_subject, 'htmlContent', p_html, 'textContent', p_text)
      || case when m.reply_to <> '' then jsonb_build_object('replyTo', jsonb_build_object('email', m.reply_to)) else '{}'::jsonb end,
    timeout_milliseconds := 15000);
end $$;

-- Texto del recordatorio: «mañana, jueves 15/01, a las 10:00» y hasta cuándo se puede cancelar sin perder la clase.
create or replace function remind_texts(c centers, k classes, p_name text) returns jsonb
language plpgsql stable set search_path = public as $$
declare
  dias text[] := array['domingo','lunes','martes','miércoles','jueves','viernes','sábado'];
  unit text := coalesce(nullif(c.cfg->>'unit', ''), 'clase');
  dl timestamp := (k.starts_at - make_interval(hours => coalesce((c.cfg->>'cancel')::int, 12))) at time zone 'Europe/Madrid';
  cuando text := 'mañana, ' || dias[extract(dow from k.date)::int + 1] || ' ' || to_char(k.date, 'DD/MM') || ', a las ' || k.time;
  cancela text; dir text := nullif(trim(c.cfg->'contact'->>'dir'), ''); url text := nullif(c.cfg->>'url', '');
  hola text := case when coalesce(p_name, '') <> '' then 'Hola, ' || p_name || '. ' else 'Hola. ' end;
  esc_dir text; html text;
begin
  cancela := case when dl > (now() at time zone 'Europe/Madrid')
    then 'Si no puedes venir, cancélala en la app antes de las ' || to_char(dl, 'HH24:MI') ||
         case when dl::date = today_es() then ' de hoy' when dl::date = today_es() + 1 then ' de mañana' else ' del ' || to_char(dl, 'DD/MM') end ||
         ' y no perderás la ' || unit || '.'
    else 'Si al final no puedes venir, cancélala en la app para que la plaza pase a otra persona.' end;
  esc_dir := replace(replace(replace(coalesce(dir, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;');
  html := '<div style="font-family:Poppins,Helvetica,Arial,sans-serif;background:#F1ECE2;padding:28px 16px;color:#2B3527">'
    || '<div style="max-width:480px;margin:0 auto;background:#ffffff;border-radius:16px;padding:28px 26px">'
    || '<p style="margin:0 0 18px;font-size:20px;letter-spacing:.18em;color:#3E4C38;font-weight:600">' || upper(c.name) || '</p>'
    || '<p style="margin:0 0 14px;font-size:16px">' || replace(replace(hola, '<', ''), '>', '') || 'Te esperamos ' || cuando || ' en <b>' || k.type || '</b>.</p>'
    || case when dir is not null then '<p style="margin:0 0 14px;font-size:14px;color:#5b6656">' || esc_dir || '</p>' else '' end
    || '<p style="margin:0 0 22px;font-size:14px;color:#5b6656">' || cancela || '</p>'
    || case when url is not null then '<p style="margin:0 0 8px"><a href="' || url || '" style="display:inline-block;background:#3E4C38;color:#F1ECE2;text-decoration:none;padding:12px 22px;border-radius:999px;font-size:14px">Abrir la app</a></p>' else '' end
    || '</div><p style="max-width:480px;margin:14px auto 0;font-size:11.5px;color:#7a8172;text-align:center">Recibes este correo porque tienes una reserva. Puedes dejar de recibir recordatorios en la app, en Mi ficha → Avisos.</p></div>';
  return jsonb_build_object(
    'notif', 'Recordatorio: te esperamos ' || cuando || ' en ' || k.type || '. ' || cancela,
    'subject', 'Recordatorio: ' || k.type || ' ' || cuando,
    'text', hola || 'Te esperamos ' || cuando || ' en ' || k.type || '.' || case when dir is not null then E'\n' || dir else '' end || E'\n\n' || cancela || case when url is not null then E'\n\n' || url else '' end,
    'html', html);
end $$;

create or replace function send_reminders() returns int
language plpgsql security definer set search_path = public as $$
declare r record; c centers; k classes; t jsonb; n int := 0;
begin
  for r in
    select b.class_id, b.profile_id, p.ficha, coalesce(nullif(p.ficha->>'email', ''), p.email) as email
      from bookings b join classes kk on kk.id = b.class_id join centers cc on cc.id = kk.center_id join profiles p on p.id = b.profile_id
     where b.status = 'booked' and not b.reminded
       and kk.date = today_es() + 1 and kk.starts_at > now()
       and coalesce((cc.cfg->'remind'->>'on')::boolean, false)
       and extract(hour from now() at time zone 'Europe/Madrid') >= coalesce((cc.cfg->'remind'->>'hour')::int, 18)
  loop
    select * into k from classes where id = r.class_id;
    select * into c from centers where id = k.center_id;
    t := remind_texts(c, k, r.ficha->>'nombre');
    perform notify_user(c.id, r.profile_id, t->>'notif');
    if not coalesce((r.ficha->>'noRemind')::boolean, false) then
      perform send_mail(c.id, r.email, trim(coalesce(r.ficha->>'nombre', '') || ' ' || coalesce(r.ficha->>'apellidos', '')), t->>'subject', t->>'html', t->>'text');
    end if;
    update bookings set reminded = true where class_id = r.class_id and profile_id = r.profile_id;
    n := n + 1;
  end loop;
  return n;
end $$;

-- Cada hora, en el minuto 5 (si ya existe, se actualiza).
select cron.schedule('recordatorios-clases', '5 * * * *', 'select public.send_reminders()');

-- Recepción: guardar el correo de salida. Clave vacía = se mantiene la que había.
create or replace function admin_mail_save(p_key text, p_sender text, p_reply text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a profiles;
begin
  a := require_admin();
  if coalesce(p_sender, '') <> '' and p_sender !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'El remitente no es un email válido.'; end if;
  if coalesce(p_reply, '') <> '' and p_reply !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'El email para respuestas no es válido.'; end if;
  insert into mail_settings (center_id, api_key, sender, reply_to) values (a.center_id, trim(coalesce(p_key, '')), trim(coalesce(p_sender, '')), trim(coalesce(p_reply, '')))
  on conflict (center_id) do update set api_key = case when trim(coalesce(p_key, '')) = '' then mail_settings.api_key else trim(p_key) end,
    sender = excluded.sender, reply_to = excluded.reply_to, updated_at = now();
  return mail_info(a.center_id);
end $$;

-- Lo que la app puede saber del correo: remitente, respuestas y si hay clave (solo sus 4 últimos caracteres).
create or replace function mail_info(p_center text) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce((select jsonb_build_object('sender', m.sender, 'reply_to', m.reply_to, 'key', case when m.api_key <> '' then '…' || right(m.api_key, 4) end)
                   from mail_settings m where m.center_id = p_center), '{}'::jsonb)
$$;

-- Recepción: correo de prueba al email de «Las respuestas llegan a» (o, si está vacío, al de su cuenta), con un recordatorio de ejemplo. Devuelve el id para consultar cómo fue.
create or replace function admin_mail_test() returns bigint
language plpgsql security definer set search_path = public as $$
declare a profiles; c centers; k classes; t jsonb; rid bigint;
begin
  a := require_admin();
  select * into c from centers where id = a.center_id;
  select * into k from classes where center_id = c.id and starts_at > now() order by starts_at limit 1;
  if k.id is null then k.type := 'Reformer'; k.time := '10:00'; k.date := today_es() + 1; k.starts_at := (k.date + time '10:00') at time zone 'Europe/Madrid'; end if;
  k.date := today_es() + 1; k.starts_at := (k.date + k.time::time) at time zone 'Europe/Madrid';
  t := remind_texts(c, k, a.ficha->>'nombre');
  rid := send_mail(c.id, test_to(c.id, a.email), '', '[Prueba] ' || (t->>'subject'), t->>'html', t->>'text');
  if rid is null then raise exception 'Falta la clave de Brevo o el remitente.'; end if;
  return rid;
end $$;

-- A quién va el correo de prueba.
create or replace function test_to(p_center text, p_email text) returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select nullif(m.reply_to, '') from mail_settings m where m.center_id = p_center), p_email)
$$;

-- Resultado de un envío de prueba: null mientras no hay respuesta.
create or replace function admin_mail_status(p_id bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a profiles; r record;
begin
  a := require_admin();
  select status_code, left(content, 400) as content, error_msg into r from net._http_response where id = p_id;
  if not found then return null; end if;
  return jsonb_build_object('status', r.status_code, 'content', r.content, 'error', r.error_msg, 'to', test_to(a.center_id, a.email));
end $$;

-- ---------- correo de bienvenida al registrarse ----------
-- Quien se registra desde la app (o recepción da de alta con su email) recibe un correo: «tu ficha está completa» o la lista de lo que le falta firmar o rellenar.
-- La lista la calcula la app (los documentos viven en la app) y se manda una sola vez por persona (profiles.welcomed).
alter table profiles add column if not exists welcomed timestamptz;

-- p_recep: alta hecha en recepción (se le explica cómo crear su cuenta en la app con ese mismo email).
create or replace function welcome_texts(c centers, p_name text, p_missing jsonb, p_recep boolean) returns jsonb
language plpgsql stable set search_path = public as $$
declare
  unit text := coalesce(nullif(c.cfg->>'unit', ''), 'clase');
  dir text := nullif(trim(c.cfg->'contact'->>'dir'), ''); url text := nullif(c.cfg->>'url', '');
  nombre text := replace(replace(trim(coalesce(p_name, '')), '<', ''), '>', '');
  hola text := case when nombre <> '' then 'Hola, ' || nombre || '.' else 'Hola.' end;
  esc_dir text := replace(replace(replace(coalesce(dir, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;');
  falta text[] := array[]::text[]; x text; li text := ''; lt text := ''; estado_h text; estado_t text; html text;
begin
  for x in select left(trim(v #>> '{}'), 120) from jsonb_array_elements(case when jsonb_typeof(p_missing) = 'array' then p_missing else '[]'::jsonb end) v limit 12 loop
    if x <> '' then falta := falta || x; end if;
  end loop;
  foreach x in array falta loop
    li := li || '<li style="margin:0 0 6px">' || replace(replace(replace(x, '&', '&amp;'), '<', '&lt;'), '>', '&gt;') || '</li>';
    lt := lt || E'\n- ' || x;
  end loop;
  if cardinality(falta) = 0 then
    estado_h := '<p style="margin:0 0 14px;font-size:15px;background:#EEF2EA;border-radius:12px;padding:12px 14px;color:#3E4C38">✓ <b>Tu ficha está completa.</b> Tienes toda la documentación firmada y no tienes que hacer nada más.</p>';
    estado_t := 'Tu ficha está completa: tienes toda la documentación firmada y no tienes que hacer nada más.';
  else
    estado_h := '<div style="margin:0 0 14px;font-size:15px;background:#F7EDE6;border-radius:12px;padding:12px 14px">'
      || '<p style="margin:0 0 8px"><b>Te falta completar en tu ficha:</b></p><ul style="margin:0 0 8px;padding-left:20px">' || li || '</ul>'
      || '<p style="margin:0;font-size:14px;color:#5b6656">Entra en la app, en «Mi ficha», y complétalo desde allí. Solo te llevará un momento.</p></div>';
    estado_t := 'Te falta completar en tu ficha:' || lt || E'\nEntra en la app, en «Mi ficha», y complétalo desde allí.';
  end if;
  html := '<div style="font-family:Poppins,Helvetica,Arial,sans-serif;background:#F1ECE2;padding:28px 16px;color:#2B3527">'
    || '<div style="max-width:480px;margin:0 auto;background:#ffffff;border-radius:16px;padding:28px 26px">'
    || '<p style="margin:0 0 18px;font-size:20px;letter-spacing:.18em;color:#3E4C38;font-weight:600">' || upper(c.name) || '</p>'
    || '<p style="margin:0 0 14px;font-size:16px">' || hola || ' Te damos la bienvenida a ' || c.name || '. ' || case when p_recep then 'Ya te hemos dado de alta en el centro.' else 'Tu cuenta ya está creada.' end || '</p>'
    || estado_h
    || case when p_recep then '<p style="margin:0 0 14px;font-size:14px;color:#5b6656">Para reservar desde el móvil, abre la app, pulsa «Crear cuenta» y regístrate con <b>este mismo email</b>: verás tu ficha ya hecha.</p>' else '' end
    || '<p style="margin:0 0 22px;font-size:14px;color:#5b6656">Para venir, compra tu bono o tu cuota en «Pagos» y reserva tu ' || unit || ' desde «Horario».</p>'
    || case when url is not null then '<p style="margin:0 0 8px"><a href="' || url || '" style="display:inline-block;background:#3E4C38;color:#F1ECE2;text-decoration:none;padding:12px 22px;border-radius:999px;font-size:14px">Abrir la app</a></p>' else '' end
    || case when dir is not null then '<p style="margin:16px 0 0;font-size:13px;color:#7a8172">' || esc_dir || '</p>' else '' end
    || '</div><p style="max-width:480px;margin:14px auto 0;font-size:11.5px;color:#7a8172;text-align:center">' || case when p_recep then 'Recibes este correo porque te has dado de alta en ' || c.name || '.' else 'Recibes este correo porque te has registrado en la app de ' || c.name || '.' end || '</p></div>';
  return jsonb_build_object(
    'subject', case when cardinality(falta) = 0 then 'Te damos la bienvenida a ' || c.name || ': tu ficha está completa'
                    else 'Te damos la bienvenida a ' || c.name || ': te falta completar tu ficha' end,
    'text', hola || ' Te damos la bienvenida a ' || c.name || '. ' || case when p_recep then 'Ya te hemos dado de alta en el centro.' else 'Tu cuenta ya está creada.' end || E'\n\n' || estado_t
      || case when p_recep then E'\n\nPara reservar desde el móvil, abre la app, pulsa «Crear cuenta» y regístrate con este mismo email: verás tu ficha ya hecha.' else '' end
      || E'\n\nPara venir, compra tu bono o tu cuota en «Pagos» y reserva tu ' || unit || ' desde «Horario».'
      || case when url is not null then E'\n\n' || url else '' end || case when dir is not null then E'\n' || dir else '' end,
    'html', html);
end $$;

-- La app la llama al terminar el registro, con la lista de lo que falta (vacía = todo correcto). Solo la primera vez.
create or replace function send_welcome(p_missing jsonb) returns boolean
language plpgsql security definer set search_path = public as $$
declare me profiles; c centers; t jsonb;
begin
  me := me_profile();
  if me.id is null or me.role <> 'socio' or me.welcomed is not null then return false; end if;
  update profiles set welcomed = now() where id = me.id;
  select * into c from centers where id = me.center_id;
  t := welcome_texts(c, me.ficha->>'nombre', p_missing, false);
  perform send_mail(c.id, coalesce(nullif(me.ficha->>'email', ''), me.email),
                    trim(coalesce(me.ficha->>'nombre', '') || ' ' || coalesce(me.ficha->>'apellidos', '')), t->>'subject', t->>'html', t->>'text');
  return true;
end $$;

-- Recepción, al dar de alta a un cliente con email: le manda la bienvenida (una sola vez, como en el registro desde la app).
create or replace function admin_send_welcome(p_uid uuid, p_missing jsonb) returns boolean
language plpgsql security definer set search_path = public as $$
declare a profiles; p profiles; c centers; t jsonb;
begin
  a := require_admin();
  select * into p from profiles where id = p_uid and center_id = a.center_id;
  if p.id is null or p.role <> 'socio' or p.welcomed is not null then return false; end if;
  update profiles set welcomed = now() where id = p.id;
  select * into c from centers where id = a.center_id;
  t := welcome_texts(c, p.ficha->>'nombre', p_missing, true);
  perform send_mail(c.id, coalesce(nullif(p.ficha->>'email', ''), p.email),
                    trim(coalesce(p.ficha->>'nombre', '') || ' ' || coalesce(p.ficha->>'apellidos', '')), t->>'subject', t->>'html', t->>'text');
  return true;
end $$;

-- Recepción: dos correos de bienvenida de ejemplo (ficha completa y con cosas pendientes). Devuelve el id del segundo.
create or replace function admin_welcome_test() returns bigint
language plpgsql security definer set search_path = public as $$
declare a profiles; c centers; t jsonb; rid bigint;
begin
  a := require_admin();
  select * into c from centers where id = a.center_id;
  t := welcome_texts(c, a.ficha->>'nombre', '[]'::jsonb, false);
  rid := send_mail(c.id, test_to(c.id, a.email), '', '[Prueba] ' || (t->>'subject'), t->>'html', t->>'text');
  if rid is null then raise exception 'Falta la clave de Brevo o el remitente.'; end if;
  t := welcome_texts(c, a.ficha->>'nombre', '["Consentimiento para tratar datos de salud", "Contacto de emergencia"]'::jsonb, false);
  return send_mail(c.id, test_to(c.id, a.email), '', '[Prueba] ' || (t->>'subject'), t->>'html', t->>'text');
end $$;

-- ---------- pagos reales con Stripe ----------
-- Sin servidor aparte: la base de datos habla con la API de Stripe con la extensión http (petición y respuesta en el momento).
-- 1. La app pide stripe_checkout(): se crea una página de pago de Stripe (Checkout) y la app abre su enlace.
-- 2. Al volver a la app (…?pago=cs_…) se llama a stripe_confirm(), que pregunta a Stripe si está pagado y entonces suma las clases.
--    Si la persona cierra antes de volver, pg_cron lo comprueba cada 2 minutos (stripe_sync) y lo apunta igual.
-- 3. Las cuotas mensuales son suscripciones de Stripe: se cobran de fecha a fecha (el mismo día de cada mes en que se contrató).
--    Cada hora (minuto 20) stripe_renewals() mira los recibos pagados de cada cuota y suma las clases del mes.
-- La clave secreta de Stripe se guarda en stripe_settings y nunca se envía a la app. sk_test_… = modo de prueba; sk_live_… = cobros reales.
create extension if not exists http with schema extensions;

create table if not exists stripe_settings (
  center_id text primary key references centers(id) on delete cascade,
  secret_key text not null default '',
  updated_at timestamptz not null default now()
);
alter table stripe_settings enable row level security;
revoke all on stripe_settings from anon, authenticated;

create table if not exists stripe_sessions (
  id text primary key,                         -- cs_… (sesión de Checkout)
  center_id text not null references centers(id) on delete cascade,
  profile_id uuid references profiles(id) on delete set null,
  kind text not null,                          -- plan | sub | gift | shop
  data jsonb not null default '{}',            -- bono, código, importe, artículos…
  status text not null default 'open',         -- open | done | expired
  result jsonb,                                -- lo que se le enseña al volver (p. ej. el código de la tarjeta regalo)
  live boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists stripe_sessions_open on stripe_sessions (status, created_at);
alter table stripe_sessions enable row level security;
revoke all on stripe_sessions from anon, authenticated;

alter table payments add column if not exists stripe_ref text;   -- sesión o recibo de Stripe (evita apuntar dos veces el mismo cobro)
create unique index if not exists payments_stripe_ref on payments (stripe_ref) where stripe_ref is not null;

-- «8 clases», «1 clase» (con la unidad del centro).
create or replace function n_units(p_center text, n int) returns text
language sql stable security definer set search_path = public as $$
  select n || ' ' || coalesce(nullif(c.cfg->>'unit', ''), 'clase') || case when n = 1 then '' else 's' end from centers c where c.id = p_center
$$;

create or replace function stripe_key(p_center text) returns text
language sql stable security definer set search_path = public as $$
  select nullif(s.secret_key, '') from stripe_settings s where s.center_id = p_center
$$;
create or replace function stripe_on(p_center text) returns boolean
language sql stable security definer set search_path = public as $$
  select stripe_key(p_center) is not null
$$;

-- Lo que la app puede saber de Stripe: si está conectado y en qué modo. Recepción ve también los 4 últimos caracteres de la clave.
create or replace function stripe_info(p_center text, p_admin boolean) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when k is null then jsonb_build_object('on', false)
    else jsonb_build_object('on', true, 'mode', case when k ~ '^(sk|rk)_live_' then 'live' else 'test' end)
         || case when p_admin then jsonb_build_object('key', '…' || right(k, 4)) else '{}'::jsonb end end
  from (select stripe_key(p_center) k) x
$$;

-- Codifica un texto para un formulario (application/x-www-form-urlencoded).
create or replace function url_enc(t text) returns text
language sql immutable set search_path = public as $$
  select coalesce(string_agg(case when b ~ '^[A-Za-z0-9_.~-]$' then b
                                  else upper(regexp_replace(encode(convert_to(b, 'UTF8'), 'hex'), '(..)', '%\1', 'g')) end, '' order by i), '')
  from regexp_split_to_table(coalesce(t, ''), '') with ordinality s(b, i)
$$;
create or replace function form_enc(p jsonb) returns text
language sql immutable set search_path = public as $$
  select coalesce(string_agg(url_enc(e.key) || '=' || url_enc(e.value), '&' order by e.key), '') from jsonb_each_text(p) e
$$;

-- Llamada a la API de Stripe. Devuelve el JSON de la respuesta o lanza «Stripe: mensaje» si Stripe da error.
create or replace function stripe_api(p_center text, p_method text, p_path text, p_form jsonb default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare k text; r extensions.http_response; j jsonb;
begin
  k := stripe_key(p_center);
  if k is null then raise exception 'STRIPE_OFF'; end if;
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', '25000');
  r := extensions.http((p_method, 'https://api.stripe.com/v1/' || p_path,
         array[extensions.http_header('Authorization', 'Bearer ' || k), extensions.http_header('Stripe-Version', '2025-03-31.basil')],
         'application/x-www-form-urlencoded', case when p_form is null then null else form_enc(p_form) end)::extensions.http_request);
  begin j := r.content::jsonb; exception when others then j := jsonb_build_object('error', jsonb_build_object('message', left(coalesce(r.content, ''), 200))); end;
  if r.status is null or r.status >= 400 then
    raise exception 'Stripe: %', coalesce(j#>>'{error,message}', 'sin respuesta (' || coalesce(r.status::text, '-') || ')');
  end if;
  return j;
end $$;

-- Fin del periodo pagado de una suscripción (ms). Con la versión 2025-03-31 de la API va en cada línea de la suscripción.
create or replace function stripe_period_end(s jsonb) returns bigint
language sql immutable set search_path = public as $$
  select (coalesce(s#>>'{items,data,0,current_period_end}', s->>'current_period_end', s->>'billing_cycle_anchor')::bigint) * 1000
$$;

-- Artículos de la tienda con el precio de Ajustes (lo usan shop_order y el pago con Stripe).
-- Si el producto tiene precio por opción (prices: {"1,3 cm": 7.2}), vale el de la opción elegida.
create or replace function shop_lines(c centers, p_items jsonb) returns jsonb
language plpgsql stable set search_path = public as $$
declare it jsonb; pr jsonb; q int; lines jsonb := '[]';
begin
  for it in select * from jsonb_array_elements(coalesce(p_items, '[]')) loop
    select x into pr from jsonb_array_elements(case when jsonb_typeof(c.cfg->'products') = 'array' then c.cfg->'products' else
      '[{"id":"rulo","name":"Rulo de pilates","price":23.5},{"id":"aro","name":"Aro de pilates","price":15},{"id":"taco","name":"Taco de yoga","price":9.5},
        {"id":"colchoneta","name":"Colchoneta 183 cm","price":18},{"id":"powerband","name":"Power band","price":4.8,"sizes":["0,64 cm","1,3 cm","2,1 cm","3,2 cm","4,5 cm"],
         "prices":{"0,64 cm":4.8,"1,3 cm":7.2,"2,1 cm":14.5,"3,2 cm":18,"4,5 cm":23}},{"id":"gluteo","name":"Bandas de glúteo","price":12.7},
        {"id":"tee","name":"Camiseta Alento","price":24},{"id":"socks","name":"Calcetines grip","price":12,"soon":true},{"id":"towel","name":"Toalla","price":16,"soon":true},
        {"id":"bottle","name":"Botella","price":18},{"id":"tote","name":"Tote bag","price":14}]'::jsonb end) x
     where x->>'id' = it->>'id' and coalesce((x->>'on')::boolean, true) limit 1;
    if pr is null then raise exception 'NOT_FOUND'; end if;
    if coalesce((pr->>'soon')::boolean, false) then raise exception 'PRODUCT_SOON'; end if;
    if jsonb_typeof(pr->'prices') = 'object' and not coalesce(pr->'sizes' ? (it->>'size'), false) then raise exception 'BAD_SIZE'; end if;
    q := greatest(least(coalesce((it->>'qty')::int, 1), 20), 1);
    lines := lines || jsonb_build_object('id', pr->>'id', 'name', pr->>'name', 'size', nullif(left(coalesce(it->>'size', ''), 20), ''), 'qty', q,
      'price', coalesce((pr->'prices'->>nullif(it->>'size', ''))::numeric, (pr->>'price')::numeric));
  end loop;
  if jsonb_array_length(lines) = 0 then raise exception 'EMPTY'; end if;
  return lines;
end $$;

-- Crea el pedido de la tienda, su cobro y los avisos.
create or replace function shop_place(me profiles, lines jsonb, p_method text, p_ref text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare tot numeric; oid bigint; names text;
begin
  select sum((l->>'qty')::int * (l->>'price')::numeric) into tot from jsonb_array_elements(lines) l;
  insert into orders (center_id, profile_id, items, total, method) values (me.center_id, me.id, lines, tot, left(coalesce(p_method, ''), 100)) returning id into oid;
  select string_agg((l->>'qty') || ' × ' || (l->>'name') || coalesce(' (' || (l->>'size') || ')', ''), ', ') into names from jsonb_array_elements(lines) l;
  insert into payments (center_id, profile_id, concept, amount, method, stripe_ref)
  values (me.center_id, me.id, left('Tienda · ' || names, 200), tot, left(coalesce(p_method, ''), 100), p_ref);
  perform notify_user(me.center_id, me.id, 'Pedido confirmado (' || to_char(tot, 'FM999990.00') || ' €). Te avisamos cuando esté listo en recepción.');
  insert into notifs (center_id, to_admin, text) values (me.center_id, true,
    'Pedido de ' || trim(coalesce(me.ficha->>'nombre', '') || ' ' || coalesce(me.ficha->>'apellidos', '')) || ': ' || names || '.');
  return jsonb_build_object('id', oid, 'total', tot);
end $$;

-- Bono a la venta y su precio final (con código). Comprueba fechas, plazas y códigos como buy_plan.
-- p_fam: descuento familiar (%) de quien paga; 0 si no tiene o si es un regalo.
drop function if exists plan_quote(centers, text, text);
create or replace function plan_quote(c centers, p_plan text, p_code text, p_fam int default 0) returns jsonb
language plpgsql set search_path = public as $$
declare pl jsonb; price numeric; pct int; code text; intro numeric; f numeric := (100 - coalesce(p_fam, 0)) / 100.0; fam int := nullif(p_fam, 0);
begin
  pl := plan_of(c, p_plan);
  if pl is null or pl->>'on' = 'false' then raise exception 'NOT_FOUND'; end if;
  if nullif(pl->>'until', '') is not null and today_es() > (pl->>'until')::date then raise exception 'PLAN_ENDED'; end if;
  if nullif(pl->>'limit', '') is not null and (select count(*) from payments y where y.center_id = c.id and y.plan_id = p_plan) >= (pl->>'limit')::int then raise exception 'SOLD_OUT'; end if;
  price := round((pl->>'price')::numeric * f, 2);
  if nullif(trim(coalesce(p_code, '')), '') is not null then
    code := upper(trim(p_code));
    pct := code_pct(c, code, p_plan);
    if pct is null then raise exception 'BAD_CODE'; end if;
  end if;
  if coalesce((pl->>'recurring')::boolean, false) then
    if nullif(pl->>'intro', '') is not null then
      if pct is not null then raise exception 'BAD_CODE'; end if;
      intro := round((pl->>'intro')::numeric * f, 2);
      return jsonb_build_object('plan', p_plan, 'name', pl->>'name', 'classes', 0, 'days', plan_days(pl), 'base', price, 'price', intro,
        'intro', intro, 'intro_months', greatest(1, coalesce(nullif(pl->>'introMonths', '')::int, 3)), 'recurring', true, 'type', nullif(pl->>'type', ''), 'fam', fam);
    end if;
    return jsonb_build_object('plan', p_plan, 'name', pl->>'name', 'classes', 0, 'days', plan_days(pl), 'base', price,
      'price', round(price * (100 - coalesce(pct, 0)) / 100.0, 2), 'pct', pct, 'code', code, 'recurring', true, 'type', nullif(pl->>'type', ''), 'fam', fam);
  end if;
  return jsonb_build_object('plan', p_plan, 'name', pl->>'name', 'classes', (pl->>'classes')::int, 'base', price,
    'price', round(price * (100 - coalesce(pct, 0)) / 100.0, 2), 'pct', pct, 'code', code, 'recurring', false, 'type', nullif(pl->>'type', ''), 'fam', fam);
end $$;

-- Crea la página de pago de Stripe y devuelve su enlace.
-- p_kind: plan (bono o cuota), gift (regalar un bono: al pagar sale un código de un solo uso), shop (pedido de la tienda).
drop function if exists stripe_checkout(text, text, text, jsonb, text);
create or replace function stripe_checkout(p_kind text, p_plan text, p_code text, p_items jsonb, p_return text, p_slots jsonb default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles; c centers; q jsonb; f jsonb; lines jsonb; l jsonb; i int := 0; mode text := 'payment'; kind text; name text; total numeric; ret text; s jsonb; cp text;
begin
  me := me_profile();
  if me.id is null then raise exception 'NO_SESSION'; end if;
  select * into c from centers where id = me.center_id;
  if not stripe_on(c.id) then raise exception 'PAYMENTS_OFF'; end if;
  ret := split_part(split_part(coalesce(p_return, ''), '#', 1), '?', 1);
  if ret !~ '^(https://[^/?#\s]+|http://(localhost|127\.0\.0\.1)(:\d+)?)(/[^?#\s]*)?$' then ret := coalesce(nullif(c.cfg->>'url', ''), 'https://savaservicios2026.github.io/Alento-app/'); end if;
  f := jsonb_build_object('success_url', ret || '?pago={CHECKOUT_SESSION_ID}', 'cancel_url', ret || '?pago=no', 'locale', 'es',
         'client_reference_id', me.id::text, 'metadata[center]', c.id, 'metadata[profile]', me.id::text, 'metadata[kind]', p_kind,
         'expires_at', (extract(epoch from now() + interval '31 minutes'))::bigint::text);
  if me.email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then f := f || jsonb_build_object('customer_email', me.email); end if;

  if p_kind = 'shop' then
    kind := 'shop'; lines := shop_lines(c, p_items);
    select sum((x->>'qty')::int * (x->>'price')::numeric) into total from jsonb_array_elements(lines) x;
    for l in select * from jsonb_array_elements(lines) loop
      f := f || jsonb_build_object(
        format('line_items[%s][quantity]', i), l->>'qty',
        format('line_items[%s][price_data][currency]', i), 'eur',
        format('line_items[%s][price_data][unit_amount]', i), round((l->>'price')::numeric * 100)::text,
        format('line_items[%s][price_data][product_data][name]', i), (l->>'name') || coalesce(' (' || (l->>'size') || ')', ''));
      i := i + 1;
    end loop;
    q := jsonb_build_object('items', lines, 'total', total);
    name := 'Pedido de la tienda';
  elsif p_kind in ('plan', 'gift') then
    q := plan_quote(c, p_plan, case when p_kind = 'plan' then p_code end, case when p_kind = 'plan' and me.family then fam_pct(c) else 0 end);
    if p_kind = 'gift' and (q->>'recurring')::boolean then raise exception 'NOT_FOUND'; end if;
    -- «A la venta desde» solo cierra la compra para uno mismo: las tarjetas regalo se pueden comprar antes.
    if p_kind = 'plan' and nullif(plan_of(c, p_plan)->>'start', '') is not null and (now() at time zone 'Europe/Madrid') < (plan_of(c, p_plan)->>'start')::timestamp then raise exception 'PLAN_NOT_YET'; end if;
    kind := case when p_kind = 'gift' then 'gift' when (q->>'recurring')::boolean then 'sub' else 'plan' end;
    if kind = 'sub' and me.subs is not null and me.subs->>'stripe' is not null and not coalesce((me.subs->>'cancelled')::boolean, false) then raise exception 'ALREADY_SUB'; end if;
    if kind = 'sub' then q := q || jsonb_build_object('slots', slots_check(c, plan_of(c, p_plan), p_slots, me.id)); end if;
    name := case when kind = 'gift' then 'Tarjeta regalo · ' else '' end || (q->>'name') || case when q->>'fam' is not null then ' (descuento familiar)' else '' end;
    total := (q->>'price')::numeric;
    if kind <> 'sub' and total <= 0 then raise exception 'FREE'; end if;
    f := f || jsonb_build_object('line_items[0][quantity]', '1', 'line_items[0][price_data][currency]', 'eur',
      'line_items[0][price_data][product_data][name]', name,
      'line_items[0][price_data][unit_amount]', round((case when kind = 'sub' then (q->>'base')::numeric else total end) * 100)::text);
    if kind = 'sub' then
      mode := 'subscription';
      f := f || jsonb_build_object('line_items[0][price_data][recurring][interval]', 'month',
                                   'subscription_data[metadata][center]', c.id, 'subscription_data[metadata][profile]', me.id::text, 'subscription_data[metadata][plan]', p_plan);
      if q ? 'intro' and (q->>'base')::numeric > (q->>'intro')::numeric then
        -- Precio de bienvenida (p. ej. socios fundadores): descuento fijo durante los primeros meses.
        cp := 'alento-intro-' || lower(p_plan) || '-' || round(((q->>'base')::numeric - (q->>'intro')::numeric) * 100)::text || '-' || (q->>'intro_months');
        begin perform stripe_api(c.id, 'GET', 'coupons/' || url_enc(cp));
        exception when others then
          perform stripe_api(c.id, 'POST', 'coupons', jsonb_build_object('id', cp, 'amount_off', round(((q->>'base')::numeric - (q->>'intro')::numeric) * 100)::text,
            'currency', 'eur', 'duration', 'repeating', 'duration_in_months', q->>'intro_months', 'name', 'Precio de bienvenida ' || (q->>'name')));
        end;
        f := f || jsonb_build_object('discounts[0][coupon]', cp);
      elsif coalesce((q->>'pct')::int, 0) > 0 then
        -- Descuento del código solo en el primer mes: cupón de Stripe de una vez (se reutiliza si ya existe).
        cp := 'alento-' || lower(q->>'code') || '-' || (q->>'pct');
        begin perform stripe_api(c.id, 'GET', 'coupons/' || url_enc(cp));
        exception when others then
          perform stripe_api(c.id, 'POST', 'coupons', jsonb_build_object('id', cp, 'percent_off', q->>'pct', 'duration', 'once', 'name', 'Código ' || (q->>'code')));
        end;
        f := f || jsonb_build_object('discounts[0][coupon]', cp);
      end if;
    else
      f := f || jsonb_build_object('payment_intent_data[description]', name);
    end if;
  else
    raise exception 'NOT_FOUND';
  end if;
  f := f || jsonb_build_object('mode', mode);
  if mode = 'payment' then f := f || jsonb_build_object('customer_creation', 'if_required'); end if;
  s := stripe_api(c.id, 'POST', 'checkout/sessions', f);
  insert into stripe_sessions (id, center_id, profile_id, kind, data, live)
  values (s->>'id', c.id, me.id, kind, q || jsonb_build_object('name', name), coalesce((s->>'livemode')::boolean, false));
  return jsonb_build_object('url', s->>'url', 'id', s->>'id');
end $$;

-- Apunta un pago de Stripe ya cobrado (una sola vez por sesión): suma clases, activa la cuota, crea la tarjeta regalo o el pedido.
create or replace function stripe_fulfil(p_id text, s jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r stripe_sessions; me profiles; c centers; amount numeric; n int; sub jsonb; code text; res jsonb; meth text := 'Tarjeta (Stripe)'; ref text; inserted boolean;
begin
  select * into r from stripe_sessions where id = p_id for update;
  if not found or r.status <> 'open' then return coalesce(r.result, jsonb_build_object('kind', r.kind)); end if;
  select * into me from profiles where id = r.profile_id;
  select * into c from centers where id = r.center_id;
  amount := coalesce((s->>'amount_total')::numeric / 100, (r.data->>'price')::numeric, 0);
  if me.id is null then
    update stripe_sessions set status = 'done', result = jsonb_build_object('kind', r.kind) where id = r.id;
    insert into payments (center_id, concept, amount, method, stripe_ref) values (r.center_id, r.data->>'name', amount, meth, r.id) on conflict do nothing;
    return jsonb_build_object('kind', r.kind);
  end if;

  if r.kind = 'plan' then
    insert into payments (center_id, profile_id, concept, amount, method, plan_id, code, stripe_ref)
    values (c.id, me.id, (r.data->>'name') || coalesce(' · código ' || (r.data->>'code'), ''), amount, meth, r.data->>'plan', r.data->>'code', r.id)
    on conflict do nothing returning true into inserted;
    if inserted then
      if nullif(r.data->>'type', '') is not null then
        update profiles set tcredits = jsonb_set(tcredits, array[r.data->>'type'], to_jsonb(coalesce((tcredits->>(r.data->>'type'))::int, 0) + (r.data->>'classes')::int)) where id = me.id;
      else
        update profiles set credits = credits + (r.data->>'classes')::int where id = me.id;
      end if;
      perform notify_user(c.id, me.id, 'Pago recibido: ' || (r.data->>'name') || ' (' || to_char(amount, 'FM999990.00') || ' €). Se han añadido ' || n_units(c.id, (r.data->>'classes')::int) || ' a tu bono.');
    end if;
    res := jsonb_build_object('kind', 'plan', 'classes', (r.data->>'classes')::int, 'type', nullif(r.data->>'type', ''));

  elsif r.kind = 'sub' then
    sub := stripe_api(c.id, 'GET', 'subscriptions/' || (s->>'subscription'));
    -- El primer recibo se apunta aquí; los siguientes, en stripe_renewals.
    ref := coalesce(s->>'invoice', r.id);
    insert into payments (center_id, profile_id, concept, amount, method, plan_id, code, stripe_ref)
    values (c.id, me.id, (r.data->>'name') || ' (primer mes)' || coalesce(' · código ' || (r.data->>'code'), ''), amount, meth, r.data->>'plan', r.data->>'code', ref)
    on conflict do nothing returning true into inserted;
    update profiles set credits = credits + case when inserted then coalesce((r.data->>'classes')::int, 0) else 0 end,
      subs = jsonb_build_object('plan', r.data->>'plan', 'classes', coalesce((r.data->>'classes')::int, 0), 'days', (r.data->>'days')::int, 'slots', r.data->'slots',
                                'price', (r.data->>'base')::numeric, 'intro', r.data->'intro', 'since', ms(now()),
                                'next', stripe_period_end(sub), 'method', 'Tarjeta', 'stripe', s->>'subscription', 'cancelled', false)
    where id = me.id;
    perform fixed_book(me.id);
    if inserted then perform notify_user(c.id, me.id, 'Cuota activada: ' || (r.data->>'name') || '. Tus clases fijas: ' || slots_text(r.data->'slots') || '. Se renovará cada mes en la misma fecha.'); end if;
    res := jsonb_build_object('kind', 'sub', 'classes', (r.data->>'classes')::int);

  elsif r.kind = 'gift' then
    perform pg_advisory_xact_lock(hashtext(c.id || ':gift'));
    loop
      code := 'REGALO-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 6));
      exit when not exists (select 1 from jsonb_array_elements(case when jsonb_typeof(c.cfg->'codes') = 'array' then c.cfg->'codes' else '[]'::jsonb end) x where upper(x->>'code') = code);
    end loop;
    update centers set cfg = jsonb_set(cfg, '{codes}', (case when jsonb_typeof(cfg->'codes') = 'array' then cfg->'codes' else '[]'::jsonb end)
      || jsonb_build_object('code', code, 'pct', 100, 'plan', r.data->>'plan', 'uses', 1, 'on', true, 'bought', trim(coalesce(me.ficha->>'nombre', '') || ' ' || coalesce(me.ficha->>'apellidos', '')), 'ts', ms(now())))
    where id = c.id;
    insert into payments (center_id, profile_id, concept, amount, method, stripe_ref)
    values (c.id, me.id, (r.data->>'name') || ' (' || code || ')', amount, meth, r.id) on conflict do nothing;
    perform notify_user(c.id, me.id, 'Tu tarjeta regalo está lista. Código: ' || code || ' (' || (r.data->>'name') || '). Quien la reciba lo escribe en Pagos → «¿Tienes un código promocional?».');
    insert into notifs (center_id, to_admin, text) values (c.id, true, 'Tarjeta regalo vendida por la app: ' || (r.data->>'name') || ', código ' || code || '.');
    res := jsonb_build_object('kind', 'gift', 'code', code, 'name', r.data->>'name');

  elsif r.kind = 'shop' then
    res := shop_place(me, r.data->'items', meth, r.id) || jsonb_build_object('kind', 'shop');
  end if;
  update stripe_sessions set status = 'done', result = res where id = r.id;
  return res;
end $$;

-- Pregunta a Stripe por una sesión abierta y, si está pagada, la apunta.
create or replace function stripe_check(p_id text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r stripe_sessions; s jsonb;
begin
  select * into r from stripe_sessions where id = p_id;
  if not found then return null; end if;
  if r.status = 'done' then return coalesce(r.result, '{}'::jsonb) || jsonb_build_object('status', 'paid'); end if;
  if r.status = 'expired' then return jsonb_build_object('status', 'expired'); end if;
  s := stripe_api(r.center_id, 'GET', 'checkout/sessions/' || r.id);
  if s->>'status' = 'complete' and s->>'payment_status' in ('paid', 'no_payment_required') then
    return stripe_fulfil(r.id, s) || jsonb_build_object('status', 'paid');
  elsif s->>'status' = 'expired' then
    update stripe_sessions set status = 'expired' where id = r.id;
    return jsonb_build_object('status', 'expired');
  end if;
  return jsonb_build_object('status', 'open');
end $$;

-- La app al volver de Stripe (con el id de la sesión) o al abrirse con pagos a medias (sin id: revisa las suyas).
create or replace function stripe_confirm(p_session text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me profiles; r stripe_sessions; out jsonb := null;
begin
  me := me_profile();
  if me.id is null then raise exception 'NO_SESSION'; end if;
  for r in select * from stripe_sessions where profile_id = me.id and (id = p_session or (p_session is null and status = 'open' and created_at > now() - interval '2 days'))
           order by created_at desc loop
    out := coalesce(out, stripe_check(r.id));
  end loop;
  return out;
end $$;

-- Cada 2 minutos: pagos de Stripe que nadie ha confirmado desde la app (la persona cerró antes de volver).
create or replace function stripe_sync() returns int
language plpgsql security definer set search_path = public as $$
declare r stripe_sessions; n int := 0;
begin
  for r in select * from stripe_sessions where status = 'open' and created_at < now() - interval '1 minute' order by created_at limit 30 loop
    begin
      if r.created_at < now() - interval '2 days' then update stripe_sessions set status = 'expired' where id = r.id;
      elsif (stripe_check(r.id))->>'status' = 'paid' then n := n + 1; end if;
    exception when others then null;
    end;
  end loop;
  return n;
end $$;

-- Cada hora: renovaciones de las cuotas (recibos pagados que aún no están apuntados) y cambios de estado de cada suscripción.
create or replace function stripe_renewals() returns int
language plpgsql security definer set search_path = public as $$
declare p profiles; sub jsonb; inv jsonb; n int := 0; nclass int; inserted boolean; pname text;
begin
  for p in select * from profiles where subs ? 'stripe' and nullif(subs->>'stripe', '') is not null loop
    begin
      sub := stripe_api(p.center_id, 'GET', 'subscriptions/' || (p.subs->>'stripe'));
      nclass := case when p.subs ? 'slots' then 0 else coalesce((p.subs->>'classes')::int, (plan_of((select c from centers c where c.id = p.center_id), p.subs->>'plan')->>'classes')::int, 0) end;
      pname := coalesce(plan_of((select c from centers c where c.id = p.center_id), p.subs->>'plan')->>'name', 'Cuota mensual');
      for inv in select * from jsonb_array_elements(stripe_api(p.center_id, 'GET', 'invoices?subscription=' || (p.subs->>'stripe') || '&status=paid&limit=12')->'data') loop
        inserted := false;
        insert into payments (center_id, profile_id, concept, amount, method, plan_id, stripe_ref, created_at)
        values (p.center_id, p.id, pname || ' (renovación)', (inv->>'amount_paid')::numeric / 100, 'Tarjeta (Stripe)', p.subs->>'plan', inv->>'id', to_timestamp((inv->>'created')::bigint))
        on conflict do nothing returning true into inserted;
        if inserted then
          update profiles set credits = credits + nclass where id = p.id;
          perform notify_user(p.center_id, p.id, 'Cuota renovada: ' || pname || ' (' || to_char((inv->>'amount_paid')::numeric / 100, 'FM999990.00') || ' €).' ||
            case when nclass > 0 then ' Se han añadido ' || n_units(p.center_id, nclass) || ' a tu bono.' else ' Sigues con tus clases fijas.' end);
          n := n + 1;
        end if;
      end loop;
      if sub->>'status' in ('canceled', 'incomplete_expired', 'unpaid') then
        perform fixed_unbook(p.id, now());
        update profiles set subs = null where id = p.id;
        perform notify_user(p.center_id, p.id, 'Tu cuota mensual ha terminado. Puedes volver a suscribirte cuando quieras desde Pagos.');
      else
        if sub->>'status' = 'past_due' and not coalesce((p.subs->>'pastdue')::boolean, false) then
          perform notify_user(p.center_id, p.id, 'No hemos podido cobrar tu cuota mensual. Revisa tu tarjeta: lo volveremos a intentar en los próximos días.');
          insert into notifs (center_id, to_admin, text) values (p.center_id, true,
            'No se ha podido cobrar la cuota de ' || trim(coalesce(p.ficha->>'nombre', '') || ' ' || coalesce(p.ficha->>'apellidos', '')) || '. Stripe lo reintentará.');
        end if;
        update profiles set subs = subs || jsonb_build_object('next', stripe_period_end(sub), 'cancelled', coalesce((sub->>'cancel_at_period_end')::boolean, false) or sub->>'cancel_at' is not null,
                                                              'ends', case when sub->>'cancel_at' is not null then (sub->>'cancel_at')::bigint * 1000
                                                                           when coalesce((sub->>'cancel_at_period_end')::boolean, false) then stripe_period_end(sub) end,
                                                              'pastdue', sub->>'status' = 'past_due')
        where id = p.id;
        perform fixed_book(p.id);
      end if;
    exception when others then null;
    end;
  end loop;
  return n;
end $$;

-- Bajas de la cuota: el socio no puede cancelarla desde la app; avisa a recepción con 15 días de antelación y recepción la tramita.
-- p_when: 'period' = termina al final del mes ya pagado (no hay más cobros); 'next' = se cobra una vez más y termina al final de ese mes;
-- 'resume' = anular la baja.
drop function if exists stripe_sub_cancel(boolean);
create or replace function admin_sub_cancel(p_uid uuid, p_when text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a profiles; p profiles; sub jsonb; f jsonb; ends bigint; nm text;
begin
  a := require_admin();
  select * into p from profiles where id = p_uid and center_id = a.center_id;
  if p.id is null or p.subs is null then raise exception 'NOT_FOUND'; end if;
  if nullif(p.subs->>'stripe', '') is null then
    -- Cuota sin Stripe (pago de prueba o en recepción): solo se marca.
    ends := case when p_when = 'next' then ms(to_timestamp((p.subs->>'next')::bigint / 1000.0) + interval '1 month') else (p.subs->>'next')::bigint end;
    update profiles set subs = (subs - 'askedBaja') || jsonb_build_object('cancelled', p_when <> 'resume', 'ends', case when p_when <> 'resume' then ends end) where id = p.id returning subs into sub;
    if p_when <> 'resume' then perform fixed_unbook(p.id, to_timestamp(ends / 1000.0)); else perform fixed_book(p.id); end if;
    return sub;
  end if;
  sub := stripe_api(a.center_id, 'GET', 'subscriptions/' || (p.subs->>'stripe'));
  if p_when = 'period' then f := jsonb_build_object('cancel_at_period_end', 'true');
  elsif p_when = 'next' then
    ends := ms(to_timestamp(stripe_period_end(sub) / 1000.0) + interval '1 month');
    f := jsonb_build_object('cancel_at', (ends / 1000)::text, 'proration_behavior', 'none');
  elsif p_when = 'resume' then
    f := case when coalesce((sub->>'cancel_at_period_end')::boolean, false) then jsonb_build_object('cancel_at_period_end', 'false') else jsonb_build_object('cancel_at', '') end;
  else raise exception 'NOT_FOUND'; end if;
  sub := stripe_api(a.center_id, 'POST', 'subscriptions/' || (p.subs->>'stripe'), f);
  ends := case when p_when = 'resume' then null when p_when = 'next' then ends else stripe_period_end(sub) end;
  update profiles set subs = (subs - 'askedBaja') || jsonb_build_object('cancelled', p_when <> 'resume', 'ends', ends, 'next', stripe_period_end(sub)) where id = p.id returning subs into sub;
  if p_when <> 'resume' then perform fixed_unbook(p.id, to_timestamp(ends / 1000.0)); else perform fixed_book(p.id); end if;
  nm := coalesce(plan_of((select c from centers c where c.id = p.center_id), p.subs->>'plan')->>'name', 'cuota mensual');
  perform notify_user(p.center_id, p.id, case when p_when = 'resume' then 'Hemos anulado la baja de tu ' || lower(nm) || ': sigue activa y se renovará como siempre.'
    else 'Hemos tramitado la baja de tu ' || lower(nm) || '. Sigue activa hasta el ' || to_char(to_timestamp(ends / 1000.0) at time zone 'Europe/Madrid', 'DD/MM/YYYY') ||
         case when p_when = 'next' then ', con un último cobro el ' || to_char(to_timestamp(stripe_period_end(sub) / 1000.0) at time zone 'Europe/Madrid', 'DD/MM/YYYY') || '.' else '. No habrá más cobros.' end end);
  return sub;
end $$;

-- Recepción: guardar la clave secreta de Stripe (vacía = no cambiarla; «borrar» = desconectar).
create or replace function admin_stripe_save(p_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a profiles; k text := trim(coalesce(p_key, ''));
begin
  a := require_admin();
  if lower(k) = 'borrar' then k := ''; elsif k !~ '^(sk|rk)_(test|live)_[A-Za-z0-9_]+$' then raise exception 'BAD_KEY'; end if;
  insert into stripe_settings (center_id, secret_key) values (a.center_id, k)
  on conflict (center_id) do update set secret_key = excluded.secret_key, updated_at = now();
  return stripe_info(a.center_id, true);
end $$;

-- Recepción: comprobar la conexión. Devuelve el nombre de la cuenta, el texto del extracto bancario y el modo.
create or replace function admin_stripe_test() returns jsonb
language plpgsql security definer set search_path = public as $$
declare a profiles; j jsonb;
begin
  a := require_admin();
  j := stripe_api(a.center_id, 'GET', 'account');
  return jsonb_build_object('name', coalesce(j#>>'{settings,dashboard,display_name}', j#>>'{business_profile,name}', ''),
    'descriptor', coalesce(j#>>'{settings,payments,statement_descriptor}', ''), 'charges', coalesce((j->>'charges_enabled')::boolean, false))
    || stripe_info(a.center_id, true);
end $$;

select cron.schedule('stripe-pagos', '*/2 * * * *', 'select public.stripe_sync()');
select cron.schedule('stripe-cuotas', '20 * * * *', 'select public.stripe_renewals()');

-- ---------- cuotas por días fijos y clases recuperables ----------
-- Una cuota (bono con recurring) no da clases contadas: da 1 o 2 días por semana (plan.days) con día, hora y actividad fijos
-- (subs.slots = [{"d":1,"t":"09:00","k":"Reformer"}, …], d = día de la semana, 0 = domingo). El socio queda apuntado solo
-- a esas clases mientras la cuota esté pagada (hasta subs.next, o subs.ends si hay baja). Los meses de 5 semanas tienen 5 clases.
-- Si cancela una clase fija con la antelación de Ajustes (cfg.cancel), gana una clase recuperable que vale hasta el final del mes
-- siguiente; como mucho 2 por mes (cfg.recov, 2 por defecto). Para reservar otra clase se gasta antes una recuperable que el bono.
alter table bookings add column if not exists src text not null default 'credit';   -- credit | recov | fixed | type

-- ---------- sesiones privadas, dúo y descuento familiar (17/12) ----------
-- Una reserva puede llevar un acompañante sin cuenta (guests = 1): ocupa 2 plazas y gasta 2 clases.
alter table bookings add column if not exists guests int not null default 0;
-- Sesiones sueltas que crea recepción (privadas a demanda). Con for_profile, solo las ve y reserva esa persona.
alter table classes add column if not exists extra boolean not null default false;
alter table classes add column if not exists for_profile uuid references profiles(id) on delete cascade;
-- Clases de bonos de una actividad concreta, p. ej. {"Privada dúo": 2}. Solo valen para esa actividad.
alter table profiles add column if not exists tcredits jsonb not null default '{}';
-- Descuento familiar: lo marca recepción en la ficha y se aplica en bonos y cuotas (cfg.family %, 10 por defecto).
alter table profiles add column if not exists family boolean not null default false;

create table if not exists recoveries (
  id bigserial primary key,
  center_id text not null references centers(id) on delete cascade,
  profile_id uuid not null references profiles(id) on delete cascade,
  earned date not null,            -- primer día del mes de la clase cancelada
  expires date not null,           -- último día en que se puede usar
  from_class uuid,
  used_class uuid,
  used_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists recoveries_profile on recoveries (profile_id, expires);
alter table recoveries enable row level security;
revoke all on recoveries from anon, authenticated;

create table if not exists fixed_skips (     -- clases fijas que el socio ha cancelado: no se le vuelven a apuntar
  profile_id uuid not null references profiles(id) on delete cascade,
  class_id uuid not null references classes(id) on delete cascade,
  primary key (profile_id, class_id)
);
alter table fixed_skips enable row level security;
revoke all on fixed_skips from anon, authenticated;

create or replace function recov_list(p_profile uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'expires', r.expires) order by r.expires, r.id), '[]'::jsonb)
  from recoveries r where r.profile_id = p_profile and r.used_at is null and r.expires >= today_es()
$$;

-- Plazas ocupadas de una clase (una reserva con acompañante cuenta 2).
create or replace function seats(p_class uuid) returns int
language sql stable security definer set search_path = public as $$
  select coalesce(sum(1 + b.guests), 0)::int from bookings b where b.class_id = p_class and b.status = 'booked'
$$;

-- ¿Esta actividad tiene su propio bono (p. ej. «Privada dúo»)? Entonces solo se reserva con clases de ese bono.
create or replace function type_only(c centers, p_type text) returns boolean
language sql stable set search_path = public as $$
  select exists (select 1 from jsonb_array_elements(case when jsonb_typeof(c.cfg->'plans') = 'array' then c.cfg->'plans' else '[]'::jsonb end) x
                 where x->>'type' = p_type and not coalesce((x->>'recurring')::boolean, false))
$$;

-- Gasta p_n clases para reservar: primero las del bono de esa actividad, si lo tiene; si la actividad no tiene bono propio,
-- una recuperable (la que caduca antes, solo para 1 plaza) o las del bono normal. Devuelve de dónde salieron (type | recov | credit) o null.
drop function if exists take_credit(uuid, uuid);
create or replace function take_credit(p_profile uuid, p_class uuid, p_n int default 1) returns text
language plpgsql security definer set search_path = public as $$
declare k classes; c centers; rid bigint; cr int; tc int;
begin
  select * into k from classes where id = p_class;
  select * into c from centers where id = k.center_id;
  select credits, coalesce((tcredits->>k.type)::int, 0) into cr, tc from profiles where id = p_profile for update;
  if tc >= p_n then
    update profiles set tcredits = jsonb_set(tcredits, array[k.type], to_jsonb(tc - p_n)) where id = p_profile;
    return 'type';
  end if;
  if type_only(c, k.type) then return null; end if;
  if p_n = 1 then
    select r.id into rid from recoveries r where r.profile_id = p_profile and r.used_at is null and r.expires >= today_es()
     order by r.expires, r.id limit 1 for update;
    if rid is not null then
      update recoveries set used_at = now(), used_class = p_class where id = rid;
      return 'recov';
    end if;
  end if;
  if cr >= p_n then
    update profiles set credits = credits - p_n where id = p_profile;
    return 'credit';
  end if;
  return null;
end $$;

drop function if exists has_credit(uuid);
create or replace function has_credit(p_profile uuid, p_class uuid, p_n int default 1) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare k classes; c centers; p profiles;
begin
  select * into k from classes where id = p_class;
  select * into c from centers where id = k.center_id;
  select * into p from profiles where id = p_profile;
  if coalesce((p.tcredits->>k.type)::int, 0) >= p_n then return true; end if;
  if type_only(c, k.type) then return false; end if;
  return p.credits >= p_n or (p_n = 1 and exists (select 1 from recoveries r where r.profile_id = p_profile and r.used_at is null and r.expires >= today_es()));
end $$;

-- Devuelve lo gastado en una reserva cancelada a tiempo (las clases fijas van aparte: dan una recuperable).
create or replace function give_back(p_profile uuid, k classes, b bookings) returns void
language plpgsql security definer set search_path = public as $$
begin
  if b.src = 'type' then
    update profiles set tcredits = jsonb_set(tcredits, array[k.type], to_jsonb(coalesce((tcredits->>k.type)::int, 0) + 1 + b.guests)) where id = p_profile;
  elsif b.src = 'recov' then
    update recoveries set used_at = null, used_class = null where profile_id = p_profile and used_class = k.id;
  elsif b.src = 'credit' then
    update profiles set credits = credits + 1 + b.guests where id = p_profile;
  end if;
end $$;

-- Descuento familiar (%) del centro y precio con ese descuento para quien lo tiene.
create or replace function fam_pct(c centers) returns int
language sql stable set search_path = public as $$
  select least(90, greatest(0, coalesce(nullif(c.cfg->>'family', '')::int, 10)))
$$;
create or replace function fam_price(c centers, p profiles, v numeric) returns numeric
language sql stable set search_path = public as $$
  select case when v is null then null when p.family then round(v * (100 - fam_pct(c)) / 100.0, 2) else v end
$$;

-- Recepción crea una sesión suelta (privada o dúo a demanda). p_for: solo para ese socio (la ve y la reserva solo él).
create or replace function admin_class_add(p_date date, p_time text, p_type text, p_instr text, p_cap int, p_for uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare a profiles; k classes; st timestamptz;
begin
  a := require_admin();
  if coalesce(p_time, '') !~ '^\d{2}:\d{2}$' or nullif(trim(coalesce(p_type, '')), '') is null or p_cap is null or p_cap not between 1 and 60 then raise exception 'BAD_INPUT'; end if;
  if p_for is not null and not exists (select 1 from profiles where id = p_for and center_id = a.center_id and role = 'socio') then raise exception 'NOT_FOUND'; end if;
  st := (p_date + p_time::time) at time zone 'Europe/Madrid';
  if st <= now() then raise exception 'STARTED'; end if;
  insert into classes (center_id, date, time, type, instr, level, cap, starts_at, extra, for_profile)
  values (a.center_id, p_date, p_time, trim(p_type), coalesce(p_instr, ''), case when p_for is null then 'Todos' else 'Privada' end, p_cap, st, true, p_for)
  on conflict (center_id, date, time, type) do nothing returning * into k;
  if k.id is null then raise exception 'EXISTS'; end if;
  if p_for is not null then
    perform notify_user(a.center_id, p_for, 'Te hemos preparado una sesión: ' || class_label(k) || '. Resérvala en Horario.');
  end if;
  return k.id;
end $$;

-- Recepción anula una sesión suelta: devuelve las clases a quien la tenía reservada y le avisa.
create or replace function admin_class_del(p_class uuid) returns void
language plpgsql security definer set search_path = public as $$
declare a profiles; k classes; b bookings;
begin
  a := require_admin();
  select * into k from classes where id = p_class and center_id = a.center_id and extra for update;
  if not found then raise exception 'NOT_FOUND'; end if;
  for b in select * from bookings where class_id = k.id loop
    if b.status = 'booked' and k.starts_at > now() then perform give_back(b.profile_id, k, b); end if;
    perform notify_user(k.center_id, b.profile_id, 'Se ha anulado la sesión de ' || class_label(k) || '.' ||
      case when b.status = 'booked' and k.starts_at > now() then ' Te devolvemos ' || n_units(k.center_id, 1 + b.guests) || ' al bono.' else '' end);
  end loop;
  delete from classes where id = k.id;
end $$;

-- Recepción marca o quita el descuento familiar. Si tiene cuota, se cambia también el precio de los próximos meses (en Stripe, sin prorratear).
create or replace function admin_set_family(p_uid uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a profiles; p profiles; c centers; pl jsonb; base numeric; newp numeric; sub jsonb; it jsonb; pct int;
begin
  a := require_admin();
  select * into p from profiles where id = p_uid and center_id = a.center_id and role = 'socio' for update;
  if not found then raise exception 'NOT_FOUND'; end if;
  select * into c from centers where id = a.center_id;
  pct := fam_pct(c);
  if p.family is not distinct from p_on then return jsonb_build_object('family', p_on); end if;
  update profiles set family = p_on where id = p.id;
  if p.subs is not null then
    pl := plan_of(c, p.subs->>'plan');
    base := coalesce((pl->>'price')::numeric, (p.subs->>'price')::numeric);
    newp := case when p_on then round(base * (100 - pct) / 100.0, 2) else base end;
    if nullif(p.subs->>'stripe', '') is not null then
      sub := stripe_api(c.id, 'GET', 'subscriptions/' || (p.subs->>'stripe'));
      it := sub->'items'->'data'->0;
      perform stripe_api(c.id, 'POST', 'subscriptions/' || (p.subs->>'stripe'), jsonb_build_object(
        'items[0][id]', it->>'id', 'items[0][price_data][currency]', 'eur', 'items[0][price_data][product]', it->'price'->>'product',
        'items[0][price_data][unit_amount]', round(newp * 100)::text, 'items[0][price_data][recurring][interval]', 'month', 'proration_behavior', 'none'));
    end if;
    -- Precio de bienvenida: en Stripe es un descuento fijo (cupón), así que se resta del precio nuevo; sin Stripe, se recalcula.
    update profiles set subs = subs || jsonb_build_object('price', newp, 'intro',
      case when nullif(subs->>'intro', '') is null then null
           when nullif(subs->>'stripe', '') is not null then newp - (coalesce((subs->>'price')::numeric, base) - (subs->>'intro')::numeric)
           else coalesce(round(nullif(pl->>'intro', '')::numeric * case when p_on then (100 - pct) / 100.0 else 1 end, 2), (subs->>'intro')::numeric) end)
    where id = p.id;
  end if;
  perform notify_user(c.id, p.id, case when p_on then 'Ya tienes el descuento familiar del ' || pct || ' %: se aplica en tus bonos y en tu cuota mensual.'
                                       else 'Se ha quitado el descuento familiar de tu cuenta.' end);
  return jsonb_build_object('family', p_on, 'price', newp);
end $$;

-- Días por semana de una cuota (los bonos antiguos sin «days»: 2 si daban 8 clases o más).
create or replace function plan_days(pl jsonb) returns int
language sql immutable set search_path = public as $$
  select greatest(1, least(5, coalesce(nullif(pl->>'days', '')::int, case when coalesce((pl->>'classes')::int, 0) >= 8 then 2 else 1 end)))
$$;

create or replace function slot_text(s jsonb) returns text
language sql immutable set search_path = public as $$
  select (array['domingo','lunes','martes','miércoles','jueves','viernes','sábado'])[(s->>'d')::int + 1] || ' ' || (s->>'t') || ' (' || (s->>'k') || ')'
$$;
create or replace function slots_text(ss jsonb) returns text
language sql immutable set search_path = public as $$
  select coalesce(string_agg(slot_text(s), ', ' order by (s->>'d')::int, s->>'t'), '') from jsonb_array_elements(coalesce(ss, '[]'::jsonb)) s
$$;

-- Cuántas cuotas activas tienen ya ese hueco (para no vender más plazas fijas que el cupo).
create or replace function slot_taken(p_center text, s jsonb, p_except uuid) returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from profiles x, jsonb_array_elements(coalesce(x.subs->'slots', '[]'::jsonb)) y
  where x.center_id = p_center and x.id is distinct from p_except and x.subs is not null
    and (y->>'d') = (s->>'d') and y->>'t' = s->>'t' and y->>'k' = s->>'k'
$$;

-- Comprueba los días elegidos para una cuota y los devuelve limpios.
create or replace function slots_check(c centers, pl jsonb, p_slots jsonb, p_profile uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s jsonb; e jsonb; out jsonb := '[]'; cap int; days int := plan_days(pl);
begin
  if jsonb_typeof(p_slots) <> 'array' or jsonb_array_length(p_slots) <> days then raise exception 'BAD_SLOTS'; end if;
  for s in select * from jsonb_array_elements(p_slots) loop
    select x into e from jsonb_array_elements(coalesce(c.week -> (s->>'d'), '[]'::jsonb)) x where x->>0 = s->>'t' and x->>1 = s->>'k' limit 1;
    if e is null then raise exception 'BAD_SLOTS'; end if;
    if nullif(pl->>'type', '') is not null and s->>'k' <> pl->>'type' then raise exception 'BAD_SLOTS'; end if;
    if exists (select 1 from jsonb_array_elements(out) o where o->>'d' = s->>'d') then raise exception 'BAD_SLOTS'; end if;
    cap := coalesce((e->>4)::int, (c.cfg->>'cap')::int, 8);
    if slot_taken(c.id, s, p_profile) >= cap then raise exception 'SLOT_FULL'; end if;
    out := out || jsonb_build_object('d', (s->>'d')::int, 't', s->>'t', 'k', s->>'k');
  end loop;
  return out;
end $$;

-- Da una clase recuperable por una clase fija cancelada (o sin plaza). Devuelve la fecha de caducidad, o null si ya tiene el máximo del mes.
create or replace function give_recovery(p profiles, k classes, p_force boolean) returns date
language plpgsql security definer set search_path = public as $$
declare m date := date_trunc('month', k.date)::date; mx int; exp date;
begin
  select coalesce(nullif(cfg->>'recov', '')::int, 2) into mx from centers where id = p.center_id;
  if not p_force and (select count(*) from recoveries r where r.profile_id = p.id and r.earned = m) >= mx then return null; end if;
  exp := (m + interval '2 months' - interval '1 day')::date;
  insert into recoveries (center_id, profile_id, earned, expires, from_class) values (p.center_id, p.id, m, exp, k.id);
  return exp;
end $$;

-- Apunta al socio de cuota a sus clases fijas del periodo pagado.
create or replace function fixed_book(p_profile uuid) returns int
language plpgsql security definer set search_path = public as $$
declare p profiles; k classes; upto timestamptz; n int := 0; nb int; exp date;
begin
  select * into p from profiles where id = p_profile;
  if p.subs is null or jsonb_typeof(p.subs->'slots') <> 'array' then return 0; end if;
  upto := to_timestamp(coalesce(nullif(p.subs->>'ends', '')::bigint, nullif(p.subs->>'next', '')::bigint, 0) / 1000.0);
  for k in select x.* from classes x where x.center_id = p.center_id and x.starts_at > now() and x.starts_at < upto
             and exists (select 1 from jsonb_array_elements(p.subs->'slots') s
                          where (s->>'d')::int = extract(dow from x.date)::int and s->>'t' = x.time and s->>'k' = x.type)
             and not exists (select 1 from bookings b where b.class_id = x.id and b.profile_id = p.id)
             and not exists (select 1 from fixed_skips f where f.class_id = x.id and f.profile_id = p.id)
           order by x.starts_at for update of x loop
    nb := seats(k.id);
    insert into fixed_skips (profile_id, class_id) values (p.id, k.id) on conflict do nothing;
    if nb < k.cap then
      insert into bookings (class_id, profile_id, status, src) values (k.id, p.id, 'booked', 'fixed');
      n := n + 1;
    else
      exp := give_recovery(p, k, true);
      perform notify_user(p.center_id, p.id, 'Tu clase fija de ' || class_label(k) || ' está completa. Te damos una clase para recuperar hasta el ' || to_char(exp, 'DD/MM') || '.');
      insert into notifs (center_id, to_admin, text) values (p.center_id, true,
        'No había plaza para la clase fija de ' || trim(coalesce(p.ficha->>'nombre', '') || ' ' || coalesce(p.ficha->>'apellidos', '')) || ' en ' || class_label(k) || '. Se le ha dado una clase recuperable.');
    end if;
  end loop;
  return n;
end $$;

-- Quita las clases fijas a partir de una fecha (baja o fin de la cuota) y deja pasar a la lista de espera.
create or replace function fixed_unbook(p_profile uuid, p_from timestamptz) returns void
language plpgsql security definer set search_path = public as $$
declare k uuid;
begin
  for k in select b.class_id from bookings b join classes x on x.id = b.class_id
            where b.profile_id = p_profile and b.src = 'fixed' and x.starts_at >= greatest(p_from, now()) loop
    delete from bookings where class_id = k and profile_id = p_profile;
    delete from fixed_skips where class_id = k and profile_id = p_profile;
    perform promote(k);
  end loop;
end $$;

-- Cada hora (minuto 40): crea las clases de las próximas 4 semanas y apunta a cada socio de cuota a sus clases fijas.
create or replace function fixed_book_all() returns int
language plpgsql security definer set search_path = public as $$
declare c text; p uuid; n int := 0;
begin
  for c in select id from centers loop perform ensure_classes(c); end loop;
  for p in select id from profiles where jsonb_typeof(subs->'slots') = 'array' loop
    begin n := n + fixed_book(p); exception when others then null; end;
  end loop;
  return n;
end $$;
select cron.schedule('clases-fijas', '40 * * * *', 'select public.fixed_book_all()');

-- Solo las funciones públicas de la app se pueden llamar desde fuera.
do $$ declare f text; begin
  foreach f in array array['me_profile()','ensure_classes(text)','notify_user(text,uuid,text)','promote(uuid)','require_admin()','handle_new_user()',
                           'start_day(centers)','plan_of(centers,text)','code_pct(centers,text,text)','plan_sold(centers,boolean)','bump_rev()','lite_ficha(jsonb)',
                           'done_count(uuid,timestamptz,timestamptz)','award_rewards(uuid)','reward_progress(profiles)',
                           'send_mail(text,text,text,text,text,text)','remind_texts(centers,classes,text)','welcome_texts(centers,text,jsonb,boolean)','send_reminders()','mail_info(text)','test_to(text,text)',
                           'n_units(text,int)','stripe_key(text)','stripe_on(text)','stripe_info(text,boolean)','url_enc(text)','form_enc(jsonb)','stripe_api(text,text,text,jsonb)',
                           'stripe_period_end(jsonb)','shop_lines(centers,jsonb)','shop_place(profiles,jsonb,text,text)','plan_quote(centers,text,text,int)',
                           'stripe_fulfil(text,jsonb)','stripe_check(text)','stripe_sync()','stripe_renewals()',
                           'recov_list(uuid)','take_credit(uuid,uuid,int)','has_credit(uuid,uuid,int)','seats(uuid)','type_only(centers,text)','give_back(uuid,classes,bookings)',
                           'fam_pct(centers)','fam_price(centers,profiles,numeric)','plan_days(jsonb)','slot_text(jsonb)','slots_text(jsonb)','slot_taken(text,jsonb,uuid)',
                           'slots_check(centers,jsonb,jsonb,uuid)','give_recovery(profiles,classes,boolean)','fixed_book(uuid)','fixed_unbook(uuid,timestamptz)','fixed_book_all()'] loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
  end loop;
  foreach f in array array['hydrate()','book_class(uuid,boolean)','cancel_booking(uuid)','buy_plan(text,text,text,jsonb)','check_code(text)','my_rev()','client_media(uuid[])','push(jsonb)',
                           'admin_create_client(jsonb)','admin_add_credits(uuid,int,numeric,text,text,text)','admin_baja(uuid)','save_config(text,jsonb,jsonb)',
                           'clock(text,double precision,double precision,real)','clock_month(text,uuid)','admin_clock_add(uuid,text,timestamptz,text)','admin_set_staff(text,text)',
                           'save_worker(uuid,jsonb)','equipo_access(text,boolean)',
                           'client_history(uuid)','admin_stats(int)','admin_reward_delivered(bigint)',
                           'admin_expense(date,text,text,numeric)','admin_expense_del(bigint)','admin_income(date,text,numeric,text)','shop_order(jsonb,text)','admin_order_status(bigint,text)','tienda_access(text)',
                           'admin_mail_save(text,text,text)','admin_mail_test()','admin_mail_status(bigint)','send_welcome(jsonb)','admin_send_welcome(uuid,jsonb)','admin_welcome_test()',
                           'stripe_checkout(text,text,text,jsonb,text,jsonb)','stripe_confirm(text)','admin_sub_cancel(uuid,text)','admin_stripe_save(text)','admin_stripe_test()',
                           'admin_class_add(date,text,text,text,int,uuid)','admin_class_del(uuid)','admin_set_family(uuid,boolean)'] loop
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
  revoke execute on function public_info(text) from public;
  grant execute on function public_info(text) to anon, authenticated;
end $$;

-- ---------- cambios de actividades (pilates) ----------
-- 2026-10-30: se retira Prenatal y Stretch & Flow pasa a llamarse Stretch. Se puede ejecutar varias veces.
update classes k set type = 'Stretch' where k.type = 'Stretch & Flow';
delete from classes k where k.type = 'Prenatal' and not exists (select 1 from bookings b where b.class_id = k.id);
update centers c set week = (select coalesce(jsonb_object_agg(e.d, (select coalesce(jsonb_agg(case when r->>1 = 'Stretch & Flow' then jsonb_set(r, '{1}', '"Stretch"') else r end), '[]'::jsonb)
                                                            from jsonb_array_elements(e.list) r where r->>1 <> 'Prenatal')), '{}'::jsonb)
                             from jsonb_each(c.week) e(d, list))
 where c.week::text like '%Prenatal%' or c.week::text like '%Stretch & Flow%';

-- ---------- el centro ----------
insert into centers (id, name, cfg) values ('alento', 'Alento', '{"cap":8,"wait":2,"cancel":12,"unit":"clase","sector":"pilates"}')
on conflict (id) do nothing;

-- DESPUÉS de crear tu cuenta en la app, conviértete en recepción cambiando el email y ejecutando solo esta línea:
-- update profiles set role = 'admin' where lower(email) = lower('TU_EMAIL@ejemplo.com');
