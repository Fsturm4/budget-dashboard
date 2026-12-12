-- Database tests for 20261211000000_mapping_label_matching.sql. Run against a local copy of the
-- database after the earlier migrations and this one. Uses made-up accounts (9101-9104) and
-- amounts in December 2026, runs as the signed-in owner the way the dashboard calls it, and rolls
-- everything back at the end. Any failed check stops the script.
\set ON_ERROR_STOP on
begin;

-- The "succeeded" check sits outside the handler, so it cannot be caught and matched as if it
-- were the expected error.
create function pg_temp.expect_error(p_sql text, p_message_like text) returns void language plpgsql as $$
declare v_succeeded boolean := false;
begin
  begin
    execute p_sql;
    v_succeeded := true;
  exception when others then
    if sqlerrm not like p_message_like then
      raise exception 'expected an error like "%", got "%"', p_message_like, sqlerrm;
    end if;
  end;
  if v_succeeded then
    raise exception 'expected an error like "%" but the statement succeeded', p_message_like;
  end if;
end $$;

create function pg_temp.active_cents(p_slug text) returns integer language sql as $$
  select amount_cents from actuals
   where company = 'greenace' and category_slug = p_slug and year = 2026 and month = 12 and status = 'active'
$$;

create function pg_temp.mappings_hash() returns text language sql as $$
  select md5(string_agg(m::text, '|' order by id)) from mappings m
$$;

insert into categories (slug, display_name, section, display_order, variance_direction) values
  ('greenace_net_revenue', 'GreenAce Net Revenue', 'revenue', 2, 'higher_is_better'),
  ('licenses_and_permits', 'Licenses & Permits',   'opex',   31, 'lower_is_better'),
  ('office_expense',       'Office Expense',       'opex',    8, 'lower_is_better'),
  ('bank_fees',            'Bank Fees',            'opex',   25, 'lower_is_better')
  on conflict (slug) do nothing;
insert into mappings (company, raw_label, category_slug) values
  ('greenace', '9100 Test Sales',              'greenace_net_revenue'),
  ('greenace', '9101 Licenses and Permits',    'licenses_and_permits'),
  ('greenace', '9103 Office Costs',            'office_expense');

insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000d9', 'owner-test@example.com');
insert into dashboard_users (user_id, email) values ('00000000-0000-0000-0000-0000000000d9', 'owner-test@example.com');
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000d9","role":"authenticated"}', true);
set local role authenticated;

-- 1. The comparison rule: capitals, leading/trailing and repeated spaces (incl. tab and
--    non-breaking space) are ignored; numbers and words are not. Same cases as qbParser.test.js.
do $$ begin
  assert mapping_key('6275 Licenses and permits') = mapping_key('6275 Licenses and Permits'), 'capitals ignored';
  assert mapping_key(E'  6275   Licenses\tand' || chr(160) || 'Permits ') = '6275 licenses and permits', 'spaces ignored';
  assert mapping_key('6275 Licenses and Permits') <> mapping_key('6276 Licenses and Permits'), 'account number matters';
  assert mapping_key('6050 Office Expense') <> mapping_key('6050 Office Expenses'), 'wording matters';
end $$;

-- 2. Duplicates within a company are refused; the same label for the other company is allowed.
select pg_temp.expect_error($$ insert into mappings (company, raw_label, category_slug)
  values ('greenace', ' 9101  licenses AND permits', 'bank_fees') $$, '%mappings_company_label_key%');
insert into mappings (company, raw_label, category_slug) values ('turf_pro', '9101 licenses and permits', 'licenses_and_permits');

-- 3. Settings' Edit (upsert on the exact label) still changes an existing mapping's category.
insert into mappings (company, raw_label, category_slug) values ('greenace', '9103 Office Costs', 'bank_fees')
  on conflict (company, raw_label) do update set category_slug = excluded.category_slug;
insert into mappings (company, raw_label, category_slug) values ('greenace', '9103 Office Costs', 'office_expense')
  on conflict (company, raw_label) do update set category_slug = excluded.category_slug;
do $$ begin
  assert (select category_slug from mappings where company = 'greenace' and raw_label = '9103 Office Costs') = 'office_expense', 'edit round-trips';
end $$;

-- 4. Upload December with two accounts held in Pending Review.
select upload_monthly_actuals(2026, 12, '[]',
  '[{"raw_label":"9100 Test Sales","amount_cents":100000},{"raw_label":"9101 Licenses and permits","amount_cents":15389},{"raw_label":"9102 Gift Cards","amount_cents":15181},{"raw_label":"9104 Postage Stamps","amount_cents":500},{"raw_label":"9103 office costs","amount_cents":700}]',
  '[]',
  '[{"category_slug":"greenace_net_revenue","amount_cents":100000},{"category_slug":"licenses_and_permits","amount_cents":15389},{"category_slug":"office_expense","amount_cents":700},{"category_slug":"pending_opex","amount_cents":15681}]',
  '[]',
  '[{"raw_label":"9102 Gift Cards","qb_section":"Expenses","amount_cents":15181},{"raw_label":"9104 Postage Stamps","qb_section":"Expenses","amount_cents":500}]');

