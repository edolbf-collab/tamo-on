const { chromium, webkit } = require('playwright');
const fs=require('node:fs'); const assert=require('node:assert/strict'); const path=require('node:path');
const repo=path.resolve(__dirname,'../../..');
const communityId='11111111-1111-4111-8111-111111111111', marketId='22222222-2222-4222-8222-222222222222';
const jwt=id=>[Buffer.from(JSON.stringify({alg:'HS256',typ:'JWT'})).toString('base64url'),Buffer.from(JSON.stringify({sub:id,exp:Math.floor(Date.now()/1000)+3600,role:'authenticated'})).toString('base64url'),'test-signature'].join('.');
const user=id=>({id,email:'pilot@example.test',aud:'authenticated',role:'authenticated',app_metadata:{provider:'google'},user_metadata:{},created_at:'2026-01-01T00:00:00Z'});
const session=id=>({access_token:jwt(id),refresh_token:'mock-refresh',expires_in:3600,expires_at:Math.floor(Date.now()/1000)+3600,token_type:'bearer',user:user(id)});
const bootstrap={profile:{id:marketId,display_name:'Conta de teste',status:'active'},is_admin:true,settings:{real_money_enabled:false,marketplace_enabled:true},generated_at:new Date().toISOString()};
for(const key of ['chats','events','groups','spaces','venues','partners','payments','schedule','vouchers','chat_unread','occurrences','reservations','venue_photos','chat_messages','group_members','notifications','voucher_usages','payment_intents','pix_installments','partner_memberships','chat_effective_state','partner_applications','group_member_directory','reservation_participants'])bootstrap[key]=[];
(async()=>{
 const sdk=process.env.PILOT_TEST_SDK ? fs.readFileSync(process.env.PILOT_TEST_SDK,'utf8')
   : await fetch('https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.57.4/dist/umd/supabase.min.js').then(r=>{if(!r.ok)throw new Error('SDK download failed');return r.text()});
 const server=require('node:http').createServer((req,res)=>{
   const pathname=decodeURIComponent(new URL(req.url,'http://test').pathname);
   const file=path.resolve(repo,'.'+pathname+(pathname.endsWith('/')?'index.html':''));
   if(!file.startsWith(repo+path.sep)){res.writeHead(403);return res.end()}
   const types={'.js':'text/javascript','.json':'application/json','.html':'text/html','.css':'text/css','.svg':'image/svg+xml','.png':'image/png'};
   const csp=fs.readFileSync(path.join(repo,'_headers'),'utf8').split('\n').find(x=>x.trim().startsWith('Content-Security-Policy:')).trim().replace('Content-Security-Policy: ','');
   try {res.writeHead(200,{'Content-Type':types[path.extname(file)]||'text/plain','Content-Security-Policy':csp});res.end(fs.readFileSync(file))}
   catch{res.writeHead(404);res.end()}
 });
 await new Promise(resolve=>server.listen(8766,'127.0.0.1',resolve));
 const engine=process.env.PILOT_TEST_BROWSER==='webkit'?webkit:chromium;
 const browser=await engine.launch({headless:true,...(engine===chromium&&process.env.CHROMIUM_PATH?{executablePath:process.env.CHROMIUM_PATH}:{})});
 try {
 for(const scenario of ['anonymous','denied','owner','customer','partner']) {
  const context=await browser.newContext({viewport:{width:390,height:844},isMobile:true,hasTouch:true});
  const page=await context.newPage(); const errors=[],requests=[],actions=[];
  let reviewStatus='pending_review';
  const allowed=['owner','customer','partner'].includes(scenario); const isOwner=scenario==='owner';
  page.on('pageerror',e=>errors.push(e.message));
  await page.route('https://cdn.jsdelivr.net/**',r=>r.fulfill({contentType:'text/javascript',body:sdk}));
  await page.route('https://*.supabase.co/**',async r=>{
   const url=new URL(r.request().url());requests.push(url.pathname);
   let data=[],status=200;
   if(url.pathname.includes('/functions/v1/community-marketplace-session')) {
    actions.push(r.request().postDataJSON()?.action);
    if(scenario==='denied') {status=403;data={error:'PILOT_RESTRICTED'}}
    else data={session:session(marketId),allowed:true,canSyncCommunity:isOwner};
   } else if(url.pathname.includes('/functions/v1/marketplace-group-pilot'))data={group_name:'Teste FC',updated:1};
   else if(url.pathname==='/auth/v1/user')data=user(marketId);
   else if(url.pathname.endsWith('/partner_readonly_status'))data={available:true,active:false};
   else if(url.pathname.endsWith('/marketplace_bootstrap'))data={...bootstrap,is_admin:isOwner};
   else if(url.pathname.endsWith('/assert_marketplace_writable'))data=true;
   else if(url.pathname.endsWith('/admin_refund_directory'))data=[{reservation_id:'11111111-1111-4111-8111-111111111119',reservation_code:'RES-QA',partner_name:'Quadra de demonstração',requested_at:'2026-11-04T12:00:00Z',required:100,refunded:0,pending:100,status:reviewStatus,attention:true,reason:'Cancelamento solicitado pelo cliente',payments:[{payer:'Cliente de demonstração',amount:100,refunded:0,channel:'asaas_pix'}],history:[]}];
   else if(url.pathname.endsWith('/review_admin_refund')){reviewStatus=r.request().postDataJSON().p_status;data={status:reviewStatus};}
   else if(url.pathname.endsWith('/functions/v1/asaas-refund')){const body=r.request().postDataJSON();actions.push('refund:'+body.action);data={reservation_id:body.reservationId,reservation_code:'RES-QA',review_approved:reviewStatus==='approved',payment_amount:100,refund_target:100,refunded_amount:0,payments:[{payment_id:'11111111-1111-4111-8111-111111111118',payer_name:'Cliente de demonstração',payment_amount:100,amount:100,refunded_amount:0,billing_type:'PIX',status:'not_requested',can_submit:true}],...(body.action==='balance'?{balance:{checked_at:new Date().toISOString(),sufficient:false,issuer_available:0,issuer_required:94,platform_available:6,platform_required:6}}:{})};}

   await r.fulfill({status,contentType:'application/json',body:JSON.stringify(data)});
  });
  if(scenario!=='anonymous') await page.addInitScript(({session})=>localStorage.setItem('sb-xvwgrpnioaqyijhzqxqh-auth-token',JSON.stringify(session)),{session:session(communityId)});
  await page.goto('http://127.0.0.1:8766/marketplace/');
  if(scenario==='anonymous')await page.getByText('Entre na Comunidade com sua conta autorizada').waitFor();
  if(scenario==='denied')await page.getByText('O acesso a quadras e reservas ainda não foi liberado para sua conta.',{exact:true}).waitFor();
  if(allowed) {
    await page.waitForFunction(()=>!document.body.classList.contains('pilot-locked'),null,{timeout:15000});
    assert.equal(await page.evaluate(()=>localStorage.getItem('tamoon-marketplace-pilot-session')),null);
    assert.equal(await page.evaluate(()=>localStorage.getItem('sb-owybghlwcohfyapvsfdo-auth-token')),null);
    assert.equal(await page.evaluate(()=>navigator.serviceWorker.controller),null);
    assert.equal(await page.locator('.sandbox-ribbon').count(),0);
    assert.equal(await page.locator('#reservationDialog .eyebrow').textContent(),'Reserva');
    if(isOwner) {
    await page.getByRole('button',{name:'Abrir menu do Marketplace',exact:true}).click();
    await page.getByRole('button',{name:'Ajuda para quadras e reservas',exact:true}).click();
    assert.equal(await page.locator('#marketplaceMenu').evaluate(node=>node.open),false);
    await page.locator('#pilotDiagnostics summary').click();
    await page.getByRole('button',{name:'Tentar sincronização agora',exact:true}).click();
    await page.getByText('Teste FC atualizado',{exact:false}).waitFor();
    await page.locator('#infoDialog').getByRole('button',{name:'Entendi',exact:true}).click();
    await page.getByRole('button',{name:'Administração',exact:true}).click();
    await page.getByRole('button',{name:'Abrir menu do Marketplace',exact:true}).click();
    await page.locator('#marketplaceMenu [data-nav="reservations"]').click();
    await page.locator('#adminReservationDate').waitFor();
    assert.equal(await page.locator('#marketplaceMenu').evaluate(node=>node.open),false);
    await page.getByRole('button',{name:'Abrir menu do Marketplace',exact:true}).click();
    await page.locator('#marketplaceMenu [data-nav="refunds"]').click();
    await page.locator('#app').getByRole('heading',{name:'Devoluções',exact:true}).waitFor();
    assert.equal(await page.locator('#marketplaceMenu').evaluate(node=>node.open),false);
    assert.equal(await page.locator('.page-header [data-action="admin-refunds"]').count(),0);
    await page.locator('#refundSearch').fill('RES-QA');
    await page.getByRole('button',{name:'Ver detalhes de RES-QA',exact:true}).click();
    await page.locator('#detailTitle').getByText('RES-QA',{exact:true}).waitFor();
    assert.equal(await page.locator('#detailDialog').evaluate(el=>el.scrollWidth>el.clientWidth+2),false);
    await page.getByRole('button',{name:'Registrar análise',exact:true}).click();
    await page.locator('#formDialog [name="note"]').fill('Conferidos motivo, prazo e composição do pagamento.');
    await page.locator('#formDialog [name="status"]').selectOption('approved');
    await page.getByRole('button',{name:'Salvar análise',exact:true}).click();
    await page.locator('#detailDialog').getByText('Aprovada para execução',{exact:true}).waitFor();
    await page.getByRole('button',{name:'Conferir pagamentos e saldos',exact:true}).click();
    await page.getByRole('button',{name:'Conferir saldos',exact:true}).click();
    await page.locator('#detailDialog').getByText('Saldo a regularizar',{exact:true}).waitFor();
    assert.equal(actions.includes('refund:submit'),false);
    await page.getByRole('button',{name:'Fila de devoluções',exact:true}).click();
    assert.equal(await page.locator('#detailDialog').evaluate(node=>node.open),false);
    assert.equal(await page.locator('#refundSearch').inputValue(),'RES-QA');
    await page.locator('#refundStatus').selectOption('completed');
    await page.getByText('Nenhum pedido nesta seleção',{exact:true}).waitFor();
    await page.getByRole('button',{name:'Limpar filtros',exact:true}).click();
    await page.getByRole('button',{name:'Ver detalhes de RES-QA',exact:true}).waitFor();
    await page.screenshot({path:'/tmp/refund-review-mobile.png',fullPage:true,animations:'disabled'});
    await page.keyboard.press('Escape');
    } else {assert.equal(requests.some(p=>p.endsWith('/admin_refund_directory')),false);assert.equal(await page.locator('[data-nav="refunds"]').count(),0);assert.equal(await page.locator('.pilot-sync-bar').isVisible(),false);assert.equal(actions.includes('import_group'),false);assert.equal(requests.some(p=>p.includes('marketplace-group-pilot')),false);assert.equal(await page.getByRole('button',{name:'Administração',exact:true}).isDisabled(),true);}
    if(process.env.PILOT_TEST_SCREENSHOT&&isOwner){
      await page.screenshot({path:process.env.PILOT_TEST_SCREENSHOT,fullPage:true,animations:'disabled'});
      await page.getByRole('button',{name:'Abrir menu do Marketplace',exact:true}).click();
      await page.screenshot({path:process.env.PILOT_TEST_SCREENSHOT.replace(/\.png$/,'-menu.png'),fullPage:true,animations:'disabled'});
      await page.keyboard.press('Escape');
    }
    await page.evaluate(()=>window.MarketplaceBackend.client.auth.signOut({scope:'local'}));
    assert.ok(await page.locator('#pilotGate').isVisible());
    // A refresh callback after access failure cannot uncover the UI again.
    await page.evaluate(()=>{window.TamoonMarketplacePilot.fail();window.TamoonMarketplacePilot.ready()});
    assert.ok(await page.locator('#pilotGate').isVisible());
  } else {
    assert.equal(await page.evaluate(()=>typeof window.MarketplaceBackend),'undefined');
    assert.equal(requests.some(p=>p.startsWith('/rest/')),false);
  }
  assert.deepEqual(errors,[]);
  console.log(`${scenario}: PASS`);await context.close();
 }
 const pixPage=await browser.newPage();
 await pixPage.setContent('<dialog data-view="asaas-payment" data-payment-identity="reservation"><div></div></dialog>');
 await pixPage.addScriptTag({path:path.join(repo,'marketplace/asaas-pix.js')});
 await pixPage.evaluate(()=>{
   document.querySelector('dialog').showModal();
   Object.defineProperty(navigator,'clipboard',{value:{writeText:async()=>{}}});
 });
 for(const environment of [undefined,'sandbox','production']){
   await pixPage.evaluate(environment=>{
     const dialog=document.querySelector('dialog'),now=Date.now();
     window.MarketplaceInlinePix.mount({
       dialog,body:dialog.querySelector('div'),identity:'reservation',isCurrent:()=>true,
       refresh:async()=>{},reservation:{id:'RES-QA'},money:String,
       result:{environment,mode:'asaas_pix',status:'pending',amount:10,encodedImage:'iVBOR123',
         payload:'000201TEST',serverNow:new Date(now).toISOString(),dueAt:new Date(now+60000).toISOString()}
     });
   },environment);
   const sandbox=environment!=='production';
   assert.equal(await pixPage.getByText(/sem dinheiro real/).count(),sandbox?1:0);
   await pixPage.getByRole('button',{name:'Copiar código Pix'}).click();
   await pixPage.locator('[data-pix-copy-feedback]').getByText(sandbox?/apenas no Asaas Sandbox/:/aplicativo do seu banco/).waitFor();
 }
 await pixPage.close();
 console.log('Pix: sandbox, legacy sandbox and production notices passed');
 } finally {await browser.close();server.close()}
})().catch(e=>{console.error(e);process.exit(1)});
