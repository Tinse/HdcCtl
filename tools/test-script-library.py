"""Emulator UI regression for local scripts. Creates and deletes only its test script.
Run after build.ps1 -Install -Unsigned: python tools/test-script-library.py --device 127.0.0.1:5555
Uses the app's MCP clipboard tool and native Paste menu because some emulator IMEs
turn injected keyboard input into literal KEYCODE strings. No script is executed.
"""
import argparse,json,re,shutil,subprocess,time,urllib.request
from pathlib import Path
p=argparse.ArgumentParser();p.add_argument('--device',required=True);p.add_argument('--hdc',default=shutil.which('hdc'));a=p.parse_args()
assert a.hdc,'hdc must be on PATH'
out=Path(__file__).resolve().parents[1]/'shots'/'script-library';out.mkdir(parents=True,exist_ok=True)
results=[];token=''
def run(*args):
 r=subprocess.run([a.hdc,'-t',a.device,*args],capture_output=True,text=True,encoding='utf-8',errors='replace',timeout=30)
 if r.returncode:raise RuntimeError(r.stdout+r.stderr)
 return r.stdout

def nodes():
 run('shell','uitest dumpLayout -p /data/local/tmp/script-review.json')
 run('file','recv','/data/local/tmp/script-review.json',str(out/'current.json'))
 def walk(n):
  yield n.get('attributes',{})
  for c in n.get('children',[]):yield from walk(c)
 return list(walk(json.loads((out/'current.json').read_text(encoding='utf-8'))))

def find(value,key='text',last=False):
 hits=[n for n in nodes() if n.get(key)==value and n.get('visible')=='true']
 if not hits:raise AssertionError('Missing visible '+key+': '+value)
 return hits[-1] if last else hits[0]

def center(n):
 x1,y1,x2,y2=map(int,re.findall(r'-?\d+',n['bounds']));return (x1+x2)//2,(y1+y2)//2

def tap(value,key='text',last=False):
 if key=='text' and value in ('MCP','脚本'):tap('自动化')
 x,y=center(find(value,key,last));run('shell',f'uitest uiInput click {x} {y}');time.sleep(.3)

def tapid(k):tap(k,'id')
def top():run('shell','uitest uiInput swipe 35 700 35 1450 1200');time.sleep(.2)
def check(label,condition):
 assert condition,label
 results.append(label);print('PASS '+label,flush=True)

def clip(text):
 body={'jsonrpc':'2.0','id':1,'method':'tools/call','params':{'name':'clipboard_set','arguments':{'text':text}}}
 req=urllib.request.Request('http://127.0.0.1:18899/mcp',data=json.dumps(body).encode(),headers={'Content-Type':'application/json','Authorization':'Bearer '+token})
 r=json.loads(urllib.request.urlopen(req,timeout=15).read())
 assert not r['result']['isError'],r

def fill(k,value):
 clip(value);n=find(k,'id');old=n.get('text','');x,y=center(n)
 run('shell',f'uitest uiInput longClick {x} {y}');time.sleep(.3)
 menu=nodes()
 if old and any(n.get('text')=='全选' and n.get('visible')=='true' for n in menu):tap('全选',last=True)
 tap('粘贴',last=True);run('shell','uitest uiInput keyEvent Back');time.sleep(.3)
 check('input '+k,find(k,'id')['text']==value)

def shot(name):
 run('shell','snapshot_display -f /data/local/tmp/script-review.jpeg')
 run('file','recv','/data/local/tmp/script-review.jpeg',str(out/(name+'.jpeg')))

def restart():
 run('shell','aa force-stop com.gtc.hdcctl');run('shell','aa start -a EntryAbility -b com.gtc.hdcctl');time.sleep(2)
 tap('脚本');top()

def feedback(value):check(value,find('script-feedback','id')['text']==value)
def save():top();tapid('script-save');feedback('已保存到本机')
def rename(value):
 n=next(n for n in nodes() if n.get('id','').startswith('script-rename-') and n.get('id')!='script-rename-input')
 tapid(n['id']);fill('script-rename-input',value)
 # Inline confirmation can be just below the viewport on short screens.
 run('shell','uitest uiInput swipe 35 1450 35 950 1000');time.sleep(.3)
 tapid('script-rename-confirm');top();feedback('脚本已重命名');find(value)

def delete_open_dialog():
 n=next(n for n in nodes() if n.get('id','').startswith('script-delete-'));tapid(n['id'])

try:
 restart();tap('MCP')
 if any(n.get('text')=='启动服务' for n in nodes()):tap('启动服务')
 token=next(n['text'] for n in nodes() if re.fullmatch(r'\d{6}',n.get('text','')))
 run('fport','tcp:18899','tcp:8899')
 tap('脚本');top();tapid('script-new')
 if any(n.get('text')=='放弃修改' for n in nodes()):tap('放弃修改')
 tapid('script-save');feedback('请输入 1–40 字的脚本名称')
 name='测试脚本-'+str(int(time.time()))
 fill('script-name',name);top();tapid('script-save');feedback('脚本内容不能为空')
 content='delay 100\n# 中文 "引号"\nhome'
 fill('script-content',content);save();tapid('script-library-tab');find(name);shot('saved-library')
 renamed=name+'-改名';rename(renamed);shot('renamed-library')
 tap('编辑');check('renamed editor',find('script-name','id')['text']==renamed)
 updated='delay 200\n# 编辑后的中文 "保留"\nback'
 fill('script-content',updated);top();tapid('script-new');find('有未保存的修改');tap('取消',last=True)
 check('cancel preserves draft',find('script-content','id')['text']==updated)
 tapid('script-library-tab');finalname=name+'-完成';rename(finalname);tap('编辑')
 check('rename preserves unsaved content',find('script-content','id')['text']==updated)
 check('dirty status retained',find('script-save-status','id')['text']=='有未保存的修改');save();shot('saved-editor')
 restart();check('restart restores name',find('script-name','id')['text']==finalname)
 check('restart restores content',find('script-content','id')['text']==updated)
 tapid('script-library-tab');shot('restored-library');delete_open_dialog();tap('取消',last=True);find(finalname)
 check('delete cancel keeps record',True)
 delete_open_dialog();tap('删除',last=True);feedback('脚本已删除')
 check('record removed',not any(n.get('text')==finalname for n in nodes()))
 restart();tapid('script-library-tab');check('delete survives restart',not any(n.get('text')==finalname for n in nodes()));shot('empty-library')
 # Return to the editor for the user; restart already stopped the temporary MCP service.
 tapid('script-editor-tab')
 (out/'results.json').write_text(json.dumps({'device':a.device,'passed':results},ensure_ascii=False,indent=2),encoding='utf-8')
 print('ALL PASS: '+str(len(results)),flush=True)
finally:
 run('fport','rm','tcp:18899','tcp:8899')
