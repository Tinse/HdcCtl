'use strict';
const $ = id => document.getElementById(id);
const token = location.hash.slice(1) || sessionStorage.getItem('hdcctl-console-token');
if (token) sessionStorage.setItem('hdcctl-console-token', token);
history.replaceState(null, '', location.pathname);
let session = null, frame = null, latestStatus = null, capturing = false, liveTimer = null;
let renderedMessages = '', spokenId = 0, activeTask = null, archiveMode = false;
let savedScript = null;
let screenUrl = null, eventsTask = null, eventCursor = 0, eventLines = [];
const labels = {running:'执行中',paused:'已暂停',stopped:'已停止派发',manual:'手动接管',
  completed:'已完成',needs_attention:'需要处理',online:'在线',unavailable:'连接不可用',capturing:'采集中',idle:'尚未观察'};
function notice(text, error=false) { $('notice').textContent=text; $('notice').className=error?'error':''; }
async function request(path, body) {
  const response = await fetch(path, {method:body===undefined?'GET':'POST',
    headers:{'X-HdcCtl-Token':token || '', 'Content-Type':'application/json'},
    body:body===undefined?undefined:JSON.stringify(body)});
  const value = await response.json();
  if (!response.ok || value.error) throw Error(value.error || '请求失败');
  return value;
}
async function tool(name, args={}) {
  const out = await request('/api/tool', {name,arguments:args});
  if(out.isError) throw Error(out.content?.[0]?.text || '工具调用失败');
  return out.structuredContent?.data ?? JSON.parse(out.content[0].text);
}
function run(fn) { return async (...args) => { try {await fn(...args);} catch(e) {notice(e.message,true);} }; }
async function ensureSession() {
  if(!session) {session=await tool('pc_session_create',{title:$('input').value.trim().slice(0,60)||'新的手机任务'});renderedMessages='';}
  return session;
}
function renderSession(value) {
  session=value; $('title').textContent=value.title; $('sessionState').textContent=labels[value.state]||value.state;
  $('detail').textContent=value.detail||'可发送补充指令，或启动 Agent 继续任务。';
  $('manualBadge').hidden=value.state!=='manual';
  $('archive').textContent=value.archived?'恢复':'归档';
  $('deleteSession').hidden=!value.archived;
  const key=JSON.stringify(value.messages);
  if(renderedMessages===key) return;
  renderedMessages=key;
  $('messages').replaceChildren();
  for(const m of value.messages) {
    const item=document.createElement('div'); item.className='message '+m.role;
    const label=document.createElement('small'); label.textContent=m.role==='user'?'你':'AGENT';
    const text=document.createElement('div'); text.textContent=m.text;
    item.append(label,text); $('messages').append(item);
    if(m.role==='assistant' && m.id>spokenId) {
      if($('speak').checked && 'speechSynthesis' in window) {
        const speech=new SpeechSynthesisUtterance(m.text);speech.lang='zh-CN';speechSynthesis.speak(speech);
      }
      spokenId=Math.max(spokenId,m.id);
    }
  }
  $('messages').scrollTop=$('messages').scrollHeight;
}
async function select(id) {renderedMessages='';spokenId=Number.MAX_SAFE_INTEGER;renderSession(await tool('pc_session_get',{session_id:id}));spokenId=Math.max(0,...session.messages.map(m=>m.id));}
async function poll() {
  if(document.hidden){setTimeout(poll,3000);return;}
  try {
    latestStatus=await request('/api/status');
    $('connection').textContent=labels[latestStatus.capture_status]||latestStatus.capture_status;
    $('model').textContent=latestStatus.model||'外部 MCP Agent';
    const sessions=archiveMode?await tool('pc_sessions',{archived:true}):latestStatus.sessions;
    $('sessions').replaceChildren();
    for(const s of sessions) {
      const button=document.createElement('button');button.className=s.id===session?.id?'selected':'';
      button.textContent=s.title; const label=document.createElement('small');label.textContent=labels[s.state]||s.state;
      button.append(label);button.onclick=run(()=>select(s.id));$('sessions').append(button);
    }
    if(session) renderSession(await tool('pc_session_get',{session_id:session.id}));
    $('taskCount').textContent=latestStatus.tasks.length;
    $('tasks').replaceChildren();
    for(const t of latestStatus.tasks.slice(0,8)) {
      const button=document.createElement('button');
      button.textContent=t.goal+' · '+t.state+(t.cancel_requested?' · 已请求取消':'');
      button.onclick=run(async()=>{activeTask=t.id;await renderEvents();});
      $('tasks').append(button);
    }
    renderMarks();
    if(activeTask) await renderEvents();
  } catch(e) {notice(e.message,true);}
  setTimeout(poll,1300);
}
async function renderEvents() {
  const task=activeTask;
  if(eventsTask!==task){eventsTask=task;eventCursor=0;eventLines=[];}
  const events=await tool('pc_events',{task_id:task,after:eventCursor,limit:100});
  if(activeTask!==task)return;
  for(const e of events){if(e.sequence>eventCursor){eventLines.push(e.sequence+' '+e.type+' '+e.message);eventCursor=e.sequence;}}
  eventLines=eventLines.slice(-300);
  $('events').textContent=eventLines.join('\n');
}
function renderMarks() {
  $('marks').replaceChildren();
  for(const m of latestStatus?.annotations||[]) {
    if(m.expires_at*1000<Date.now() || !frame || m.hash!==frame.hash) continue;
    const mark=document.createElement('span');mark.style.left=(m.x*100)+'%';mark.style.top=(m.y*100)+'%';
    const text=document.createElement('b');text.textContent=m.text;mark.append(text);$('marks').append(mark);
  }
}
async function observe() {
  if(capturing || document.hidden) return;
  capturing=true; $('refresh').disabled=true;
  try {
    const value=await request('/api/observe',{include_tree:false,since_hash:frame?.hash||''});
    if(value.image_url) {
      const response=await fetch(value.image_url,{headers:{'X-HdcCtl-Token':token||''}});
      if(!response.ok)throw Error('画面已过期，请重新刷新');
      const nextUrl=URL.createObjectURL(await response.blob());
      $('screen').src=nextUrl;if(screenUrl)URL.revokeObjectURL(screenUrl);screenUrl=nextUrl;
      $('screen').hidden=false;$('empty').hidden=true;
    }
    frame=value;
    $('frameInfo').textContent=value.width+' × '+value.height+' · '+(value.bundle||'前台包名不可用')+' · '+value.duration_ms+' ms'+(value.cached?' · 共享最近采集':'');
    notice('新画面已就绪。'+(session?.state==='manual'?'可点击预览操作手机。':'点击“接管”后可手动操作。'));
  } catch(e) {$('frameInfo').textContent='当前画面可能已过期 · '+e.message;notice(e.message,true);}
  finally {
    capturing=false;$('refresh').disabled=false;
    clearTimeout(liveTimer);
    if($('live').checked) liveTimer=setTimeout(observe,frame?.changed?1800:4000);
  }
}
async function control(action) {
  await ensureSession();
  renderSession(await tool('pc_session_control',{session_id:session.id,action}));
  notice(action==='resume'?'已允许新动作；内置 Agent 请点击启动。':'已停止派发，正在请求手机结束当前动作。');
}
async function stop() {await tool('pc_stop');if('speechSynthesis' in window)speechSynthesis.cancel();notice('已阻止新动作。手机端取消状态请查看运行记录。');}
async function sendMessage() {
  const text=$('input').value.trim();if(!text) return;
  await ensureSession();renderSession(await tool('pc_session_message',{session_id:session.id,text}));
  $('input').value='';notice('指令已保存，旧一轮模型动作已失效。');
}
async function manual(action,args) {
  if(!session||session.state!=='manual') throw Error('请先接管手机');
  if(!frame) throw Error('请先刷新画面');
  const value=await request('/api/manual',{session_id:session.id,epoch:session.epoch,observation_id:frame.id,
    action_id:crypto.randomUUID(),action,arguments:args});
  activeTask=value.id;notice('动作已提交 · '+value.state);setTimeout(observe,500);
}
$('new').onclick=run(async()=>{session=await tool('pc_session_create',{title:'新的手机任务'});renderedMessages='';renderSession(session);});
$('showArchive').onchange=()=>{archiveMode=$('showArchive').checked;};
$('refresh').onclick=run(observe);
$('live').onchange=()=>{$('live').checked?observe():clearTimeout(liveTimer);};
document.addEventListener('visibilitychange',()=>{if(!document.hidden&&$('live').checked)observe();});
window.addEventListener?.('pagehide',()=>{if(screenUrl)URL.revokeObjectURL(screenUrl);});
$('stop').onclick=run(stop);
$('pause').onclick=run(()=>control('pause'));
$('resume').onclick=run(()=>control('resume'));
$('takeover').onclick=run(()=>control('takeover'));
$('send').onclick=run(sendMessage);
$('startAgent').onclick=run(async()=>{
  await sendMessage();await ensureSession();
  renderSession(await request('/api/agent',{session_id:session.id}));
  $('live').checked=true;observe();notice('Agent 已启动，可以继续追加指令。');
});
$('input').onkeydown=e=>{if(e.key==='Enter'&&(e.ctrlKey||e.metaKey)){e.preventDefault();run(sendMessage)();}};
$('stage').onclick=run(async e=>{
  if(e.target.id!=='screen') return;
  if(session?.state==='running') {await control('takeover');return;}
  const rect=$('screen').getBoundingClientRect();
  await manual('tap',{x:(e.clientX-rect.left)/rect.width,y:(e.clientY-rect.top)/rect.height});
});
$('back').onclick=run(()=>manual('press_key',{key:'Back'}));
$('home').onclick=run(()=>manual('press_key',{key:'Home'}));
$('swipe').onclick=run(()=>manual('swipe',{x1:.5,y1:.8,x2:.5,y2:.25}));
$('more').onclick=run(async()=>{
  await ensureSession();const title=prompt('会话名称',session.title);
  if(title?.trim())renderSession(await tool('pc_session_edit',{session_id:session.id,title:title.trim()}));
});
$('archive').onclick=run(async()=>{
  if(!session)return;renderSession(await tool('pc_session_edit',{session_id:session.id,archived:!session.archived}));
});
$('deleteSession').onclick=run(async()=>{
  if(!session?.archived || !confirm('删除此归档会话及消息？手机运行记录仍会保留。'))return;
  await tool('pc_session_delete',{session_id:session.id});session=null;renderedMessages='';
  $('messages').replaceChildren();$('title').textContent='新建一个协作会话';notice('会话已删除');
});
$('export').onclick=run(async()=>{
  if(!session)return;const value=await request('/api/export',{session_id:session.id});
  const url=URL.createObjectURL(new Blob([JSON.stringify(value,null,2)],{type:'application/json'}));
  const link=document.createElement('a');link.href=url;link.download='hdcctl-session-'+session.id+'.json';link.click();setTimeout(()=>URL.revokeObjectURL(url),1000);
});
$('runScript').onclick=run(async()=>{
  const value=await tool('pc_start',{request_key:crypto.randomUUID(),goal:$('scriptName').value||'控制台脚本',execution:{language:$('scriptLanguage').value,source:$('script').value,parameters:JSON.parse($('scriptParameters').value)}});
  activeTask=value.id;notice('脚本已提交 · '+value.state);
});
async function refreshScripts() {
  const result=await tool('phone_list_scripts',{include_deleted:$('showTrash').checked});
  const scripts=Array.isArray(result)?result:result.scripts;
  $('scripts').replaceChildren();
  for(const s of scripts) {
    const button=document.createElement('button');button.textContent=s.name+' · '+s.language+' · v'+s.revision+(s.deleted_at?' · 已删除':'');
    button.onclick=run(async()=>{
      if(s.deleted_at) {
        savedScript=s;$('scriptVersion').textContent=s.name+' · 已在回收站，恢复后可加载编辑';
        $('trashScript').textContent='恢复脚本';return;
      }
      savedScript=await tool('phone_get_script',{id:s.id});
      $('script').value=savedScript.content;$('scriptName').value=savedScript.name;$('scriptLanguage').value=savedScript.language;
      $('scriptVersion').textContent='已加载 v'+savedScript.revision;
      $('trashScript').textContent=savedScript.deleted_at?'恢复脚本':'移入回收站';
    });
    $('scripts').append(button);
  }
}
$('refreshScripts').onclick=run(refreshScripts);
$('showTrash').onchange=run(refreshScripts);
$('newScript').onclick=()=>{savedScript=null;$('script').value='';$('scriptName').value='';$('scriptLanguage').value='javascript';$('scriptVersion').textContent='未保存的草稿';$('trashScript').textContent='移入回收站';};
$('saveScript').onclick=run(async()=>{
  if(savedScript?.deleted_at)throw Error('请先恢复脚本，或点击新建保存为其他脚本');
  const args={name:$('scriptName').value.trim(),language:$('scriptLanguage').value,content:$('script').value};
  savedScript=await tool(savedScript?'phone_update_script':'phone_create_script',savedScript?{...args,id:savedScript.id,expected_revision:savedScript.revision}:args);
  $('scriptVersion').textContent='已保存 v'+savedScript.revision;notice('脚本已保存，未执行');await refreshScripts();
});
$('trashScript').onclick=run(async()=>{
  if(!savedScript)throw Error('请先加载保存的脚本');
  await tool(savedScript.deleted_at?'phone_restore_script':'phone_trash_script',{id:savedScript.id,expected_revision:savedScript.revision});
  savedScript=null;$('scriptVersion').textContent='手机脚本库已更新，编辑区保留草稿';await refreshScripts();
});
$('checkScript').onclick=run(async()=>{
  const value=await tool('phone_validate_script',{language:$('scriptLanguage').value,source:$('script').value});
  notice('语法检查：'+JSON.stringify(value));
});
$('runSaved').onclick=run(async()=>{
  if(!savedScript)throw Error('请先加载保存的脚本');
  if(savedScript.deleted_at)throw Error('请先恢复脚本');
  const value=await tool('pc_start',{request_key:crypto.randomUUID(),goal:savedScript.name,execution:{script_id:savedScript.id,revision:savedScript.revision,parameters:JSON.parse($('scriptParameters').value)}});
  activeTask=value.id;notice('保存版本已提交 · '+value.state);
});
$('syncTask').onclick=run(async()=>{
  if(!activeTask)throw Error('请先选择一条运行记录');
  const value=await tool('pc_sync',{task_id:activeTask});notice(value.error||('手机状态 · '+value.state),!!value.error);
});
$('cancelTask').onclick=run(async()=>{
  if(!activeTask)throw Error('请先选择一条运行记录');
  await tool('pc_cancel',{task_id:activeTask});notice('已请求取消，请同步确认手机状态');
});
let escapeAt=0;
document.addEventListener('keydown',e=>{
  if(e.key==='Escape'){const now=Date.now();if(now-escapeAt<1000)run(stop)();escapeAt=now;}
});
const Recognition=window.SpeechRecognition||window.webkitSpeechRecognition;
let recognition=null;
if(Recognition) {
  $('voice').title='使用浏览器语音服务，音频可能由浏览器发送到其识别服务。识别文字可编辑后发送。';
  $('voice').onclick=()=>{
    if(recognition){recognition.stop();return;}
    recognition=new Recognition();recognition.lang='zh-CN';recognition.interimResults=true;recognition.continuous=true;
    const original=$('input').value;
    let finals='';
    recognition.onresult=e=>{
      let interim='';
      for(let i=e.resultIndex;i<e.results.length;i++) {
        const words=e.results[i][0].transcript;
        if(/^(停止|停下|停止任务|stop)[。.!！\s]*$/i.test(words)){run(stop)();recognition?.stop();return;}
        if(e.results[i].isFinal) finals+=words;else interim+=words;
      }
      $('input').value=original+finals+interim;
    };
    recognition.onstart=()=>{$('voiceState').textContent='正在听 · 点击语音结束';};
    recognition.onend=()=>{recognition=null;$('voiceState').textContent='已停止收音';};
    recognition.onerror=e=>{notice('语音识别不可用 · '+e.error,true);recognition?.stop();};
    try{recognition.start();}catch(e){recognition=null;notice(e.message,true);}
  };
} else {$('voice').disabled=true;$('voice').title='当前浏览器不支持语音识别，可继续使用文字输入';}
if(!token)notice('缺少控制台令牌，请使用程序启动时输出的完整链接。',true);
else{notice('控制台已连接。刷新画面开始观察。');poll();}
