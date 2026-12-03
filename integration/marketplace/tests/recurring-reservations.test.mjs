import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import {readFileSync} from 'node:fs';
const source=readFileSync(new URL('../../../marketplace/app.js',import.meta.url),'utf8');
function feature(start,end,context){
  return vm.runInNewContext(source.slice(source.indexOf(start),source.indexOf(end)),context);
}
test('monthly presentation follows the terms actually accepted for the cycle',()=>{
  const context={state:{monthlyCycles:[]}};
  feature('  const monthlyDuePolicyText','  function monthlyCycleStatusLabel',context);
  const current={monthly_total:400,total_paid:100,partner_managed_due:true,status:'awaiting_full'};
  const presentation=context.monthlyPaymentPresentation({},current);
  assert.equal(presentation.balance,300);
  assert.match(presentation.label,/Horários garantidos/);
  assert.match(context.monthlyPaymentPresentation({},{...current,total_paid:400}).label,/quitado/);
  assert.match(context.monthlyPaymentPresentation({},{...current,partner_managed_due:false,guarantee_required:120}).label,/Mínimo inicial pendente/);
});
test('release previews dates and the exact excess before submitting the reviewed values',async()=>{
  const calls=[];
  let dialog;
  const context={backendDateTimeLabel:value=>value,money:value=>'R$ '+value,askConfirm:options=>{dialog=options},
    window:{MarketplaceBackend:{rpc:(name,args)=>calls.push([name,args])}},
    runBackendMutation:async(_text,fn)=>{await fn();return false;}};
  feature('  async function decideMonthlyOverdue','  async function openWeeklyPreferences',context);
  const review={paid:200,kept_value:100,review_amount:100,future_dates:['17/12','24/12']};
  const button={dataset:{action:'overdue-release'},closest:()=>({dataset:{cycle:'cycle',venue:'venue',review:JSON.stringify(review)}})};
  await context.decideMonthlyOverdue(button);
  assert.equal(calls.length,0);
  assert.match(dialog.message,/17\/12, 24\/12/);
  assert.match(dialog.message,/R\$ 100 seguirá para revisão financeira, sem estorno automático/);
  await dialog.onConfirm();
  assert.equal(calls[0][0],'monthly_overdue_decide');
  assert.deepEqual(JSON.parse(JSON.stringify(calls[0][1].p_review)),review);
  button.dataset.action='overdue-keep';
  await context.decideMonthlyOverdue(button);
  assert.equal(calls[1][1].p_decision,'keep');
});
