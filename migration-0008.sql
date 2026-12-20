-- ============================================================
-- המפקד האחרון — מיגרציה 0008: טיימר תור 15 שניות, יציאה/פרישה
-- מריצים ב-Supabase Dashboard -> SQL Editor (פרויקט last-commander
-- rjcgeirxeuosxaaherxh). אידמפוטנטי, לא מוחק נתונים.
-- הדדליין נשמר במצב המשחק בשרת. כל לקוח מחובר יכול לקרוא
-- timeout_move אחרי הדדליין; השרת בודק את הזמן ובוחר מהלך חוקי
-- רנדומלי לשחקן שתורו עבר, גם אם הוא בלובי/מנותק.
-- פרישה: השחקן מודח, מאבד את דמי הכניסה ולא מקבל נקודות ניצחון.
-- ב-1v1 היריב מנצח מיד ומקבל את הפרס; ב-3/4 המשחק ממשיך.
-- ============================================================

create or replace function public.start_match_internal(p_match_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_match   public.matches;
  v_deck    integer[] := public.shuffled_deck();
  v_pos     integer := 1;
  v_players jsonb := '[]'::jsonb;
  v_first   uuid;
  r         record;
begin
  select * into v_match from public.matches where id = p_match_id for update;
  if not found then
    raise exception 'match_not_found';
  end if;
  if v_match.status <> 'waiting' then
    return to_jsonb(v_match);
  end if;
  if (select count(*) from public.match_players where match_id = p_match_id) < 2 then
    raise exception 'not_enough_players';
  end if;
  -- בדיוק חבילה אחת מלאה וטרייה: 52 קלפים ייחודיים 0..51 בכל משחק.
  if coalesce(array_length(v_deck, 1), 0) <> 52
     or (select count(distinct c) from unnest(v_deck) as c) <> 52
     or exists (select 1 from unnest(v_deck) as c where c < 0 or c > 51) then
    raise exception 'invalid_deck';
  end if;

  -- גביית כניסה: 10 מטבעות מכל שחקן, פעם אחת, כשהמשחק מתחיל.
  if not coalesce(v_match.entry_charged, false) then
    if exists (select 1 from public.match_players mp
               join public.profiles pr on pr.id = mp.user_id
               where mp.match_id = p_match_id and pr.coins < 10) then
      raise exception 'not_enough_coins';
    end if;
    update public.profiles pr set coins = coins - 10
    from public.match_players mp
    where mp.match_id = p_match_id and pr.id = mp.user_id;
    insert into public.coin_transactions (user_id, amount, kind, match_id)
    select mp.user_id, -10, 'entry', p_match_id
    from public.match_players mp where mp.match_id = p_match_id;
    update public.matches
    set entry_charged = true,
        prize = floor((select count(*) from public.match_players
                       where match_id = p_match_id) * 10 * 0.9)::integer
    where id = p_match_id
    returning * into v_match;
  end if;

  for r in
    select mp.user_id, mp.seat, p.display_name, p.avatar_id
    from public.match_players mp
    join public.profiles p on p.id = mp.user_id
    where mp.match_id = p_match_id
    order by mp.seat
  loop
    if v_first is null then
      v_first := r.user_id;
    end if;
    v_players := v_players || jsonb_build_object(
      'user_id', r.user_id,
      'seat', r.seat,
      'display_name', r.display_name,
      'avatar_id', coalesce(r.avatar_id, 'commander'),
      'hp', (v_deck[v_pos] % 13) + 1 + (v_deck[v_pos + 1] % 13) + 1,
      'shield', public.card_json(v_deck[v_pos + 2]),
      'shield_v', (v_deck[v_pos + 2] % 13) + 1,
      'alive', true,
      'life_cards', jsonb_build_array(
        public.life_card_json(v_deck[v_pos]),
        public.life_card_json(v_deck[v_pos + 1])));
    v_pos := v_pos + 3;
  end loop;

  insert into public.match_secrets (match_id, deck, discard)
  values (p_match_id, to_jsonb(v_deck[v_pos:]), '[]'::jsonb)
  on conflict (match_id) do update
    set deck = excluded.deck, discard = '[]'::jsonb;

  update public.matches
  set status = 'active',
      started_at = now(),
      state = jsonb_build_object(
        'players', v_players,
        'turn_user_id', v_first,
        'turn_seconds', 15,
        'turn_deadline', to_jsonb(now() + interval '15 seconds'),
        'server_now', to_jsonb(now()),
        'deck_count', 52 - (v_pos - 1),
        'discard_count', 0,
        'deck_version', 2,
        'move_number', 0,
        'last_move', null,
        'winner_id', null)
  where id = p_match_id
  returning * into v_match;

  return to_jsonb(v_match);
end;
$$;


create or replace function public.apply_move_internal(
  p_match_id  uuid,
  p_actor_id  uuid,
  p_action    text,
  p_target_id uuid default null,
  p_auto      boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid        uuid := p_actor_id;
  v_match      public.matches;
  v_players    jsonb;
  v_actor      jsonb;
  v_target     jsonb;
  v_actor_idx  integer;
  v_target_idx integer;
  v_target_id  uuid;
  v_deck       integer[];
  v_discard    integer[];
  v_drawn_code integer;
  v_drawn      integer;  -- ערך הקלף 1-13
  v_legacy     boolean;
  v_reshuffled boolean := false;
  v_old_shield_code integer;
  v_old_shield_v    integer;
  v_target_shield_v integer;
  v_hp         integer;
  v_damage     integer := 0;
  v_blocked    boolean := false;
  v_eliminated boolean := false;
  v_alive      integer := 0;
  v_winner     uuid;
  v_next_turn  uuid;
  v_state      jsonb;
  v_life       jsonb;
  v_left       integer;
  v_cur        integer;
  i            integer;
  j            integer;
begin
  if p_action not in ('fortify', 'plant', 'attack') then
    raise exception 'invalid_action';
  end if;

  select * into v_match from public.matches where id = p_match_id for update;
  if not found then
    raise exception 'match_not_found';
  end if;
  if v_match.status <> 'active' then
    raise exception 'match_not_active';
  end if;
  if (v_match.state ->> 'turn_user_id') is distinct from v_uid::text then
    raise exception 'not_your_turn' using errcode = '42501';
  end if;

  v_players := v_match.state -> 'players';
  v_legacy := coalesce((v_match.state ->> 'deck_version')::integer, 1) < 2;

  for i in 0 .. jsonb_array_length(v_players) - 1 loop
    if v_players -> i ->> 'user_id' = v_uid::text then
      v_actor_idx := i;
      v_actor := v_players -> i;
    end if;
  end loop;
  if v_actor is null or not (v_actor ->> 'alive')::boolean then
    raise exception 'not_alive' using errcode = '42501';
  end if;

  if p_action = 'fortify' then
    v_target_id := v_uid;
    v_target_idx := v_actor_idx;
    v_target := v_actor;
  else
    if p_target_id is null or p_target_id = v_uid then
      raise exception 'invalid_target';
    end if;
    v_target_id := p_target_id;
    for i in 0 .. jsonb_array_length(v_players) - 1 loop
      if v_players -> i ->> 'user_id' = v_target_id::text then
        v_target_idx := i;
        v_target := v_players -> i;
      end if;
    end loop;
    if v_target is null or not (v_target ->> 'alive')::boolean then
      raise exception 'invalid_target';
    end if;
  end if;

  -- שליפה מהקופה הסודית; כשהיא נגמרת מערבבים את הזרוקים חזרה.
  -- קלפים שבמשחק לא נמצאים בזרוקים ולכן לא חוזרים לערבוב.
  select array(select x::integer from jsonb_array_elements_text(deck) as x),
         array(select x::integer from jsonb_array_elements_text(discard) as x)
    into v_deck, v_discard
  from public.match_secrets
  where match_id = p_match_id
  for update;
  if not found then
    raise exception 'match_secrets_missing';
  end if;

  if coalesce(array_length(v_deck, 1), 0) = 0 then
    if coalesce(array_length(v_discard, 1), 0) = 0 then
      raise exception 'deck_empty';
    end if;
    select array_agg(card order by random()) into v_deck
    from unnest(v_discard) as card;
    v_discard := '{}'::integer[];
    v_reshuffled := true;
  end if;

  v_drawn_code := v_deck[1];
  if array_length(v_deck, 1) = 1 then
    v_deck := '{}'::integer[];
  else
    v_deck := v_deck[2:];
  end if;
  v_drawn := case when v_legacy then v_drawn_code else (v_drawn_code % 13) + 1 end;

  -- המגן הישן של היעד (לזרוקים בהתבצרות/שתילה)
  if v_legacy then
    v_old_shield_code := (v_target ->> 'shield')::integer;
    v_old_shield_v := v_old_shield_code;
  else
    v_old_shield_code := (v_target -> 'shield' ->> 'code')::integer;
    v_old_shield_v := (v_target ->> 'shield_v')::integer;
  end if;
  v_target_shield_v := v_old_shield_v;
  v_hp := (v_target ->> 'hp')::integer;

  if p_action = 'fortify' then
    v_discard := v_discard || v_old_shield_code;
    if v_legacy then
      v_actor := v_actor || jsonb_build_object('shield', v_drawn);
    else
      v_actor := v_actor || jsonb_build_object(
        'shield', public.card_json(v_drawn_code), 'shield_v', v_drawn);
    end if;
    v_target := v_actor;
  elsif p_action = 'plant' then
    v_discard := v_discard || v_old_shield_code;
    if v_legacy then
      v_target := v_target || jsonb_build_object('shield', v_drawn);
    else
      v_target := v_target || jsonb_build_object(
        'shield', public.card_json(v_drawn_code), 'shield_v', v_drawn);
    end if;
  else  -- attack
    v_discard := v_discard || v_drawn_code;
    if v_drawn > v_target_shield_v then
      v_damage := least(v_drawn - v_target_shield_v, v_hp);
      v_hp := v_hp - v_damage;
      v_eliminated := v_hp = 0;
      -- עדכון קלפי החיים: הנזק יורד מהקלף הראשון, אז מהשני (כמו בבוט)
      if not v_legacy then
        v_life := v_target -> 'life_cards';
        v_left := v_damage;
        for j in 0 .. 1 loop
          v_cur := (v_life -> j ->> 'cur')::integer;
          v_life := jsonb_set(v_life, array[j::text, 'cur'],
                              to_jsonb(greatest(v_cur - v_left, 0)));
          v_left := greatest(v_left - v_cur, 0);
        end loop;
        v_target := v_target || jsonb_build_object('life_cards', v_life);
      end if;
      v_target := v_target || jsonb_build_object(
        'hp', v_hp, 'alive', v_hp > 0);
    else
      v_blocked := true;  -- כולל תיקו: שלוף = מגן נבלם
    end if;
  end if;

  v_players := jsonb_set(v_players, array[v_actor_idx::text], v_actor);
  if v_target_idx <> v_actor_idx then
    v_players := jsonb_set(v_players, array[v_target_idx::text], v_target);
  end if;

  -- נקודות: חיסול 10; נקודה לכל 4 נזק מצטבר בפועל.
  if v_damage > 0 or v_eliminated then
    update public.profiles
    set points = points
          + (case when v_eliminated then 10 else 0 end)
          + ((damage_dealt + v_damage) / 4 - damage_dealt / 4),
        damage_dealt = damage_dealt + v_damage,
        eliminations = eliminations + (case when v_eliminated then 1 else 0 end)
    where id = v_uid;
  end if;

  for i in 0 .. jsonb_array_length(v_players) - 1 loop
    if (v_players -> i ->> 'alive')::boolean then
      v_alive := v_alive + 1;
      v_winner := (v_players -> i ->> 'user_id')::uuid;
    end if;
  end loop;
  if v_alive > 1 then
    v_winner := null;
  end if;

  if v_winner is not null then
    update public.profiles
    set wins = wins + 1, points = points + 30
    where id = v_winner;
    if coalesce(v_match.entry_charged, false) and not coalesce(v_match.entry_paid, false)
       and coalesce(v_match.prize, 0) > 0 then
      update public.profiles set coins = coins + v_match.prize where id = v_winner;
      insert into public.coin_transactions (user_id, amount, kind, match_id)
      values (v_winner, v_match.prize, 'payout', p_match_id);
      update public.matches set entry_paid = true where id = p_match_id;
    end if;
    update public.profiles
    set losses = losses + 1
    where id in (select user_id from public.match_players
                 where match_id = p_match_id)
      and id <> v_winner;
    v_next_turn := null;
  else
    for j in 1 .. jsonb_array_length(v_players) loop
      i := (v_actor_idx + j) % jsonb_array_length(v_players);
      if (v_players -> i ->> 'alive')::boolean then
        v_next_turn := (v_players -> i ->> 'user_id')::uuid;
        exit;
      end if;
    end loop;
  end if;

  v_state := jsonb_build_object(
    'players', v_players,
    'turn_user_id', v_next_turn,
    'turn_seconds', 15,
    'turn_deadline', case when v_next_turn is null then null else to_jsonb(now() + interval '15 seconds') end,
    'server_now', to_jsonb(now()),
    'deck_count', coalesce(array_length(v_deck, 1), 0),
    'discard_count', coalesce(array_length(v_discard, 1), 0),
    'deck_version', case when v_legacy then 1 else 2 end,
    'move_number', coalesce((v_match.state ->> 'move_number')::integer, 0) + 1,
    'last_move', jsonb_build_object(
      'user_id', v_uid,
      'action', p_action,
      'target_id', v_target_id,
      'drawn_card', case when v_legacy then to_jsonb(v_drawn)
                         else public.card_json(v_drawn_code) end,
      'old_shield_v', v_old_shield_v,
      'damage', v_damage,
      'blocked', v_blocked,
      'eliminated', v_eliminated,
      'reshuffled', v_reshuffled,
      'auto', p_auto,
      'at', now()),
    'winner_id', v_winner,
    'auto', p_auto);

  update public.match_secrets
  set deck = to_jsonb(v_deck), discard = to_jsonb(v_discard)
  where match_id = p_match_id;

  insert into public.moves (match_id, user_id, action, target_id, drawn_card, damage)
  values (p_match_id, v_uid, p_action, v_target_id, v_drawn, v_damage);

  update public.matches
  set state = v_state,
      status = case when v_winner is not null then 'finished' else status end,
      winner_id = coalesce(v_winner, winner_id),
      finished_at = case when v_winner is not null then now() else finished_at end
  where id = p_match_id
  returning * into v_match;

  return jsonb_build_object(
    'match', to_jsonb(v_match),
    'drawn_card', case when v_legacy then to_jsonb(v_drawn)
                       else public.card_json(v_drawn_code) end,
    'damage', v_damage,
    'blocked', v_blocked,
    'eliminated', v_eliminated,
    'winner_id', v_winner,
    'auto', p_auto);
end;
$$;

-- מהלך רגיל: רק השחקן שתורו, ורק לפני הדדליין בשרת.
create or replace function public.apply_move(
  p_match_id  uuid,
  p_action    text,
  p_target_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid   uuid := public.assert_active_user();
  v_match public.matches;
begin
  select * into v_match from public.matches where id = p_match_id for update;
  if not found then raise exception 'match_not_found'; end if;
  if v_match.status = 'active'
     and (v_match.state ->> 'turn_user_id') = v_uid::text
     and nullif(v_match.state ->> 'turn_deadline', '') is not null
     and now() > (v_match.state ->> 'turn_deadline')::timestamptz then
    raise exception 'turn_expired';
  end if;
  return public.apply_move_internal(p_match_id, v_uid, p_action, p_target_id, false);
end;
$$;

-- תום זמן: כל לקוח מחובר יכול להפעיל; השרת מאמת דדליין ובוחר רנדומלית.
create or replace function public.timeout_move(p_match_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_caller  uuid := public.assert_active_user();
  v_match   public.matches;
  v_actor   uuid;
  v_action  text;
  v_target  uuid;
  v_targets uuid[];
begin
  select * into v_match from public.matches where id = p_match_id for update;
  if not found then raise exception 'match_not_found'; end if;
  if v_match.status <> 'active' then raise exception 'match_not_active'; end if;
  if nullif(v_match.state ->> 'turn_deadline', '') is null then
    raise exception 'no_turn_deadline';
  end if;
  if now() < (v_match.state ->> 'turn_deadline')::timestamptz then
    raise exception 'turn_not_expired';
  end if;
  v_actor := nullif(v_match.state ->> 'turn_user_id', '')::uuid;
  if v_actor is null then raise exception 'no_turn_player'; end if;

  select array_agg((p ->> 'user_id')::uuid)
    into v_targets
  from jsonb_array_elements(v_match.state -> 'players') p
  where (p ->> 'user_id')::uuid <> v_actor
    and coalesce((p ->> 'alive')::boolean, false)
    and coalesce((p ->> 'hp')::integer, 0) > 0;
  if coalesce(array_length(v_targets, 1), 0) = 0 then
    raise exception 'no_legal_target';
  end if;

  v_action := (array['attack', 'fortify', 'plant'])[1 + floor(random() * 3)::integer];
  if v_action = 'fortify' then
    v_target := null;
  else
    v_target := v_targets[1 + floor(random() * array_length(v_targets, 1))::integer];
  end if;
  return public.apply_move_internal(p_match_id, v_actor, v_action, v_target, true);
end;
$$;

-- פרישה מהמשחק: הדחה מידית. יציאה ללובי אינה קוראת לפונקציה הזו.
create or replace function public.forfeit_match(p_match_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid       uuid := public.assert_active_user();
  v_match     public.matches;
  v_players   jsonb;
  v_player    jsonb;
  v_idx       integer;
  v_alive     integer := 0;
  v_winner    uuid;
  v_next_turn uuid;
  v_state     jsonb;
  v_life      jsonb;
  i           integer;
  j           integer;
begin
  select * into v_match from public.matches where id = p_match_id for update;
  if not found then raise exception 'match_not_found'; end if;
  if v_match.status <> 'active' then raise exception 'match_not_active'; end if;

  v_players := v_match.state -> 'players';
  for i in 0 .. jsonb_array_length(v_players) - 1 loop
    if v_players -> i ->> 'user_id' = v_uid::text then
      v_idx := i;
      v_player := v_players -> i;
    end if;
  end loop;
  if v_player is null then raise exception 'not_a_participant'; end if;
  if not coalesce((v_player ->> 'alive')::boolean, false)
     or coalesce((v_player ->> 'hp')::integer, 0) <= 0 then
    raise exception 'already_eliminated';
  end if;

  v_life := v_player -> 'life_cards';
  if jsonb_typeof(v_life) = 'array' then
    for j in 0 .. jsonb_array_length(v_life) - 1 loop
      if jsonb_typeof(v_life -> j) = 'object' then
        v_life := jsonb_set(v_life, array[j::text, 'cur'], '0'::jsonb);
      end if;
    end loop;
    v_player := v_player || jsonb_build_object('life_cards', v_life);
  end if;
  v_player := v_player || jsonb_build_object(
    'hp', 0, 'alive', false, 'forfeited', true);
  v_players := jsonb_set(v_players, array[v_idx::text], v_player);

  for i in 0 .. jsonb_array_length(v_players) - 1 loop
    if coalesce((v_players -> i ->> 'alive')::boolean, false)
       and coalesce((v_players -> i ->> 'hp')::integer, 0) > 0 then
      v_alive := v_alive + 1;
      v_winner := (v_players -> i ->> 'user_id')::uuid;
    end if;
  end loop;
  if v_alive > 1 then v_winner := null; end if;

  if v_winner is not null then
    update public.profiles
    set wins = wins + 1, points = points + 30
    where id = v_winner;
    if coalesce(v_match.entry_charged, false)
       and not coalesce(v_match.entry_paid, false)
       and coalesce(v_match.prize, 0) > 0 then
      update public.profiles set coins = coins + v_match.prize where id = v_winner;
      insert into public.coin_transactions (user_id, amount, kind, match_id)
      values (v_winner, v_match.prize, 'payout', p_match_id);
      update public.matches set entry_paid = true where id = p_match_id;
    end if;
    update public.profiles
    set losses = losses + 1
    where id in (select user_id from public.match_players where match_id = p_match_id)
      and id <> v_winner;
    v_next_turn := null;
  elsif (v_match.state ->> 'turn_user_id') = v_uid::text then
    for j in 1 .. jsonb_array_length(v_players) loop
      i := (v_idx + j) % jsonb_array_length(v_players);
      if coalesce((v_players -> i ->> 'alive')::boolean, false)
         and coalesce((v_players -> i ->> 'hp')::integer, 0) > 0 then
        v_next_turn := (v_players -> i ->> 'user_id')::uuid;
        exit;
      end if;
    end loop;
  else
    v_next_turn := nullif(v_match.state ->> 'turn_user_id', '')::uuid;
  end if;

  v_state := (v_match.state || jsonb_build_object(
    'players', v_players,
    'turn_user_id', v_next_turn,
    'turn_seconds', 15,
    'turn_deadline', case
      when v_next_turn is null then null
      when (v_match.state ->> 'turn_user_id') = v_uid::text
        then to_jsonb(now() + interval '15 seconds')
      else coalesce(v_match.state -> 'turn_deadline',
                    to_jsonb(now() + interval '15 seconds'))
    end,
    'server_now', to_jsonb(now()),
    'move_number', coalesce((v_match.state ->> 'move_number')::integer, 0) + 1,
    'last_move', jsonb_build_object(
      'user_id', v_uid,
      'action', 'forfeit',
      'target_id', v_uid,
      'drawn_card', null,
      'damage', 0,
      'blocked', false,
      'eliminated', true,
      'auto', false,
      'at', now()),
    'winner_id', v_winner));

  update public.matches
  set state = v_state,
      status = case when v_winner is not null then 'finished' else status end,
      winner_id = coalesce(v_winner, winner_id),
      finished_at = case when v_winner is not null then now() else finished_at end
  where id = p_match_id
  returning * into v_match;

  return jsonb_build_object(
    'match', to_jsonb(v_match),
    'forfeited', true,
    'winner_id', v_winner);
end;
$$;

revoke execute on function public.apply_move_internal(uuid, uuid, text, uuid, boolean)
  from public, anon, authenticated;
revoke execute on function public.apply_move(uuid, text, uuid) from public, anon;
revoke execute on function public.timeout_move(uuid) from public, anon;
revoke execute on function public.forfeit_match(uuid) from public, anon;
grant execute on function public.apply_move(uuid, text, uuid) to authenticated;
grant execute on function public.timeout_move(uuid) to authenticated;
grant execute on function public.forfeit_match(uuid) to authenticated;
