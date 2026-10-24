// Inbound Truck Gateway: dispatching fleet from Central, tracking live GPS & ETA on Store Console,
// and gating at the darkstore dock with seal verification and directed putaway.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (promise, code) => assert.rejects(promise, (e) => {
  assert.equal(e.message, code, `expected ${code}, got ${e.message} (${e.hint ?? ''})`)
  return true
})

const admin = as(await user('919000000001')) // ops
const [baner] = await sql("select id from stores where code = 'PNQ-BAN-01'")
const [item] = await sql("select s.id, s.barcode, s.sku_code, p.brand_id from skus s join products p on p.id = s.product_id where p.title = 'Liquid Eyeliner'")

await admin('ops_store_add_person', { p_store: baner.id, p_phone: '9811400099', p_role: 'store_staff', p_name: 'Kiran' })
const picker = as(await user('919811400099'))

test('central dispatches a truck with apparel items to a darkstore', async () => {
  await fails(admin('ops_dispatch_truck', {
    p_store: baner.id, p_brand: item.brand_id, p_items: [{ sku_id: item.id, qty: 10 }],
    p_truck_plate: '', p_driver_name: 'Vikram', p_driver_phone: '9811000001', p_seal_barcode: 'SEAL-01'
  }), 'TRUCK_PLATE_REQUIRED')

  await fails(admin('ops_dispatch_truck', {
    p_store: baner.id, p_brand: item.brand_id, p_items: [{ sku_id: item.id, qty: 10 }],
    p_truck_plate: 'MH-12-TR-8821', p_driver_name: 'Vikram', p_driver_phone: '9811000001', p_seal_barcode: ''
  }), 'SEAL_REQUIRED')

  const res = await admin('ops_dispatch_truck', {
    p_store: baner.id, p_brand: item.brand_id, p_items: [{ sku_id: item.id, qty: 12 }],
    p_truck_plate: 'mh-12-tr-8821', p_driver_name: 'Vikram Singh', p_driver_phone: '9811000001',
    p_seal_barcode: 'seal-fash-9901', p_lat: 18.5590, p_lng: 73.7868, p_eta: 18
  })

  assert.ok(res.id)
  assert.equal(res.truck_plate, 'MH-12-TR-8821')
  assert.equal(res.seal_barcode, 'SEAL-FASH-9901')
  assert.equal(res.eta_minutes, 18)
  assert.equal(res.status, 'in_transit')
  assert.equal(res.gating_code.length, 6)

  // Store radar sees the incoming truck (and does not leak gating code or seal barcode)
  const radar = await picker('store_inbound_radar')
  assert.ok(radar.length >= 1)
  const truck = radar.find((t) => t.id === res.id)
  assert.ok(truck)
  assert.equal(truck.truck_plate, 'MH-12-TR-8821')
  assert.equal(truck.driver_name, 'Vikram Singh')
  assert.equal(truck.gating_status, 'in_transit')
  assert.equal(truck.items[0].qty_expected, 12)
  assert.equal(truck.gating_code, undefined)
  assert.equal(truck.seal_barcode, undefined)

  // Dispatched truck does NOT show under pending shipments before dock gating (one truck, one place)
  const pendingBeforeGate = await picker('store_pending_shipments')
  assert.equal(pendingBeforeGate.find((s) => s.id === res.id), undefined)
})

test('live telematics update GPS, speed and dynamic ETA, switching to arrived at destination', async () => {
  const res = await admin('ops_dispatch_truck', {
    p_store: baner.id, p_brand: item.brand_id, p_items: [{ sku_id: item.id, qty: 5 }],
    p_truck_plate: 'MH-12-AB-1234', p_driver_name: 'Ramesh', p_driver_phone: '9811000002',
    p_seal_barcode: 'SEAL-8821', p_lat: 18.5500, p_lng: 73.7800, p_eta: 12
  })

  // Moving closer (ETA 8 mins)
  const t1 = await admin('ops_update_truck_telematics', {
    p_shipment: res.id, p_lat: 18.5550, p_lng: 73.7850, p_eta: 8, p_speed: 35.5
  })
  assert.equal(t1.eta_minutes, 8)
  assert.equal(t1.gating_status, 'in_transit')

  // Reaching store curb (ETA 2 mins -> triggers arrived)
  const t2 = await admin('ops_update_truck_telematics', {
    p_shipment: res.id, p_lat: 18.5585, p_lng: 73.7865, p_eta: 2, p_speed: 10.0
  })
  assert.equal(t2.eta_minutes, 2)
  assert.equal(t2.gating_status, 'arrived')

  // Store radar reflects arrived status
  const radar = await picker('store_inbound_radar')
  const truck = radar.find((t) => t.id === res.id)
  assert.equal(truck.gating_status, 'arrived')
  assert.equal(truck.eta_minutes, 2)
})

