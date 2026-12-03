-- =====================================================================
-- LostLink - database UPDATE script
-- Run this whole file in: Supabase > SQL Editor > New query > Run
-- It brings an existing LostLink database up to date. It is safe to run
-- more than once, and it does not delete any data.
-- =====================================================================

-- 1. Student ID: "2" + 6 digits (e.g. 2412345), or ADMIN for the admin account
alter table user_profile drop constraint if exists user_profile_student_id_check;
alter table user_profile add constraint user_profile_student_id_check
    check (student_id ~ '^2[0-9]{6}$' or student_id = 'ADMIN') not valid;

-- 2. Phone: 012-3456789, 0123456789 or +60123456789. Optional for the admin.
alter table user_profile drop constraint if exists user_profile_phone_check;
alter table user_profile add constraint user_profile_phone_check
    check (phone ~ '^(\+?6)?01[0-9]-?[0-9]{7,8}$') not valid;
alter table user_profile alter column phone drop not null;

-- 3. Functions (latest versions)
create or replace function is_admin()
returns boolean
language sql stable security definer set search_path = public
as $$
    select exists (
        select 1 from user_profile
        where id = auth.uid() and role = 'Admin' and status = 'Active'
    );
$$;

create or replace function handle_new_user()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
    -- users made in the Supabase dashboard (the admin) have no register-form details
    if new.raw_user_meta_data ->> 'student_id' is null then
        return new;
    end if;
    insert into user_profile (id, name, student_id, email, phone)
    values (
        new.id,
        new.raw_user_meta_data ->> 'name',
        upper(new.raw_user_meta_data ->> 'student_id'),
        new.email,
        new.raw_user_meta_data ->> 'phone'
    );
    return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
    after insert on auth.users
    for each row execute function handle_new_user();

create or replace function check_registration(p_email text, p_student_id text)
returns text
language plpgsql stable security definer set search_path = public
as $$
begin
    if exists (select 1 from user_profile where lower(email) = lower(p_email)) then
        return 'This email is already registered.';
    end if;
    if exists (select 1 from user_profile where student_id = upper(p_student_id)) then
        return 'This student ID is already registered.';
    end if;
    return null;
end;
$$;
grant execute on function check_registration(text, text) to anon, authenticated;

create or replace function set_user_status(p_user_id uuid, p_status text)
returns void
language plpgsql security definer set search_path = public
as $$
begin
    if not is_admin() then
        raise exception 'Only admin can change user status.';
    end if;
    if p_user_id = auth.uid() then
        raise exception 'You cannot deactivate your own account.';
    end if;
    update user_profile set status = p_status where id = p_user_id;
end;
$$;
grant execute on function set_user_status(uuid, text) to authenticated;

-- Login with student ID: the login page asks for the email that belongs to an ID
-- (Supabase Auth itself only signs in with an email). Returns null if not found.
create or replace function get_login_email(p_student_id text)
returns text
language sql stable security definer set search_path = public
as $$
    select email from user_profile where student_id = upper(trim(p_student_id));
$$;
grant execute on function get_login_email(text) to anon, authenticated;

-- 4. Chat table (skipped if it already exists)
create table if not exists chat_message (
    id          bigint generated always as identity primary key,
    student_id  uuid not null references user_profile(id) on delete cascade,
    sender_id   uuid not null references user_profile(id) on delete cascade,
    message     text not null check (length(trim(message)) between 1 and 500),
    is_edited   boolean not null default false,
    created_at  timestamptz not null default now(),
    updated_at  timestamptz
);

create or replace function check_chat_update()
returns trigger
language plpgsql
as $$
begin
    if new.student_id <> old.student_id or new.sender_id <> old.sender_id then
        raise exception 'You cannot move a message to another chat.';
    end if;
    new.is_edited := true;
    new.updated_at := now();
    return new;
end;
$$;

drop trigger if exists chat_update_rules on chat_message;
create trigger chat_update_rules
    before update on chat_message
    for each row execute function check_chat_update();

alter table chat_message enable row level security;
drop policy if exists "student reads own chat, admin reads all" on chat_message;
drop policy if exists "send message" on chat_message;
drop policy if exists "edit own message" on chat_message;
drop policy if exists "delete own message" on chat_message;
create policy "student reads own chat, admin reads all" on chat_message for select to authenticated
    using (student_id = auth.uid() or is_admin());
create policy "send message" on chat_message for insert to authenticated
    with check (sender_id = auth.uid() and (student_id = auth.uid() or is_admin()));
create policy "edit own message" on chat_message for update to authenticated
    using (sender_id = auth.uid()) with check (sender_id = auth.uid());
create policy "delete own message" on chat_message for delete to authenticated
    using (sender_id = auth.uid());

do $$
begin
    if not exists (select 1 from pg_publication_tables
                   where pubname = 'supabase_realtime' and tablename = 'chat_message') then
        alter publication supabase_realtime add table chat_message;
    end if;
end $$;

-- 4b. Found items (Member C): students can turn in found items + extra columns
alter table category add column if not exists description text;
alter table location add column if not exists latitude double precision;
alter table location add column if not exists longitude double precision;

drop policy if exists "student turns in found item" on found_item;
create policy "student turns in found item" on found_item for insert to authenticated
    with check (created_by = auth.uid() and status = 'Available');
