import { ScriptHostError } from '@meowfilm/script-host';

const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const text = value => typeof value === 'string' ? value.trim() : '';
const FATAL_CODES = new Set(['CANCELLED', 'STALE_SOURCE', 'SOURCE_NOT_FOUND', 'CLOSED', 'HOST_CLOSED']);
const list = value => {
  if (Array.isArray(value)) return value.filter(object);
  for (const key of ['data', 'list', 'books', 'kinds', 'chapters', 'blocks']) {
    if (Array.isArray(value?.[key])) return value[key].filter(object);
  }
  return [];
};

const isEmptyResult = (operation, value) => {
  switch (operation) {
    case 'content':
      return !list(value?.blocks ?? value).some(block => text(block.text) || text(block.src));
    case 'search':
    case 'explore':
      return list(value?.books ?? value).length === 0;
    case 'exploreKinds':
      return list(value?.kinds ?? value).length === 0;
    case 'toc':
      return list(value?.chapters ?? value).length === 0;
    case 'bookInfo':
      return !object(value) || Object.keys(value).length === 0;
    default:
      return value === null || value === undefined;
  }
};

export async function runNovelSourceProbe({ invoke, actions, checkKeyword = '', signal, debug } = {}) {
  const declared = new Set(actions);
  const branchController = new AbortController();
  const activeSignal = signal ? AbortSignal.any([signal, branchController.signal]) : branchController.signal;
  const bookVerifications = new Map();
  const call = async (operation, payload, branchSteps) => {
    if (activeSignal.aborted) throw new ScriptHostError('CANCELLED');
    try {
      const value = await invoke(operation, payload, activeSignal);
      if (activeSignal.aborted) throw new ScriptHostError('CANCELLED');
      const empty = isEmptyResult(operation, value);
      branchSteps.push({ operation, state: empty ? 'empty' : 'success' });
      return value;
    } catch (error) {
      if (activeSignal.aborted || FATAL_CODES.has(error?.code)) throw error;
      branchSteps.push({ operation, state: error?.code === 'CAPABILITY_UNAVAILABLE' ? 'unsupported' : 'failed',
        ...(typeof error?.code === 'string' ? { error: error.code } : {}) });
      return null;
    }
  };
  const verifyBook = (found, branchSteps) => {
    const bookUrl = text(found.bookUrl ?? found.book_url);
    if (bookVerifications.has(bookUrl)) return bookVerifications.get(bookUrl);
    const work = (async () => {
      let book = found;
      if (declared.has('bookInfo')) {
        const info = await call('bookInfo', { bookUrl }, branchSteps);
        if (object(info)) book = { ...book, ...(object(info.book) ? info.book : info) };
      }
      const tocUrl = text(book.tocUrl ?? book.toc_url) || bookUrl;
      if (!tocUrl || !declared.has('toc')) return false;
      const tocReply = await call('toc', { bookUrl, tocUrl, book }, branchSteps);
      const chapters = list(tocReply);
      const chapter = chapters.find(item => text(item.chapterUrl ?? item.chapter_url) &&
        !item.isVolume && !item.isVip && !item.is_vip) ?? chapters.find(item => text(item.chapterUrl ?? item.chapter_url));
      const chapterUrl = text(chapter?.chapterUrl ?? chapter?.chapter_url);
      if (!chapterUrl || !declared.has('content')) return false;
      const content = await call('content', { bookUrl, chapterUrl, chapter, book }, branchSteps);
      const blocks = list(content?.blocks ?? content);
      return blocks.some(block => text(block.text) || text(block.src));
    })();
    bookVerifications.set(bookUrl, work);
    return work;
  };
  const verifyReadable = async (books, branchSteps) => {
    for (const found of books.filter(book => text(book.bookUrl ?? book.book_url) && text(book.name)).slice(0, 2)) {
      if (await verifyBook(found, branchSteps)) return true;
    }
    return false;
  };
  const hasExplore = declared.has('exploreKinds') && declared.has('explore');
  const hasSearch = declared.has('search');
  const exploreSteps = [];
  const searchSteps = [];
  let fatalError = null;
  const runBranch = async fn => {
    try {
      return await fn();
    } catch (error) {
      if (!fatalError || (fatalError.code === 'CANCELLED' && error?.code && error.code !== 'CANCELLED')) {
        fatalError = error;
      }
      if (!branchController.signal.aborted) branchController.abort(error);
      throw error;
    }
  };
  const runExplore = async () => {
    if (!hasExplore) return false;
    const kinds = list(await call('exploreKinds', {}, exploreSteps));
    const kind = kinds.find(item => text(item.url));
    if (kind) return verifyReadable(list(await call('explore', { url: text(kind.url), page: 1 }, exploreSteps)), exploreSteps);
    exploreSteps.push({ operation: 'explore', state: 'empty' });
    return false;
  };
  const runSearch = async () => {
    if (!hasSearch) {
      searchSteps.push({ operation: 'search', state: 'unsupported', error: 'CAPABILITY_UNAVAILABLE' });
      return false;
    }
    const keyword = text(checkKeyword).split('::')[0].trim() || '斗破';
    return verifyReadable(list(await call('search', { keyword, page: 1 }, searchSteps)), searchSteps);
  };
  const [exploreOutcome, searchOutcome] = await Promise.allSettled([
    runBranch(runExplore),
    runBranch(runSearch),
  ]);
  const rejected = [exploreOutcome, searchOutcome]
    .filter(outcome => outcome.status === 'rejected')
    .map(outcome => outcome.reason);
  if (fatalError) throw fatalError;
  const nonCancelled = rejected.find(error => error?.code && error.code !== 'CANCELLED');
  if (nonCancelled) throw nonCancelled;
  if (rejected.length) throw rejected[0];
  if (signal?.aborted) throw new ScriptHostError('CANCELLED');
  const exploreOk = exploreOutcome.value;
  const searchOk = searchOutcome.value;
  const steps = [...exploreSteps, ...searchSteps];
  const result = hasExplore && hasSearch
    ? exploreOk && searchOk ? 'valid' : !exploreOk && searchOk ? 'explore_error' : exploreOk && !searchOk ? 'search_error' : 'invalid'
    : hasSearch ? searchOk ? 'valid' : 'invalid' : hasExplore ? exploreOk ? 'valid' : 'invalid' : 'invalid';
  debug?.emit({ level: 'debug', cat: 'novel', sub: 'source.probe', event: 'probe.end', data: { result, steps } });
  return { result, checkedAt: Date.now(), steps };
}
