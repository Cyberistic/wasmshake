// 08. 120-language Wasm syntax highlighter — call ONLY `highlightTypeScript()` + `highlightSQL()`!
//   442 KB -> 11.9 KB (-97.3%) via static AST + --gc-relocs (the other 118 languages vanish!)
import type { HighlighterModule } from './env.d.ts';

export interface HighlightPair {
  tsHtml: string;
  sqlHtml: string;
}

export function highlightDocsSnippets(
  hl: HighlighterModule,
  wasmBytes: Uint8Array,
  tsCode: string,
  sqlCode: string,
): HighlightPair {
  hl.initHighlighter(wasmBytes);
  return {
    tsHtml: hl.highlightTypeScript(tsCode),
    sqlHtml: hl.highlightSQL(sqlCode),
  };
}