test('picker gates in the truck with gating pass and seal verification, then counts pieces into stock', async () => {
  const res = await admin('ops_dispatch_truck', {
    p_store: baner.id, p_brand: item.brand_id, p_items: [{ sku_id: item.id, qty: 8 }],
    p_truck_plate: 'MH-14-GH-9090', p_driver_name: 'Anil', p_driver_phone: '9811000003',
    p_seal_barcode: 'SEAL-VERIFY-1', p_lat: 18.5580, p_lng: 73.7860, p_eta: 3
  })

  // Central ops sees all inbound trucks across darkstores with GPS and items
  const centralRadar = await admin('ops_inbound_trucks', { p_store: baner.id })
  assert.ok(centralRadar.length >= 1)
  const trackedTruck = centralRadar.find((t) => t.id === res.id)
  assert.ok(trackedTruck)
  assert.equal(trackedTruck.truck_plate, 'MH-14-GH-9090')
  assert.equal(trackedTruck.store_code, 'PNQ-BAN-01')
  assert.ok(trackedTruck.store_lat)
  assert.ok(trackedTruck.store_lng)

  // Store staff/picker cannot call store_issue_gating_pass to inspect the code (code is for ops/driver only)
  await fails(picker('store_issue_gating_pass', { p_shipment: res.id }), 'NOT_ALLOWED')

  // Ops fetches/confirms gating pass
  const pass = await admin('store_issue_gating_pass', { p_shipment: res.id })
  assert.equal(pass.truck_plate, 'MH-14-GH-9090')
  assert.equal(pass.gating_code, res.gating_code)

  // Picker tries with wrong gating code
  await fails(picker('picker_gate_in_truck', {
    p_shipment: res.id, p_gating_code: '000000', p_seal_barcode: 'SEAL-VERIFY-1'
  }), 'INVALID_GATING_CODE')

  // Picker tries with wrong seal
  await fails(picker('picker_gate_in_truck', {
    p_shipment: res.id, p_gating_code: res.gating_code, p_seal_barcode: 'SEAL-TAMPERED'
  }), 'SEAL_MISMATCH')

  // Ungated truck cannot be received via store_receive_shipment before dock gating
  await fails(picker('store_receive_shipment', {
    p_shipment: res.id, p_items: [{ sku_id: item.id, received: 8, damaged: 0 }]
  }), 'TRUCK_NOT_GATED')

  // Picker succeeds with correct code and seal -> checks truck into dock (gated status only)
  const gateRes = await picker('picker_gate_in_truck', {
    p_shipment: res.id, p_gating_code: res.gating_code, p_seal_barcode: 'seal-verify-1',
    p_seal_photo: 'https://cdn.vestra.app/seals/gate-9090.jpg'
  })
  assert.equal(gateRes.status, 'notified')
  assert.equal(gateRes.gating_status, 'gated')
  assert.equal(gateRes.truck_plate, 'MH-14-GH-9090')

  // Truck gates in only once
  await fails(picker('picker_gate_in_truck', {
    p_shipment: res.id, p_gating_code: res.gating_code, p_seal_barcode: 'seal-verify-1'
  }), 'ALREADY_GATED')

  // Gated truck leaves radar
  const radarAfterGate = await picker('store_inbound_radar')
  assert.equal(radarAfterGate.find((t) => t.id === res.id), undefined)

  // Gated truck now appears under store_pending_shipments ready for piece count
  const pendingAfterGate = await picker('store_pending_shipments')
  const readyShipment = pendingAfterGate.find((s) => s.id === res.id)
  assert.ok(readyShipment)
  assert.equal(readyShipment.gating_status, 'gated')

  // Stock is NOT added prematurely before actual piece counting
  const receivingStockBeforeCount = await sql(
    "select coalesce(sum(ss.qty), 0)::int as qty from shelf_stock ss join store_locations l on l.id = ss.location_id where l.store_id = $1 and l.kind = 'receiving' and ss.sku_id = $2",
    [baner.id, item.id]
  )
  assert.equal(receivingStockBeforeCount[0].qty, 0)

  // Store staff scans and receives counted pieces via store_receive_shipment
  const receiveRes = await picker('store_receive_shipment', {
    p_shipment: res.id,
    p_items: [{ sku_id: item.id, received: 8, damaged: 0 }]
  })
  assert.equal(receiveRes.received, 8)
  assert.equal(receiveRes.damaged, 0)

  // Verify counted stock now lands in RECEIVING
  const receivingStock = await sql(
    "select ss.qty from shelf_stock ss join store_locations l on l.id = ss.location_id where l.store_id = $1 and l.kind = 'receiving' and ss.sku_id = $2",
    [baner.id, item.id]
  )
  assert.ok(receivingStock[0].qty >= 8)

  // Directed putaway moves item to shelf
  const shelf = (await sql("select code from store_locations where store_id = $1 and kind = 'shelf' limit 1", [baner.id]))[0].code
  await picker('store_putaway', { p_sku: item.id, p_shelf: shelf, p_qty: 8 })

  // Shelf now holds the pieces and item is available for customer 10-minute orders
  const shelfPieces = await sql(
    "select ss.qty from shelf_stock ss join store_locations l on l.id = ss.location_id where l.store_id = $1 and l.code = $2 and ss.sku_id = $3",
    [baner.id, shelf, item.id]
  )
  assert.ok(shelfPieces[0].qty >= 8)
})

test('ordinary brand shipments with no truck do not appear on inbound truck radar', async () => {
  // Brand shipment created without a truck
  const [ordinaryShipment] = await sql(
    "insert into inbound_shipments (brand_id, store_id, expected_at, status) values ($1, $2, current_date, 'notified') returning id",
    [item.brand_id, baner.id]
  )
  await sql(
    "insert into inbound_items (shipment_id, sku_id, qty_expected) values ($1, $2, 5)",
    [ordinaryShipment.id, item.id]
  )

  // Must NOT appear on inbound radar
  const radar = await picker('store_inbound_radar')
  assert.equal(radar.find((t) => t.id === ordinaryShipment.id), undefined)

  // MUST appear under pending shipments due
  const pending = await picker('store_pending_shipments')
  const found = pending.find((s) => s.id === ordinaryShipment.id)
  assert.ok(found)
  assert.equal(found.truck_plate, null)
})
