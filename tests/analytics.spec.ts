import { readFile } from 'node:fs/promises'
import { test, expect, type Page } from '@playwright/test'
import type { PGlite } from '@electric-sql/pglite'
import { createDatabase } from './support/database'
import { createAnalyticsHarness, factsOf } from './support/analytics'
import { apiOrigin, mockSupabase, signIn } from './support/supabase'
// M14 end to end: the Analytics Center with its period, definitions, drill-down and CSV export; member restrictions;
// saved reports with a schedule; questions answered from registered metrics; and AI insights checked against the
// calculated figures (simulated model). Auth and HTTP are simulated; every RPC runs the real migration SQL in embedded
// PostgreSQL, and the analytics Edge Function runs its real handler.
const owner={id:'11111111-1111-4111-8111-111111111111',email:'owner@example.com',password:'test-password'}
const member={id:'33333333-3333-4333-8333-333333333333',email:'member@example.com',password:'test-password'}
let db:PGlite
test.describe.configure({timeout:180000})
test.afterEach(async()=>{await db?.close()})
const as=async<T>(user:string,sql:string,params:unknown[]=[])=>db.transaction(async tx=>{
 await tx.query("select set_config('request.jwt.claim.sub',$1,true), set_config('request.jwt.claims',$2,true)",[user,JSON.stringify({sub:user,role:'authenticated'})]);await tx.exec('set local role authenticated')
 return (await tx.query<{r:T}>(sql,params)).rows[0]?.r})
const one=async(sql:string,params:unknown[]=[])=>Object.values((await db.query<Record<string,unknown>>(sql,params)).rows[0]??{})[0]
const daysAgo=(days:number)=>new Date(Date.now()-days*86400000).toISOString()
const lead=(id:string,status:string,source:string,age:number)=>({id,name:`Person ${id}`,email:'',phone:'',company:`Company ${id}`,service:'Website design',source,message:'',status,
 createdAt:daysAgo(age),website:'',industry:'Dental clinics',address:'',city:'Austin',region:'TX',postcode:'',country:'US'})

async function start(page:Page,{signInAs=owner,ai=false}:{signInAs?:typeof owner;ai?:boolean}={}){
 db=await createDatabase([owner.id,member.id])
 for(const user of [owner,member])await db.query('update auth.users set email=$2 where id=$1',[user.id,user.email])
 await as(owner.id,'select public.load_workspace() as r')
 await as(owner.id,"select public.set_workspace_member($1,$2,'member') as r",[owner.id,member.id])
 // Four leads in the last 30 days, one in the 30 days before.
 const current=await as<{data:Record<string,unknown>;revision:number}>(owner.id,'select public.load_workspace_for($1) as r',[owner.id])
 await as(owner.id,'select public.save_workspace_for($1,$2,$3,$4) as r',[owner.id,JSON.stringify({...current.data,leads:[lead('L1','New','Website',2),lead('L2','Qualified','Referral',5),
  lead('L3','Converted','Website',10),lead('L4','Lost','Referral',12),lead('L5','New','Website',40)]}),current.revision,crypto.randomUUID()])
 const deal=async(leadId:string,title:string,value:string)=>as<{id:string;version:number}>(owner.id,'select public.create_deal($1,$2,$3,false) as r',[owner.id,JSON.stringify({leadId,title,value,currency:'USD'}),crypto.randomUUID()])
 const won=await deal('L3','Local SEO retainer','1800'), lost=await deal('L4','Website refresh','900')
 await as(owner.id,'select public.close_deal($1,$2,$3,$4,$5,$6) as r',[owner.id,won.id,'won','{}',won.version,crypto.randomUUID()])
 await as(owner.id,'select public.close_deal($1,$2,$3,$4,$5,$6) as r',[owner.id,lost.id,'lost',JSON.stringify({reason:'Budget constraints'}),lost.version,crypto.randomUUID()])
 const harness=createAnalyticsHarness(db)
 await mockSupabase(page,db,{users:[owner,member]})
 await page.route(`${apiOrigin}/functions/v1/analytics`,async route=>{
  const request=route.request()
  const handler=ai?harness.analytics:harness.unconfigured
  const response=await handler(new Request(request.url(),{method:request.method(),headers:request.headers(),body:request.method()==='POST'?request.postData():undefined}))
  return route.fulfill({status:response.status,headers:Object.fromEntries(response.headers),body:await response.text()})
 })
 await page.goto('/login');await signIn(page,signInAs.email)
 await expect(page.getByRole('heading',{level:1})).toBeVisible()
 await page.getByRole('navigation',{name:'Main navigation'}).getByRole('button',{name:'Analytics',exact:true}).click()
 await expect(page.getByRole('heading',{level:1,name:'Analytics'})).toBeVisible()
 await expect(page.locator('.an-section[aria-busy=false]')).toBeVisible()
 return {harness}
}
const kpi=(page:Page,label:string)=>page.locator('.an-kpi').filter({has:page.locator('.an-kpi-head',{hasText:new RegExp(`^${label}`)})}).first()
const tab=(page:Page,name:string)=>page.getByRole('tab',{name,exact:true}).click()

