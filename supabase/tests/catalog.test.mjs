// Catalogs: catalog > category > sub-category, rules that pass down, and customer browsing and search through them.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createDb, rpc } from '../local/pglite.mjs'

const db = await createDb()
const sql = async (q, p) => (await db.query(q, p)).rows
const user = async (phone) => (await sql('insert into auth.users (phone) values ($1) returning id', [phone]))[0].id
const as = (uid) => (fn, args) => rpc(db, { role: 'authenticated', sub: uid }, fn, args)
const fails = (p, code) => assert.rejects(p, (e) => e.message === code)

const adminId = await user('919000000001')
const admin = as(adminId)
const customer = as(await user('919811100077'))
const [baner] = await sql(`select id from stores where code = 'PNQ-BAN-01'`)
const titles = async (args) => (await customer('browse', { p_store: baner.id, p_limit: 100, ...args })).map((p) => p.title)

test('the tree has every catalog, its categories and their sub-categories', async () => {
  const tree = await customer('categories_tree')
  assert.deepEqual(tree.map((c) => c.slug), ['women', 'men', 'kids', 'beauty', 'home', 'footwear', 'accessories', 'jewellery'])
  const women = tree.find((c) => c.slug === 'women')
  assert.ok(women.children.length >= 19)
  const kurtas = women.children.find((k) => k.slug === 'women-kurtas')
  assert.deepEqual(kurtas.children.map((k) => k.name).slice(0, 3), ['Kurtas', 'Kurta sets', 'Kurtis'])
  const shop = (await customer('storefront')).categories.map((c) => c.slug)
  assert.deepEqual(shop, ['women', 'men', 'beauty', 'home', 'footwear', 'accessories', 'jewellery'],
    'the app only shows groups with live products (nothing for kids yet)')
  const total = (await sql(`select count(*)::int as n from categories`))[0].n
  assert.ok(total > 200, `${total} nodes`)
})

test('products in a sub-category show under its category and catalog, and search finds them by any of those', async () => {
  await sql(`update products set category_id = (select id from categories where slug = 'beauty-eyes-liner')
             where title in ('Liquid Eyeliner', 'Smudge-proof Kajal')`)
  assert.deepEqual((await titles({ p_category: 'beauty-eyes-liner' })).sort(),
    ['Ayurvedic Kajal Pencil', 'Liquid Eyeliner', 'Smudge-proof Kajal'])
  assert.ok((await titles({ p_category: 'beauty-eyes' })).includes('Liquid Eyeliner'))
  assert.ok((await titles({ p_category: 'beauty' })).includes('Liquid Eyeliner'))
  assert.ok((await titles({ p_query: 'eyeliner' })).includes('Smudge-proof Kajal'), 'by sub-category name')
  assert.ok((await titles({ p_query: 'cosmetics' })).includes('Liquid Eyeliner'), 'by catalog search word')
  const clothes = await titles({ p_query: 'clothes' })
  assert.ok(clothes.includes('Satin Slip Dress'))
  assert.ok(!clothes.includes('Liquid Eyeliner'))

  const chips = await customer('search_categories', { p_query: 'kajal' })
  assert.deepEqual(chips.map((c) => [c.slug, c.path]), [['beauty-eyes-liner', 'Beauty › Eyes']])
  assert.ok((await customer('search_categories', { p_query: 'dress' })).some((c) => c.slug === 'women-dresses'))
  assert.deepEqual(await customer('search_categories', { p_query: 'payal' }), [], 'nothing to buy there yet')
})

test('ops add, edit, assign and switch off nodes; rules pass down', async () => {
  const added = await admin('ops_save_catalog_node', { p: { parent_slug: 'women-dresses', name: 'Tiered dresses', keywords: ['Tiered', ' '] } })
  assert.equal(added.slug, 'women-dresses-tiered-dresses')
  await fails(admin('ops_save_catalog_node', { p: { parent_slug: added.slug, name: 'Too deep' } }), 'TOO_DEEP')
  await fails(admin('ops_save_catalog_node', { p: { parent_slug: 'women-dresses', name: 'Tiered dresses' } }), 'DUPLICATE_CATEGORY')
  await fails(admin('ops_save_catalog_node', { p: { id: added.id, size_type: 'giant' } }), 'BAD_VALUE')
  const custId = (await sql(`select id from profiles where phone = '919811100077'`))[0].id
  await fails(admin('ops_save_catalog_node', { p: { id: added.id, manager_id: custId } }), 'BAD_MANAGER')

  const [beauty] = await sql(`select id from categories where slug = 'beauty'`)
  await admin('ops_save_catalog_node', { p: { id: beauty.id, manager_id: adminId } })
  const tree = await admin('ops_catalog')
  const b = tree.find((c) => c.slug === 'beauty')
  const liner = b.children.find((k) => k.slug === 'beauty-eyes').children.find((k) => k.slug === 'beauty-eyes-liner')
  assert.equal(liner.level, 2)
  assert.equal(liner.rules.manager, 'Ananya Deshpande', 'manager passes down')
  assert.equal(liner.rules.size_type, 'shade', 'from Eyes')
  assert.equal(Number(liner.rules.gst_rate), 18, 'from Beauty')
  assert.equal(liner.rules.path, 'Beauty › Eyes › Kajal & eyeliner')
  assert.equal(liner.products, 3)
  assert.ok(b.products >= 2)

  // Switching Eyes off hides it and everything under it from customers.
  const [eyes] = await sql(`select id from categories where slug = 'beauty-eyes'`)
  await admin('ops_save_catalog_node', { p: { id: eyes.id, is_active: false } })
  assert.ok(!(await titles({ p_category: 'beauty' })).includes('Liquid Eyeliner'))
  assert.ok(!(await customer('categories_tree')).find((c) => c.slug === 'beauty').children.some((k) => k.slug === 'beauty-eyes'))
  assert.deepEqual(await customer('search_categories', { p_query: 'mascara' }), [])
  await admin('ops_save_catalog_node', { p: { id: eyes.id, is_active: true } })
})

test('nodes with products move them before they can be removed', async () => {
  const [liner] = await sql(`select id from categories where slug = 'beauty-eyes-liner'`)
  await fails(admin('ops_delete_catalog_node', { p_id: liner.id }), 'HAS_PRODUCTS')
  await fails(admin('ops_delete_catalog_node', { p_id: (await sql(`select id from categories where slug = 'beauty-eyes'`))[0].id }), 'HAS_CHILDREN')
  await fails(admin('ops_move_catalog_products', { p_from: 'beauty-eyes', p_to: 'beauty-eyes-liner' }), 'BAD_MOVE')
  assert.equal(await admin('ops_move_catalog_products', { p_from: 'beauty-eyes-liner', p_to: 'beauty-eyes-mascara' }), 3)
  await admin('ops_delete_catalog_node', { p_id: liner.id })
  assert.equal((await sql(`select count(*)::int as n from categories where slug = 'beauty-eyes-liner'`))[0].n, 0)
  await fails(customer('ops_catalog'), 'NOT_ALLOWED')
  await fails(customer('ops_save_catalog_node', { p: { name: 'X' } }), 'NOT_ALLOWED')
})
