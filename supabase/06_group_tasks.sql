-- =========================================================
-- Lab Manager — ອັບເດດ #6: ມອບວຽກເປັນກຸ່ມ
--   ວຽກ 1 ອັນ ມີຜູ້ຮັບຜິດຊອບໄດ້ຫຼາຍຄົນ — ທຸກຄົນໃນກຸ່ມເຫັນ ແລະ ອັບເດດຄວາມຄືບໜ້າຮ່ວມກັນ
-- ວິທີໃຊ້: SQL Editor → New query → ວາງທັງໝົດ → Run (ແລ່ນຊ້ຳໄດ້)
-- ຕ້ອງແລ່ນ 05_task_updates.sql ກ່ອນ
-- =========================================================

-- ---------- ສະມາຊິກຂອງແຕ່ລະວຽກ ----------
create table if not exists public.task_members (
  task_id   uuid not null references public.tasks(id) on delete cascade,
  member_id uuid not null references public.profiles(id) on delete cascade,
  added_at  timestamptz not null default now(),
  primary key (task_id, member_id)
);
create index if not exists task_members_member_idx on public.task_members (member_id);

-- ຍ້າຍຜູ້ຮັບຜິດຊອບເດີມ (ຄົນດຽວ) ເຂົ້າຕາຕະລາງໃໝ່
insert into public.task_members (task_id, member_id)
select id, assignee from public.tasks where assignee is not null
on conflict do nothing;

-- ເປັນສະມາຊິກຂອງວຽກນີ້ບໍ່
create or replace function public.is_task_member(p_task uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.task_members where task_id = p_task and member_id = auth.uid());
$$;

alter table public.task_members enable row level security;
drop policy if exists "task members read" on public.task_members;
create policy "task members read" on public.task_members
  for select to authenticated using (public.is_admin() or public.is_task_member(task_id));
-- ບໍ່ມີ policy ຂຽນ → ປ່ຽນສະມາຊິກໄດ້ສະເພາະ Admin ຜ່ານຟັງຊັນ set_task_members

-- ---------- Admin ກຳນົດສະມາຊິກຂອງວຽກ ----------
create or replace function public.set_task_members(p_task uuid, p_members uuid[])
returns void language plpgsql security definer set search_path = public as $$
declare
  ids uuid[] := array(select distinct m from unnest(coalesce(p_members, '{}'::uuid[])) m
                      where exists (select 1 from public.profiles where id = m));
begin
  if not public.is_admin() then raise exception 'ສະເພາະ Admin ເທົ່ານັ້ນ'; end if;
  if not exists (select 1 from public.tasks where id = p_task) then raise exception 'ບໍ່ພົບວຽກນີ້'; end if;

  delete from public.task_members where task_id = p_task and not (member_id = any(ids));
  insert into public.task_members (task_id, member_id)
  select p_task, m from unnest(ids) m on conflict do nothing;

  -- tasks.assignee = ຄົນຫຼັກ (ໃຫ້ເຂົ້າກັນໄດ້ກັບຂໍ້ມູນເກົ່າ): ຄົງໄວ້ຖ້າຍັງຢູ່ໃນກຸ່ມ, ບໍ່ດັ່ງນັ້ນໃຊ້ຄົນທຳອິດ
  update public.tasks set assignee = ids[1]
   where id = p_task
     and (assignee is null or not (assignee = any(ids)))
     and assignee is distinct from ids[1];
end;
$$;
revoke execute on function public.set_task_members(uuid, uuid[]) from public, anon;
grant  execute on function public.set_task_members(uuid, uuid[]) to authenticated;

-- ວຽກທີ່ສ້າງດ້ວຍ assignee ຄົນດຽວ (ເຊັ່ນ ຈາກໜ້າເວັບເວີຊັນເກົ່າ) → ເພີ່ມເຂົ້າ task_members ອັດຕະໂນມັດ
create or replace function public.sync_task_assignee()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.assignee is not null then
    insert into public.task_members (task_id, member_id) values (new.id, new.assignee) on conflict do nothing;
  end if;
  return new;
end;
$$;
revoke execute on function public.sync_task_assignee() from public, anon, authenticated;
drop trigger if exists tasks_sync_assignee on public.tasks;
create trigger tasks_sync_assignee after insert or update of assignee on public.tasks
  for each row execute function public.sync_task_assignee();

-- ---------- ສິດ: ທຸກຄົນໃນກຸ່ມເຫັນວຽກ ແລະ ປະຫວັດ ----------
drop policy if exists "tasks read" on public.tasks;
create policy "tasks read" on public.tasks
  for select to authenticated using (public.is_admin() or public.is_task_member(id));

drop policy if exists "task updates read" on public.task_updates;
create policy "task updates read" on public.task_updates
  for select to authenticated using (public.is_admin() or public.is_task_member(task_id));

-- ທຸກຄົນໃນກຸ່ມອັບເດດຄວາມຄືບໜ້າໄດ້
create or replace function public.update_task_progress(p_id uuid, p_status text, p_progress integer, p_note text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'ກະລຸນາເຂົ້າສູ່ລະບົບ'; end if;
  if p_status not in ('ຕ້ອງເຮັດ', 'ກຳລັງເຮັດ', 'ສຳເລັດແລ້ວ') then raise exception 'ສະຖານະບໍ່ຖືກຕ້ອງ'; end if;
  if char_length(coalesce(p_note, '')) > 2000 then raise exception 'ບັນທຶກຍາວເກີນໄປ'; end if;

  perform set_config('lab.round_note', coalesce(p_note, ''), true);
  update public.tasks
     set status = p_status,
         progress = case when p_status = 'ສຳເລັດແລ້ວ' then 100
                         else greatest(0, least(100, coalesce(p_progress, progress))) end,
         progress_note = case when coalesce(p_note, '') <> '' then p_note else progress_note end
   where id = p_id and (public.is_admin() or public.is_task_member(p_id));
  if not found then raise exception 'ທ່ານບໍ່ມີສິດອັບເດດວຽກນີ້'; end if;
end;
$$;
revoke execute on function public.update_task_progress(uuid, text, integer, text) from public, anon;
grant  execute on function public.update_task_progress(uuid, text, integer, text) to authenticated;

-- ---------- Realtime ----------
do $$
begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'task_members') then
    alter publication supabase_realtime add table public.task_members;
  end if;
end $$;
