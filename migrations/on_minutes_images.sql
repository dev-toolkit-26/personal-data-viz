-- ════════════════════════════════════════════════════════════════════
--  On 회의록 이미지 분리 저장 (2026-12-01) — off_minutes_images.sql과 같은 방식
--  · 카드 본문(meeting_minutes.agenda)의 이미지 원본(base64)을 meeting_minutes_images로 옮기고
--    본문엔 src="minimg:<id>"만 남긴다. index.html은 화면에 보일 때만 이미지를 불러온다.
--  · 실행 순서: index.html 새 버전 배포 확인 → ①②(검증 실패 시 전체 취소) → ③ 확인. 되돌리기 ④.
-- ════════════════════════════════════════════════════════════════════

-- ① 이미지 테이블 ----------------------------------------------------------
create table if not exists public.meeting_minutes_images (
  id          bigserial primary key,
  minutes_id  bigint,
  mime        text,
  data        text not null,          -- data:image/...;base64,... 전체
  created_at  timestamptz not null default now()
);
create index if not exists meeting_minutes_images_minutes_idx on public.meeting_minutes_images (minutes_id);
alter table public.meeting_minutes_images enable row level security;
drop policy if exists open_all on public.meeting_minutes_images;
create policy open_all on public.meeting_minutes_images for all using (true) with check (true);
notify pgrst, 'reload schema';


-- ② 기존 회의록 이관 (한 트랜잭션, agenda가 text든 jsonb든 처리) ------------------
do $$
declare
  r record; m record; orig text; newt text; chk text; iid bigint; ids bigint[];
  typ text; n_rows int := 0; n_imgs int := 0;
begin
  select data_type into typ from information_schema.columns
   where table_schema = 'public' and table_name = 'meeting_minutes' and column_name = 'agenda';
  for r in select id, agenda::text as t from public.meeting_minutes
           where agenda::text like '%data:image/%' order by id
  loop
    orig := r.t; newt := r.t; ids := '{}';
    for m in select distinct (regexp_matches(orig, 'data:image/[A-Za-z0-9.+-]+;base64,[A-Za-z0-9+/=]+', 'g'))[1] as uri loop
      insert into public.meeting_minutes_images (minutes_id, mime, data)
      values (r.id, substring(m.uri from '^data:([^;]+)'), m.uri) returning id into iid;
      newt := replace(newt, m.uri, 'minimg:' || iid);
      ids := ids || iid; n_imgs := n_imgs + 1;
    end loop;
    chk := newt;   -- 큰 번호부터 되돌려 원문과 같은지 검증
    for iid in select unnest(ids) order by 1 desc loop
      chk := replace(chk, 'minimg:' || iid, (select data from public.meeting_minutes_images where id = iid));
    end loop;
    if chk is distinct from orig then raise exception '검증 실패: 회의록 id=% (이관 전체 취소)', r.id; end if;
    if typ = 'jsonb' then
      update public.meeting_minutes set agenda = newt::jsonb where id = r.id;
    elsif typ = 'json' then
      update public.meeting_minutes set agenda = newt::json where id = r.id;
    else
      update public.meeting_minutes set agenda = newt where id = r.id;
    end if;
    n_rows := n_rows + 1;
  end loop;
  raise notice '이관 완료: 회의록 %건, 이미지 %장 (agenda 형식 %)', n_rows, n_imgs, typ;
end $$;


-- ③ 확인 --------------------------------------------------------------------
-- select count(*) rows, pg_size_pretty(sum(pg_column_size(agenda))::bigint) agenda_size,
--        count(*) filter (where agenda::text like '%data:image/%') still_base64 from public.meeting_minutes;
-- select count(*) images, pg_size_pretty(pg_total_relation_size('public.meeting_minutes_images')) size
--   from public.meeting_minutes_images;


-- ④ 되돌리기 (필요할 때만, agenda가 text일 때 — jsonb면 t::jsonb로) -----------------
-- do $$
-- declare r record; t text; iid bigint;
-- begin
--   for r in select id, agenda::text as t from public.meeting_minutes where agenda::text like '%minimg:%' loop
--     t := r.t;
--     for iid in select (regexp_matches(r.t, 'minimg:([0-9]+)', 'g'))[1]::bigint order by 1 desc loop
--       t := replace(t, 'minimg:' || iid, coalesce((select data from public.meeting_minutes_images where id = iid), 'minimg:' || iid));
--     end loop;
--     update public.meeting_minutes set agenda = t where id = r.id;
--   end loop;
-- end $$;
-- (되돌린 걸 확인한 뒤에만) drop table public.meeting_minutes_images;
