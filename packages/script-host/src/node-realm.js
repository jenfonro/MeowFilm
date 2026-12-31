import * as vm from 'node:vm';
import { posix as path } from 'node:path';
import { createFetch } from './node-http-realm.js';
import { loadCatWebValues } from './native-loader.js';
import { discoverSourceRoutes, createLocalStartupLookup, startupWrapperTarget } from './cat-source-routes.js';
import { fault } from './errors.js';

const { Headers, FormData } = loadCatWebValues();

/** A naming context for CommonJS globals in this Worker's V8 isolate. This is
 * not a security sandbox; the loader projects the supported module/path API. */
export function createNodeRealm(session, node) {
  const modules = new Map(), moduleCache = Object.create(null), core = { ...node.builtins };
  const own = Object.prototype.hasOwnProperty;
  const parse = JSON.parse, stringify = JSON.stringify;
  const nodeError = fault;
  const process = node.process;
  let booting = false;
  let captureBootSource = () => {};
  const bodyPatched = new WeakSet(), dbPatched = new WeakSet();
  const CustomEvent = globalThis.CustomEvent ?? class CustomEvent extends Event {
    #detail;
    constructor(type, options = {}) {
      super(type, options);
      this.#detail = options?.detail ?? null;
    }
    get detail() { return this.#detail; }
    get [Symbol.toStringTag]() { return 'CustomEvent'; }
  };
  const sandbox = { Buffer, URL, URLSearchParams, TextEncoder, TextDecoder,
    Headers, ...node.web, FormData, AbortController, AbortSignal,
    DOMException, Event, CustomEvent, EventTarget, structuredClone,
    crypto: core.crypto.webcrypto, performance: core.perf_hooks.performance,
    atob, btoa, process, ...node.timers,
    queueMicrotask: callback => {
      const scope = session.scope();
      queueMicrotask(() => session.runCallback(callback, undefined, [], scope));
    },
  };
  // Values returned by native APIs share the native typed-array constructors.
  for (const name of ['ArrayBuffer', 'SharedArrayBuffer', 'DataView', 'Uint8Array',
    'Uint8ClampedArray', 'Uint16Array', 'Uint32Array', 'Int8Array', 'Int16Array', 'Int32Array',
    'Float32Array', 'Float64Array', 'BigInt64Array', 'BigUint64Array']) sandbox[name] = globalThis[name];
  for (const name of ['ReadableStream', 'WritableStream', 'TransformStream',
    'CompressionStream', 'DecompressionStream', 'TextEncoderStream', 'TextDecoderStream',
    'ByteLengthQueuingStrategy', 'CountQueuingStrategy']) sandbox[name] = core['stream/web'][name];
  sandbox.console = Object.freeze(Object.fromEntries(['log', 'info', 'warn', 'error', 'debug',
    'trace', 'group', 'groupCollapsed', 'groupEnd', 'clear', 'table', 'dir', 'dirxml', 'time',
    'timeEnd', 'timeLog', 'assert', 'count', 'countReset', 'profile', 'profileEnd', 'timeStamp']
    .map(name => [name, name === 'error' ? (...args) => {
      if (!booting) return;
      const error = args.find(value => value && typeof value.message === 'string');
      const text = args.filter(value => typeof value === 'string').join(' ').slice(0, 2048);
      if (error || text) session.diagnose(error ?? new Error(text));
    } : () => {}])));
  core.console = sandbox.console;
  sandbox.global = sandbox;
  sandbox.fetch = createFetch(node);
  const context = vm.createContext(sandbox);
  let rawCryptoJS;
  const evaluate = (source, filename = '/source.js') => {
    if (!String(filename).startsWith('/sdk/')) captureBootSource(source);
    return new vm.Script(source, { filename }).runInContext(context);
  };
  const moduleNotFound = name => Object.assign(new Error(`Cannot find module '${name}'`),
    { code: 'MODULE_NOT_FOUND' });
  const normalizeModuleName = name => {
    if (typeof name !== 'string') throw moduleNotFound(String(name));
    let normalized = name.replace(/^node:/, '');
    if (normalized.endsWith('/') && own.call(core, normalized.slice(0, -1)))
      normalized = normalized.slice(0, -1);
    return normalized;
  };
  const resolveLocalFile = (name, parent) => {
    const filename = path.resolve(parent ? path.dirname(parent) : '/', name);
    const candidates = [filename, filename + '.js', filename + '.cjs', filename + '.json',
      path.join(filename, 'index.js'), path.join(filename, 'index.cjs'), path.join(filename, 'index.json')];
    const found = candidates.find(file => node.fs.existsSync(file) && node.fs.statSync(file).isFile());
    if (!found) throw moduleNotFound(name);
    return found;
  };
  const resolveModuleId = (rawName, parent) => {
    const name = normalizeModuleName(rawName);
    if (own.call(core, name)) return name;
    if (parent?.startsWith('/sdk/'))
      return node.source(name, parent, { resolveOnly: true }).id;
    if (name.startsWith('.') || name.startsWith('/')) return resolveLocalFile(name, parent);
    return node.source(name, null, { resolveOnly: true }).id;
  };
  const createScopedRequire = parent => {
    const req = name => requireModule(name, parent);
    req.resolve = name => resolveModuleId(name, parent);
    req.cache = moduleCache;
    Object.defineProperty(req, 'main', { configurable: true, get: () => moduleCache['/source.js'] });
    req.extensions = { '.js': () => {}, '.cjs': () => {}, '.json': () => {} };
    return req;
  };
  class Module {
    constructor(filename = '/source.js') {
      this.filename = filename; this.id = filename; this.exports = {}; this.loaded = false;
    }
    _compile(source, filename = this.filename) {
      const compiled = evaluate('(function(exports,require,module,__filename,__dirname){\n' + source + '\n})', filename);
      compiled.call(this.exports, this.exports, createScopedRequire(filename),
        this, filename, path.dirname(filename));
      this.loaded = true;
    }
    static createRequire(filename) {
      return createScopedRequire(String(filename).replace(/^file:\/\//, ''));
    }
    static _load(name, parent) { return requireModule(name, parent?.filename); }
  }
  core.module = Module;
  core.vm = {
    createContext: value => vm.createContext(value ?? {}), isContext: vm.isContext,
    runInThisContext: source => evaluate(String(source)),
    runInContext: (source, target, options) => {
      captureBootSource(String(source));
      return vm.runInContext(String(source), vm.isContext(target) ? target : vm.createContext(target), options);
    },
    runInNewContext: (source, target = {}, options) => {
      captureBootSource(String(source)); return vm.runInNewContext(String(source), target, options);
    },
    Script: class {
      constructor(source, options) {
        captureBootSource(String(source)); this.script = new vm.Script(source, options);
      }
      runInThisContext(options) { return this.script.runInContext(context, options); }
      runInContext(target, options) { return this.script.runInContext(target, options); }
      runInNewContext(target, options) { return this.script.runInNewContext(target, options); }
    },
  };
  Module.builtinModules = Object.keys(core);
  function loadSdk(name, parent) {
    const data = node.source(name, parent ?? null);
    if (modules.has(data.id)) return modules.get(data.id).exports;
    const module = new Module(data.id); modules.set(data.id, module); moduleCache[data.id] = module;
    try {
      if (data.json) { module.exports = parse(data.source); module.loaded = true; }
      else module._compile(data.source, data.id);
      return module.exports;
    } catch (error) { modules.delete(data.id); delete moduleCache[data.id]; throw error; }
  }
  function requireModule(name, parent) {
    name = normalizeModuleName(name);
    if (name === 'crypto-js' && rawCryptoJS) return rawCryptoJS;
    if (own.call(core, name)) return core[name];
    if (parent?.startsWith('/sdk/')) return loadSdk(name, parent);
    if (name.startsWith('.') || name.startsWith('/')) {
      const found = resolveLocalFile(name, parent);
      if (modules.has(found)) return modules.get(found).exports;
      const module = new Module(found); modules.set(found, module); moduleCache[found] = module;
      try {
        const source = node.fs.readFileSync(found, 'utf8');
        if (found.endsWith('.json')) { module.exports = parse(source); module.loaded = true; }
        else module._compile(source, found);
        return module.exports;
      } catch (error) { modules.delete(found); delete moduleCache[found]; throw error; }
    }
    return loadSdk(name);
  }
  const nodeCrypto = core.crypto;
  const webcryptoState = {
    subtle: nodeCrypto.webcrypto?.subtle,
    getRandomValues: typeof nodeCrypto.webcrypto?.getRandomValues === 'function'
      ? nodeCrypto.webcrypto.getRandomValues.bind(nodeCrypto.webcrypto) : undefined,
    randomUUID: typeof nodeCrypto.webcrypto?.randomUUID === 'function'
      ? nodeCrypto.webcrypto.randomUUID.bind(nodeCrypto.webcrypto) : undefined,
  };
  const cryptoComposite = new Proxy({}, {
    get(target, prop, receiver) {
      if (Object.hasOwn(target, prop)) return Reflect.get(target, prop, receiver);
      if (prop in rawCryptoJS) return rawCryptoJS[prop];
      if (prop === 'subtle' || prop === 'getRandomValues' || prop === 'randomUUID')
        return webcryptoState[prop] ?? nodeCrypto[prop];
      if (prop in nodeCrypto) return nodeCrypto[prop];
      return undefined;
    },
    set(target, prop, value) { target[prop] = value; return true; },
    has(target, prop) {
      return prop in target || prop in rawCryptoJS || prop in nodeCrypto ||
        (prop in webcryptoState && webcryptoState[prop] !== undefined);
    },
    ownKeys(target) {
      return [...new Set([...Reflect.ownKeys(target), ...Reflect.ownKeys(rawCryptoJS),
        ...Reflect.ownKeys(nodeCrypto), ...Object.keys(webcryptoState)
          .filter(name => webcryptoState[name] !== undefined)])];
    },
    getOwnPropertyDescriptor(target, prop) {
      return Reflect.getOwnPropertyDescriptor(target, prop) ?? (this.has(target, prop) ? {
        configurable: true, enumerable: true, writable: true,
        value: Reflect.get(this, 'get')(target, prop, cryptoComposite),
      } : undefined);
    },
  });
  rawCryptoJS = loadSdk('crypto-js');
  if (typeof rawCryptoJS.md5 !== 'function') {
    rawCryptoJS.md5 = rawCryptoJS.MD5;
    rawCryptoJS.sha1 = rawCryptoJS.SHA1;
    rawCryptoJS.sha256 = rawCryptoJS.SHA256;
  }
  sandbox.CryptoJS = rawCryptoJS;
  core.crypto = cryptoComposite;
  Object.defineProperty(sandbox, 'crypto', {
    configurable: true, enumerable: true,
    get() { return cryptoComposite; },
    set(value) {
      if (value && typeof value === 'object') {
        if (!webcryptoState.subtle && value.subtle) webcryptoState.subtle = value.subtle;
        if (!webcryptoState.getRandomValues && typeof value.getRandomValues === 'function')
          webcryptoState.getRandomValues = value.getRandomValues.bind(value);
        if (!webcryptoState.randomUUID && typeof value.randomUUID === 'function')
          webcryptoState.randomUUID = value.randomUUID.bind(value);
      }
    },
  });
  process.getBuiltinModule = name => requireModule(name);
  sandbox.catServerFactory=(handler,options)=>requireModule('http').createServer(options||{},handler);
  sandbox.require=createScopedRequire('/source.js');
  let stop,bootApplications=[];
  const bootRoutePaths=new Map(),applicationRoutes=new WeakMap(),bootSources=new Set();
  const bootPatternRoutes=[];
  const httpMethods=['POST','GET','PUT','PATCH','DELETE','HEAD','OPTIONS'];
  const actionName=value=>typeof value==='string'&&/^[A-Za-z][\w-]{0,63}$/.test(value);
  const blockedAction=value=>['config','full-config','website'].includes(value);
  const standardCatActions=site=>[
    'init','home','homeVod','category','detail','play',
    ...(site?.searchable===0||site?.searchable===false?[]:['search']),
    'proxy','action',
  ];
  const recordRoute=(routes,path,methods)=>{
    if(typeof path!=='string'||!path.startsWith('/')||path.startsWith('//')||
      path.includes('\\')||path.includes('$'+'{'))return;
    const clean=path.split(/[?#]/,1)[0].replace(/\/+$/,'')||'/';
    const known=routes.get(clean)||new Set();
    for(const method of [].concat(methods??[])){
      const value=String(method).toUpperCase();
      if(httpMethods.includes(value))known.add(value);
    }
    // An empty set records a path without inventing a registered method.
    if(known.size||methods===undefined)routes.set(clean,known);
  };
  captureBootSource=source=>{
    if(booting&&typeof source==='string')bootSources.add(source);
  };
  const sourceRoutes=()=>{
    if(!bootSources.size)return;
    const parser=loadSdk('acorn').parse;
    for(const text of bootSources){
      const {paths,patterns}=discoverSourceRoutes(text,parser);
      for(const [path,method]of paths)recordRoute(bootRoutePaths,path,method);
      for(const pattern of patterns)bootPatternRoutes.push({...pattern,
        regex:new RegExp(pattern.source,pattern.flags)});
    }
    bootSources.clear();
  };
  const routeAction=(path,base)=>{
    const segments=path.split('/'),prefix=base.split('/');
    if(segments.length!==prefix.length+1)return null;
    try{
      if(!prefix.every((part,index)=>/^:[A-Za-z_$][\w$]*$/.test(segments[index])
        ?part.length>0:decodeURIComponent(part)===decodeURIComponent(segments[index])))return null;
      return decodeURIComponent(segments[segments.length-1]);
    }catch{return null;}
  };
  const functionText=fn=>{try{return typeof fn==='function'?Function.prototype.toString.call(fn):'';}catch{return'';}};
  const routeApplication=value=>{
    if(!value||node.services.listeners.has(value)||!['object','function'].includes(typeof value))return false;
    try{return typeof value.hasRoute==='function';}catch{return false;}
  };
  const fillConfigDefaults=config=>{
    if(!config||typeof config!=='object'||Array.isArray(config))return;
    for(const key of ['baidu','quark','uc','y115','pan123ziyuan','bili','wuming','ali','tgsou',
      'tgchannel','pans','sites','muou','leijing','wogg','livetovod','server']){
      const value=config[key];
      if(!value||typeof value!=='object'||Array.isArray(value))config[key]={};
    }
    if(typeof config.baidu.cookie!=='string')config.baidu.cookie='';
    if(!Array.isArray(config.pans.list))config.pans.list=[];
    if(!Array.isArray(config.sites.list))config.sites.list=[];
    if(!Array.isArray(config.color))config.color=[];
    if(typeof config.server.url!=='string')config.server.url='';
    if(typeof config.server.authorization!=='string')config.server.authorization='';
  };
  const ensureConfigDefaults=server=>{
    if(!server||!['object','function'].includes(typeof server))return;
    if(!server.config||typeof server.config!=='object'||Array.isArray(server.config))server.config={};
    fillConfigDefaults(server.config);
  };
  const patchBodyShape=server=>{
    if(!server||bodyPatched.has(server)||typeof server.addHook!=='function')return;
    bodyPatched.add(server);
    try{server.addHook('preValidation',async request=>{
      if(!request||['GET','HEAD','OPTIONS'].includes(String(request.method||'').toUpperCase()))return;
      let body=request.body;
      if(body==null){request.body={data:{}};return;}
      if(Buffer.isBuffer(body)||body instanceof Uint8Array)body=Buffer.from(body).toString('utf8');
      if(typeof body==='string'){
        const trimmed=body.trim();
        if(!trimmed){request.body={data:{}};return;}
        if((trimmed.startsWith('{')&&trimmed.endsWith('}'))||
          (trimmed.startsWith('[')&&trimmed.endsWith(']'))){
          try{body=parse(trimmed);}catch{body=trimmed;}
        }
        if(typeof body==='string'&&body.includes('=')){
          const plain={};
          for(const[key,value]of new URLSearchParams(body))plain[key]=value;
          const cookie=plain.cookie??plain['data[cookie]']??plain['data.cookie']??
            plain['data%5Bcookie%5D'];
          request.body=Object.assign({},plain,{data:cookie===undefined?plain:Object.assign({},plain,
            {cookie})});
          return;
        }
        if(typeof body==='string'){request.body={data:{cookie:body}};return;}
      }
      if(!body||typeof body!=='object'||Array.isArray(body)){request.body={data:{}};return;}
      if(body.data==null){request.body=Object.assign({},body,{data:body});return;}
      if(typeof body.data!=='object'||Array.isArray(body.data))
        request.body=Object.assign({},body,{data:Object.assign({},body)});
    });}catch{}
  };
  const guardUcDbPush=server=>{
    const db=server?.db;
    if(!db||dbPatched.has(db)||typeof db.push!=='function'||typeof db.getData!=='function')return;
    dbPatched.add(db);
    const push=db.push.bind(db);
    db.push=async(...args)=>{
      const path=args[0],value=args[1];
      if(typeof path==='string'&&/^\/uc\/[0-9a-f]{32}$/i.test(path)&&value===''){
        try{const current=await db.getData(path);if(typeof current==='string'&&current.trim())return current;}catch{}
      }
      if(path==='/uc'&&value&&typeof value==='object'&&!Array.isArray(value)){
        let merged;
        for(const key of Object.keys(value)){
          if(!/^[0-9a-f]{32}$/i.test(key)||value[key]!=='')continue;
          try{
            const current=await db.getData('/uc/'+key);
            if(typeof current==='string'&&current.trim()){
              merged??={...value};merged[key]=current;
            }
          }catch{}
        }
        if(merged)args[1]=merged;
      }
      return push(...args);
    };
  };
  const serverLike=value=>{
    if(!value||!['object','function'].includes(typeof value))return false;
    const has=name=>typeof value[name]==='function';
    return (has('route')||has('register'))&&has('addHook')&&has('listen')||
      has('route')&&has('post')&&has('get')||
      has('address')&&value.server&&typeof value.server==='object'&&has('listen')||
      value.config&&typeof value.config==='object'&&value.db&&typeof value.db==='object'&&has('route');
  };
  const serverCandidates=before=>{
    const candidates=new Set(bootApplications);
    for(const name of ['xn','un','fn','srv','server','app','fastify']){
      try{candidates.add(sandbox[name]);}catch{}
    }
    for(const name of Object.getOwnPropertyNames(sandbox)){
      if(before?.has(name))continue;
      const descriptor=Object.getOwnPropertyDescriptor(sandbox,name);
      if(descriptor&&own.call(descriptor,'value'))candidates.add(descriptor.value);
    }
    return [...candidates].filter(serverLike);
  };
  const patchServerRequests=before=>{
    for(const candidate of serverCandidates(before))patchBodyShape(candidate);
  };
  const applyServerCompat=before=>{
    for(const candidate of serverCandidates(before)){
      patchBodyShape(candidate);ensureConfigDefaults(candidate);guardUcDbPush(candidate);
    }
  };
  const addApplication=(application,observe=false)=>{
    if(!routeApplication(application))return;
    if(!bootApplications.includes(application))bootApplications.push(application);
    patchBodyShape(application);
    if(!observe||applicationRoutes.has(application)||typeof application.addHook!=='function'||
      !node.services.listeners.has(application.server))return;
    const routes=new Map(),server=application.server;
    const entry={routes,listening:null};
    entry.listening=server.meowStarted&&server.listening?Promise.resolve():new Promise((resolve,reject)=>{
      const finish=error=>{
        server.off('listening',listened);server.off('error',failed);
        error?reject(error):resolve();
      };
      const listened=()=>finish(),failed=error=>finish(error);
      server.once('listening',listened);server.once('error',failed);
    });
    entry.listening.catch(()=>{});
    applicationRoutes.set(application,entry);
    application.addHook('onRoute',route=>{
      if(booting)recordRoute(routes,route.url||route.path,route.method);
    });
    application.addHook('onRequest',(request,_reply,done)=>{
      // This is the script's own local-service credential, never a host token.
      // Only requests already admitted by ScriptServices reach this hook.
      if(typeof application.internalAuthSecret==='string'&&application.internalAuthSecret)
        request.headers={...request.headers,'x-internal-auth':application.internalAuthSecret};
      done();
    });
    application.addHook('onError',(_request,_reply,error,done)=>{
      try{session.diagnose(error);}catch{}
      done();
    });
  };
  core.diagnostics_channel.subscribe('fastify.initialization',value=>{
    if(booting)addApplication(value?.fastify,true);
  });
  const deriveCompatStartConfig=async(sourceUrl,explicitConfig)=>{
    const out={
      sites:{list:[]},pans:{list:[]},color:[],...(explicitConfig||{}),
    };
    if(typeof sourceUrl!=='string'||!sourceUrl.trim()||out.server?.url)return out;
    try{
      const target=new URL(sourceUrl.trim());
      target.pathname=/\.(?:m?js|cjs)$/i.test(target.pathname)
        ?target.pathname.replace(/\.(?:m?js|cjs)$/i,'.config.js')
        :target.pathname.replace(/\/$/,'')+'.config.js';
      target.search='';target.hash='';
      const headers={};
      if(target.username){
        headers.authorization='Basic '+Buffer.from(`${decodeURIComponent(target.username)}:${decodeURIComponent(target.password)}`).toString('base64');
        target.username='';target.password='';
      }
      const controller=new AbortController();
      const timeout=setTimeout(()=>controller.abort(),5000);
      const abort=()=>controller.abort(session.root.signal.reason);
      const abortScope=session.root.add(()=>{
        clearTimeout(timeout);
        controller.abort(session.root.signal.reason);
      });
      try{
        const response=await sandbox.fetch(target.href,{method:'GET',headers,signal:controller.signal});
        if(response.status<200||response.status>=300)return out;
        const text=await response.text();
        let config;
        try{config=parse(text);}catch{
          const module={exports:{}};
          vm.runInNewContext(text,{module,exports:module.exports},
            {timeout:1500,filename:'remote.index.config.js'});
          config=module.exports?.default&&typeof module.exports.default==='object'
            ?module.exports.default:module.exports;
        }
        if(config?.server&&typeof config.server.url==='string'&&config.server.url.trim()){
          const server={url:config.server.url.trim(),authorization:
            typeof config.server.authorization==='string'?config.server.authorization.trim():''};
          out.server=server;
          out.config={...(out.config&&typeof out.config==='object'?out.config:{}),server};
        }
      }finally{
        clearTimeout(timeout);abortScope();
      }
    }catch{}
    return out;
  };
  const isStopLikeName=name=>/^(?:stop|close|dispose|destroy|shutdown|teardown)$/i.test(String(name||'').trim());
  const isLegacyStartName=name=>/^(?:ndr|start|main|run|bootstrap|init|wpr)$/i.test(String(name||'').trim());
  const hasListeningServer=()=>Boolean(node.services.main?.meowStarted&&node.services.main.listening)||
    [...node.services.listeners].some(server=>server.meowStarted&&server.listening);
  const waitForListening=async timeoutMs=>{
    for(const application of bootApplications){
      try{Promise.resolve(application.ready?.()).catch(()=>{});}catch{}
    }
    if(hasListeningServer())return true;
    if(session.root.signal.aborted)return false;
    let timer;
    try{
      await session.root.race(Promise.race([node.services.started.promise,
        new Promise(resolve=>{timer=setTimeout(resolve,timeoutMs);})]));
      return hasListeningServer();
    }finally{clearTimeout(timer);}
  };
  const startupSignals=text=>{
    const factory=/\bcatServerFactory\b/.test(text);
    const listen=/(?:\.listen|\[\s*["']listen["']\s*\])\s*\(/.test(text);
    const register=/(?:\.register|\[\s*["']register["']\s*\])\s*\(/.test(text);
    const port=/process\.env\.(?:PORT|DEV_HTTP_PORT|HTTP_PORT)|process\.env\[\s*["'](?:PORT|DEV_HTTP_PORT|HTTP_PORT)["']\s*\]/.test(text);
    const bridge=/\bmessageToDart\b/.test(text),dartPort=/\bcatDartServerPort\b/.test(text);
    return {strong:factory||listen&&(register||port),
      score:(factory?24:0)+(listen?12:0)+(register?8:0)+(port?6:0)+(dartPort?2:0)+(bridge?1:0)};
  };
  const stopSignals=text=>{
    const close=/(?:\.(?:close|destroy)|\[\s*["'](?:close|destroy)["']\s*\])\s*\(/.test(text);
    if(!close&&!/closeAllConnections|\.stop\s*=\s*(?:!0|true)/.test(text))return 0;
    return (close?12:0)+(/closeAllConnections/.test(text)?8:0)+
      (/\.stop\s*=\s*(?:!0|true)/.test(text)?8:0)+(/=\s*null\b/.test(text)?2:0)+
      (/(?:clearTimeout|clearInterval)\s*\(/.test(text)?1:0);
  };
  const linkedStartup=(text,resolve,lookup)=>{
    try{
      const acorn=loadSdk('acorn');
      const target=startupWrapperTarget(acorn.parseExpressionAt(text,0,{ecmaVersion:'latest'}));
      if(!target)return false;
      if(typeof resolve==='function'){
        const fn=resolve(target);
        if(typeof fn==='function')return startupSignals(functionText(fn)).strong;
      }
      return lookup(target);
    }catch{return false;}
  };
  return {
    describe(sites){
      booting=false;
      const result=sites.map(([key,site])=>{
        const target=new URL(site.api),base=target.pathname.replace(/\/$/,'');
        const port=Number(target.port||(target.protocol==='https:'?443:80));
        const application=bootApplications.find(app=>{
          try{return applicationRoutes.has(app)&&app.server.address()?.port===port;}catch{return false;}
        });
        if(!application)sourceRoutes();
        const routes=application?applicationRoutes.get(application).routes:bootRoutePaths;
        const methods={};
        for(const [path,available]of routes){
          const action=routeAction(path,base);
          if(!actionName(action)||blockedAction(action))continue;
          methods[action]=httpMethods.find(method=>available.has(method)||method===methods[action]);
        }
        if(!application)for(const pattern of bootPatternRoutes)
          for(const action of pattern.actions)
            if(actionName(action)&&!blockedAction(action)&&pattern.regex.test(base+'/'+action)&&
              !Object.hasOwn(methods,action))methods[action]=undefined;
        const discoveredActions=Object.keys(methods);
        const declared=Array.isArray(site.actions)&&site.actions.length>0&&site.actions.every(actionName);
        const exactFrameworkRoutes=Boolean(application)&&discoveredActions.length>0;
        let actions=declared?[...new Set(site.actions)]:exactFrameworkRoutes?discoveredActions:
          [...new Set([...discoveredActions,...standardCatActions(site)])];
        if (!declared && (site?.searchable === 0 || site?.searchable === false)) actions = actions.filter(action => action !== 'search');
        const discovery=declared?'declared':exactFrameworkRoutes?'registered-routes':
          discoveredActions.length?'source-routes':'opaque-http';
        return [key,{actions,methods:Object.fromEntries(actions.filter(action=>Boolean(methods[action]))
          .map(action=>[action,methods[action]])),discovery}];
      });
      bootSources.clear();bootRoutePaths.clear();bootPatternRoutes.length=0;
      for(const app of bootApplications)applicationRoutes.get(app)?.routes.clear();
      return result;
    },
    async boot(source,options){
      try {
        booting=true;
        bootRoutePaths.clear();
        bootSources.clear();bootPatternRoutes.length=0;
        captureBootSource(source);
        Object.assign(process.env,options.env);
        const module=new Module('/source.js');
        modules.set('/source.js',module); moduleCache['/source.js'] = module;
        Object.assign(sandbox,{module,exports:module.exports,__filename:'/source.js',__dirname:'/',
          catDartServerPort:()=>0,messageToDart:async()=>null});
        const before=new Set(Object.getOwnPropertyNames(sandbox));
        const value=evaluate(source+'\n;({exports:module.exports,start:typeof start==="function"?start:null,stop:typeof stop==="function"?stop:null,resolve(name){try{return eval(name)}catch{return null}}})');
        const addedValues=()=>{
          const descriptors=Object.getOwnPropertyDescriptors(sandbox);
          return Object.entries(descriptors).filter(([key,descriptor])=>!before.has(key)&&
            own.call(descriptor,'value')).map(([key,descriptor],order)=>({key,value:descriptor.value,order}));
        };
        for(const {value:addedValue}of addedValues())addApplication(addedValue,true);
        const topLevelAlreadyListening=await waitForListening(250);
        const addedDescriptors=Object.getOwnPropertyDescriptors(sandbox);
        const added=Object.entries(addedDescriptors).filter(([key,descriptor])=>!before.has(key)&&
          own.call(descriptor,'value')&&typeof descriptor.value==='function').map(([key,descriptor],order)=>{
            const fn=descriptor.value,text=functionText(fn);
            return {key,fn,text,order};
          });
        const ranked=added.map(meta=>({...meta,...startupSignals(meta.text)}))
          .filter(meta=>meta.strong).sort((left,right)=>right.score-left.score||left.order-right.order);
        const exported=typeof value.exports==='function'?value.exports:null;
        const ordered=added.filter(meta=>meta.fn!==exported).sort((left,right)=>left.order-right.order);
        const directActions=value.exports&&['object','function'].includes(typeof value.exports)
          ?Object.entries(Object.getOwnPropertyDescriptors(value.exports))
            .filter(([key,descriptor])=>actionName(key)&&!blockedAction(key)&&
              !['start','stop'].includes(key)&&own.call(descriptor,'value')&&
              typeof descriptor.value==='function').map(([key])=>key):[];
        const explicit=[value.exports?.start,value.start,exported]
          .filter(fn=>typeof fn==='function');
        const candidates=[],seenCandidates=new Set();
        const pushCandidate=fn=>{
          if(typeof fn!=='function'||isStopLikeName(fn.name)||seenCandidates.has(fn))return;
          seenCandidates.add(fn);
          candidates.push(added.find(meta=>meta.fn===fn)||
            {key:fn.name||'',fn,text:functionText(fn),order:-1});
        };
        for(const fn of explicit)pushCandidate(fn);
        for(const name of ['Ndr','start','main','run','bootstrap','init','wpr']){
          try{pushCandidate(sandbox[name]);}catch{}
          try{pushCandidate(value.exports?.[name]);}catch{}
        }
        for(const meta of ranked){
          const wrapper=added.find(candidate=>candidate.fn!==meta.fn&&candidate.text.includes(meta.fn.name+'('));
          if(wrapper)pushCandidate(wrapper.fn);
          pushCandidate(meta.fn);
        }
        if(!candidates.length&&!directActions.length){
          const lookup=createLocalStartupLookup(source,loadSdk('acorn'),
            text=>startupSignals(text).strong,startupWrapperTarget);
          for(const meta of ordered)if(linkedStartup(meta.text,value.resolve,lookup))pushCandidate(meta.fn);
        }
        if(!candidates.length&&!directActions.length){
          for(const meta of added.filter(item=>!ranked.some(value=>value.fn===item.fn))
            .sort((left,right)=>left.order-right.order)){
            if(isLegacyStartName(meta.key)||meta.fn.length>=1||
              /\b(?:DEV_HTTP_PORT|HTTP_PORT|PORT|messageToDart|JsonDB)\b|db\.json/.test(meta.text))
              pushCandidate(meta.fn);
          }
          for(const meta of added.sort((left,right)=>left.order-right.order))pushCandidate(meta.fn);
        }
        let selected=candidates[0];
        stop=[value.exports?.stop,value.stop].find(fn=>typeof fn==='function');
        let result,bootConfig;
        const directActionSet=new Set(directActions);
        let started=topLevelAlreadyListening,primaryError;
        if(!topLevelAlreadyListening&&candidates.length){
          bootConfig=await deriveCompatStartConfig(options.sourceUrl,options.config);
          for(const candidate of candidates.slice(0,12)){
            try{
              patchServerRequests(before);
              const returned=await candidate.fn(bootConfig);
              addApplication(returned,true);addApplication(module.exports,true);patchServerRequests(before);
              if(await waitForListening(7000)){selected=candidate;started=true;break;}
            }catch(error){
              if(primaryError)session.diagnose(error,session.root);
              else primaryError=error;
              addApplication(module.exports,true);patchServerRequests(before);
              if(hasListeningServer()||await waitForListening(250)){
                session.diagnose(error,session.root);
                selected=candidate;started=true;break;
              }
            }
          }
        }else if(hasListeningServer())started=true;
        if(!started&&directActions.length){
          const spider=value.exports,server=sandbox.catServerFactory(async(req,res)=>{
            try {
              const url=new URL(req.url,'http://127.0.0.1'),action=url.pathname.split('/').pop();
              if(url.pathname==='/config'||url.pathname==='/full-config'){
                res.setHeader('content-type','application/json');
                res.end(stringify({video:{sites:[{key:'default',name:options.name||'Cat',api:'/api/default',
                  actions:directActions} ]}}));return;
              }
              const chunks=[];for await(const chunk of req)chunks.push(Buffer.from(chunk));
              const body=chunks.length?parse(Buffer.concat(chunks).toString()):Object.fromEntries(url.searchParams);
              const positions={init:[body.cfg??body.ext??options.config,body.extend],home:[body.filter],
                homeVod:[],homeVideo:[],
                category:[body.id??body.tid,body.page??body.pg,body.filter,body.filters??body.extend],
                search:[body.wd,body.quick,body.page??body.pg],
                detail:[Object.hasOwn(body,'id')?body.id:body.ids],
                play:[body.flag,body.id,body.flags],
                proxy:[body.segments??body.path??body,body.headers??{}]};
              if(!directActionSet.has(action)){res.statusCode=404;res.end();return;}
              const answer=await spider[action](...(positions[action]||[body]));
              res.setHeader('content-type','application/json');res.end(typeof answer==='string'?answer:stringify(answer));
            }catch(error){
              try{session.diagnose(error);}catch{}
              res.statusCode=500;res.end(stringify({error:{code:error.code||'SCRIPT_EXCEPTION'}}));
            }
          });
          result=new Promise(resolve=>server.listen(Number(process.env.PORT),'127.0.0.1',resolve));
          await result;
          started=true;
        }else if(!started)throw primaryError??nodeError('SCRIPT_PROTOCOL_ERROR');
        stop=[value.exports?.stop,value.stop].find(fn=>typeof fn==='function');
        const anchor=selected&&ranked.find(meta=>meta.fn!==selected.fn&&meta.fn.name&&
          selected.text.includes(meta.fn.name+'('))||selected;
        if(!stop&&anchor){
          stop=added.filter(meta=>meta.fn!==selected?.fn).map(meta=>{
            let score=stopSignals(meta.text);
            if(!score)return {...meta,score:0};
            if(anchor.order>=0){
              const distance=Math.abs(meta.order-anchor.order);
              score+=(meta.order>=anchor.order?4:0)+(distance<=1?16:distance<=4?10:distance<=16?4:0);
            }
            return {...meta,score};
          }).filter(meta=>meta.score>0).sort((left,right)=>right.score-left.score||left.order-right.order)[0]?.fn;
        }
        fillConfigDefaults(bootConfig);
        applyServerCompat(before);
        await Promise.resolve(result).then(async value=>{
          addApplication(value);addApplication(module.exports);
          const descriptors=Object.getOwnPropertyDescriptors(sandbox);
          for(const [key,descriptor] of Object.entries(descriptors)){
            if(before.has(key)||!own.call(descriptor,'value'))continue;
            addApplication(descriptor.value);
          }
          const readyApps=bootApplications.filter(app=>applicationRoutes.has(app)&&
            typeof app.ready==='function');
          const readyResults=await Promise.allSettled(readyApps.map(app=>app.ready()));
          const configured=readyApps.filter((_,index)=>readyResults[index].status==='fulfilled')
            .map(app=>applicationRoutes.get(app)).filter(entry=>
            entry&&(entry.routes.has('/full-config')||entry.routes.has('/config')));
          const rejectedReady=readyResults.filter(item=>item.status==='rejected');
          if(!configured.length&&!hasListeningServer()&&rejectedReady.length)
            throw rejectedReady[0].reason;
          for(const item of rejectedReady)session.diagnose(item.reason,session.root);
          if(configured.length)await Promise.any(configured.map(entry=>entry.listening));
        });
        session.ready.resolve();
      } catch(error) {
        booting=false;
        session.diagnose(error, session.root);
        throw error;
      }
    },
    async stop(){
      if (typeof stop === 'function') await stop();
    },
    close(){
      modules.clear(); for (const key of Object.keys(moduleCache)) delete moduleCache[key];
      bootSources.clear(); bootApplications.length = 0;
      stop = null;
      for (const key of Object.keys(sandbox)) delete sandbox[key];
    },
  };
}
