import { legacyWord } from './word.js';
import { el, btn } from './core.js';
import { unzipSync, strFromU8 } from '/zip.js';

let parser;
export function markdown(text) {
  if (!parser) {
    parser = window.markdownit({ html: false, breaks: true, maxNesting: 32 });
    parser.disable('image');
    parser.validateLink = (url) => /^https?:\/\//i.test(url);
    parser.renderer.rules.link_open = (tokens, i, options, env, self) => {
      tokens[i].attrSet('rel', 'noopener noreferrer');
      tokens[i].attrSet('target', '_blank');
      return self.renderToken(tokens, i, options);
    };
  }
  const div = el('div', null, 'md');
  div.innerHTML = parser.render(text);
  for (const pre of div.querySelectorAll('pre')) {
    const value = pre.textContent;
    pre.before(
      btn('复制代码', async (e) => {
        await navigator.clipboard.writeText(value);
        e.target.textContent = '已复制';
      })
    );
  }
  return div;
}
const tags = (node, tag) => Array.from(node.getElementsByTagNameNS('*', tag));
function xml(bytes) {
  const doc = new DOMParser().parseFromString(strFromU8(bytes), 'application/xml');
  if (doc.doctype || tags(doc, 'parsererror').length) throw Error('文档格式不支持');
  return doc;
}
function office(data) {
  let bytes = 0,
    count = 0;
  const files = unzipSync(new Uint8Array(data), {
    filter: (f) => {
      if (
        !/^(word\/document|xl\/(sharedStrings|worksheets\/sheet\d+)|ppt\/slides\/slide\d+|content)\.xml$/.test(
          f.name
        )
      )
        return false;
      bytes += f.originalSize;
      if (++count > 150 || bytes > 20 * 1024 * 1024) throw Error('文档过大');
      return true;
    },
  });
  const strings = files['xl/sharedStrings.xml']
    ? tags(xml(files['xl/sharedStrings.xml']), 'si').map((n) => n.textContent)
    : [];
  const out = el('div');
  for (const name of Object.keys(files).sort((a, b) => a.localeCompare(b, 'en', { numeric: true }))) {
    if (name === 'xl/sharedStrings.xml') continue;
    const doc = xml(files[name]);
    if (name.startsWith('xl/')) {
      out.append(el('h3', name.split('/').pop().slice(0, -4)));
      const table = el('table');
      for (const row of tags(doc, 'row').slice(0, 1000)) {
        const tr = el('tr');
        let col = 0;
        for (const c of tags(row, 'c').slice(0, 100)) {
          const ref = c.getAttribute('r')?.match(/^[A-Z]+/)?.[0] || '';
          const index = [...ref].reduce((v, k) => v * 26 + k.charCodeAt(0) - 64, 0);
          while (col < Math.min(100, index - 1)) {
            tr.append(el('td'));
            col++;
          }
          const value = tags(c, 'v')[0]?.textContent ?? tags(c, 'is')[0]?.textContent;
          tr.append(el('td', c.getAttribute('t') === 's' ? strings[value] : value));
          col++;
        }
        table.append(tr);
      }
      out.append(table);
    } else if (name === 'content.xml' && tags(doc, 'spreadsheet').length) {
      for (const sheet of tags(doc, 'table').slice(0, 50)) {
        const table = el('table');
        for (const row of tags(sheet, 'table-row').slice(0, 1000)) {
          const tr = el('tr');
          for (const c of tags(row, 'table-cell').slice(0, 50)) {
            const repeat = Number(c.getAttribute('table:number-columns-repeated') || 1);
            for (let i = 0; i < repeat && tr.children.length < 50; i++) tr.append(el('td', c.textContent));
          }
          table.append(tr);
        }
        out.append(el('h3', sheet.getAttribute('table:name')), table);
      }
    } else if (name.startsWith('word/')) {
      for (const node of tags(doc, 'body')[0].children) {
        if (node.localName === 'tbl') {
          const table = el('table');
          for (const row of tags(node, 'tr')) {
            const tr = el('tr');
            for (const c of tags(row, 'tc')) tr.append(el('td', c.textContent));
            table.append(tr);
          }
          out.append(table);
        } else out.append(el('p', node.textContent));
      }
    } else {
      if (name.startsWith('ppt/')) out.append(el('h3', '幻灯片 ' + name.match(/\d+/)[0]));
      for (const p of tags(doc, 'p').slice(0, 5000)) out.append(el('p', p.textContent));
    }
  }
  if (!out.textContent) throw Error('没有可预览的文字');
  return out;
}
export async function preview(file, blob, out) {
  const ext = file.name.split('.').pop().toLowerCase();
  const isPdf = ext === 'pdf';
  const url = URL.createObjectURL(
    blob.slice(
      0,
      blob.size,
      isPdf ? 'application/pdf' : file.kind === 'image' ? 'image/' + ext : 'application/octet-stream'
    )
  );
  out.append(
    btn(
      '下载原文件',
      () => {
        const link = el('a');
        link.href = url;
        link.download = file.name;
        link.click();
      },
      'primary'
    )
  );
  try {
    if (file.kind === 'image' || isPdf) {
      const viewer = el(isPdf ? 'iframe' : 'img');
      viewer.src = url;
      viewer.title = file.name;
      out.append(viewer);
    } else if (file.kind === 'text' && blob.size <= 2 * 1024 * 1024) {
      const text = await blob.text();
      out.append(/^md|markdown$/.test(ext) ? markdown(text) : el('pre', text));
    } else if (ext === 'doc') {
      out.append(el('pre', await legacyWord(await blob.arrayBuffer())));
    } else if (/^(docx|pptx|xlsx|odt|ods|odp)$/.test(ext)) {
      out.append(
        el('p', '内容预览 · 格式可能简化，表格最多显示前 1000 行、100 列'),
        office(await blob.arrayBuffer())
      );
    } else out.append(el('p', '请下载后使用本机应用打开'));
  } catch {
    out.append(el('p', '无法预览此文件，请下载后查看'));
  }
  return () => URL.revokeObjectURL(url);
}
