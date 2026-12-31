// Reader behavior reference: meowfilm-server 934a03e5aeda7edbcef0cfb037734fed93bfe881.
// The Node owner provides JSON, cancellation and a real execution deadline.
(() => {
  'use strict';

  const runWithDeadline = typeof globalThis.__meowRunWithDeadline === 'function'
    ? globalThis.__meowRunWithDeadline : null;
  delete globalThis.__meowRunWithDeadline;
  const regexCache = new Map();
  const MAX_REGEX_CACHE = 256;
  function compiledRegex(source) {
    const cached = regexCache.get(source);
    if (cached) {
      cached.lastIndex = 0;
      return cached;
    }
    let compiled;
    try { compiled = new RegExp(source, 'g'); }
    catch (error) {
      if (error instanceof SyntaxError) throw fault('Invalid regex', 'INVALID_RULE');
      throw error;
    }
    if (regexCache.size >= MAX_REGEX_CACHE) {
      regexCache.delete(regexCache.keys().next().value);
    }
    regexCache.set(source, compiled);
    return compiled;
  }

  const text = value => typeof value === 'string' ? value : '';
  const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
  const fault = (message, code = 'INVALID_ARGUMENT') => Object.assign(new Error(message), { code });
  const fold = value => text(value).normalize('NFKC').trim().toLowerCase()
    .replace(/[\s\u3000·•《》<>〈〉「」『』【】[\]（）()_\-—–:：,，.。!！?？]+/g, '');
  const bookName = book => text(book.name || book.title || book.bookName);
  const normalizedName = value => fold(value)
    .replace(/(?:(?:最新章节|全文阅读|免费阅读|无弹窗|章节目录))+$/g, '');
  const normalizedAuthor = value => {
    const author = fold(text(value).replace(/^作者[:：\s]*/, '').replace(/[著作]$/g, ''));
    return /^(未知|佚名|无|匿名|null|undefined)$/i.test(author) ? '' : author;
  };
  const sourceIdentity = book => text(book.installationId || book.sourceKey || book.origin || book.bookSourceUrl);
  const sourceBook = book => text(book.bookUrl || book.url);
  const sourceKey = book => {
    const source = sourceIdentity(book), url = sourceBook(book);
    return source && url ? JSON.stringify([source, url]) : '';
  };

  function identity(book) {
    if (!object(book)) throw fault('INVALID_BOOK');
    const name = normalizedName(bookName(book)), author = normalizedAuthor(book.author);
    return {
      name, author,
      key: name && author ? JSON.stringify(['book', name, author])
        : sourceKey(book) ? JSON.stringify(['source', sourceIdentity(book), sourceBook(book)]) : '',
    };
  }

  function flattenUniqueBooks(books) {
    if (!Array.isArray(books)) throw fault('INVALID_BOOKS');
    const members = [], positions = new Map();
    let invalid = false;
    for (const entry of books) {
      if (!object(entry)) { invalid = true; continue; }
      const list = Array.isArray(entry.candidates) ? entry.candidates : [entry];
      for (const book of list) {
        if (!object(book)) { invalid = true; continue; }
        const key = sourceKey(book);
        if (key && positions.has(key)) {
          const position = positions.get(key);
          const previous = members[position];
          members[position] = { ...previous, ...book,
            author: normalizedAuthor(book.author) ? book.author : previous.author,
          };
        } else {
          if (key) positions.set(key, members.length);
          members.push({ ...book });
        }
      }
    }
    if (invalid && !members.length) throw fault('INVALID_BOOK');
    return members;
  }

  function merge(books) {
    const members = flattenUniqueBooks(books);
    const groups = new Map();
    for (let index = 0; index < members.length; index++) {
      const book = members[index], normalized = identity(book);
      // Missing identity cannot collapse unrelated results. It is not a
      // persistent book ID; the native library owns that separate identity.
      const key = normalized.key || JSON.stringify(['unidentified', index]);
      if (!groups.has(key)) groups.set(key, []);
      groups.get(key).push(book);
    }
    return { books: [...groups].map(([groupKey, candidates]) => ({
      ...candidates[0], groupKey, candidates,
    })) };
  }

  function sourceCandidates(books, target) {
    if (!Array.isArray(books)) throw fault('INVALID_BOOKS');
    const targetIdentity = identity(target);
    const targetSource = sourceKey(target);
    const members = flattenUniqueBooks(books);
    const candidates = [];
    if (targetIdentity.name) {
      for (const book of members) {
        const candidateIdentity = identity(book);
        if (candidateIdentity.name !== targetIdentity.name) continue;
        const missingAuthor = !targetIdentity.author || !candidateIdentity.author;
        if (!missingAuthor && candidateIdentity.author !== targetIdentity.author) continue;
        const candidateSource = sourceKey(book);
        candidates.push({
          book,
          identity: candidateIdentity,
          sameBook: true,
          needsConfirmation: missingAuthor,
          sameSource: Boolean(targetSource && candidateSource && candidateSource === targetSource),
        });
      }
    }
    return { targetIdentity, candidates };
  }

  const chineseDigits = Object.freeze({
    '零': 0, '〇': 0, '一': 1, '二': 2, '两': 2, '三': 3, '四': 4,
    '五': 5, '六': 6, '七': 7, '八': 8, '九': 9,
  });
  const chineseUnits = Object.freeze({ '十': 10, '百': 100, '千': 1000 });
  function chapterNumber(value) {
    if (/^\d+$/.test(value)) return String(Number(value));
    if (![...value].some(character => '十百千万'.includes(character))) {
      return String(Number([...value].map(character => chineseDigits[character]).join('')));
    }
    let total = 0, section = 0, digit = 0;
    for (const character of value) {
      if (Object.hasOwn(chineseDigits, character)) digit = chineseDigits[character];
      else if (character === '万') {
        total += (section + digit || 1) * 10000;
        section = 0; digit = 0;
      } else {
        section += (digit || 1) * chineseUnits[character];
        digit = 0;
      }
    }
    return String(total + section + digit);
  }
  function chapterName(value) {
    return fold(value).replace(
      /^第([零〇一二两三四五六七八九十百千万\d]+)[章回节]/,
      (_match, number) => `第${chapterNumber(number)}章`,
    );
  }

  function matchChapter(chapters, anchor) {
    if (!Array.isArray(chapters) || !object(anchor)) throw fault('INVALID_CHAPTERS');
    if (chapters.length && !chapters.some(chapter => object(chapter) &&
        (chapter.isVolume || text(chapter.chapterUrl || chapter.url) ||
          text(chapter.name || chapter.title)))) throw fault('INVALID_CHAPTER');
    const url = text(anchor.chapterUrl), title = chapterName(anchor.chapterTitle);
    const select = predicate => chapters.reduce((indices, chapter, index) => {
      if (object(chapter) && !chapter.isVolume && predicate(chapter)) indices.push(index);
      return indices;
    }, []);
    if (url) {
      const matches = select(chapter => text(chapter.chapterUrl || chapter.url) === url);
      if (matches.length === 1) return { index: matches[0], requiresSelection: false };
    }
    if (title) {
      const matches = select(chapter => chapterName(chapter.name || chapter.title) === title);
      if (matches.length === 1) return { index: matches[0], requiresSelection: false };
    }
    return { index: null, requiresSelection: true };
  }

  function inScope(scope, book, source) {
    const entries = text(scope).split(/[,，;；\r\n]+/).map(value => value.trim()).filter(Boolean);
    if (!entries.length) return false;
    const name = normalizedName(bookName(book));
    const url = text(source.sourceUrl || source.bookSourceUrl);
    return entries.some(entry => entry === url || Boolean(name && normalizedName(entry) === name));
  }

  function transform(input) {
    const book = input.book || {}, source = input.source || {};
    if (typeof input.title !== 'string' || !Array.isArray(input.blocks) || !Array.isArray(input.rules)) throw fault('INVALID_CHAPTER');
    let title = input.title, blocks = input.blocks.slice();
    const ordered = input.rules.map((rule, index) => ({ rule, index })).filter(({ rule }) => object(rule) && rule.isEnabled !== false)
      .sort((left, right) => (left.rule.order ?? 0) - (right.rule.order ?? 0) || left.index - right.index);
    for (const { rule } of ordered) {
      if ((rule.scopeTitle !== undefined && typeof rule.scopeTitle !== 'boolean') ||
          (rule.scopeContent !== undefined && typeof rule.scopeContent !== 'boolean') ||
          (rule.scope !== undefined && typeof rule.scope !== 'string') ||
          (rule.excludeScope !== undefined && typeof rule.excludeScope !== 'string')) continue;
      const scope = rule.scope ?? '', excludeScope = rule.excludeScope ?? '';
      if (scope.trim() && !inScope(scope, book, source)) continue;
      if (inScope(excludeScope, book, source)) continue;
      const content = rule.scopeContent !== false && blocks.some(block => block?.type === 'text');
      if (rule.scopeTitle !== true && !content) continue;
      const started = Date.now(), budget = rule.timeoutMillisecond ?? rule.timeoutMs ?? 3000;
      if (typeof rule.pattern !== 'string' || !rule.pattern ||
          rule.replacement !== undefined && typeof rule.replacement !== 'string' ||
          !Number.isSafeInteger(budget) || budget <= 0 || budget > 3_000) continue;
      const applyRule = () => {
        const pattern = rule.isRegex !== false ? compiledRegex(rule.pattern) : null;
        const replace = value => {
          if (Date.now() - started >= budget) throw fault('RULE_TIMEOUT', 'TIMEOUT');
          if (pattern) pattern.lastIndex = 0;
          const result = pattern ? value.replace(pattern, rule.replacement ?? '') : value.split(rule.pattern).join(rule.replacement ?? '');
          if (Date.now() - started >= budget) throw fault('RULE_TIMEOUT', 'TIMEOUT');
          return result;
        };
        if (rule.scopeTitle === true) title = replace(title);
        if (content) {
          const next = [];
          for (let index = 0; index < blocks.length;) {
            if (blocks[index]?.type !== 'text') { next.push(blocks[index++]); continue; }
            const run = [];
            while (index < blocks.length && blocks[index]?.type === 'text') {
              if (typeof blocks[index].text !== 'string') throw fault('INVALID_BLOCK');
              run.push(blocks[index++]);
            }
            const original = run.map(block => block.text).join('\n'), result = replace(original);
            if (result === original) next.push(...run); else next.push(...result.split('\n').map(value => ({ type: 'text', text: value })));
          }
          blocks = next;
        }
      };
      try { if (runWithDeadline) runWithDeadline(budget, applyRule); else applyRule(); }
      catch (error) { if (error?.code === 'INVALID_RULE') continue; throw error; }
    }
    const conversion = input.conversion ?? 'none';
    if (!['none', 'simplified', 'traditional'].includes(conversion)) throw fault('INVALID_CONVERSION');
    if (conversion !== 'none') {
      const map = conversion === 'traditional' ? simplifiedToTraditional : traditionalToSimplified;
      const convert = value => { if (typeof value !== 'string') throw fault('INVALID_BLOCK'); return [...value].map(character => map[character] || character).join(''); };
      const applyConversion = () => { title = convert(title); blocks = blocks.map(block => block?.type === 'text' ? { ...block, text: convert(block.text) } : block); };
      if (runWithDeadline) runWithDeadline(3000, applyConversion); else applyConversion();
    }
    return { title, blocks };
  }

  function prepareSearchRules(source) {
    if (!Array.isArray(source)) throw fault('INVALID_INPUT');
    return source.map((rule, index) => ({ rule, index })).filter(({ rule }) => object(rule) && rule.isEnabled !== false)
      .sort((a, b) => (a.rule.position ?? a.rule.order ?? 0) - (b.rule.position ?? b.rule.order ?? 0) || a.index - b.index);
  }
  function cleanSearch(input, prepared = null) {
    if (typeof input.text !== 'string' || !Array.isArray(input.rules)) throw fault('INVALID_INPUT');
    let result = input.text;
    const rules = prepared ?? prepareSearchRules(input.rules);
    for (const { rule } of rules) {
      const budget = rule.timeoutMillisecond ?? rule.timeoutMs ?? 3000;
      if (typeof rule.pattern !== 'string' || !rule.pattern || rule.replacement !== undefined && typeof rule.replacement !== 'string' ||
          !Number.isSafeInteger(budget) || budget <= 0 || budget > 3_000) continue;
      const started = Date.now();
      const apply = () => {
        const regex = rule.isRegex === false ? null : compiledRegex(rule.pattern);
        if (regex) regex.lastIndex = 0;
        result = regex ? result.replace(regex, rule.replacement ?? '')
          : result.split(rule.pattern).join(rule.replacement ?? '');
        if (Date.now() - started >= budget) throw fault('RULE_TIMEOUT', 'TIMEOUT');
      };
      try { if (runWithDeadline) runWithDeadline(budget, apply); else apply(); }
      catch (error) { if (error?.code === 'INVALID_RULE') continue; throw error; }
    }
    return { text: result.trim() };
  }

  function searchDisplay(input) {
    if (!Array.isArray(input.books) || !Array.isArray(input.sources) || !Array.isArray(input.cleanRules)) throw fault('INVALID_INPUT');
    const sourceOrder = new Map(input.sources.map((source, index) => [text(source.installationId || source.sourceKey || source.key || source.sourceUrl), index]));
    const cleanRules = prepareSearchRules(input.cleanRules);
    const queryText = text(input.query);
    const cleanedQuery = cleanSearch({ text: queryText, rules: input.cleanRules }, cleanRules).text;
    const toSimplified = value => [...text(value)].map(character => traditionalToSimplified[character] || character).join('');
    const normalizeRelevanceText = value => fold(toSimplified(value));
    const normalizeRelevanceTitle = value => normalizeRelevanceText(value)
      .replace(/(?:(?:最新章节|全文阅读|免费阅读|无弹窗|章节目录))+$/g, '');
    const normalizeRelevanceAuthor = value => {
      const author = toSimplified(value).replace(/^作者[:：\s]*/, '').replace(/[著作]$/g, '');
      const normalizedAuthor = fold(author);
      return /^(未知|佚名|无|匿名|null|undefined)$/i.test(normalizedAuthor) ? '' : normalizedAuthor;
    };
    const normalizedQuery = normalizeRelevanceTitle(cleanedQuery || queryText);
    const chapterBadge = book => {
      const chapter = text(book.latestChapterTitle || book.latestChapter || book.lastChapterTitle).trim();
      const normalized = chapter.replace(/[０-９]/g, c => String('０１２３４５６７８９'.indexOf(c)));
      const match = normalized.match(/(?:第\s*([0-9一二两三四五六七八九十百千万零〇]+)\s*([章话节回])|(?<!\d)([0-9]{1,5})\s*([章话节回]))/);
      if (match) {
        const token = match[1] ?? match[3], unit = match[2] ?? match[4];
        const number = chapterNumber(token);
        return !Number.isFinite(Number(number)) ? `第${token.replace(/\s+/g, '')}${unit}` : `第${number}${unit}`;
      }
      return chapter.length > 14 ? `${chapter.slice(0, 13)}…` : chapter;
    };
    const books = input.books.map(book => {
      const name = bookName(book);
      return { ...book, name: cleanSearch({ text: name, rules: input.cleanRules }, cleanRules).text };
    });
    const relevance = (book, authorText) => {
      const title = normalizeRelevanceTitle(bookName(book)), author = normalizeRelevanceAuthor(authorText);
      if (!normalizedQuery) return [0, 0, 0, 0];
      if (title === normalizedQuery) return [7, 0, 0, 0];
      const titleIndex = title.indexOf(normalizedQuery), titleLengthDiff = title.length - normalizedQuery.length;
      if (title.startsWith(normalizedQuery)) return [6, titleLengthDiff, 0, 0];
      if (titleIndex >= 0) return [5, titleIndex, titleLengthDiff, 0];
      if (author === normalizedQuery) return [4, 0, 0, 0];
      const authorIndex = author.indexOf(normalizedQuery);
      if (authorIndex >= 0) return [3, author.startsWith(normalizedQuery) ? 0 : 1, authorIndex, author.length - normalizedQuery.length];
      const queryCharacters = [...normalizedQuery];
      let cursor = 0, firstIndex = -1, lastIndex = -1;
      for (const [index, character] of [...title].entries()) {
        if (character !== queryCharacters[cursor]) continue;
        if (firstIndex < 0) firstIndex = index;
        lastIndex = index;
        cursor++;
        if (cursor === queryCharacters.length) break;
      }
      if (cursor === queryCharacters.length) return [2, lastIndex - firstIndex, titleLengthDiff, 0];
      const hitCount = [...new Set(queryCharacters)].filter(character => title.includes(character) || author.includes(character)).length;
      if (hitCount) return [1, -hitCount / normalizedQuery.length, title.length, 0];
      return [0, 0, 0, 0];
    };
    const compareText = (left, right) => left < right ? -1 : left > right ? 1 : 0;
    const compareCards = (left, right) => {
      const leftScore = relevance(left.book, left.author), rightScore = relevance(right.book, right.author);
      if (leftScore[0] !== rightScore[0]) return rightScore[0] - leftScore[0];
      for (let index = 1; index < leftScore.length; index++) {
        if (leftScore[index] !== rightScore[index]) return leftScore[index] - rightScore[index];
      }
      return compareText(left.t, right.t) || compareText(left.a, right.a) || compareText(left.displayKey, right.displayKey);
    };
    const groups = new Map();
    for (const [bookIndex, book] of books.entries()) {
      const key = identity(book).key || JSON.stringify(['unidentified', bookIndex]);
      if (!groups.has(key)) groups.set(key, []);
      groups.get(key).push(book);
    }
    const cards = [];
    const lockedPosters = { ...(input.previousPosters || {}) };
    for (const [groupKey, grouped] of groups) {
      const candidates = grouped.slice().sort((a, b) => (sourceOrder.get(sourceIdentity(a)) ?? Number.MAX_SAFE_INTEGER) - (sourceOrder.get(sourceIdentity(b)) ?? Number.MAX_SAFE_INTEGER));
      const primaryBook = candidates[0], displayKey = input.rawMode ? '' : groupKey;
      const posterBook = candidates.find(book => text(book.coverUrl || book.cover || book.poster));
      const poster = input.rawMode ? text(primaryBook.coverUrl || primaryBook.cover || primaryBook.poster)
        : text(lockedPosters[displayKey]) || text(posterBook?.coverUrl || posterBook?.cover || posterBook?.poster);
      const entries = input.rawMode ? candidates : [primaryBook];
      for (const [rawIndex, book] of entries.entries()) {
        const key = input.rawMode ? (sourceKey(book) || JSON.stringify(['raw', sourceIdentity(book), rawIndex])) : displayKey;
        const count = input.rawMode ? 1 : candidates.length;
        const cardPoster = input.rawMode ? text(book.coverUrl || book.cover || book.poster) : poster;
        if (!input.rawMode && cardPoster) lockedPosters[key] = cardPoster;
        const author = text(book.author).trim() || (input.rawMode ? '' : text(candidates.find(candidate => text(candidate.author).trim())?.author).trim());
        cards.push({ displayKey: key, title: bookName(book), author, poster: cardPoster,
          badge: chapterBadge(book), subtitle: author, sourceCount: count,
          primaryBook: input.rawMode ? book : primaryBook, candidates: input.rawMode ? [book] : candidates,
          book, t: normalizeRelevanceTitle(bookName(book)), a: normalizeRelevanceAuthor(author) });
      }
    }
    cards.sort(compareCards);
    for (const card of cards) { delete card.book; delete card.t; delete card.a; }
    return { cards, lockedPosters };
  }


  // The fixed Reader character table is inserted below, not a user dictionary.
  const simplifiedToTraditional = Object.create(null), traditionalToSimplified = Object.create(null);
  const characterPairs = ["皑蔼碍爱翱袄奥坝罢摆败颁办绊帮绑镑谤剥饱宝报鲍辈贝钡狈备惫绷笔毕毙闭边编贬变辩辫鳖瘪濒滨宾摈饼拨钵铂驳卜补参蚕残惭惨灿苍舱仓沧厕侧册测层诧搀掺蝉馋谗缠铲产阐颤场尝长偿肠厂畅钞车彻尘陈衬撑称惩诚骋痴迟驰耻齿炽冲虫宠畴踌筹绸丑橱厨锄雏础储触处传疮闯创锤纯绰辞词赐聪葱囱从丛凑窜错达带贷担单郸掸胆惮诞弹当挡党荡档捣岛祷导盗灯邓敌涤递缔点垫电淀钓调迭谍叠钉顶锭订东动栋冻斗犊独读赌镀锻断缎兑队对吨顿钝夺鹅额讹恶饿儿尔饵贰发罚阀珐矾钒烦范贩饭访纺飞废费纷坟奋愤粪丰枫锋风疯冯缝讽凤肤辐抚辅赋复负讣妇缚该钙盖干赶秆赣冈刚钢纲岗皋镐搁鸽阁铬个给龚宫巩贡钩沟构购够蛊顾剐关观馆惯贯广规硅归龟闺轨诡柜贵刽辊滚锅国过骇韩汉阂鹤贺横轰鸿红后壶护沪户哗华画划话怀坏欢环还缓换唤痪焕涣黄谎挥辉毁贿秽会烩汇讳诲绘荤浑伙获货祸击机积饥讥鸡绩缉极辑级挤几蓟剂济计记际继纪夹荚颊贾钾价驾歼监坚笺间艰缄茧检碱硷拣捡简俭减荐槛鉴践贱见键舰剑饯渐溅涧浆蒋桨奖讲酱胶浇骄娇搅铰矫侥脚饺缴绞轿较秸阶节茎惊经颈静镜径痉竞净纠厩旧驹举据锯惧剧鹃绢杰洁结诫届紧锦仅谨进晋烬尽劲荆觉决诀绝钧军骏开凯颗壳课垦恳抠库裤夸块侩宽矿旷况亏岿窥馈溃扩阔蜡腊莱来赖蓝栏拦篮阑兰澜谰揽览懒缆烂滥捞劳涝乐镭垒类泪篱离里鲤礼丽厉励砾历沥隶俩联莲连镰怜涟帘敛脸链恋炼练粮凉两辆谅疗辽镣猎临邻鳞凛赁龄铃凌灵岭领馏刘龙聋咙笼垄拢陇楼娄搂篓芦卢颅庐炉掳卤虏鲁赂禄录陆驴吕铝侣屡缕虑滤绿峦挛孪滦乱抡轮伦仑沦纶论萝罗逻锣箩骡骆络妈玛码蚂马骂吗买麦卖迈脉瞒馒蛮满谩猫锚铆贸么霉没镁门闷们锰梦谜弥觅绵缅庙灭悯闽鸣铭谬谋亩钠纳难挠脑恼闹馁腻撵捻酿鸟聂啮镊镍柠狞宁拧泞钮纽脓浓农疟诺欧鸥殴呕沤盘庞国爱赔喷鹏骗飘频贫苹凭评泼颇扑铺朴谱脐齐骑岂启气弃讫牵扦钎铅迁签谦钱钳潜浅谴堑枪呛墙蔷强抢锹桥乔侨翘窍窃钦亲轻氢倾顷请庆琼穷趋区躯驱龋颧权劝却鹊让饶扰绕热韧认纫荣绒软锐闰润洒萨鳃赛伞丧骚扫涩杀纱筛晒闪陕赡缮伤赏烧绍赊摄慑设绅审婶肾渗声绳胜圣师狮湿诗尸时蚀实识驶势释饰视试寿兽枢输书赎属术树竖数帅双谁税顺说硕烁丝饲耸怂颂讼诵擞苏诉肃虽绥岁孙损笋缩琐锁獭挞抬摊贪瘫滩坛谭谈叹汤烫涛绦腾誊锑题体屉条贴铁厅听烃铜统头图涂团颓蜕脱鸵驮驼椭洼袜弯湾顽万网韦违围为潍维苇伟伪纬谓卫温闻纹稳问瓮挝蜗涡窝呜钨乌诬无芜吴坞雾务误锡牺袭习铣戏细虾辖峡侠狭厦锨鲜纤咸贤衔闲显险现献县馅羡宪线厢镶乡详响项萧销晓啸蝎协挟携胁谐写泻谢锌衅兴汹锈绣虚嘘须许绪续轩悬选癣绚学勋询寻驯训讯逊压鸦鸭哑亚讶阉烟盐严颜阎艳厌砚彦谚验鸯杨扬疡阳痒养样瑶摇尧遥窑谣药爷页业叶医铱颐遗仪彝蚁艺亿忆义诣议谊译异绎荫阴银饮樱婴鹰应缨莹萤营荧蝇颖哟拥佣痈踊咏涌优忧邮铀犹游诱舆鱼渔娱与屿语吁御狱誉预驭鸳渊辕园员圆缘远愿约跃钥岳粤悦阅云郧匀陨运蕴酝晕韵杂灾载攒暂赞赃脏凿枣灶责择则泽贼赠扎札轧铡闸诈斋债毡盏斩辗崭栈战绽张涨帐账胀赵蛰辙锗这贞针侦诊镇阵挣睁狰帧郑证织职执纸挚掷帜质钟终种肿众诌轴皱昼骤猪诸诛烛瞩嘱贮铸筑驻专砖转赚桩庄装妆壮状锥赘坠缀谆浊兹资渍踪综总纵邹诅组钻致钟么为只凶准启板里雳余链泄", "皚藹礙愛翺襖奧壩罷擺敗頒辦絆幫綁鎊謗剝飽寶報鮑輩貝鋇狽備憊繃筆畢斃閉邊編貶變辯辮鼈癟瀕濱賓擯餅撥缽鉑駁蔔補參蠶殘慚慘燦蒼艙倉滄廁側冊測層詫攙摻蟬饞讒纏鏟産闡顫場嘗長償腸廠暢鈔車徹塵陳襯撐稱懲誠騁癡遲馳恥齒熾沖蟲寵疇躊籌綢醜櫥廚鋤雛礎儲觸處傳瘡闖創錘純綽辭詞賜聰蔥囪從叢湊竄錯達帶貸擔單鄲撣膽憚誕彈當擋黨蕩檔搗島禱導盜燈鄧敵滌遞締點墊電澱釣調叠諜疊釘頂錠訂東動棟凍鬥犢獨讀賭鍍鍛斷緞兌隊對噸頓鈍奪鵝額訛惡餓兒爾餌貳發罰閥琺礬釩煩範販飯訪紡飛廢費紛墳奮憤糞豐楓鋒風瘋馮縫諷鳳膚輻撫輔賦複負訃婦縛該鈣蓋幹趕稈贛岡剛鋼綱崗臯鎬擱鴿閣鉻個給龔宮鞏貢鈎溝構購夠蠱顧剮關觀館慣貫廣規矽歸龜閨軌詭櫃貴劊輥滾鍋國過駭韓漢閡鶴賀橫轟鴻紅後壺護滬戶嘩華畫劃話懷壞歡環還緩換喚瘓煥渙黃謊揮輝毀賄穢會燴彙諱誨繪葷渾夥獲貨禍擊機積饑譏雞績緝極輯級擠幾薊劑濟計記際繼紀夾莢頰賈鉀價駕殲監堅箋間艱緘繭檢堿鹼揀撿簡儉減薦檻鑒踐賤見鍵艦劍餞漸濺澗漿蔣槳獎講醬膠澆驕嬌攪鉸矯僥腳餃繳絞轎較稭階節莖驚經頸靜鏡徑痙競淨糾廄舊駒舉據鋸懼劇鵑絹傑潔結誡屆緊錦僅謹進晉燼盡勁荊覺決訣絕鈞軍駿開凱顆殼課墾懇摳庫褲誇塊儈寬礦曠況虧巋窺饋潰擴闊蠟臘萊來賴藍欄攔籃闌蘭瀾讕攬覽懶纜爛濫撈勞澇樂鐳壘類淚籬離裏鯉禮麗厲勵礫曆瀝隸倆聯蓮連鐮憐漣簾斂臉鏈戀煉練糧涼兩輛諒療遼鐐獵臨鄰鱗凜賃齡鈴淩靈嶺領餾劉龍聾嚨籠壟攏隴樓婁摟簍蘆盧顱廬爐擄鹵虜魯賂祿錄陸驢呂鋁侶屢縷慮濾綠巒攣孿灤亂掄輪倫侖淪綸論蘿羅邏鑼籮騾駱絡媽瑪碼螞馬罵嗎買麥賣邁脈瞞饅蠻滿謾貓錨鉚貿麽黴沒鎂門悶們錳夢謎彌覓綿緬廟滅憫閩鳴銘謬謀畝鈉納難撓腦惱鬧餒膩攆撚釀鳥聶齧鑷鎳檸獰甯擰濘鈕紐膿濃農瘧諾歐鷗毆嘔漚盤龐國愛賠噴鵬騙飄頻貧蘋憑評潑頗撲鋪樸譜臍齊騎豈啓氣棄訖牽扡釺鉛遷簽謙錢鉗潛淺譴塹槍嗆牆薔強搶鍬橋喬僑翹竅竊欽親輕氫傾頃請慶瓊窮趨區軀驅齲顴權勸卻鵲讓饒擾繞熱韌認紉榮絨軟銳閏潤灑薩鰓賽傘喪騷掃澀殺紗篩曬閃陝贍繕傷賞燒紹賒攝懾設紳審嬸腎滲聲繩勝聖師獅濕詩屍時蝕實識駛勢釋飾視試壽獸樞輸書贖屬術樹豎數帥雙誰稅順說碩爍絲飼聳慫頌訟誦擻蘇訴肅雖綏歲孫損筍縮瑣鎖獺撻擡攤貪癱灘壇譚談歎湯燙濤縧騰謄銻題體屜條貼鐵廳聽烴銅統頭圖塗團頹蛻脫鴕馱駝橢窪襪彎灣頑萬網韋違圍爲濰維葦偉僞緯謂衛溫聞紋穩問甕撾蝸渦窩嗚鎢烏誣無蕪吳塢霧務誤錫犧襲習銑戲細蝦轄峽俠狹廈鍁鮮纖鹹賢銜閑顯險現獻縣餡羨憲線廂鑲鄉詳響項蕭銷曉嘯蠍協挾攜脅諧寫瀉謝鋅釁興洶鏽繡虛噓須許緒續軒懸選癬絢學勳詢尋馴訓訊遜壓鴉鴨啞亞訝閹煙鹽嚴顔閻豔厭硯彥諺驗鴦楊揚瘍陽癢養樣瑤搖堯遙窯謠藥爺頁業葉醫銥頤遺儀彜蟻藝億憶義詣議誼譯異繹蔭陰銀飲櫻嬰鷹應纓瑩螢營熒蠅穎喲擁傭癰踴詠湧優憂郵鈾猶遊誘輿魚漁娛與嶼語籲禦獄譽預馭鴛淵轅園員圓緣遠願約躍鑰嶽粵悅閱雲鄖勻隕運蘊醞暈韻雜災載攢暫贊贓髒鑿棗竈責擇則澤賊贈紮劄軋鍘閘詐齋債氈盞斬輾嶄棧戰綻張漲帳賬脹趙蟄轍鍺這貞針偵診鎮陣掙睜猙幀鄭證織職執紙摯擲幟質鍾終種腫衆謅軸皺晝驟豬諸誅燭矚囑貯鑄築駐專磚轉賺樁莊裝妝壯狀錐贅墜綴諄濁茲資漬蹤綜總縱鄒詛組鑽緻鐘麼為隻兇準啟闆裡靂餘鍊洩"];
  const canonicalTraditional = new Map();
  for (let index = 0; index < characterPairs[0].length; index++) {
    canonicalTraditional.set(characterPairs[0][index], characterPairs[1][index]);
    traditionalToSimplified[characterPairs[1][index]] = characterPairs[0][index];
  }
  for (const [simplified, traditional] of canonicalTraditional)
    simplifiedToTraditional[simplified] = traditional;

  globalThis.meowfilmProcess = input => {
    if (!object(input)) throw fault('INVALID_INPUT');
    switch (input.operation) {
      case 'identity': return identity(input.book);
      case 'merge': return merge(input.books);
      case 'sourceCandidates': return sourceCandidates(input.books, input.target);
      case 'matchChapter': return matchChapter(input.chapters, input.anchor);
      case 'transform': return transform(input);
      case 'cleanSearch': return cleanSearch(input);
      case 'searchDisplay': return searchDisplay(input);
      case 'matchUrl': {
        if (typeof input.pattern !== 'string' || typeof input.url !== 'string') throw fault('INVALID_INPUT');
        let match;
        try { match = new RegExp(input.pattern).exec(input.url); }
        catch (error) {
          if (error instanceof SyntaxError) throw fault('INVALID_PATTERN');
          throw error;
        }
        return Boolean(match && match.index === 0 && match[0].length === input.url.length);
      }
      default: throw fault('UNSUPPORTED_OPERATION');
    }
  };
})();
