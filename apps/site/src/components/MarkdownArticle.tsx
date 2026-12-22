import { Check, Copy } from "lucide-react";
import { Fragment, useState, type ReactNode } from "react";

type Block =
  | { type: "h1" | "h2" | "h3" | "h4"; text: string }
  | { type: "code"; lang: string; code: string }
  | { type: "table"; headers: string[]; rows: string[][] }
  | { type: "ul"; items: string[] }
  | { type: "ol"; items: string[] }
  | { type: "quote"; text: string }
  | { type: "hr" }
  | { type: "p"; text: string };

function parseBlocks(md: string): Block[] {
  const lines = md.replace(/\r\n/g, "\n").split("\n");
  const blocks: Block[] = [];
  let i = 0;

  while (i < lines.length) {
    const line = lines[i] ?? "";
    const trimmed = line.trim();

    if (!trimmed) {
      i += 1;
      continue;
    }

    if (trimmed.startsWith("```")) {
      const lang = trimmed.slice(3).trim() || "text";
      const codeLines: string[] = [];
      i += 1;
      while (i < lines.length && !(lines[i] ?? "").trim().startsWith("```")) {
        codeLines.push(lines[i] ?? "");
        i += 1;
      }
      i += 1;
      blocks.push({ type: "code", lang, code: codeLines.join("\n") });
      continue;
    }

    if (/^---+$/.test(trimmed)) {
      blocks.push({ type: "hr" });
      i += 1;
      continue;
    }

    const headingMatch = /^(#{1,4})\s+(.+)$/.exec(trimmed);
    if (headingMatch) {
      const level = headingMatch[1]!.length as 1 | 2 | 3 | 4;
      blocks.push({ type: `h${level}`, text: headingMatch[2]! });
      i += 1;
      continue;
    }

    if (trimmed.startsWith(">")) {
      const qLines: string[] = [];
      while (i < lines.length && (lines[i] ?? "").trim().startsWith(">")) {
        qLines.push((lines[i] ?? "").trim().replace(/^>\s?/, ""));
        i += 1;
      }
      blocks.push({ type: "quote", text: qLines.join(" ") });
      continue;
    }

    if (
      trimmed.startsWith("|") &&
      i + 1 < lines.length &&
      /^\|[\s:|-]+\|?$/.test((lines[i + 1] ?? "").trim())
    ) {
      const parseRow = (row: string) =>
        row
          .trim()
          .replace(/^\|/, "")
          .replace(/\|$/, "")
          .split("|")
          .map((c) => c.trim());
      const headers = parseRow(trimmed);
      i += 2;
      const rows: string[][] = [];
      while (i < lines.length && (lines[i] ?? "").trim().startsWith("|")) {
        rows.push(parseRow(lines[i] ?? ""));
        i += 1;
      }
      blocks.push({ type: "table", headers, rows });
      continue;
    }

    if (/^[-*]\s+/.test(trimmed)) {
      const items: string[] = [];
      while (i < lines.length && /^[-*]\s+/.test((lines[i] ?? "").trim())) {
        items.push((lines[i] ?? "").trim().replace(/^[-*]\s+/, ""));
        i += 1;
      }
      blocks.push({ type: "ul", items });
      continue;
    }

    if (/^\d+\.\s+/.test(trimmed)) {
      const items: string[] = [];
      while (i < lines.length && /^\d+\.\s+/.test((lines[i] ?? "").trim())) {
        items.push((lines[i] ?? "").trim().replace(/^\d+\.\s+/, ""));
        i += 1;
      }
      blocks.push({ type: "ol", items });
      continue;
    }

    const pLines: string[] = [];
    while (i < lines.length) {
      const cur = (lines[i] ?? "").trim();
      if (
        !cur ||
        cur.startsWith("```") ||
        cur.startsWith("#") ||
        cur.startsWith(">") ||
        cur.startsWith("|") ||
        /^---+$/.test(cur) ||
        /^[-*]\s+/.test(cur) ||
        /^\d+\.\s+/.test(cur)
      ) {
        break;
      }
      pLines.push(cur);
      i += 1;
    }
    blocks.push({ type: "p", text: pLines.join(" ") });
  }

  return blocks;
}

function renderInline(text: string): ReactNode[] {
  const tokens: ReactNode[] = [];
  const regex = /(\*\*[^*]+\*\*|`[^`]+`|\[[^\]]+\]\([^)]+\)|\*[^*]+\*)/g;
  let last = 0;
  let match: RegExpExecArray | null;
  let key = 0;

  while ((match = regex.exec(text)) !== null) {
    if (match.index > last) {
      tokens.push(<Fragment key={key++}>{text.slice(last, match.index)}</Fragment>);
    }
    const raw = match[0];
    if (raw.startsWith("**") && raw.endsWith("**")) {
      tokens.push(
        <strong key={key++} className="font-semibold text-[var(--ink)]">
          {renderInline(raw.slice(2, -2))}
        </strong>,
      );
    } else if (raw.startsWith("`") && raw.endsWith("`")) {
      tokens.push(
        <code
          key={key++}
          className="font-mono-code rounded-md border border-[var(--line)] bg-[var(--surface-2)] px-1.5 py-0.5 text-[0.86em] text-[var(--taro)]"
        >
          {raw.slice(1, -1)}
        </code>,
      );
    } else if (raw.startsWith("[")) {
      const m = /^\[([^\]]+)\]\(([^)]+)\)$/.exec(raw);
      if (m) {
        const href = m[2]!.startsWith("http")
          ? m[2]!
          : `https://github.com/Cyberistic/wasmshake/blob/main/${m[2]!.replace(/^(\.\.\/)+/, "")}`;
        tokens.push(
          <a
            key={key++}
            href={href}
            target="_blank"
            rel="noreferrer"
            className="underline decoration-[var(--taro)] underline-offset-4 hover:text-[var(--taro)]"
          >
            {renderInline(m[1]!)}
          </a>,
        );
      }
    } else if (raw.startsWith("*") && raw.endsWith("*")) {
      tokens.push(
        <em key={key++} className="italic">
          {raw.slice(1, -1)}
        </em>,
      );
    }
    last = match.index + raw.length;
  }

  if (last < text.length) {
    tokens.push(<Fragment key={key++}>{text.slice(last)}</Fragment>);
  }
  return tokens;
}

