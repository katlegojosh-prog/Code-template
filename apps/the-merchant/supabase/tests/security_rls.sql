begin;

select plan(8);

set local "request.jwt.claim.role" = 'service_role';
set local "request.jwt.claims" = '{"role":"service_role"}';

insert into auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at)
values
  ('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'manager@example.test', '', now()),
  ('00000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'staff@example.test', '', now())
on conflict (id) do nothing;

insert into public.profiles (id, email, role)
values
  ('00000000-0000-0000-0000-000000000001', 'manager@example.test', 'Manager'),
  ('00000000-0000-0000-0000-000000000002', 'staff@example.test', 'Staff')
on conflict (id) do update set email = excluded.email, role = excluded.role;

insert into public.products (id, name, quantity, expiry_date, status, created_by)
values
  ('00000000-0000-0000-0000-000000000003', 'Test product', 1, current_date, 'in-stock',
   '00000000-0000-0000-0000-000000000002')
on conflict (id) do nothing;

insert into public.product_events (product_name, action, actor_id, actor_email)
values ('Test product', 'created', '00000000-0000-0000-0000-000000000002', 'staff@example.test');

set local role authenticated;
set local "request.jwt.claims" = '{"sub":"00000000-0000-0000-0000-000000000002","role":"authenticated","email":"staff@example.test"}';
set local "request.jwt.claim.sub" = '00000000-0000-0000-0000-000000000002';
set local "request.jwt.claim.role" = 'authenticated';

select throws_ok(
  $$insert into public.profiles (id, email, role)
    values ('00000000-0000-0000-0000-000000000002', 'staff@example.test', 'Manager')$$,
  '42501',
  'Only administrators can assign profile roles',
  'staff cannot insert a manager profile'
);

select throws_ok(
  $$update public.profiles set role = 'Manager'
    where id = '00000000-0000-0000-0000-000000000002'$$,
  '42501',
  'Only administrators can change profile roles',
  'staff cannot promote their own profile'
);

select throws_ok(
  $$update public.products set name = 'Modified product'
    where id = '00000000-0000-0000-0000-000000000003'$$,
  '42501',
  'Only managers can edit product details',
  'staff cannot edit product details'
);

select lives_ok(
  $$update public.products set status = 'sold', closed_by = 'forged@example.test'
    where id = '00000000-0000-0000-0000-000000000003'$$,
  'staff can close a product'
);

select is(
  (select closed_by from public.products
   where id = '00000000-0000-0000-0000-000000000003'),
  'staff@example.test',
  'close attribution comes from the authenticated identity'
);

select lives_ok(
  $$update public.products set status = 'in-stock', closed_by = 'forged@example.test'
    where id = '00000000-0000-0000-0000-000000000003'$$,
  'staff can reopen a product'
);

set local "request.jwt.claims" = '{"sub":"00000000-0000-0000-0000-000000000001","role":"authenticated","email":"manager@example.test"}';
set local "request.jwt.claim.sub" = '00000000-0000-0000-0000-000000000001';
set local "request.jwt.claim.email" = 'manager@example.test';

select lives_ok(
  $$update public.products set name = 'Manager edit'
    where id = '00000000-0000-0000-0000-000000000003'$$,
  'manager can edit product details'
);

select is(
  (select count(*)::integer from public.product_events
   where actor_id = '00000000-0000-0000-0000-000000000002'),
  1,
  'manager can read staff activity'
);

reset role;
select * from finish();
rollback;
