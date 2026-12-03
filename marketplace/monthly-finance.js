(function(global){
'use strict';
const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const money=v=>Number(v||0).toLocaleString('pt-BR',{style:'currency',currency:'BRL'});
const date=v=>v?String(v).slice(0,10).split('-').reverse().join('/'):'—';
const paidDate=v=>v?new Date(v).toLocaleString('pt-BR',{timeZone:'America/Sao_Paulo'}):'—';
const month=v=>String(v||'').slice(0,7).split('-').reverse().join('/');
const labels={planned:'Aguardando emissão',issuing:'Em processamento',pending:'Em aberto',paid:'Paga',overdue:'Vencida',cancelled:'Cancelada',refunded:'Devolvida',review:'Em conferência'};
const errors={PLAN_SESSION_REQUIRED:'Entre novamente para continuar.',PLAN_READ_ONLY:'Esta visualização permite apenas consulta.',PLAN_ACCESS_DENIED:'Sua conta não tem acesso a esta mensalidade.',PLAN_CHECKOUT_SANDBOX_ONLY:'O pagamento real ainda não está habilitado. Esta etapa está restrita à homologação.',PLAN_CHECKOUT_NOT_CONFIGURED:'O Pix da mensalidade aguarda a configuração da conta emissora.',PLAN_ISSUANCE_NOT_AVAILABLE:'Confira a data de início e a revisão do calendário do plano. Mensalidades recorrentes são emitidas no mês de referência.',PLAN_ISSUANCE_REVIEW:'A emissão está em conferência. Não tente fazer outro pagamento.',PLAN_INSUFFICIENT_BALANCE:'Saldo Asaas disponível insuficiente. Você pode pagar pelo Pix em outro banco.',PLAN_PARTNER_CONFIRMATION_REQUIRED:'O titular ou responsável financeiro do parceiro deve confirmar o pagamento.',PLAN_BALANCE_NOT_CONFIGURED:'O pagamento com saldo ainda não está habilitado para este parceiro.',PLAN_NOT_PAYABLE:'Esta mensalidade mudou de situação. Atualize a consulta.',PLAN_NOT_SIMULATABLE:'Esta mensalidade já tem uma operação registrada e não permite simulação.',PLAN_PIX_UNAVAILABLE:'O Pix está indisponível ou expirou. Atualize a cobrança.'};
const unpaid=i=>!['paid','cancelled','refunded'].includes(i.status);
const overdue=(i,today)=>unpaid(i)&&i.due_on<today;
function summarize(invoices,today){const sum=rows=>rows.reduce((n,i)=>n+Math.round(Number(i.amount)*100),0)/100;return {paid:sum(invoices.filter(i=>i.status==='paid')),open:sum(invoices.filter(unpaid)),overdue:sum(invoices.filter(i=>overdue(i,today)))};}
const receiptLabels={off:'Desativado',requested:'Aguardando autorização',activating:'Em ativação',on:'Ativo'};
function receiptPanel(venue,data){
 if(!venue?.receipts)return '';
 const state=venue.receipts;
 const ready=typeof venue.receiving==='boolean'&&Boolean(venue.next_month);
 const active=venue.receiving===true;
 const next=date(venue.next_month);
 const scheduled=ready&&((state==='on'&&!active)||(state==='off'&&active));
 const request=ready&&!scheduled&&!data.readonly&&!data.admin&&state==='off';
 const disable=ready&&!data.readonly&&state!=='off';
 const action=request?'request':'off';
 const title=request?'Habilitar recebimentos':'Desabilitar recebimentos';
 const current=active?'Gestão com Recebimentos · R$ 299,90':'Gestão · R$ 219,90';
 const approve=ready&&!data.readonly&&data.admin&&['requested','activating'].includes(state);
 return `<section class="card" data-receipt-venue="${esc(venue.id)}"><h3>Receber pelo Tâmo On</h3>
 <p>${esc(venue.name)} · <strong>${ready?current:'Atualizando planos'}</strong></p>
 <p>${scheduled?(active?'Desativação agendada para ':'Ativação agendada para ')+next:esc(receiptLabels[state])}</p>
 ${['requested','activating'].includes(state)?`<p>Ativação prevista para ${next}, sujeita à aprovação da subconta e do escrow.</p>`:''}
 ${request||disable?`<button type="button" class="button secondary" data-monthly="receipt-open">${title}</button>
 <dialog data-receipt-dialog class="monthly-payment-dialog" aria-label="${title}"><form data-receipt-form data-action="${action}">
 <h3>${title}</h3><p>Plano atual: ${current}. O funcionamento e o valor permanecem iguais até o fim do mês.</p>
 ${request?`<p>A partir de ${next}, o plano passa a Gestão com Recebimentos por R$ 299,90 se o Asaas aprovar a subconta e o escrow até a virada. Uma aprovação posterior adia a mudança para o primeiro dia do mês seguinte à aprovação.</p>
 <asaas-provider></asaas-provider>
 <p>O parceiro assume as tarifas aplicáveis de abertura, manutenção, escrow, Pix e cartão do Asaas.</p>
 <label class="field">Tipo de empresa<select name="company" required><option value="">Selecione</option><option value="MEI">MEI</option><option value="LIMITED">Sociedade limitada</option><option value="INDIVIDUAL">Empresário individual</option><option value="ASSOCIATION">Associação</option></select></label>
 <label class="field">Faturamento mensal declarado (R$)<input required name="income" type="number" min="0.01" max="999999999999" step="0.01"></label>
 `:`<p>A partir de ${next}, o plano será Gestão por R$ 219,90. Novas reservas terão pagamento direto. As cobranças anteriores seguem seu fluxo. O desligamento não encerra a subconta nem as tarifas aplicáveis do Asaas.</p>`}
 <label class="plan-check"><input required type="checkbox" name="terms">Li e entendi as regras desta alteração${request?' e autorizo a abertura da subconta e o escrow':''}.</label>
 <button type="submit" class="button primary" disabled>Confirmar agendamento</button>
 <button type="button" class="button ghost" data-monthly="receipt-close">Voltar</button></form></dialog>`:''}
 ${approve?`<button type="button" class="button primary" data-monthly="receipt-approve">${state==='requested'?'Autorizar ativação':'Consultar ativação'}</button>`:''}
 ${venue.opening_fee>0?`<p>Taxa única de abertura atribuída ao estabelecimento: ${money(venue.opening_fee)}. ${['RECEIVED','CONFIRMED'].includes(venue.fee_status)?'Paga.':!data.admin&&!data.readonly?(venue.fee_url&&/^https:\/\/sandbox\.asaas\.com\/i\/[a-zA-Z0-9_-]+$/.test(venue.fee_url)?`<a href="${esc(venue.fee_url)}" rel="noopener noreferrer" target="_blank">Pagar abertura pelo Pix</a>`:'<button type="button" class="button ghost" data-monthly="receipt-fee">Gerar Pix da abertura</button>'):''}</p>`:''}
 </section>`;
}
function mount(root,{rpc,invoke,identity,partnerId=null,onPlans=()=>{}}){
 const key=identity();let disposed=false,data=null,epoch=0,request=0,busy=false,timer=null,invoice=null,payment=null,opener=null,financeTimer=null,liveBusy=false,loading=false;
 let receiptBusy=false;
 let filters={venue:'',month:'',status:'all',environment:''};
 const valid=()=>!disposed&&root.isConnected&&identity()===key;
 const message=e=>errors[e?.message]||'Não foi possível concluir a consulta. Atualize e tente novamente.';
 const status=t=>{if(valid())root.querySelector('[data-monthly-status]').textContent=t;};
 function close(){clearTimeout(timer);request++;invoice=null;payment=null;busy=false;const dialog=root.querySelector('dialog[aria-labelledby="monthlyPaymentTitle"]');dialog?.close();opener?.focus();}
 function render(live=false){
  if(!live)close();
  const venues=data.venues||[],all=data.invoices||[];
  const rows=all.filter(i=>i.environment===filters.environment&&(!filters.venue||i.venue_id===filters.venue)&&(!filters.month||i.competence.slice(0,7)===filters.month));
  const totals=summarize(rows,data.today),visible=rows.filter(i=>filters.status==='all'||(filters.status==='open'?unpaid(i):filters.status==='overdue'?overdue(i,data.today):i.status===filters.status));
  const markup=`<section class="commercial-plans monthly-finance"><div class="section-heading"><div><h2>Mensalidades Tâmo On</h2><p>Histórico por estabelecimento. Valores separados das reservas e comissões.</p></div><button class="button ghost" data-monthly="plans">Consultar planos</button></div>
   ${filters.environment==='sandbox'?'<p class="callout">As cobranças deste ambiente usam o Asaas Sandbox e não movimentam dinheiro real.</p>':''}${data.admin?'<p class="callout">A Administração acompanha as mensalidades. O pagamento deve ser iniciado pelo responsável financeiro na conta do parceiro.</p>':''}${data.readonly?'<p class="callout">Visualização como parceiro · somente consulta.</p>':''}
   <div class="plan-toolbar"><label class="field"><span>Estabelecimento</span><select name="monthly-venue"><option value="">Todos os estabelecimentos</option>${venues.map(v=>`<option value="${esc(v.id)}" ${filters.venue===v.id?'selected':''}>${esc(v.partner)} · ${esc(v.name)}</option>`).join('')}</select></label><label class="field"><span>Mês de referência</span><input type="month" name="monthly-month" value="${esc(filters.month)}"></label><label class="field"><span>Situação</span><select name="monthly-status">${[['all','Todas'],['open','Em aberto (inclui vencidas)'],['overdue','Vencidas'],['paid','Pagas'],['cancelled','Canceladas'],['refunded','Devolvidas']].map(([v,t])=>`<option value="${v}" ${filters.status===v?'selected':''}>${t}</option>`).join('')}</select></label><label class="field"><span>Ambiente</span><select name="monthly-environment"><option value="sandbox" ${filters.environment==='sandbox'?'selected':''}>Testes e simulações</option><option value="production" ${filters.environment==='production'?'selected':''}>Pagamentos reais</option></select></label></div>
   <div class="item-actions"><button class="button ghost" data-monthly="all-months">Todos os meses</button><button class="button ghost" data-monthly="refresh">Atualizar mensalidades</button></div>
   <p data-monthly-status role="status" aria-live="polite"></p>
   ${(filters.venue?venues.filter(v=>v.id===filters.venue):venues.length===1?venues:[]).map(v=>receiptPanel(v,data)).join('') || (venues.length>1&&!filters.venue?'<p>Selecione um estabelecimento acima para consultar ou alterar o recebimento pelo app.</p>':'')}
   <div class="plan-summary" aria-label="Totais das mensalidades"><div class="stat"><span>Pagas</span><strong>${money(totals.paid)}</strong></div><div class="stat"><span>Em aberto</span><strong>${money(totals.open)}</strong></div><div class="stat"><span>Vencidas</span><strong>${money(totals.overdue)}</strong></div></div><p class="field-help">Totais do estabelecimento, mês e ambiente selecionados. Vencidas estão incluídas em “Em aberto”. A situação filtra apenas a lista.</p>
   <asaas-provider></asaas-provider><div class="card monthly-invoices">${visible.map(i=>`<article class="plan-invoice"><div><h3>${esc(i.venue)}</h3><small>${esc(i.partner)}</small><strong>${month(i.competence)} · ${money(i.amount)}</strong><small>Vencimento: ${date(i.due_on)} · ${esc(labels[i.status]||i.status)}${overdue(i,data.today)&&i.status!=='overdue'?' · Vencida':''}</small><small>${i.simulated?'Simulação':i.environment==='sandbox'?'Teste Asaas':'Pagamento real'}${i.payment_method?' · '+(i.payment_method==='balance'?'Saldo Asaas':'Pix'):''}</small>${i.paid_at?`<small>Pagamento registrado: ${paidDate(i.paid_at)} (Brasília)</small>`:''}${i.attempt_state?'<small>Solicitação de pagamento registrada.</small>':''}</div>${!data.readonly&&!data.admin&&unpaid(i)&&i.environment===(data.test_mode?'sandbox':'production')?`<button class="button primary" data-monthly="pay" data-invoice="${esc(i.id)}">${i.attempt_state?'Consultar pagamento':'Pagar mensalidade'}</button>`:''}</article>`).join('')||'<p>Nenhuma mensalidade neste filtro. A primeira será registrada quando a Administração fechar a carteira inicial do estabelecimento.</p>'}</div>
   <dialog class="monthly-payment-dialog" aria-labelledby="monthlyPaymentTitle"><div data-monthly-dialog></div></dialog></section>`;
  if(live){
   const template=document.createElement('template');template.innerHTML=markup;
   for(const selector of ['.plan-summary','.monthly-invoices'])root.querySelector(selector)?.replaceWith(template.content.querySelector(selector));
   return;
  }
  root.innerHTML=markup;
  root.querySelector('dialog[aria-labelledby="monthlyPaymentTitle"]').addEventListener('cancel',event=>{event.preventDefault();close();});
 }
 async function load(sync=false){loading=true;const e=++epoch;close();if(!valid())return;root.innerHTML='<p data-monthly-status role="status">Carregando mensalidades…</p>';try{let result=await rpc('establishment_finance_read',{p_partner_id:partnerId});if(!valid()||e!==epoch)return;if(!Array.isArray(result?.invoices)||!Array.isArray(result?.venues))throw Error('Invalid response');let syncFailed=false;
 if(sync&&!result.readonly){const pending=result.invoices.filter(i=>i.provider_issued&&!i.simulated&&i.environment===(result.test_mode?'sandbox':'production')&&(!filters.venue||i.venue_id===filters.venue)&&(!filters.month||i.competence.slice(0,7)===filters.month));
  for(let offset=0;offset<pending.length;offset+=4){if(!valid()||e!==epoch)return;const checked=await Promise.allSettled(pending.slice(offset,offset+4).map(i=>invoke('establishment-checkout',{invoiceId:i.id,action:'status'})));if(checked.some(r=>r.status==='rejected'||r.value?.mode==='unavailable'))syncFailed=true;}
  if(pending.length)result=await rpc('establishment_finance_read',{p_partner_id:partnerId});}
 if(!valid()||e!==epoch)return;data=result;if(!filters.environment)filters.environment=data.test_mode?'sandbox':'production';render();if(syncFailed)status('Histórico carregado. Algumas confirmações do Asaas estão indisponíveis; os últimos registros foram preservados.');}catch(e){if(valid()){root.innerHTML='<p data-monthly-status role="alert"></p><button class="button ghost" data-monthly="refresh">Tentar novamente</button>';status(message(e));}}finally{if(e===epoch)loading=false;}}
 function scheduleLive(){clearTimeout(financeTimer);if(valid())financeTimer=setTimeout(liveRefresh,10000);}
 const editing=()=>root.contains(document.activeElement)&&document.activeElement.matches('input,select,textarea');
 async function liveRefresh(){
  if(!valid()){dispose();return;}if(liveBusy)return;const e=epoch;
  try{
   // Preserve an open checkout, editing focus and active filters; pause hidden tabs.
   if(document.hidden||loading||invoice||receiptBusy||root.querySelector('[data-receipt-dialog][open]'))return;
   liveBusy=true;
   const result=await rpc('establishment_finance_read',{p_partner_id:partnerId});
   if(!valid()||e!==epoch||invoice||loading||document.hidden||root.querySelector('[data-receipt-dialog][open]'))return;
   if(!Array.isArray(result?.invoices)||!Array.isArray(result?.venues))throw Error('Invalid response');
   if(JSON.stringify(result)!==JSON.stringify(data)){
    const scope=d=>JSON.stringify([d?.venues,d?.admin,d?.readonly,d?.test_mode]);
    const preserve=scope(result)===scope(data);
    if(!preserve&&editing())return;
    const focus=document.activeElement?.dataset?.monthly;
    data=result;if(!filters.environment)filters.environment=data.test_mode?'sandbox':'production';render(preserve);
    if(focus&&!root.contains(document.activeElement))root.querySelector('[data-monthly="'+focus+'"]')?.focus();
    status('Mensalidades atualizadas automaticamente.');
   }
  }catch(error){
   if(valid()&&e===epoch&&['PLAN_ACCESS_DENIED','PLAN_SESSION_REQUIRED'].includes(error?.message)){
    close();data=null;root.innerHTML='<p data-monthly-status role="alert"></p><button class="button ghost" data-monthly="refresh">Tentar novamente</button>';status(message(error));
   }
  }finally{liveBusy=false;scheduleLive();}
 }
 const onResume=()=>{if(!document.hidden)liveRefresh();};
 function dialogContent(){if(!valid()||!invoice)return;const p=payment,host=root.querySelector('[data-monthly-dialog]');
  const sandbox=invoice.environment==='sandbox';
  host.innerHTML=`<h2 id="monthlyPaymentTitle">Pagar mensalidade</h2><asaas-provider></asaas-provider><p><strong>${esc(invoice.venue)} · ${month(invoice.competence)}</strong></p><p>${money(invoice.amount)} · vencimento ${date(invoice.due_on)}</p><p class="field-help">Recebedor: conta principal do Tâmo On no Asaas.</p><div role="status" data-payment-status>${busy?'Consultando pagamento…':''}</div><div class="monthly-payment-content">${p?.mode==='simulation'?`<p class="callout">Simulação de teste. Nenhuma cobrança Pix foi emitida e nenhum saldo será debitado. O QR Code e o Copia e Cola serão fornecidos pelo Asaas após a configuração da conta emissora.</p><label class="field"><span>Forma de pagamento a simular</span><select name="monthly-sim-method"><option value="pix">Pix</option><option value="balance">Saldo Asaas</option></select></label><button class="button secondary" data-monthly="simulate-confirm">Simular pagamento desta mensalidade</button>`:
   p?.mode==='pix'?`${sandbox?'<p class="callout">Pix de teste do Asaas. Use apenas no Sandbox, sem dinheiro real.</p>':''}<img class="monthly-qr" alt="QR Code Pix da mensalidade" src="data:image/png;base64,${esc(p.pix.encodedImage)}"><label class="field"><span>Pix Copia e Cola</span><textarea readonly rows="3" data-monthly-payload>${esc(p.pix.payload)}</textarea></label><button class="button primary" data-monthly="copy">Copiar código Pix</button><p class="field-help">Validade do código: ${esc(p.pix.expirationDate)}. O vencimento da mensalidade permanece ${date(invoice.due_on)}.</p><hr><button class="button secondary" data-monthly="balance-confirm" ${p.balanceAvailable?'':'disabled'}>Pagar com saldo Asaas</button><p class="field-help">${p.availableBalance==null?'Pagamento com saldo aguardando habilitação e homologação da subconta.':'Saldo disponível: '+money(p.availableBalance)+(p.balanceAvailable?'':'. Saldo insuficiente para esta mensalidade.')}</p>`:
   ['processing','review'].includes(p?.mode)?'<p class="callout">Solicitação registrada. A confirmação está sendo consultada no Asaas. Não refaça o pagamento enquanto estiver em processamento ou conferência.</p>':p?.mode==='closed'?`<p class="callout">Situação atual: ${esc(labels[p.status]||p.status)}.</p>`:p?.mode==='unavailable'?'<p>O pagamento aguarda a configuração da conta emissora. Consulte a Administração.</p>':''}</div><div class="monthly-payment-actions"><button class="button ghost" data-monthly="check" ${busy?'disabled':''}>Verificar pagamento</button><button class="button ghost" data-monthly="close">Fechar</button></div>`;
 }
 async function checkout(action='open',confirmed=false){if(busy||!invoice||!valid()||data.readonly||data.admin)return;busy=true;const n=++request,id=invoice.id;if(action==='balance')payment={mode:'processing'};dialogContent();try{const p=await invoke('establishment-checkout',{invoiceId:id,action,confirmed});if(!valid()||n!==request||invoice?.id!==id)return;payment=p;busy=false;dialogContent();if(p.mode==='closed'){await load();status('Mensalidade atualizada: '+(labels[p.status]||p.status)+'.');return;}
  if(['pix','processing','review'].includes(p.mode)){clearTimeout(timer);timer=setTimeout(()=>{if(valid()&&invoice?.id===id&&!document.hidden)checkout('refresh');},20000);}
 }catch(e){if(valid()&&n===request){busy=false;dialogContent();root.querySelector('[data-payment-status]').textContent=message(e);}}finally{if(n===request)busy=false;}}
 function confirm(kind){clearTimeout(timer);if(!invoice||busy||data.readonly||data.admin)return;const method=root.querySelector('[name=monthly-sim-method]')?.value||'pix';const content=root.querySelector('.monthly-payment-content');content.innerHTML=`<p>Confirmar ${kind==='simulate'?'a simulação do pagamento':'o pagamento com saldo Asaas'} de <strong>${money(invoice.amount)}</strong> para <strong>${esc(invoice.venue)}</strong>, referente a <strong>${month(invoice.competence)}</strong>?</p>${kind==='simulate'?'<p>Nenhum valor real será movimentado.</p>':(invoice.environment==='sandbox'?'<p>Será usado o saldo de teste da subconta no Asaas Sandbox.</p>':'<p>Será utilizado o saldo disponível da subconta deste parceiro.</p>')}<button class="button primary" data-monthly="${kind==='simulate'?'simulate':'balance'}" data-method="${esc(method)}">Confirmar ${kind==='simulate'?'simulação':'pagamento'}</button><button class="button ghost" data-monthly="back">Voltar</button>`;}
 async function changeReceipts(host,action){
  if(receiptBusy||!valid()||data.readonly||!host)return;
  const id=host.dataset.receiptVenue;
  receiptBusy=true;
  try{
   let result;
   if(action==='approve'||action==='fee')result=await invoke('establishment-receipts',{venueId:id,action});
   else {
    const form=host.querySelector('[data-receipt-form]');
    if(!form?.reportValidity()||!form.elements.terms.checked)return;
    const args={p_venue_id:id,p_action:action,p_terms:'receipt-plans-v2'};
    if(action==='request'){
     if(!form?.reportValidity())return;
     Object.assign(args,{p_income:Number(form.elements.income.value),p_company_type:form.elements.company.value});
    }
    result=await rpc('establishment_receipt_change',args);
   }
   if(valid()){await load();status('Situação dos recebimentos atualizada.');}
  }catch(e){
   if(valid()){await load();status(e.message==='RECEIPT_CONFIGURATION_REQUIRED'?'Ativação pendente. A administração precisa conferir a configuração do Asaas e o prazo de retenção.':'Não foi possível concluir a alteração. Confira a situação antes de tentar novamente.');}
  }finally{receiptBusy=false;}
 }
 function receiptSubmit(e){
  if(!e.target.matches('[data-receipt-form]'))return;
  e.preventDefault();changeReceipts(e.target.closest('[data-receipt-venue]'),e.target.dataset.action);
 }
 async function click(e){const button=e.target.closest('[data-monthly]');if(!button||!valid())return;const action=button.dataset.monthly;
  if(action==='receipt-open'||action==='receipt-close'){
   const dialog=button.closest('[data-receipt-venue]').querySelector('[data-receipt-dialog]');
   if(action==='receipt-close')dialog.close();
   else {dialog.querySelector('form').reset();dialog.querySelector('[type=submit]').disabled=true;dialog.showModal();}
   return;
  }
  if(action.startsWith('receipt-')){changeReceipts(button.closest('[data-receipt-venue]'),action.slice(8));return;}
  if(action==='refresh'){load(true);return;}if(action==='plans'){onPlans();return;}if(action==='all-months'){filters.month='';render();return;}
  if(action==='close'){close();return;}if(action==='back'){dialogContent();return;}
  if(action==='pay'){if(busy||data.readonly||data.admin)return;invoice=data.invoices.find(i=>i.id===button.dataset.invoice);if(!invoice)return;opener=button;payment=null;dialogContent();root.querySelector('dialog[aria-labelledby="monthlyPaymentTitle"]').showModal();checkout();return;}
  if(action==='check'){checkout('refresh');return;}if(action==='balance-confirm'){confirm('balance');return;}if(action==='simulate-confirm'){confirm('simulate');return;}
  if(action==='balance'){checkout('balance',true);return;}
  if(action==='copy'){try{await navigator.clipboard.writeText(payment.pix.payload);if(valid()&&invoice)root.querySelector('[data-payment-status]').textContent=invoice.environment==='sandbox'?'Código de teste copiado. Use apenas no Asaas Sandbox.':'Código Pix copiado.';}catch{root.querySelector('[data-monthly-payload]')?.select();root.querySelector('[data-payment-status]').textContent='Selecione e copie o código acima.';}return;}
  if(action==='simulate'&&!busy&&invoice&&!data.readonly&&!data.admin){busy=true;button.disabled=true;const id=invoice.id,n=++request;try{await rpc('establishment_invoice_simulate',{p_invoice_id:id,p_method:button.dataset.method});if(valid()&&n===request){await load();status('Pagamento simulado registrado no histórico. Nenhum dinheiro real foi movimentado.');}}catch(error){if(valid()&&n===request){root.querySelector('[data-payment-status]').textContent=message(error);button.disabled=false;}}finally{if(n===request)busy=false;}}
 }
 function change(e){if(e.target.name==='terms'&&e.target.closest('[data-receipt-form]')){e.target.form.querySelector('[type=submit]').disabled=!e.target.checked;return;}const name=e.target.name;if(!name?.startsWith('monthly-')||name==='monthly-sim-method')return;const field=name.slice(8);if(Object.hasOwn(filters,field)){filters[field]=e.target.value;render();}}
 function dispose(){if(disposed)return;close();disposed=true;epoch++;clearTimeout(financeTimer);document.removeEventListener('visibilitychange',onResume);global.removeEventListener('focus',onResume);observer.disconnect();root.removeEventListener('submit',receiptSubmit);root.removeEventListener('click',click);root.removeEventListener('change',change);root.replaceChildren();}
 const observer=new MutationObserver(()=>{if(!valid())dispose();});observer.observe(document.body,{childList:true,subtree:true});
 root.addEventListener('submit',receiptSubmit);root.addEventListener('click',click);root.addEventListener('change',change);document.addEventListener('visibilitychange',onResume);global.addEventListener('focus',onResume);load();scheduleLive();return {root,key,dispose};
}
global.TamoonMonthlyFinance={mount,summarize};
})(window);
