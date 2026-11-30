import { nfkcData } from './nfkc-data.js';

const S_BASE = 0xac00, L_BASE = 0x1100, V_BASE = 0x1161, T_BASE = 0x11a7;
const L_COUNT = 19, V_COUNT = 21, T_COUNT = 28, N_COUNT = 588, S_COUNT = 11172;
let decompositions, compositions;

function tables() {
  if (decompositions) return;
  decompositions = new Map(nfkcData.decompositions.split(';').map(entry => {
    const [point, mapping] = entry.split(':');
    return [Number.parseInt(point, 16), mapping.split(' ').map(value => Number.parseInt(value, 16))];
  }));
  compositions = new Map();
  for (let index = 0; index < nfkcData.compositions.length; index += 3) {
    const [first, second, composite] = nfkcData.compositions.slice(index, index + 3);
    compositions.set(first * 0x110000 + second, composite);
  }
}

function combiningClass(point) {
  const ranges = nfkcData.combining;
  let low = 0, high = ranges.length / 3 - 1;
  while (low <= high) {
    const middle = (low + high) >> 1, index = middle * 3;
    if (point < ranges[index]) high = middle - 1;
    else if (point > ranges[index + 1]) low = middle + 1;
    else return ranges[index + 2];
  }
  return 0;
}

function compose(first, second) {
  if (first >= L_BASE && first < L_BASE + L_COUNT && second >= V_BASE && second < V_BASE + V_COUNT) {
    return S_BASE + (first - L_BASE) * N_COUNT + (second - V_BASE) * T_COUNT;
  }
  if (first >= S_BASE && first < S_BASE + S_COUNT && (first - S_BASE) % T_COUNT === 0 &&
      second > T_BASE && second < T_BASE + T_COUNT) return first + second - T_BASE;
  return compositions.get(first * 0x110000 + second);
}

/** Unicode NFKC without ICU; data is generated from the locked UCD version. */
export function normalizeNFKC(value) {
  if (!/[^\x00-\x7f]/.test(value)) return value;
  tables();
  const points = [], classes = [];
  function append(point) {
    const kind = combiningClass(point);
    let index = points.length;
    points.push(point);
    classes.push(kind);
    while (kind > 0 && index > 0 && classes[index - 1] > kind) {
      points[index] = points[index - 1];
      classes[index] = classes[index - 1];
      index--;
    }
    points[index] = point;
    classes[index] = kind;
  }
  for (const character of value) {
    const point = character.codePointAt(0), syllable = point - S_BASE;
    if (syllable >= 0 && syllable < S_COUNT) {
      append(L_BASE + Math.floor(syllable / N_COUNT));
      append(V_BASE + Math.floor(syllable % N_COUNT / T_COUNT));
      const trailing = syllable % T_COUNT;
      if (trailing) append(T_BASE + trailing);
    } else {
      const mapping = decompositions.get(point);
      if (mapping) { for (const part of mapping) append(part); }
      else append(point);
    }
  }
  const output = [];
  let starter = -1, lastClass = 0;
  for (let index = 0; index < points.length; index++) {
    const point = points[index], kind = classes[index];
    if (starter >= 0 && (lastClass < kind || lastClass === 0)) {
      const composite = compose(output[starter], point);
      if (composite !== undefined) {
        output[starter] = composite;
        continue;
      }
    }
    if (kind === 0) starter = output.length;
    lastClass = kind;
    output.push(point);
  }
  let result = '';
  for (let index = 0; index < output.length; index += 8192) {
    result += String.fromCodePoint(...output.slice(index, index + 8192));
  }
  return result;
}