-- 5. Reconcile matches the mapping despite capitals, and refuses a duplicate "new" mapping.
select replace_company_actuals('greenace', 2026, 'ga-december.xlsx', 'Corrected December', jsonb_build_array(jsonb_build_object(
  'month', 12, 'qb_net_income_cents', 100000 - 16000 - 700 - 15681,
  'raw_items', '[{"raw_label":"9100 Test Sales","qb_section":"Income","amount_cents":100000},{"raw_label":"9101 LICENSES  and permits ","qb_section":"Expenses","amount_cents":16000},{"raw_label":"9103 Office Costs","qb_section":"Expenses","amount_cents":700},{"raw_label":"9102 Gift Cards","qb_section":"Expenses","amount_cents":15181},{"raw_label":"9104 Postage Stamps","qb_section":"Expenses","amount_cents":500}]'::jsonb,
  'pending', '[{"raw_label":"9102 Gift Cards","qb_section":"Expenses","amount_cents":15181},{"raw_label":"9104 Postage Stamps","qb_section":"Expenses","amount_cents":500}]'::jsonb,
  'expected_fingerprint', actuals_fingerprint('greenace', 2026, 12),
  'expected_after', '[{"category_slug":"greenace_net_revenue","amount_cents":100000},{"category_slug":"licenses_and_permits","amount_cents":16000},{"category_slug":"office_expense","amount_cents":700},{"category_slug":"pending_opex","amount_cents":15681}]'::jsonb)));
do $$ begin
  assert pg_temp.active_cents('licenses_and_permits') = 16000, 'variant label replaced through the existing mapping';
  assert (select count(*) from pending_items where company = 'greenace' and year = 2026 and month = 12 and status = 'pending') = 2, 'held accounts still held';
end $$;
select pg_temp.expect_error($$
  select replace_company_actuals('greenace', 2026, 'x.xlsx', 'x', '[{"month":12}]'::jsonb,
    '[{"raw_label":"9101 licenses and PERMITS","qb_section":"Expenses","category_slug":"bank_fees"}]'::jsonb)
$$, 'An account named "9101 licenses and PERMITS" is already mapped (capitals and spacing are ignored).%');

-- 6. Pending Review, save mapping on, no mapping exists: the mapping is saved.
select resolve_pending_item((select id from pending_items where raw_label = '9102 Gift Cards' and status = 'pending'), 'office_expense', 'Vendor gift cards (example)', true);
do $$ begin
  assert (select category_slug from mappings where company = 'greenace' and raw_label = '9102 Gift Cards') = 'office_expense', 'mapping saved';
end $$;

-- 7. Save mapping on, a variant of the label is already mapped to a different category: refused,
--    nothing changed (no figures, no item status, no mapping), never silently dropped.
insert into mappings (company, raw_label, category_slug) values ('greenace', '9104 POSTAGE stamps', 'bank_fees');
do $$
declare v_mappings text := pg_temp.mappings_hash();
        v_actuals  text := (select md5(string_agg(a::text, '|' order by id)) from actuals a where company = 'greenace');
begin
  perform pg_temp.expect_error(format('select resolve_pending_item(%s, %L, %L, true)',
    (select id from pending_items where raw_label = '9104 Postage Stamps' and status = 'pending'), 'office_expense', 'Stamps (example)'),
    'The account "9104 Postage Stamps" is already mapped as "9104 POSTAGE stamps" to bank_fees. Nothing was changed.%');
  assert pg_temp.mappings_hash() = v_mappings, 'mappings unchanged';
  assert (select md5(string_agg(a::text, '|' order by id)) from actuals a where company = 'greenace') = v_actuals, 'actuals unchanged';
  assert (select status from pending_items where raw_label = '9104 Postage Stamps' and month = 12 order by id desc limit 1) = 'pending', 'item still pending';
end $$;

-- 8. Same account, save mapping on, same category as the existing mapping: resolves; the existing
--    mapping is kept as it was and no second one is added.
select resolve_pending_item((select id from pending_items where raw_label = '9104 Postage Stamps' and status = 'pending'), 'bank_fees', 'Stamps (example)', true);
do $$ begin
  assert (select count(*) from mappings where company = 'greenace' and mapping_key(raw_label) = mapping_key('9104 Postage Stamps')) = 1, 'no duplicate added';
  assert (select raw_label from mappings where company = 'greenace' and mapping_key(raw_label) = mapping_key('9104 Postage Stamps')) = '9104 POSTAGE stamps', 'existing mapping kept';
  assert pg_temp.active_cents('pending_opex') = 0, 'pending line emptied once';
  assert pg_temp.active_cents('bank_fees') = 500, 'amount moved once';
end $$;

-- 9. Net Income is unchanged by all of the above.
do $$ begin
  assert (select sum(case c.section when 'revenue' then a.amount_cents when 'other' then a.amount_cents else -a.amount_cents end)
            from actuals a join categories c on c.slug = a.category_slug
           where a.company = 'greenace' and a.year = 2026 and a.month = 12 and a.status = 'active') = 100000 - 16000 - 700 - 15681,
         'Net Income unchanged';
end $$;

\echo 'All mapping label matching database tests passed.'
rollback;
