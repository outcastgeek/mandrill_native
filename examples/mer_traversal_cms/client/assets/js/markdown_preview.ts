const INLINE_PATTERN =
  /`([^`]+)`|\*\*([^*]+)\*\*|\*([^*]+)\*|\[([^\]]+)\]\(([^)]+)\)/g;

function sanitizeHref(raw: string): string | null {
  const cleaned = raw.trim().replace(/[\u0000-\u001f\u007f]/g, "");
  if (!cleaned || cleaned.startsWith("//")) return null;
  if (
    cleaned.startsWith("/") ||
    cleaned.startsWith("./") ||
    cleaned.startsWith("../") ||
    cleaned.startsWith("#")
  ) {
    return cleaned;
  }
  try {
    const parsed = new URL(cleaned);
    if (
      parsed.protocol === "http:" ||
      parsed.protocol === "https:" ||
      parsed.protocol === "mailto:"
    ) {
      return cleaned;
    }
    return null;
  } catch {
    return null;
  }
}

function appendInline(doc: Document, parent: HTMLElement, text: string): void {
  INLINE_PATTERN.lastIndex = 0;
  let cursor = 0;
  let match: RegExpExecArray | null;
  while ((match = INLINE_PATTERN.exec(text)) !== null) {
    if (match.index > cursor) {
      parent.append(doc.createTextNode(text.slice(cursor, match.index)));
    }
    if (match[1] !== undefined) {
      const code = doc.createElement("code");
      code.textContent = match[1];
      parent.append(code);
    } else if (match[2] !== undefined) {
      const strong = doc.createElement("strong");
      strong.textContent = match[2];
      parent.append(strong);
    } else if (match[3] !== undefined) {
      const em = doc.createElement("em");
      em.textContent = match[3];
      parent.append(em);
    } else if (match[4] !== undefined && match[5] !== undefined) {
      const safeHref = sanitizeHref(match[5]);
      if (safeHref) {
        const anchor = doc.createElement("a");
        anchor.setAttribute("href", safeHref);
        if (safeHref.startsWith("http://") || safeHref.startsWith("https://")) {
          anchor.setAttribute("rel", "noopener noreferrer");
        }
        anchor.textContent = match[4];
        parent.append(anchor);
      } else {
        parent.append(doc.createTextNode(match[4]));
      }
    }
    cursor = INLINE_PATTERN.lastIndex;
  }
  if (cursor < text.length) {
    parent.append(doc.createTextNode(text.slice(cursor)));
  }
}

function isBlockStart(line: string): boolean {
  return (
    /^\s*```/.test(line) ||
    /^#{1,3}\s+/.test(line) ||
    /^\s*>\s?/.test(line) ||
    /^\s*[-*+]\s+/.test(line)
  );
}

export function renderMarkdownInto(container: HTMLElement, markdown: string): void {
  const doc = container.ownerDocument;
  container.replaceChildren();
  if (!markdown.trim()) {
    const empty = doc.createElement("p");
    empty.className = "cms-preview-empty";
    empty.textContent = "Nothing to preview yet.";
    container.append(empty);
    return;
  }

  const lines = markdown.replace(/\r\n?/g, "\n").split("\n");
  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    if (!line.trim()) {
      i += 1;
      continue;
    }

    if (/^\s*```/.test(line)) {
      i += 1;
      const codeLines: string[] = [];
      while (i < lines.length && !/^\s*```/.test(lines[i])) {
        codeLines.push(lines[i]);
        i += 1;
      }
      if (i < lines.length) i += 1;
      const pre = doc.createElement("pre");
      const code = doc.createElement("code");
      code.textContent = codeLines.join("\n");
      pre.append(code);
      container.append(pre);
      continue;
    }

    const headingMatch = /^(#{1,3})\s+(.*)$/.exec(line);
    if (headingMatch) {
      const heading = doc.createElement(`h${headingMatch[1].length}`);
      appendInline(doc, heading, headingMatch[2].trim());
      container.append(heading);
      i += 1;
      continue;
    }

    if (/^\s*>\s?/.test(line)) {
      const quoteLines: string[] = [];
      while (i < lines.length && /^\s*>\s?/.test(lines[i])) {
        quoteLines.push(lines[i].replace(/^\s*>\s?/, ""));
        i += 1;
      }
      const blockquote = doc.createElement("blockquote");
      const paragraph = doc.createElement("p");
      appendInline(doc, paragraph, quoteLines.join(" ").trim());
      blockquote.append(paragraph);
      container.append(blockquote);
      continue;
    }

    if (/^\s*[-*+]\s+/.test(line)) {
      const ul = doc.createElement("ul");
      while (i < lines.length && /^\s*[-*+]\s+/.test(lines[i])) {
        const li = doc.createElement("li");
        appendInline(doc, li, lines[i].replace(/^\s*[-*+]\s+/, "").trim());
        ul.append(li);
        i += 1;
      }
      container.append(ul);
      continue;
    }

    const paragraphLines: string[] = [];
    while (i < lines.length && lines[i].trim() && !isBlockStart(lines[i])) {
      paragraphLines.push(lines[i].trim());
      i += 1;
    }
    const p = doc.createElement("p");
    appendInline(doc, p, paragraphLines.join(" "));
    container.append(p);
  }
}
