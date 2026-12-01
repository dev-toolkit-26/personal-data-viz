-- ════════════════════════════════════════════════════════════════════
--  Off 회의록 이미지 분리 저장 (2026-12-01)
--  · 배경: 카드 본문(agenda jsonb)에 붙여넣은 이미지 원본(base64)이 그대로 들어가
--    회의록 몇십 건이 수십~100MB가 됨 → 열기·저장·모아 보기마다 DB Disk IO 예산 소진 → 접속 장애.
--  · 변경: 이미지 원본은 off_minutes_images 한 장 = 한 행, 본문엔 src="minimg:<id>"만.
--    클라이언트(Off/index.html)는 화면에 보일 때만 이미지를 따로 불러온다.
--  · 실행 순서: ① 테이블 만들기 → ② 기존 회의록 이관(검증 포함, 실패 시 전체 취소)
--    ③ 확인 쿼리. 되돌리기는 맨 아래 ④.
--  · Off/index.html 새 버전을 배포한 뒤에 ②를 실행할 것(옛 화면은 minimg: 이미지를 못 그림).
-- ════════════════════════════════════════════════════════════════════

-- ① 이미지 테이블 ----------------------------------------------------------
create table if not exists public.off_minutes_images (
  id          bigserial primary key,
  minutes_id  bigint,                 -- 처음 저장된 회의록(참고용, 새 회의록이면 null 가능)
  mime        text,
  data        text not null,          -- data:image/...;base64,... 전체
  created_at  timestamptz not null default now()
);
create index if not exists off_minutes_images_minutes_idx on public.off_minutes_images (minutes_id);

-- RLS: off_ 테이블들과 같은 규칙(open_all). 보안 B안 2단계 잠금 때 함께 잠긴다.
alter table public.off_minutes_images enable row level security;
drop policy if exists open_all on public.off_minutes_images;
create policy open_all on public.off_minutes_images for all using (true) with check (true);

notify pgrst, 'reload schema';


-- ② 기존 회의록 이관 (한 트랜잭션 — 한 건이라도 검증 실패면 전부 취소) -------------
--    행마다: 본문에서 data:image URL을 뽑아 이미지 테이블에 넣고 minimg:<id>로 치환
--    → 다시 원래대로 바꿔 원문과 완전히 같은지 확인한 뒤에만 저장.
do $$
declare
  r        record;
  m        record;
  orig     text;
  newt     text;
  chk      text;
  iid      bigint;
  ids      bigint[];
  n_rows   int := 0;
  n_imgs   int := 0;
begin
  for r in select id, agenda::text as t from public.off_meeting_minutes
           where agenda::text like '%data:image/%' order by id
  loop
    orig := r.t;
    newt := r.t;
    ids  := '{}';
    for m in select distinct (regexp_matches(orig, 'data:image/[A-Za-z0-9.+-]+;base64,[A-Za-z0-9+/=]+', 'g'))[1] as uri
    loop
      insert into public.off_minutes_images (minutes_id, mime, data)
      values (r.id, substring(m.uri from '^data:([^;]+)'), m.uri)
      returning id into iid;
      newt := replace(newt, m.uri, 'minimg:' || iid);
      ids  := ids || iid;
      n_imgs := n_imgs + 1;
    end loop;

    -- 검증: 큰 번호부터 되돌려야 minimg:1 이 minimg:12 일부를 잘못 바꾸지 않는다
    chk := newt;
    for iid in select unnest(ids) order by 1 desc loop
      chk := replace(chk, 'minimg:' || iid, (select data from public.off_minutes_images where id = iid));
    end loop;
    if chk is distinct from orig then
      raise exception '검증 실패: 회의록 id=% (이관 전체 취소)', r.id;
    end if;

    update public.off_meeting_minutes set agenda = newt::jsonb where id = r.id;
    n_rows := n_rows + 1;
  end loop;
  raise notice '이관 완료: 회의록 %건, 이미지 %장', n_rows, n_imgs;
end $$;


-- ③ 확인 --------------------------------------------------------------------
-- select count(*) as rows, pg_size_pretty(sum(pg_column_size(agenda))::bigint) as agenda_size,
--        count(*) filter (where agenda::text like '%data:image/%') as still_has_base64
--   from public.off_meeting_minutes;
-- select count(*) as images, pg_size_pretty(pg_total_relation_size('public.off_minutes_images')) as size
--   from public.off_minutes_images;


-- ④ 되돌리기 (필요할 때만) ------------------------------------------------------
--    본문의 minimg:<id>를 원본 data URL로 되돌린다. 그 뒤 옛 화면으로 돌려도 이미지가 보인다.
-- do $$
-- declare r record; t text; iid bigint;
-- begin
--   for r in select id, agenda::text as t from public.off_meeting_minutes where agenda::text like '%minimg:%' loop
--     t := r.t;
--     for iid in select (regexp_matches(r.t, 'minimg:([0-9]+)', 'g'))[1]::bigint order by 1 desc loop
--       t := replace(t, 'minimg:' || iid, coalesce((select data from public.off_minutes_images where id = iid), 'minimg:' || iid));
--     end loop;
--     update public.off_meeting_minutes set agenda = t::jsonb where id = r.id;
--   end loop;
-- end $$;
-- (되돌린 걸 확인한 뒤에만) drop table public.off_minutes_images;
