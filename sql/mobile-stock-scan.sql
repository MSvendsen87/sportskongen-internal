create schema if not exists stocktake_private;
revoke all on schema stocktake_private from public, anon, authenticated;

create table if not exists stocktake_private.mobile_scan_events (
  operation_id uuid primary key,
  item_id uuid not null references public.internal_stock_count_items(id) on delete cascade,
  actor uuid not null,
  barcode text,
  delta integer not null,
  quantity_before numeric,
  quantity_after numeric not null,
  registered_at timestamptz not null default clock_timestamp()
);

create or replace function public.internal_mobile_stock_verified_scan(p_item_id uuid, p_barcode text)
returns boolean
language sql stable security definer set search_path = ''
as $$
  with candidates as (
    select p.id as product_id, null::uuid as variant_id
    from public.internal_products p
    where p.quickbutik_gtin = p_barcode
    union
    select v.product_id, v.id
    from public.internal_product_variants v
    where v.quickbutik_variant_gtin = p_barcode
    union
    select b.product_id, b.product_variant_id
    from public.internal_barcode_assignments b
    where b.ean13 = p_barcode and b.status in ('synced','allocated')
  )
  select auth.uid() is not null
    and exists (select 1 from public.internal_admin_users a
      where a.user_id=auth.uid() and a.is_active and a.role in ('owner','admin'))
    and (select count(*) from candidates) = 1
    and exists (
      select 1 from public.internal_stock_count_items i
      join candidates c on c.product_id=i.product_id
        and c.variant_id is not distinct from i.product_variant_id
      where i.id=p_item_id
    )
$$;

create or replace function public.internal_mobile_stock_add_once(
  p_operation_id uuid, p_item_id uuid, p_delta integer, p_barcode text, p_automatic boolean
)
returns table(item_id uuid, counted_quantity numeric)
language plpgsql security definer set search_path = ''
as $$
declare
  previous_event stocktake_private.mobile_scan_events%rowtype;
  prior_quantity numeric;
  actual_quantity numeric;
begin
  if auth.uid() is null or not exists (
    select 1 from public.internal_admin_users a
    where a.user_id=auth.uid() and a.is_active and a.role in ('owner','admin')
  ) then
    raise exception 'Kun administrator kan registrere varetelling';
  end if;
  if p_operation_id is null or p_delta is null or p_delta not between 1 and 1000 then
    raise exception 'Ugyldig registrering';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_operation_id::text, 773));
  select * into previous_event from stocktake_private.mobile_scan_events e
    where e.operation_id=p_operation_id;
  if found then
    if previous_event.item_id<>p_item_id or previous_event.delta<>p_delta
      or previous_event.actor<>auth.uid() or previous_event.barcode is distinct from p_barcode then
      raise exception 'Registrerings-ID er allerede brukt';
    end if;
    return query select i.id,i.counted_quantity from public.internal_stock_count_items i where i.id=p_item_id;
    return;
  end if;
  select i.counted_quantity into prior_quantity from public.internal_stock_count_items i
    where i.id=p_item_id for update;
  if not found then raise exception 'Varelinjen finnes ikke'; end if;
  if p_automatic and not coalesce(public.internal_mobile_stock_verified_scan(p_item_id,p_barcode),false) then
    raise exception 'KODE_MÅ_BEKREFTES';
  end if;
  select a.counted_quantity into strict actual_quantity
    from public.internal_mobile_stock_add(p_item_id,p_delta) a;
  insert into stocktake_private.mobile_scan_events
    values (p_operation_id,p_item_id,auth.uid(),p_barcode,p_delta,prior_quantity,actual_quantity);
  return query select p_item_id,actual_quantity;
end
$$;

revoke all on function public.internal_mobile_stock_verified_scan(uuid,text) from public,anon;
revoke all on function public.internal_mobile_stock_add_once(uuid,uuid,integer,text,boolean) from public,anon;
grant execute on function public.internal_mobile_stock_verified_scan(uuid,text) to authenticated;
grant execute on function public.internal_mobile_stock_add_once(uuid,uuid,integer,text,boolean) to authenticated;
