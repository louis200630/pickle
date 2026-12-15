/* Release candidate only. No network, no real credentials. Adapter must serialize all writers. */
var FinanceSyncCandidate = (() => {
  const fail=(message)=>{throw new Error(message)};
  const integer=v=>typeof v==='number'&&Number.isSafeInteger(v);
  const keys=['sessionId','row','status','reconciled','profit','reserveBefore','distributable','share','advance','paid','holds','offset','ticket','cash','income','manual','due'];
  const signature=r=>JSON.stringify(keys.map(k=>r[k]));
  function verified(r) {
    if(!r||r.status!=='settled'||r.reconciled!==true||typeof r.sessionId!=='string'||!r.sessionId||!integer(r.row)||r.row<10)fail('場次未完成收入核對');
    const fields=['profit','reserveBefore','distributable','share','advance','paid','holds','offset','ticket','cash','income','manual','due'];
    if(fields.some(k=>!integer(r[k]))||['share','advance','paid','holds','offset','ticket','cash','due'].some(k=>r[k]<0))fail('帳務欄位不完整');
    if(r.cash+r.holds+r.offset+r.ticket!==r.income+r.manual)fail('收款核對差額非零');
    const distributable=Math.max(0,r.profit+Math.min(0,r.reserveBefore));
    if(r.distributable!==distributable||r.share!==Math.round(distributable*.3))fail('分潤公式不一致');
    const raw=r.share+r.advance-r.paid-r.holds-r.offset-r.ticket;
    if(raw<0)fail('溢付，需人工核對');
    if(raw!==r.due)fail('應匯金額不一致');
    return raw;
  }
  function plan(row,event,original){
    const due=verified(row);
    if(!event||event.expected!==signature(row)||event.sessionId!==row.sessionId)fail('帳務已變更，請重新核對');
    if(event.ack!==true||!integer(event.amount)||event.amount<0||event.amount>10000000)fail('請確認全額付款');
    if(event.kind==='confirm'){
      if(event.amount!==due||(due>0&&row.paid!==0))fail('僅允許單場全額付款');
      if(due===0&&event.zeroVerified!==true)fail('零元仍需人工確認');
      return {paid:row.paid+due,due:0};
    }
    if(event.kind!=='reverse'||!original||original.state!=='committed'||original.event.kind!=='confirm'||original.event.sessionId!==row.sessionId||original.event.id!==event.reversalOf||original.event.amount!==event.amount||!String(event.reason||'').trim()||event.correctionVerified!==true)fail('沖銷需原紀錄、原因及人工核對');
    if(row.paid!==original.target.paid||signature(row)!==original.after)fail('原確認後帳務已變更，請人工處理');
    return {paid:original.beforePaid,due:original.event.amount};
  }
  // Adapter contract: withLock, read, get, hasUnresolved, active, prepare, writePaid, commit.
  // Journal is durable. A prepared/unknown entry is never retried blindly.
  function synchronize(adapter,event){
    if(!event||typeof event.id!=='string'||!/^[A-Za-z0-9_-]{8,128}$/.test(event.id)||typeof event.sessionId!=='string'||!event.sessionId||!['confirm','reverse'].includes(event.kind))fail('無效付款請求');
    const payload=JSON.stringify(event);
    return adapter.withLock(()=>{
      const existing=adapter.get(event.id);
      if(existing){
        if(existing.payload!==payload)fail('重複識別碼內容不同');
        if(existing.state==='committed')return existing;
        fail('上次寫入結果待人工核對，不可重送');
      }
      if(adapter.hasUnresolved(event.sessionId))fail('存在待人工核對的同步紀錄');
      const active=adapter.active(event.sessionId);
      if(event.kind==='confirm'&&active)fail('已有未沖銷的確認');
      if(event.kind==='reverse'&&(!active||active.event.id!==event.reversalOf))fail('原紀錄已沖銷或不存在');
      const row=adapter.read(event.sessionId),target=plan(row,event,active);
      const prepared={state:'prepared',payload,event,beforePaid:row.paid,target,after:null};
      adapter.prepare(prepared);
      // Once prepared, any exception leaves an unresolved entry. Never add money a second time.
      if(target.paid!==row.paid)adapter.writePaid(event.sessionId,target.paid,row);
      const after=adapter.read(event.sessionId);
      if(verified(after)!==target.due||after.paid!==target.paid||keys.some(k=>!['paid','due'].includes(k)&&after[k]!==row[k]))fail('寫入後核對失敗，請人工處理');
      return adapter.commit(event.id,signature(after));
    });
  }
  return {signature,verified,plan,synchronize};
})();
/* Independent mock only. No Supabase, Sheets, or real accounts. */
var FinanceSyncMock=(()=>{
 const fresh=()=>({sessionId:'MOCK-5000',row:10,status:'settled',reconciled:true,profit:2000,reserveBefore:0,distributable:2000,share:600,advance:6600,paid:0,holds:1800,offset:0,ticket:400,cash:6400,income:8600,manual:0,due:5000});
 function make(row=fresh()){
  let r={...row},journal=[],writes=0,mode='';
  const a={
   withLock:fn=>fn(),read:()=>({...r}),get:id=>journal.find(x=>x.event.id===id),hasUnresolved:()=>journal.some(x=>x.state!=='committed'),
   active:()=>journal.find(x=>x.state==='committed'&&x.event.kind==='confirm'&&!journal.some(y=>y.state==='committed'&&y.event.kind==='reverse'&&y.event.reversalOf===x.event.id)),
   prepare:e=>journal.push(JSON.parse(JSON.stringify(e))),
   writePaid:(id,paid,before)=>{if(mode==='before')throw Error('模擬寫入失敗');if(FinanceSyncCandidate.signature(r)!==FinanceSyncCandidate.signature(before))throw Error('CAS conflict');r.paid=paid;r.due=Math.max(0,r.share+r.advance-paid-r.holds-r.offset-r.ticket);writes++;if(mode==='after')throw Error('模擬寫入後回應中斷')},
   commit:(id,after)=>{const e=a.get(id);e.state='committed';e.after=after;return e;},
   journal:()=>JSON.parse(JSON.stringify(journal)),writes:()=>writes,setMode:m=>mode=m,patch:changes=>Object.assign(r,changes)
  };return a;
 }
 const event=(a,id='MOCK-confirm-001',extra={})=>({id,sessionId:'MOCK-5000',kind:'confirm',amount:5000,ack:true,expected:FinanceSyncCandidate.signature(a.read()),...extra});
 const reverse=(a,id='MOCK-reverse-001',extra={})=>event(a,id,{kind:'reverse',reversalOf:'MOCK-confirm-001',reason:'模擬帳務修正',correctionVerified:true,...extra});
 const sync=(a,e)=>FinanceSyncCandidate.synchronize(a,e);
 function tests(){
  const results=[];const test=(name,fn)=>{try{results.push({name,passed:fn()===true})}catch(e){results.push({name,passed:false,error:e.message})}};
  const rejects=(fn)=>{try{fn();return false}catch{return true}};
  test('5000 全額付款與同步',()=>{const a=make();return sync(a,event(a)).state==='committed'&&a.read().paid===5000&&a.read().due===0&&a.writes()===1});
  test('同一請求重試只寫一次',()=>{const a=make(),e=event(a);sync(a,e);sync(a,e);return a.writes()===1&&a.journal().length===1});
  test('相同識別碼不同內容',()=>{const a=make(),e=event(a);sync(a,e);return rejects(()=>sync(a,{...e,amount:4999}))&&a.writes()===1});
  test('禁止重複確認',()=>{const a=make();sync(a,event(a));return rejects(()=>sync(a,event(a,'MOCK-confirm-002',{amount:0,zeroVerified:true})))});
  test('拒絕部分付款',()=>{const a=make();return rejects(()=>sync(a,event(a,'MOCK-confirm-001',{amount:4000})))&&a.writes()===0});
  test('拒絕過期快照',()=>{const a=make(),e=event(a);a.patch({profit:2001});return rejects(()=>sync(a,e))&&a.writes()===0});
  test('拒絕溢付',()=>{const a=make();a.patch({paid:5100,due:0});return rejects(()=>sync(a,event(a,'MOCK-confirm-001',{amount:0,zeroVerified:true})))});
  test('拒絕對帳差額',()=>{const a=make();a.patch({cash:6401});return rejects(()=>sync(a,event(a)))});
  test('寫入失敗保留待核對，不盲目重試',()=>{const a=make(),e=event(a);a.setMode('before');const x=rejects(()=>sync(a,e));a.setMode('');return x&&rejects(()=>sync(a,e))&&a.writes()===0&&a.journal()[0].state==='prepared'});
  test('寫入後斷線不重複累加',()=>{const a=make(),e=event(a);a.setMode('after');const x=rejects(()=>sync(a,e));a.setMode('');return x&&rejects(()=>sync(a,e))&&a.writes()===1&&a.read().paid===5000});
  test('沖銷保留原紀錄',()=>{const a=make();sync(a,event(a));sync(a,reverse(a));return a.read().paid===0&&a.read().due===5000&&a.journal().length===2});
  test('無人工核對不得沖銷',()=>{const a=make();sync(a,event(a));return rejects(()=>sync(a,reverse(a,'MOCK-reverse-001',{correctionVerified:false})))});
  test('沖銷後重新確認',()=>{const a=make();sync(a,event(a));sync(a,reverse(a));sync(a,event(a,'MOCK-confirm-003'));return a.read().paid===5000&&a.journal().length===3});
  test('沖銷後不得重複沖銷',()=>{const a=make();sync(a,event(a));sync(a,reverse(a));return rejects(()=>sync(a,reverse(a,'MOCK-reverse-002')))});
  return results;
 }
 return {make,event,reverse,sync,tests};
})();
