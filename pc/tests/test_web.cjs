// Exercise frontend handlers using the phone's actual envelope and trash contract.
const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict');
function element(){return {value:'',checked:false,hidden:false,children:[],textContent:'',className:'',
  append(...items){this.children.push(...items)},replaceChildren(){this.children=[]},style:{}};}
const elements=new Map(),calls=[];
const revoked=[], previews=[];let imageNumber=0;
const get=id=>{if(!elements.has(id))elements.set(id,element());return elements.get(id)};
const active={id:'active',name:'Active',revision:2,language:'javascript',deleted_at:0,content:'console.log(1)'};
const trash={id:'trash',name:'Deleted',revision:3,language:'javascript',deleted_at:100};
const context={console,URL:{createObjectURL(){return 'blob:frame-'+(++imageNumber)},revokeObjectURL(url){revoked.push(url)}},Blob,Error,JSON,Date,Math,Number,Promise,
  location:{hash:'',pathname:'/'},history:{replaceState(){}},sessionStorage:{getItem(){return null},setItem(){}},
  window:{},document:{getElementById:get,createElement:element,addEventListener(){},hidden:false},
  setTimeout(){},clearTimeout(){},crypto:require('node:crypto'),
  fetch:async(path,opts)=>{
    if(path==='/api/observe') {
      previews.push(JSON.parse(opts.body));
      return {ok:true,json:async()=>({id:'frame',hash:'hash-'+previews.length,width:1080,height:2340,image_url:'/api/frame/frame',changed:true})};
    }
    if(path==='/api/frame/frame')return {ok:true,blob:async()=>new Blob(['image bytes'])};
    const input=JSON.parse(opts.body);calls.push(input);let data;
    if(input.name==='phone_list_scripts')data={scripts:[active,trash],count:2};
    else if(input.name==='phone_get_script'){assert.equal(input.arguments.id,'active');data=active;}
    else if(input.name==='phone_restore_script'){assert.deepEqual(input.arguments,{id:'trash',expected_revision:3});data={...trash,deleted_at:0,revision:4};}
    else if(input.name==='pc_events')data=input.arguments.after===0?[{sequence:1,type:'log',message:'new event'}]:[];
    else throw Error('Unexpected tool '+input.name);
    return {ok:true,json:async()=>({content:[{type:'text',text:JSON.stringify(data)}],structuredContent:{data}})};
  }};
vm.createContext(context);
vm.runInContext(fs.readFileSync(require('node:path').join(__dirname,'../hdcctl_pc/web/app.js'),'utf8'),context);
get('notice').className='';
(async()=>{
  await get('refreshScripts').onclick();assert.equal(get('scripts').children.length,2);
  await get('scripts').children[0].onclick();assert.equal(get('script').value,active.content);
  await get('scripts').children[1].onclick();assert.equal(get('trashScript').textContent,'恢复脚本');
  assert.equal(calls.filter(c=>c.name==='phone_get_script').length,1);
  await get('trashScript').onclick();assert(calls.some(c=>c.name==='phone_restore_script'));
  assert(!get('notice').className.includes('error'),get('notice').textContent);
  await get('refresh').onclick();assert.equal(get('screen').src,'blob:frame-1');
  await get('refresh').onclick();assert.equal(get('screen').src,'blob:frame-2');
  assert.deepEqual(revoked,['blob:frame-1']);assert.equal(previews[1].since_hash,'hash-1');
  context.document.hidden=true;await get('refresh').onclick();assert.equal(previews.length,2);
  await vm.runInContext("activeTask='test-task';renderEvents()",context);
  await vm.runInContext('renderEvents()',context);
  assert.deepEqual(calls.filter(c=>c.name==='pc_events').map(c=>c.arguments.after),[0,1]);
  assert.equal(get('events').textContent,'1 log new event');
  console.log('PASS: script library; binary preview and Blob release; hidden-tab pause; incremental event cursor');
})().catch(e=>{console.error(e);process.exitCode=1});