drop policy if exists "finder adds secret for own item" on found_item_secret;
create policy "finder adds secret for own item" on found_item_secret for insert to authenticated
    with check (exists (select 1 from found_item f
                        where f.id = found_item_id and f.created_by = auth.uid()));

-- Found item photos: any logged-in user may upload into the "item-photo" bucket
drop policy if exists "logged-in users upload item photos" on storage.objects;
create policy "logged-in users upload item photos" on storage.objects for insert to authenticated
    with check (bucket_id = 'item-photo');


-- 4c. Lost reports (Member B): the admin marks a report as Found
drop policy if exists "admin updates lost report status" on lost_report;
create policy "admin updates lost report status" on lost_report for update to authenticated
    using (is_admin()) with check (is_admin());


-- 4d. Claims (Member A): a student cannot claim an item they turned in;
--     "Claimed" = the item has a pending claim (set automatically)
create or replace function check_claim_rules()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
    if tg_op = 'INSERT' then
        -- "Claimed" = the item already has a pending claim; others may still claim it
        if (select status from found_item where id = new.found_item_id) not in ('Available', 'Claimed') then
            raise exception 'This item is not available for claiming.';
        end if;
        -- the student who turned the item in wrote its hidden detail, so they cannot claim it
        if (select created_by from found_item where id = new.found_item_id) = new.user_id then
            raise exception 'You cannot claim an item you turned in yourself.';
        end if;
        new.status := 'Pending';
    end if;

    if tg_op = 'UPDATE' and not is_admin() then
        if old.status <> 'Pending' then
            raise exception 'You can only edit a claim while it is Pending.';
        end if;
        if new.status <> old.status
           or new.admin_remark is distinct from old.admin_remark then
            raise exception 'Only admin can approve or reject a claim.';
        end if;
        if new.found_item_id <> old.found_item_id then
            raise exception 'You cannot change the item of a claim.';
        end if;
    end if;

    return new;
end;
$$;
create or replace function sync_item_claim_status()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
    v_item bigint;
begin
    if tg_op = 'DELETE' then v_item := old.found_item_id; else v_item := new.found_item_id; end if;
    update found_item f
    set status = case
            when exists (select 1 from claim c where c.found_item_id = v_item and c.status = 'Pending')
            then 'Claimed' else 'Available' end
    where f.id = v_item and f.status in ('Available', 'Claimed');
    return null;
end;
$$;

drop trigger if exists claim_sync_item_status on claim;
create trigger claim_sync_item_status
    after insert or update or delete on claim
    for each row execute function sync_item_claim_status();

-- bring existing items in step once
update found_item f set status = 'Claimed'
where f.status = 'Available'
  and exists (select 1 from claim c where c.found_item_id = f.id and c.status = 'Pending');


-- 4e. Auto-match when a new found item is added (Member B unique feature, other direction)
create or replace function match_new_found_item()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
    r record;
    w text;
    found_text text := lower(new.item_name || ' ' || coalesce(new.description, ''));
begin
    for r in
        select * from lost_report
        where status = 'Lost'
          and category_id = new.category_id
          and location_id = new.location_id
          and abs(date_lost - new.date_found) <= 7
    loop
        for w in
            select distinct m[1] from regexp_matches(lower(r.item_name || ' ' || r.description), '[a-z0-9]{3,}', 'g') as m
        loop
            if w not in ('the', 'and', 'with', 'for', 'was', 'lost', 'near', 'from', 'this', 'that')
               and position(w in found_text) > 0 then
                insert into notification (user_id, title, message, type)
                values (r.user_id, 'Possible Match Found!',
                        'A new found item "' || new.item_name || '" (FI' || lpad(new.id::text, 3, '0') ||
                        ') may match your lost report "' || r.item_name || '". Check Found Items to claim it.',
                        'Match');
                exit;   -- one notification per lost report
            end if;
        end loop;
    end loop;
    return new;
end;
$$;

drop trigger if exists found_item_auto_match on found_item;
create trigger found_item_auto_match
    after insert on found_item
    for each row execute function match_new_found_item();


-- 4f. Photo storage folders + upload rules (safe to run again)
insert into storage.buckets (id, name, public)
values ('lost-photos', 'lost-photos', true), ('item-photo', 'item-photo', true)
on conflict (id) do nothing;
drop policy if exists "logged-in users upload lost photos" on storage.objects;
create policy "logged-in users upload lost photos" on storage.objects for insert to authenticated
    with check (bucket_id = 'lost-photos');


-- 5. Admin account: give the admin login an Admin profile.
--    The login itself must be created first in:
--    Authentication > Users > Add user  (admin@tarc.edu.my, tick "Auto Confirm User")
insert into user_profile (id, name, student_id, email, role, status)
select id, 'Admin', 'ADMIN', email, 'Admin', 'Active'
from auth.users
where email = 'admin@tarc.edu.my'
on conflict (id) do update set role = 'Admin', status = 'Active';

-- 6. Result: this row tells you if the admin account is ready
select
    (select count(*) from auth.users where email = 'admin@tarc.edu.my')            as admin_login_exists,
    (select email_confirmed_at is not null from auth.users where email = 'admin@tarc.edu.my') as admin_email_confirmed,
    (select role || ' / ' || status from user_profile where email = 'admin@tarc.edu.my')     as admin_profile,
    (select count(*) from user_profile)                                              as total_profiles;