test('shows figures with their period, comparison, definitions and the records behind them',async({page})=>{
 await start(page)
 // The reporting period is always visible: dates, comparison, time zone and freshness.
 const periodText=page.locator('.an-period-text')
 await expect(periodText).toContainText('(30 days)'); await expect(periodText).toContainText('Compared with'); await expect(periodText).toContainText('Dates in'); await expect(periodText).toContainText('Live')
 // Leads created: 4 in the period, 1 in the previous one.
 await expect(kpi(page,'Leads created').locator('.an-kpi-value')).toHaveText('4')
 await expect(kpi(page,'Leads created').locator('.an-delta')).toContainText('+3 (+300%)')
 // Win rate counts closed deals only, with its base.
 await expect(kpi(page,'Win rate').locator('.an-kpi-value')).toHaveText('50%')
 await expect(kpi(page,'Win rate')).toContainText('1 of 2')
 await expect(kpi(page,'Won deal value')).toContainText('$1,800')
 // A definition for every figure.
 await kpi(page,'Win rate').getByRole('button',{name:/How “Win rate” is calculated/}).click()
 const info=page.getByRole('dialog',{name:'Win rate'})
 await expect(info).toContainText('How it’s calculated'); await expect(info).toContainText(/won/i)
 await info.getByRole('button',{name:'Close',exact:true}).click()
 // The records behind a figure, with a CSV export.
 await kpi(page,'Leads created').getByRole('button',{name:'Leads created: show the records'}).click()
 const records=page.getByRole('dialog',{name:'Leads created'})
 await expect(records).toContainText('4 records')
 await expect(records.getByRole('button',{name:'Company L1'})).toBeVisible()
 await expect(records).not.toContainText('Company L5')
 const download=page.waitForEvent('download')
 await records.getByRole('button',{name:'Export CSV'}).click()
 const file=await readFile(await (await download).path(),'utf8')
 expect(file).toContain('Company L2'); expect(file).not.toContain('Company L5')
 await records.getByRole('button',{name:'Done'}).click()
 // A grouped figure drills down to its group.
 await page.locator('.an-card').filter({hasText:'Leads by source'}).getByRole('button',{name:/^Website: 2\./}).click()
 await expect(page.getByRole('dialog',{name:'Leads created · Source: Website'})).toContainText('2 records')
 await page.getByRole('dialog',{name:'Leads created · Source: Website'}).getByRole('button',{name:'Done'}).click()
 // Another period recalculates everything and says which dates it covers.
 await page.getByLabel('Period',{exact:true}).selectOption('last_7_days')
 await expect(periodText).toContainText('(7 days)')
 await expect(kpi(page,'Leads created').locator('.an-kpi-value')).toHaveText('2')
 // Sales: stages, and the team comparison for owners.
 await tab(page,'Sales')
 await expect(page.locator('.an-card').filter({hasText:'Stages'})).toBeVisible()
 await expect(page.locator('.an-card').filter({hasText:'Team'})).not.toContainText('Owners and admins only')
 // Outreach says what LeadFlow doesn't record instead of showing a number.
 await tab(page,'Outreach')
 await expect(kpi(page,'Provider-confirmed sends')).toContainText('Not recorded')
 // Data quality lists gaps with the figures they affect.
 await tab(page,'Data quality')
 await expect(page.locator('.an-quality')).toContainText('Open deals without an expected close date')
})

