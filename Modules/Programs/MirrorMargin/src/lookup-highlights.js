import { StateEffect } from "@codemirror/state";
import { Decoration, ViewPlugin } from "@codemirror/view";

const wordPattern = /\p{L}[\p{L}\p{M}'’-]*/gu;
const wholeWord = /^\p{L}[\p{L}\p{M}'’-]*$/u;
export const lookupHighlightsChanged = StateEffect.define();

export function normalizeText(value) {
  return value.replace(/\s+/g, " ").trim();
}

export function lookupKey(text) {
  return normalizeText(text).toLocaleLowerCase();
}

function normalizedSlice(text) {
  let value = "";
  const starts = [], ends = [];
  for (const match of text.matchAll(/\s+|\S+/g)) {
    const part = match[0];
    if (/^\s/u.test(part)) {
      value += " ";
      starts.push(match.index);
      ends.push(match.index + part.length);
      continue;
    }
    value += part.toLocaleLowerCase();
    let offset = match.index;
    for (const character of part) {
      const foldedLength = character.toLocaleLowerCase().length;
      for (let i = 0; i < foldedLength; i += 1) {
        starts.push(offset);
        ends.push(offset + character.length);
      }
      offset += character.length;
    }
  }
  return { value, starts, ends };
}

export function createLookupHighlighter() {
  const words = new Map();
  const phrases = new Map();
  let contextLength = 0;

  function set(key, count) {
    if (!key || !Number.isFinite(count) || count < 1) return;
    const isWord = wholeWord.test(key);
    const level = Math.min(count, 5);
    const mark = Decoration.mark({
      class: (isWord ? "mm-looked-up-word" : "mm-looked-up-phrase") + " mm-lookup-count-" + level,
      attributes: { title: "Looked up " + count + (count === 1 ? " time" : " times") },
    });
    contextLength = Math.max(contextLength, key.length);
    if (isWord) {
      words.set(key, mark);
      return;
    }
    let children = phrases;
    let node;
    for (let i = 0; i < key.length; i += 1) {
      const character = key[i];
      node = children.get(character);
      if (!node) {
        node = { children: new Map(), mark: null };
        children.set(character, node);
      }
      children = node.children;
    }
    node.mark = mark;
  }

  function scan(view) {
    if (!words.size && !phrases.size) return Decoration.none;
    const ranges = [];
    const seen = new Set();
    for (const { from, to } of view.visibleRanges) {
      // The book model collapses whitespace within paragraphs and uses one
      // newline between them. Include enough context for matches cut by the
      // viewport, plus a little room to recognize surrounding word characters.
      const offset = Math.max(0, from - contextLength - 2);
      const text = view.state.doc.sliceString(offset, Math.min(view.state.doc.length, to + contextLength + 2));
      function add(mark, start, end) {
        start += offset;
        end += offset;
        if (start >= to || end <= from) return;
        const id = start + ":" + end;
        if (seen.has(id)) return;
        seen.add(id);
        ranges.push(mark.range(start, end));
      }

      if (words.size) {
        for (const match of text.matchAll(wordPattern)) {
          const mark = words.get(match[0].toLocaleLowerCase());
          if (mark) add(mark, match.index, match.index + match[0].length);
        }
      }
      if (!phrases.size) continue;
      const { value, starts, ends } = normalizedSlice(text);
      // Walk only prefixes present in the phrase index. Off-screen text and
      // unrelated saved phrases never take part in the scan.
      for (let i = 0; i < value.length; i += 1) {
        let node = phrases.get(value[i]);
        for (let j = i; node; j += 1) {
          if (node.mark) add(node.mark, starts[i], ends[j]);
          node = node.children.get(value[j + 1]);
        }
      }
    }
    return Decoration.set(ranges, true);
  }

  const extension = ViewPlugin.fromClass(class {
    constructor(view) {
      this.decorations = scan(view);
    }

    update(update) {
      if (update.docChanged || update.viewportChanged ||
          update.transactions.some((transaction) => transaction.effects.some((effect) => effect.is(lookupHighlightsChanged)))) {
        this.decorations = scan(update.view);
      }
    }
  }, { decorations: (plugin) => plugin.decorations });

  return { extension, set };
}
