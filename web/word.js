// Word 97–2003 main body, following Android LegacyWord. No field or macro execution.
import { loadScript } from './core.js';
export async function legacyWord(data) {
  if (!window.CFB) await loadScript('/cfb.js');
  if (new DataView(data).getUint32(0) !== 0xd0cf11e0) throw Error();
  const streams = CFB.read(new Uint8Array(data), { type: 'array' });
  function stream(name) {
    const b = Uint8Array.from(CFB.find(streams, name).content);
    const view = new DataView(b.buffer);
    return { b, u16: (p) => view.getUint16(p, true), u32: (p) => view.getUint32(p, true) };
  }
  const word = stream('WordDocument');
  if (word.u16(0) !== 0xa5ec || word.u16(10) & 0x100) throw Error();
  const table = stream(word.u16(10) & 0x200 ? '1Table' : '0Table');
  const p = 34 + 2 * word.u16(32),
    lw = p + 2,
    fc = lw + 4 * word.u16(p);
  if (word.u16(p) < 4 || word.u16(fc) <= 33) throw Error();
  const limit = word.u32(lw + 12);
  let offset = word.u32(fc + 2 + 33 * 8);
  const end = offset + word.u32(fc + 6 + 33 * 8);
  if (end > table.b.length || limit > 2000000) throw Error();
  while (offset < end && table.b[offset] === 1) offset += 3 + table.u16(offset + 1);
  if (table.b[offset++] !== 2) throw Error();
  const size = table.u32(offset);
  offset += 4;
  const count = (size - 4) / 12;
  if (!Number.isInteger(count) || offset + size > end || count > 100000) throw Error();
  let text = '';
  for (let i = 0; i < count; i++) {
    const start = table.u32(offset + i * 4),
      stop = Math.min(limit, table.u32(offset + (i + 1) * 4));
    if (start >= limit) break;
    if (stop < start || text.length + stop - start > limit) throw Error();
    const pos = table.u32(offset + (count + 1) * 4 + i * 8 + 2);
    const single = !!(pos & 0x40000000),
      from = (pos & 0x3fffffff) / (single ? 2 : 1);
    const to = from + (stop - start) * (single ? 1 : 2);
    if (to > word.b.length) throw Error();
    text += new TextDecoder(single ? 'windows-1252' : 'utf-16le').decode(word.b.subarray(from, to));
  }
  return text
    .replaceAll('\r', '\n')
    .replaceAll('\x07', '\t')
    .replace(/[\x00-\x08\x0b\x0c\x0e-\x1f]/g, '');
}