test('members see their workspace figures but not financials or comparisons between people',async({page})=>{
 await start(page,{signInAs:member})
 await expect(kpi(page,'Leads created').locator('.an-kpi-value')).toHaveText('4')
 await tab(page,'Financials')
 await expect(kpi(page,'Agreed project value')).toContainText('Owners and admins only')
 await expect(kpi(page,'Collected revenue')).toContainText('Not recorded')
 await tab(page,'Sales')
 await expect(page.locator('.an-card').filter({hasText:'Team'})).toContainText('Owners and admins only')
 // Questions map to registered metrics (keywords here: no AI model is configured).
 await page.getByRole('button',{name:'Ask a question'}).first().click()
 const ask=page.getByRole('dialog',{name:'Ask about your numbers'})
 await ask.getByLabel('Question').fill('How many leads did we acquire in the last 30 days?')
 await ask.getByRole('button',{name:'Ask',exact:true}).click()
 await expect(ask.locator('.an-answer-text')).toContainText(/Leads created from .*: 4\./)
 await expect(ask).toContainText('Matched by keywords; LeadFlow calculated the answer.')
 await ask.getByLabel('Question').fill('What is our agreed project value?')
 await ask.getByRole('button',{name:'Ask',exact:true}).click()
 await expect(ask.locator('.an-answer-text')).toContainText('visible only to workspace owners and admins')
})

test('saves a report, exports it and schedules it',async({page})=>{
 await start(page)
 await tab(page,'Reports')
 await page.getByRole('button',{name:'New report'}).click()
 await page.getByLabel('Name').fill('Lead sources')
 await page.getByLabel('Group by').selectOption('field:source')
 await expect(page.getByLabel('Show as')).toHaveValue('bar')
 await page.getByRole('button',{name:'Preview'}).click()
 await expect(page.locator('.an-preview .an-bars')).toContainText('Website')
 await page.getByRole('button',{name:'Save report'}).click()
 await expect(page.getByRole('heading',{level:2,name:'Lead sources'})).toBeVisible()
 const bars=page.locator('.an-print-area .an-bars')
 await expect(bars).toContainText('Website'); await expect(bars).toContainText('Referral')
 // CSV: the period, the definition and the rows.
 const download=page.waitForEvent('download')
 await page.getByRole('button',{name:'Export CSV'}).click()
 const file=await readFile(await (await download).path(),'utf8')
 expect(file).toContain('Lead sources'); expect(file).toContain('Definition'); expect(file).toMatch(/Website,2,2/)
 // A schedule to the signed-in owner; the database delivers it when due.
 await page.getByRole('button',{name:'Schedule'}).click()
 const dialog=page.getByRole('dialog',{name:'Schedule “Lead sources”'})
 await dialog.getByRole('button',{name:'Schedule report'}).click()
 await expect(dialog.locator('.an-schedules')).toContainText('Every Monday at 08:00')
 await expect(dialog.locator('.an-schedules')).toContainText('Active')
 await db.query(`update leadflow_private.analytics_schedules set next_run_at=now()-interval '1 minute'`)
 expect(await one('select leadflow_private.analytics_deliver_due(10)')).toBe(1)
 expect(await one(`select title from leadflow_private.portal_notifications where user_id=$1 and event='scheduled_report'`,[owner.id])).toBe('Weekly report: Lead sources')
 await dialog.getByRole('button',{name:'Pause'}).click()
 await expect(dialog.locator('.an-schedules')).toContainText('Paused')
 await dialog.getByRole('button',{name:'Close',exact:true}).click()
 await page.getByRole('button',{name:'← All reports'}).click()
 await expect(page.locator('.an-report-list')).toContainText('Lead sources')
})

test('AI insights cite calculated figures, and ungrounded ones are left out',async({page})=>{
 const {harness}=await start(page,{ai:true})
 harness.ai.answer=request=>{
  const fact=factsOf(request).find(item=>item.metric==='leads.created'&&item.group===null)!
  return {insights:[
   {title:'More leads than before',explanation:'Leads created went from 1 to 4.',comparison:'4 against 1 in the previous 30 days.',evidence:'moderate',nextAction:'Review the newest leads and qualify them.',factIds:[fact.id]},
   {title:'Invented growth',explanation:'Leads grew to 99.',comparison:'',evidence:'strong',nextAction:'Celebrate.',factIds:[fact.id]}]}
 }
 await page.getByRole('button',{name:'Generate insights'}).click()
 const insight=page.locator('.an-insight')
 await expect(insight).toHaveCount(1)
 await expect(insight).toContainText('More leads than before'); await expect(insight).toContainText('Moderate evidence')
 await insight.getByText('Figures used (1)').click()
 await expect(insight).toContainText('Leads created: 4 (before: 1)')
 await expect(page.locator('.an-insights')).toContainText('1 suggestion was left out')
 await expect(page.locator('.an-insights')).toContainText('Nothing was changed or sent.')
 expect(harness.ai.calls).toHaveLength(1)
})
