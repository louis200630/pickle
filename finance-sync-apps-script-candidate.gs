/**
 * RELEASE CANDIDATE — not deployed. Copy FinanceSyncCandidate library into the
 * existing Apps Script only after reviewing its actual finance_read/save handlers.
 * All money writers (including existing finance_save and direct edits) must use
 * the same script lock or be blocked during release; lock is not cross-project.
 * Caller must authenticate an active admin, verify a real (not preview) event,
 * session status, and explicit actual payment/correction acknowledgement.
 * No HTTP handler is added here. No production spreadsheet is configured.
 */
function financePaymentSyncCandidate_(spreadsheet, event, trustedContext) {
  const props=PropertiesService.getScriptProperties();
  if(props.getProperty('FINANCE_SYNC_RELEASE_ENABLED')!=='approved-v1')throw Error('付款同步尚未核准上線');
  if(!spreadsheet||spreadsheet.getId()!==props.getProperty('FINANCE_SYNC_TARGET_ID'))throw Error('試算表環境不符');
  if(!trustedContext||trustedContext.activeAdmin!==true||trustedContext.realEvent!==true||
     trustedContext.sessionStatus!=='settled'||trustedContext.sessionId!==event.sessionId||
     trustedContext.eventId!==event.id||trustedContext.actorId!==event.actorId||
     event.preview!==false||event.ack!==true)throw Error('未驗證正式付款及管理員身分');
  const main=spreadsheet.getSheetByName('1026球敘財務總表');
  const split=spreadsheet.getSheetByName('團主 × 財務｜分帳對帳表');
  // Create this journal only as an explicit migration; never silently create it.
  const journal=spreadsheet.getSheetByName('付款同步台帳');
  if(!main||!split||!journal)throw Error('正式分帳或付款同步台帳尚未配置');
  const headers=['request_id','session_id','state','payload','before_paid','target','after_signature'];
  if(JSON.stringify(journal.getRange(1,1,1,headers.length).getValues()[0])!==JSON.stringify(headers))throw Error('付款台帳欄位不符');
  const mh=main.getRange(9,1,1,22).getDisplayValues()[0];
  const sh=split.getRange(9,1,1,24).getDisplayValues()[0];
  const check=(row,expected)=>Object.keys(expected).every(k=>row[Number(k)]===expected[k]);
  if(!check(mh,{1:'活動日期',2:'活動場地',4:'系統收入（含套票）',5:'特殊收入調整',8:'場次盈餘',10:'場次ID（系統）',20:'待人工核對次數',21:'收入檢核差額'})||
     !check(sh,{1:'日期',2:'場次',3:'尚需匯給團主',4:'團主分潤30%',5:'團主代墊款',6:'已支付團主結算款',13:'場次盈餘',14:'期初公積金',15:'可分配盈餘',17:'團主已持有本場收入',18:'團主本場自付球費抵扣',19:'我持有的本場現金',20:'本次套票轉交抵扣',21:'本場收入核對差額'}))throw Error('分帳欄位不符');
  const n=(v,blankZero=false)=>{if(blankZero&&v==='')return 0;if(typeof v!=='number'||!Number.isSafeInteger(v))throw Error('金額不是有效整數');return v;};
  const same=(a,b)=>a instanceof Date&&b instanceof Date?a.getTime()===b.getTime():String(a)===String(b);
  const read=(sessionId)=>{
    const last=main.getLastRow();
    if(last<10||last>10000)throw Error('場次資料範圍異常');
    const ids=main.getRange(10,11,last-9,1).getValues().flat();
    const indexes=ids.map((id,i)=>String(id)===sessionId?i+10:0).filter(Boolean);
    if(indexes.length!==1)throw Error('找不到唯一場次');
    const row=indexes[0],m=main.getRange(row,1,1,22).getValues()[0],d=split.getRange(row,1,1,24).getValues()[0];
    if(!same(m[1],d[1])||!same(m[2],d[2])||n(m[8])!==n(d[13]))throw Error('分帳列與場次不一致');
    if(split.getRange(row,7).getFormula())throw Error('已付金額為公式，不可覆寫');
    if(n(m[20],true)!==0||n(m[21])!==0||n(d[21])!==0)throw Error('收入或收款尚待核對');
    return {sessionId,row,status:'settled',reconciled:true,profit:n(m[8]),reserveBefore:n(d[14]),distributable:n(d[15]),share:n(d[4]),advance:n(d[5],true),paid:n(d[6],true),holds:n(d[17],true),offset:n(d[18],true),ticket:n(d[20],true),cash:n(d[19]),income:n(m[4]),manual:n(m[5],true),due:n(d[3])};
  };
  const records=()=>{
    const last=journal.getLastRow();if(last>10000)throw Error('付款台帳超過檢查範圍');
    const data=last<2?[]:journal.getRange(2,1,last-1,7).getValues();
    const seen=new Set();
    return data.map((x,i)=>{
      if(!x[0]||seen.has(x[0])||!['prepared','committed'].includes(x[2]))throw Error('付款台帳紀錄異常');
      seen.add(x[0]);const e=JSON.parse(x[3]),target=JSON.parse(x[5]);
      if(e.id!==x[0]||e.sessionId!==x[1])throw Error('付款台帳識別碼異常');
      return {journalRow:i+2,state:x[2],payload:x[3],event:e,beforePaid:n(x[4]),target,after:x[6]||null};
    });
  };
  const adapter={
    withLock:fn=>{const lock=LockService.getScriptLock();if(!lock.tryLock(30000))throw Error('帳務處理中，請稍後重新讀取');try{return fn()}finally{lock.releaseLock()}},
    read,
    get:id=>records().find(x=>x.event.id===id),
    hasUnresolved:sid=>records().some(x=>x.event.sessionId===sid&&x.state!=='committed'),
    active:sid=>{const all=records().filter(x=>x.event.sessionId===sid&&x.state==='committed');const active=all.filter(x=>x.event.kind==='confirm'&&!all.some(y=>y.event.kind==='reverse'&&y.event.reversalOf===x.event.id));if(active.length>1)throw Error('多筆有效確認，需人工處理');return active[0]},
    prepare:e=>{journal.appendRow([e.event.id,e.event.sessionId,'prepared',e.payload,e.beforePaid,JSON.stringify(e.target),'']);SpreadsheetApp.flush();const saved=adapter.get(e.event.id);if(!saved||saved.state!=='prepared'||saved.payload!==e.payload)throw Error('付款台帳預備寫入失敗')},
    writePaid:(sid,value,before)=>{const actual=read(sid);if(FinanceSyncCandidate.signature(actual)!==FinanceSyncCandidate.signature(before))throw Error('帳務已變更');split.getRange(actual.row,7).setValue(value);SpreadsheetApp.flush()},
    commit:(id,after)=>{const e=adapter.get(id);if(!e||e.state!=='prepared')throw Error('台帳紀錄狀態異常');journal.getRange(e.journalRow,3,1,5).setValues([['committed',e.payload,e.beforePaid,JSON.stringify(e.target),after]]);SpreadsheetApp.flush();const saved=adapter.get(id);if(!saved||saved.state!=='committed'||saved.after!==after)throw Error('付款台帳確認寫入失敗');return saved;}
  };
  return FinanceSyncCandidate.synchronize(adapter,event);
}
