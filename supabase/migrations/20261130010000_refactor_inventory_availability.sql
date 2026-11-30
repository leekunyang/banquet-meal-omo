-- One source for unreserved stock. Only the catalog passes two null filters;
-- a missing location on an order must never fall back to other locations.
create or replace function public._inventory_lot_availability(p_product uuid, p_location text)
returns table (lot_id text, product_id uuid, location_id text, expires_on date, free bigint)
language sql
stable
set search_path = public
as $$
  select l.id, l.product_id, l.location_id, l.expires_on,
         l.qty - coalesce((
           select sum(r.qty) from public.stock_reservations r where r.lot_id = l.id
         ), 0)
  from public.inventory_lots l
  where (p_product is null and p_location is null)
     or (l.product_id = p_product and l.location_id = p_location);
$$;
revoke execute on function public._inventory_lot_availability(uuid, text) from public, anon, authenticated, service_role;

create or replace function public.product_availability()
returns table (product_id uuid, location_id text, available integer)
language sql
stable
security definer
set search_path = public
as $$
  select l.product_id, l.location_id, sum(l.free)::integer
  from public._inventory_lot_availability(null, null) l
  group by l.product_id, l.location_id;
$$;

create or replace function public.place_order(
  p_lines jsonb,
  p_fulfillment text,
  p_event_id text,
  p_use_points boolean,
  p_payment_method text,
  p_address jsonb,
  p_channel text default 'online'
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_member public.members%rowtype;
  v_location text := public._location_for(p_fulfillment);
  v_line jsonb;
  v_product public.products%rowtype;
  v_qty integer;
  v_available integer;
  v_subtotal integer := 0;
  v_shipping integer;
  v_event_discount integer := 0;
  v_discount integer;
  v_base integer;
  v_points_used integer := 0;
  v_event_id text := null;
  v_order_id uuid := gen_random_uuid();
  v_number text;
  v_need integer;
  v_lot record;
  v_take integer;
  v_hold interval;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'code', 'PRODUCT_UNAVAILABLE', 'message', '請先登入');
  end if;
  if p_fulfillment not in ('delivery', 'pickup') or p_payment_method not in ('card', 'atm', 'cvs') then
    raise exception 'invalid fulfillment or payment method';
  end if;
  if jsonb_array_length(coalesce(p_lines, '[]'::jsonb)) = 0 then
    return jsonb_build_object('ok', false, 'code', 'EMPTY_CART', 'message', '購物車是空的');
  end if;
  if p_fulfillment = 'delivery' and p_address is null then
    return jsonb_build_object('ok', false, 'code', 'ADDRESS_REQUIRED', 'message', '請填寫收件地址');
  end if;

  select * into v_member from public.members where id = auth.uid() for update;

  -- Validate every line and lock its lots before touching anything.
  for v_line in select * from jsonb_array_elements(p_lines) loop
    v_qty := (v_line ->> 'qty')::integer;
    if v_qty is null or v_qty <= 0 then continue; end if;
    select * into v_product from public.products where slug = v_line ->> 'slug';
    if not found or not v_product.is_active or v_product.status <> 'ready' then
      return jsonb_build_object('ok', false, 'code', 'PRODUCT_UNAVAILABLE',
        'message', '有商品已下架，請回購物車確認', 'slug', v_line ->> 'slug');
    end if;
    perform 1 from public.inventory_lots
      where product_id = v_product.id and location_id = v_location for update;
    select coalesce(sum(l.free), 0) into v_available
      from public._inventory_lot_availability(v_product.id, v_location) l;
    if v_available < v_qty then
      return jsonb_build_object('ok', false, 'code', 'OUT_OF_STOCK',
        'message', v_product.name || case when p_fulfillment = 'pickup' then '門市自取' else '冷凍宅配' end
                   || '庫存不足，目前剩 ' || v_available || ' 份',
        'slug', v_product.slug, 'remaining', v_available);
    end if;
    v_subtotal := v_subtotal + v_product.price * v_qty;
  end loop;

  if v_subtotal = 0 then
    return jsonb_build_object('ok', false, 'code', 'EMPTY_CART', 'message', '購物車是空的');
  end if;

  if p_event_id is not null then
    select id, case when now() <= valid_until then discount_amount else 0 end
      into v_event_id, v_event_discount
      from public.events where id = p_event_id;
    v_event_discount := coalesce(v_event_discount, 0);
  end if;

  v_shipping := case when p_fulfillment = 'pickup' or v_subtotal >= 2000 then 0 else 180 end;
  v_discount := least(v_event_discount, v_subtotal);
  v_base := v_subtotal + v_shipping - v_discount;
  if p_use_points then
    v_points_used := least(v_member.points, floor(v_base * 20 / 100)::integer);
  end if;
  v_hold := case when p_payment_method = 'card' then interval '30 minutes' else interval '3 days' end;
  v_number := public._next_order_number();

  insert into public.orders (id, number, member_id, channel, event_id, fulfillment, status, payment_method,
    subtotal, shipping_fee, discount, points_used, total, pickup_location_id, shipping_address, expires_at)
  values (v_order_id, v_number, v_member.id,
    case when v_event_id is not null then 'qr' else coalesce(nullif(p_channel, 'qr'), 'online') end,
    v_event_id, p_fulfillment, 'pending_payment', p_payment_method,
    v_subtotal, v_shipping, v_discount, v_points_used, v_base - v_points_used,
    case when p_fulfillment = 'pickup' then v_location end, p_address, now() + v_hold);

  -- Reserve stock first-expiry-first-out and snapshot prices.
  for v_line in select * from jsonb_array_elements(p_lines) loop
    v_qty := (v_line ->> 'qty')::integer;
    if v_qty is null or v_qty <= 0 then continue; end if;
    select * into v_product from public.products where slug = v_line ->> 'slug';
    insert into public.order_items (order_id, product_id, name, qty, unit_price)
      values (v_order_id, v_product.id, v_product.name, v_qty, v_product.price);
    v_need := v_qty;
    for v_lot in
      select l.id, l.qty - coalesce((select sum(r.qty) from public.stock_reservations r where r.lot_id = l.id), 0) as free
      from public.inventory_lots l
      where l.product_id = v_product.id and l.location_id = v_location
      order by l.expires_on, l.id
    loop
      exit when v_need = 0;
      continue when v_lot.free <= 0;
      v_take := least(v_need, v_lot.free);
      insert into public.stock_reservations (order_id, lot_id, qty) values (v_order_id, v_lot.id, v_take);
      v_need := v_need - v_take;
    end loop;
  end loop;

  if v_points_used > 0 then
    perform public._add_points(v_member.id, -v_points_used, '訂單 ' || v_number || ' 折抵', v_order_id);
  end if;

  return jsonb_build_object('ok', true, 'order_id', v_order_id);
end;
$$;
