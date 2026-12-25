import { readFileSync, mkdirSync, writeFileSync, existsSync } from 'node:fs';
import { join } from 'node:path';
import { runCli } from '../debug.mjs';
import { launch } from './launcher.mjs';
import { output } from './output.mjs';

function at(value, path) { return path.split('.').reduce((item, key) => /^-\d+$/.test(key) ? item?.at(Number(key)) : item?.[key], value); }
function interpolate(value, vars) {
  if (typeof value === 'string') {
    const exact = value.match(/^\$\{vars\.([\w.-]+)\}$/); if (exact) return at(vars, exact[1]);
    return value.replace(/\$\{vars\.([\w.-]+)\}/g, (_, key) => String(at(vars, key)));
  }
  if (Array.isArray(value)) return value.map(item => interpolate(item, vars));
  if (value && typeof value === 'object') return Object.fromEntries(Object.entries(value).map(([key,item]) => [key,interpolate(item,vars)]));
  return value;
}
function test(actual, assertions, vars) {
  for (const [path, rule] of Object.entries(assertions ?? {})) {
    const value = at(actual, path);
    const check = (op, rawExpected) => {
      const expected = interpolate(rawExpected, vars);
      return op === 'eq' ? value === expected : op === 'ne' ? value !== expected : op === 'gt' ? value > expected : op === 'gte' ? value >= expected : op === 'lt' ? value < expected : op === 'lte' ? value <= expected : op === 'in' ? expected.includes(value) : op === 'contains' ? value?.includes(expected) : op === 'exists' ? (expected ? value !== undefined : value === undefined) : op === 'notEmpty' ? (expected ? value != null && value !== '' && value.length !== 0 : value == null || value === '' || value.length === 0) : false;
    };
    if (rule && typeof rule === 'object' && !('op' in rule)) {
      if (!Object.entries(rule).every(([op, expected]) => check(op, expected))) return false;
    } else if (!check(rule?.op, rule?.value)) return false;
  }
  return true;
}
async function command(step, vars, global = {}, session = null) {
  if(step.cmd==='poll') {
    const deadline=Date.now()+step.timeoutMs; let result;
    const targetStep = step.step ?? { cmd: step.subcmd, args: step.args };
    if (!targetStep?.cmd) throw new Error('Batch poll requires step.cmd or subcmd');
    do { result=await command(targetStep,vars,global,session); if(test(result,step.assert,vars))return result; if(step.failFast&&typeof step.failFast==='object'&&Object.keys(step.failFast).length>0&&test(result,step.failFast,vars))throw new Error('Batch poll fail-fast condition matched'); await new Promise(r=>setTimeout(r,step.intervalMs??250)); } while(Date.now()<deadline);
    throw new Error('Batch poll timed out');
  }
  const old=process.stdout.write; let text=''; process.stdout.write=function(chunk){text+=String(chunk);return true;};
  const args=[...(session?.endpoint?['--endpoint',session.endpoint]:global.endpoint?['--endpoint',global.endpoint]:[]),...(session?.debugDir?['--debug-dir',session.debugDir]:global.debugDir?['--debug-dir',global.debugDir]:[]),...(session?.sessionToken||global.token?['--token',session?.sessionToken||global.token]:[]),'--json',step.cmd,...(step.args??[])];
  try {const code=await runCli(args);if(code!==0)throw new Error(`Batch command failed: ${step.cmd}`);}finally{process.stdout.write=old;}
  try{return JSON.parse(text);}catch{return text;}
}
export function readBatch(argument) {
  const input = argument === '-' ? readFileSync(0, 'utf8') : argument.startsWith('@') ? readFileSync(argument.slice(1), 'utf8') : !argument.trim().startsWith('{') && !argument.trim().startsWith('[') && existsSync(argument) ? readFileSync(argument, 'utf8') : argument;
  return JSON.parse(input);
}
export async function runBatch(configuration,{out,evidenceDir,pullOnExit=false,pullOnFail=true,quitOnExit=Boolean(configuration.launch),cleanTemp=false,redactUrls=false,launchJson,global={}}={}) {
  const config=Array.isArray(configuration)?{steps:configuration}:configuration; const vars={...(config.vars??{})}; const results=[]; let failure, launchResult;
  if(config.launch||launchJson) { const cliLaunch=launchJson?readBatch(launchJson):{}; launchResult=await launch({target:cliLaunch.target??config.launch?.target??global.target,options:{...(config.launch??{}),...cliLaunch}}); }
  try {
    for(const original of config.steps??[]) {
      const step=interpolate(original,vars); const result=await command(step,vars,global,launchResult); results.push(result);
      if(step.save) for(const [name,path] of Object.entries(typeof step.save==='string'?{[step.save]:step.path??'data'}:step.save)) vars[name]=at(result,path);
      if(step.assert&&!test(result,step.assert,vars))throw new Error(`Batch assertion failed in ${step.cmd}`);
    }
  } catch(error){failure=error;}
  finally {
    const evidence=evidenceDir??(launchResult?.debugDir?join(launchResult.debugDir,'batch-evidence'):null);
    if((failure&&pullOnFail)||pullOnExit){if(evidence){mkdirSync(evidence,{recursive:true});for(const [filename,step] of [['status',{cmd:'status'}],['logs',{cmd:'logs'}]])try{const value=await command(step,vars,global,launchResult);writeFileSync(join(evidence,`${filename}.json`),`${JSON.stringify(value,null,2)}\n`);}catch(error){writeFileSync(join(evidence,`${filename}.error.txt`),String(error));}try{await command({cmd:'screenshot',args:['--out',join(evidence,'failure.png')]},vars,global,launchResult);}catch(error){writeFileSync(join(evidence,'screenshot.error.txt'),String(error));}try{await command({cmd:'pull',args:['--out',join(evidence,'session')]},vars,global,launchResult);}catch(error){writeFileSync(join(evidence,'pull.error.txt'),String(error));}}}
    for(const step of config.finally??[])try{await command(interpolate(step,vars),vars,global,launchResult);}catch(error){failure??=error;}
    if(quitOnExit)try{await command({cmd:'quit',args:[...(launchResult?.runId?['--run-id',launchResult.runId]:[]),...(launchResult?.executionId?['--execution-id',launchResult.executionId]:[]),...(launchResult?.udid?['--udid',launchResult.udid]:[]),...(cleanTemp?['--clean-temp']:[])]},vars,global,launchResult);}catch(error){failure??=error;}
  }
  if(failure)throw failure;
  const report={vars,results}; output(report,{out,redactUrls}); return report;
}
