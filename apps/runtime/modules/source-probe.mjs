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
  const steps = [];
  const verifiedBookUrls = new Set();
  const call = async (operation, payload) => {
    if (signal?.aborted) throw new ScriptHostError('CANCELLED');
    try {
      const value = await invoke(operation, payload, signal);
      const empty = isEmptyResult(operation, value);
      steps.push({ operation, state: empty ? 'empty' : 'success' });
      return value;
    } catch (error) {
      if (signal?.aborted || FATAL_CODES.has(error?.code)) throw error;
      steps.push({ operation, state: error?.code === 'CAPABILITY_UNAVAILABLE' ? 'unsupported' : 'failed',
        ...(typeof error?.code === 'string' ? { error: error.code } : {}) });
      return null;
    }
  };
  const verifyReadable = async books => {
    for (const found of books.filter(book => text(book.bookUrl ?? book.book_url) && text(book.name)).slice(0, 2)) {
      let book = found;
      const bookUrl = text(book.bookUrl ?? book.book_url);
      if (verifiedBookUrls.has(bookUrl)) return true;
      if (declared.has('bookInfo')) {
        const info = await call('bookInfo', { bookUrl });
        if (object(info)) book = { ...book, ...(object(info.book) ? info.book : info) };
      }
      const tocUrl = text(book.tocUrl ?? book.toc_url) || bookUrl;
      if (!tocUrl || !declared.has('toc')) continue;
      const tocReply = await call('toc', { bookUrl, tocUrl, book });
      const chapters = list(tocReply);
      const chapter = chapters.find(item => text(item.chapterUrl ?? item.chapter_url) &&
        !item.isVolume && !item.isVip && !item.is_vip) ?? chapters.find(item => text(item.chapterUrl ?? item.chapter_url));
      const chapterUrl = text(chapter?.chapterUrl ?? chapter?.chapter_url);
      if (!chapterUrl || !declared.has('content')) continue;
      const content = await call('content', { bookUrl, chapterUrl, chapter, book });
      const blocks = list(content?.blocks ?? content);
      if (blocks.some(block => text(block.text) || text(block.src))) {
        verifiedBookUrls.add(bookUrl);
        return true;
      }
    }
    return false;
  };
  const hasExplore = declared.has('exploreKinds') && declared.has('explore');
  let exploreOk = false;
  if (hasExplore) {
    const kinds = list(await call('exploreKinds', {}));
    const kind = kinds.find(item => text(item.url));
    if (kind) exploreOk = await verifyReadable(list(await call('explore', { url: text(kind.url), page: 1 })));
    else steps.push({ operation: 'explore', state: 'empty' });
  }
  const hasSearch = declared.has('search');
  let searchOk = false;
  if (hasSearch) {
    const keyword = text(checkKeyword).split('::')[0].trim() || '斗破';
    searchOk = await verifyReadable(list(await call('search', { keyword, page: 1 })));
  } else steps.push({ operation: 'search', state: 'unsupported', error: 'CAPABILITY_UNAVAILABLE' });
  const result = hasExplore && hasSearch
    ? exploreOk && searchOk ? 'valid' : !exploreOk && searchOk ? 'explore_error' : exploreOk && !searchOk ? 'search_error' : 'invalid'
    : hasSearch ? searchOk ? 'valid' : 'invalid' : hasExplore ? exploreOk ? 'valid' : 'invalid' : 'invalid';
  debug?.emit({ level: 'debug', cat: 'novel', sub: 'source.probe', event: 'probe.end', data: { result, steps } });
  return { result, checkedAt: Date.now(), steps };
}