function CodeBlock({ lang, code }: { readonly lang: string; readonly code: string }) {
  const [copied, setCopied] = useState(false);
  return (
    <div className="my-5 overflow-hidden rounded-xl border border-[var(--line)] bg-[#0f111a] text-[#e6e4f2]">
      <div className="flex items-center justify-between border-b border-white/10 px-4 py-2 text-xs text-white/55">
        <span className="font-mono-code uppercase tracking-wider">{lang}</span>
        <button
          type="button"
          onClick={() => {
            navigator.clipboard?.writeText(code);
            setCopied(true);
            setTimeout(() => setCopied(false), 1600);
          }}
          className="inline-flex cursor-pointer items-center gap-1.5 rounded-md px-2 py-0.5 text-white/70 transition hover:bg-white/10 hover:text-white"
        >
          {copied ? <Check className="h-3.5 w-3.5 text-emerald-400" /> : <Copy className="h-3.5 w-3.5" />}
          <span>{copied ? "Copied" : "Copy"}</span>
        </button>
      </div>
      <pre className="font-mono-code overflow-x-auto p-4 text-[13px] leading-relaxed">
        <code>{code}</code>
      </pre>
    </div>
  );
}

export function MarkdownArticle({ markdown }: { readonly markdown: string }) {
  const blocks = parseBlocks(markdown);

  return (
    <article className="space-y-4 text-[15.5px] leading-7 text-[var(--ink-2)]">
      {blocks.map((block, idx) => {
        switch (block.type) {
          case "h1":
            return (
              <h1
                key={idx}
                className="mb-4 text-3xl font-black tracking-tight text-[var(--ink)] sm:text-4xl"
              >
                {renderInline(block.text)}
              </h1>
            );
          case "h2":
            return (
              <h2
                key={idx}
                className="mt-10 border-b border-[var(--line)] pb-2 text-2xl font-bold tracking-tight text-[var(--ink)]"
              >
                {renderInline(block.text)}
              </h2>
            );
          case "h3":
            return (
              <h3 key={idx} className="mt-6 text-lg font-bold text-[var(--ink)]">
                {renderInline(block.text)}
              </h3>
            );
          case "h4":
            return (
              <h4 key={idx} className="mt-4 text-base font-bold text-[var(--ink)]">
                {renderInline(block.text)}
              </h4>
            );
          case "p":
            return <p key={idx}>{renderInline(block.text)}</p>;
          case "hr":
            return <hr key={idx} className="my-8 border-[var(--line)]" />;
          case "quote":
            return (
              <blockquote
                key={idx}
                className="my-5 rounded-r-xl border-l-4 border-[var(--taro)] bg-[var(--surface-2)] px-4 py-3 text-sm italic text-[var(--ink)]"
              >
                {renderInline(block.text)}
              </blockquote>
            );
          case "ul":
            return (
              <ul key={idx} className="list-disc space-y-2 pl-6">
                {block.items.map((item, i) => (
                  <li key={i}>{renderInline(item)}</li>
                ))}
              </ul>
            );
          case "ol":
            return (
              <ol key={idx} className="list-decimal space-y-2 pl-6">
                {block.items.map((item, i) => (
                  <li key={i}>{renderInline(item)}</li>
                ))}
              </ol>
            );
          case "code":
            return <CodeBlock key={idx} lang={block.lang} code={block.code} />;
          case "table":
            return (
              <div
                key={idx}
                className="my-6 overflow-x-auto rounded-xl border border-[var(--line)] bg-[var(--surface)]"
              >
                <table className="w-full border-collapse text-left text-xs sm:text-sm">
                  <thead>
                    <tr className="border-b border-[var(--line)] bg-[var(--surface-2)]">
                      {block.headers.map((h, i) => (
                        <th key={i} className="px-3.5 py-2.5 font-semibold text-[var(--ink)]">
                          {renderInline(h)}
                        </th>
                      ))}
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-[var(--line)]">
                    {block.rows.map((row, ri) => (
                      <tr key={ri} className="hover:bg-[var(--surface-2)]/50">
                        {row.map((cell, ci) => (
                          <td key={ci} className="px-3.5 py-2.5 align-top">
                            {renderInline(cell)}
                          </td>
                        ))}
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            );
        }
      })}
    </article>
  );
}
