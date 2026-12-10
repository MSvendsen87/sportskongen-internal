create or replace function public.internal_mobile_stock_catalog_v6(p_stock_count_id uuid)
returns table (
 item_id uuid, product_id uuid, product_variant_id uuid, product_name text, variant_name text,
 brand text, expected_quantity numeric, counted_quantity numeric, unit_cost_ex_vat numeric,
 barcodes text[], is_inactive boolean, image_url text, variant_options text
)
language sql stable security definer set search_path = ''
as $$
 select c.item_id,c.product_id,c.product_variant_id,c.product_name,c.variant_name,c.brand,
        c.expected_quantity,c.counted_quantity,c.unit_cost_ex_vat,c.barcodes,c.is_inactive,
        p.image_url,
        nullif(concat_ws(' · ',nullif(v.option_1_value,''),nullif(v.option_2_value,''),nullif(v.option_3_value,'')),'')
 from public.internal_mobile_stock_catalog_v5(p_stock_count_id) c
 join public.internal_products p on p.id=c.product_id
 left join public.internal_product_variants v on v.id=c.product_variant_id
 order by c.product_name,c.variant_name,c.item_id
$$;

create or replace function public.internal_mobile_stock_correct(
 p_item_id uuid, p_expected_counted numeric, p_counted_quantity numeric
)
returns table(item_id uuid, counted_quantity numeric)
language plpgsql security definer set search_path = ''
as $$
declare item public.internal_stock_count_items%rowtype; count_status text;
begin
 if auth.uid() is null or not exists(select 1 from public.internal_admin_users a
   where a.user_id=auth.uid() and a.is_active and a.role in ('owner','admin')) then
   raise exception 'Kun administrator kan korrigere varetelling';
 end if;
 if p_counted_quantity is not null and (p_counted_quantity<>trunc(p_counted_quantity)
   or p_counted_quantity not between 0 and 100000) then
   raise exception 'Ugyldig antall';
 end if;
 select * into item from public.internal_stock_count_items i where i.id=p_item_id for update;
 if not found then raise exception 'Varelinjen finnes ikke';end if;
 select s.status into count_status from public.internal_stock_counts s where s.id=item.stock_count_id for update;
 if count_status is distinct from 'in_progress' then raise exception 'Tellingen er låst';end if;
 if item.counted_quantity is distinct from p_expected_counted then
   raise exception 'ANTALL_ENDRET: Hent oppdatert total før du prøver igjen';
 end if;
 update public.internal_stock_count_items i
   set counted_quantity=p_counted_quantity,counted_at=case when p_counted_quantity is not null then now() end,
       counted_by=case when p_counted_quantity is not null then auth.uid() end,updated_at=now()
   where i.id=p_item_id;
 update public.internal_stock_counts s set updated_at=now() where s.id=item.stock_count_id;
 return query select p_item_id,p_counted_quantity;
end
$$;

create or replace function public.internal_mobile_stock_history(p_stock_count_id uuid)
returns table(item_id uuid, changed_at timestamptz, before_quantity numeric, after_quantity numeric, barcode text)
language sql stable security definer set search_path = ''
as $$
 select changes.item_id,changes.changed_at,changes.before_quantity,changes.after_quantity,changes.barcode
 from (
   select i.id item_id, a.changed_at,(a.old_data->>'counted_quantity')::numeric before_quantity,
          (a.new_data->>'counted_quantity')::numeric after_quantity,e.barcode
   from public.internal_audit_log a
   join public.internal_stock_count_items i on i.id=a.record_id
   left join stocktake_private.mobile_scan_events e
     on e.item_id=i.id and e.registered_at=a.changed_at
   where i.stock_count_id=p_stock_count_id and a.table_name='internal_stock_count_items'
     and a.action='update'
     and (a.old_data->>'counted_quantity') is distinct from (a.new_data->>'counted_quantity')
 ) changes
 where auth.uid() is not null and exists(select 1 from public.internal_admin_users a
   where a.user_id=auth.uid() and a.is_active and a.role in ('owner','admin'))
 order by changes.changed_at desc,changes.item_id
 limit 50
$$;

-- Match the existing audit trigger's transaction timestamp for scan history.
alter table stocktake_private.mobile_scan_events alter column registered_at set default now();

revoke all on function public.internal_mobile_stock_catalog_v6(uuid) from public,anon;
revoke all on function public.internal_mobile_stock_correct(uuid,numeric,numeric) from public,anon;
revoke all on function public.internal_mobile_stock_history(uuid) from public,anon;
grant execute on function public.internal_mobile_stock_catalog_v6(uuid) to authenticated;
grant execute on function public.internal_mobile_stock_correct(uuid,numeric,numeric) to authenticated;
grant execute on function public.internal_mobile_stock_history(uuid) to authenticated;

alter table stocktake_private.mobile_scan_events add column if not exists undone_at timestamptz;

create or replace function public.internal_mobile_stock_undo(p_operation_id uuid)
returns table(item_id uuid, counted_quantity numeric)
language plpgsql security definer set search_path = ''
as $$
declare event_row stocktake_private.mobile_scan_events%rowtype; current_item public.internal_stock_count_items%rowtype;
begin
 if auth.uid() is null or not exists(select 1 from public.internal_admin_users a
   where a.user_id=auth.uid() and a.is_active and a.role in ('owner','admin')) then
   raise exception 'Kun administrator kan angre en registrering';
 end if;
 select * into event_row from stocktake_private.mobile_scan_events e
   where e.operation_id=p_operation_id and e.actor=auth.uid() for update;
 if not found then raise exception 'Fant ikke ditt skann'; end if;
 select * into current_item from public.internal_stock_count_items i
   where i.id=event_row.item_id for update;
 if not found then raise exception 'Varelinjen finnes ikke'; end if;
 if event_row.undone_at is not null then
   return query select current_item.id,current_item.counted_quantity;
   return;
 end if;
 if current_item.updated_at is distinct from event_row.registered_at
   or current_item.counted_quantity is distinct from event_row.quantity_after then
   raise exception 'ANTALL_ENDRET: Varen ble endret etter dette skannet. Åpne varen for å korrigere totalen.';
 end if;
 perform public.internal_mobile_stock_correct(event_row.item_id,event_row.quantity_after,event_row.quantity_before);
 update stocktake_private.mobile_scan_events e set undone_at=now() where e.operation_id=p_operation_id;
 return query select event_row.item_id,event_row.quantity_before;
end
$$;
revoke all on function public.internal_mobile_stock_undo(uuid) from public,anon;
grant execute on function public.internal_mobile_stock_undo(uuid) to authenticated;

create or replace function public.internal_mobile_stock_sync_v6(p_stock_count_id uuid)
returns table(item_id uuid, counted_quantity numeric, updated_at timestamptz)
language sql stable security definer set search_path = ''
as $$
 select i.id,i.counted_quantity,i.updated_at
 from public.internal_stock_count_items i
 where i.stock_count_id=p_stock_count_id and auth.uid() is not null
 and exists(select 1 from public.internal_admin_users a where a.user_id=auth.uid() and a.is_active)
 order by i.id
$$;
revoke all on function public.internal_mobile_stock_sync_v6(uuid) from public,anon;
grant execute on function public.internal_mobile_stock_sync_v6(uuid) to authenticated;
