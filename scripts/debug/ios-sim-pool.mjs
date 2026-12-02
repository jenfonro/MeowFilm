import { execFileSync, spawnSync } from 'node:child_process';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { setTimeout as delay } from 'node:timers/promises';

const directory = join(process.env.MEOWFILM_DEVELOPER_ROOT || join(homedir(), 'Developer'), 'temp/simulator-usage');
const coordinator = String.raw`import fcntl,json,os,sys,time,subprocess
root,action,execution,purpose,requested=sys.argv[1:]
os.makedirs(root,exist_ok=True); lock=open(os.path.join(root,'.lock'),'a+')
def acquire():
 deadline=time.monotonic()+10
 while True:
  try: fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB); return
  except BlockingIOError:
   if time.monotonic()>=deadline: raise TimeoutError('Timed out acquiring simulator lock')
   time.sleep(.1)
def read(path):
 try:
  with open(path,encoding='utf8') as stream:return json.load(stream)
 except FileNotFoundError:return {}
def write(path,value):
 tmp=path+'.tmp'
 with open(tmp,'w',encoding='utf8') as stream:json.dump(value,stream,indent=2);stream.write('\n')
 os.replace(tmp,path)
def simctl(args):return json.loads(subprocess.check_output(['xcrun','simctl']+args,text=True))
def devices_init(value):
 if not isinstance(value.get('devices'),list) or not value['devices']:
  listing=simctl(['list','devices','available','-j']); value.update(listing)
  value['devices']=[{'udid':item['udid'],'name':item['name'],'deviceTypeIdentifier':item.get('deviceTypeIdentifier'),'state':item['state'],'availability':'available','occupancy':None} for group in listing['devices'].values() for item in group if 'iPhone' in item.get('name','')]
 return value
acquire(); devices_path=os.path.join(root,'devices.json'); state_path=os.path.join(root,'state.json'); registry=devices_init(read(devices_path)); state=read(state_path)
if action=='claim':
 requested_udid=requested
 if not requested_udid or requested_udid=='booted':
  live=simctl(['list','devices','-j']); booted={d['udid'] for group in live['devices'].values() for d in group if d.get('state')=='Booted'}
  candidates=[d for d in registry['devices'] if d.get('availability','available')=='available' and d.get('occupancy') is None and d.get('udid') in booted]
  if not candidates:candidates=[d for d in registry['devices'] if d.get('availability','available')=='available' and d.get('occupancy') is None]
  if not candidates: fcntl.flock(lock,fcntl.LOCK_UN);sys.exit(4)
  selected=candidates[0]
 else:
  selected=next((d for d in registry['devices'] if d.get('udid')==requested_udid),None)
  if selected is None:raise RuntimeError('Requested simulator is not in the available device pool')
  if (selected.get('occupancy') or {}).get('execution_id') is not None and (selected.get('occupancy') or {}).get('execution_id')!=execution:fcntl.flock(lock,fcntl.LOCK_UN);sys.exit(4)
 udid=selected['udid']; purpose_value=json.loads(purpose)
 occupancy={'execution_id':execution,'purpose':{'project':'meowfilm','workspace':purpose_value['workspace'],'bundle_id':purpose_value['bundleId'],'app_path':purpose_value['appPath'],'app_sha256':purpose_value['binarySha256']},'started_at':time.strftime('%Y-%m-%dT%H:%M:%SZ',time.gmtime())}
 selected['occupancy']=occupancy; registry['udid']=udid; registry['occupancy']=occupancy
 write(devices_path,registry)
 if os.path.exists(state_path):state.update({'udid':udid,'occupancy':occupancy,'updatedAt':time.strftime('%Y-%m-%dT%H:%M:%SZ',time.gmtime())});write(state_path,state)
 print(json.dumps({'udid':udid,'devices':len(registry['devices'])}));fcntl.flock(lock,fcntl.LOCK_UN)
elif action=='release':
 matched=next((d for d in registry.get('devices',[]) if (d.get('occupancy') or {}).get('execution_id')==execution),None)
 if matched is None:raise RuntimeError('Simulator occupancy belongs to another execution')
 matched['occupancy']=None; registry['occupancy']=None; write(devices_path,registry)
 if os.path.exists(state_path):state.update({'udid':registry.get('udid'),'occupancy':None,'updatedAt':time.strftime('%Y-%m-%dT%H:%M:%SZ',time.gmtime())});write(state_path,state)
 fcntl.flock(lock,fcntl.LOCK_UN)
else:
 print(json.dumps(registry));fcntl.flock(lock,fcntl.LOCK_UN)
`;
function run(action, executionId, purpose = {}, udid = '') { return spawnSync('python3', ['-I', '-c', coordinator, directory, action, executionId, JSON.stringify(purpose), udid], { encoding: 'utf8' }); }
export async function claimSimulator({ executionId = randomUUID(), purpose, udid, timeoutMs = 300000 }) {
  const deadline = Date.now() + timeoutMs;
  while (true) {
    const result = run('claim', executionId, purpose, udid ?? 'booted');
    if (result.status === 0) return { executionId, udid: JSON.parse(result.stdout).udid, purpose };
    if (result.status !== 4) throw new Error(result.stderr || 'Unable to claim simulator');
    if (Date.now() >= deadline) throw new Error('Timed out waiting for simulator occupancy');
    await delay(250);
  }
}
export function releaseSimulator(executionId) { const r = run('release', executionId); if (r.status !== 0) throw new Error(r.stderr || 'Unable to release simulator'); }
export function simulatorRegistry() { const r = run('list', '', {}); if (r.status !== 0) throw new Error(r.stderr || 'Unable to read simulator registry'); return JSON.parse(r.stdout); }
function simctl(args) { return execFileSync('xcrun', ['simctl', ...args], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim(); }
export function ensureBooted(udid) { const list=JSON.parse(simctl(['list','devices','--json'])); const device=Object.values(list.devices).flat().find(x=>x.udid===udid); if(device?.state!=='Booted'){simctl(['boot',udid]);simctl(['bootstatus',udid,'-b']);} }
export function ensureAppInstalled(udid,{appPath,bundleId,binarySha256,executableName,forceInstall=false}) { let installedHash=null; try{const container=simctl(['get_app_container',udid,bundleId,'app']);installedHash=execFileSync('shasum',['-a','256',join(container,executableName)],{encoding:'utf8'}).trim().split(/\s+/)[0];}catch{} if(forceInstall||installedHash!==binarySha256){simctl(['install',udid,appPath]);const container=simctl(['get_app_container',udid,bundleId,'app']);const actual=execFileSync('shasum',['-a','256',join(container,executableName)],{encoding:'utf8'}).trim().split(/\s+/)[0];if(actual!==binarySha256)throw new Error(`Installed app SHA-256 mismatch: ${actual}`);} }
export function terminateApp(udid,bundleId){try{simctl(['terminate',udid,bundleId]);}catch{}}
