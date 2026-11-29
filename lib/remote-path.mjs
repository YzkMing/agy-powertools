const COLON_LINE_SUFFIX_RE = /(?::|%3a)(\d+)(?:(?::|%3a)(\d+))?(?:-(\d+)(?:(?::|%3a)(\d+))?)?$/i;

function splitTrailingColonLineSuffix(uriWithoutFragment) {
  const queryIdx = uriWithoutFragment.indexOf('?');
  const pathPart = queryIdx >= 0 ? uriWithoutFragment.slice(0, queryIdx) : uriWithoutFragment;
  const queryPart = queryIdx >= 0 ? uriWithoutFragment.slice(queryIdx) : '';
  const slashIdx = Math.max(pathPart.lastIndexOf('/'), pathPart.lastIndexOf('\\'));
  const dirPart = slashIdx >= 0 ? pathPart.slice(0, slashIdx + 1) : '';
  const basePart = slashIdx >= 0 ? pathPart.slice(slashIdx + 1) : pathPart;
  const match = basePart.match(COLON_LINE_SUFFIX_RE);
  if (!match || match.index <= 0) {
    return { uri: uriWithoutFragment, line: null, column: null };
  }
  const line = Number(match[1]);
  const col = match[2] !== undefined ? Number(match[2]) : null;
  const endLine = match[3] !== undefined ? Number(match[3]) : null;
  const endCol = match[4] !== undefined ? Number(match[4]) : null;
  if (!(Number.isInteger(line) && line > 0)) {
    return { uri: uriWithoutFragment, line: null, column: null };
  }
  if (col !== null && !(Number.isInteger(col) && col > 0)) {
    return { uri: uriWithoutFragment, line: null, column: null };
  }
  if (endLine !== null && !(Number.isInteger(endLine) && endLine > 0)) {
    return { uri: uriWithoutFragment, line: null, column: null };
  }
  if (endCol !== null && !(Number.isInteger(endCol) && endCol > 0)) {
    return { uri: uriWithoutFragment, line: null, column: null };
  }
  const strippedBase = basePart.slice(0, match.index);
  return {
    uri: `${dirPart}${strippedBase}${queryPart}`,
    line,
    column: col
  };
}

function normalizeRemoteFileUri(uri) {
  let s = String(uri || '').trim();
  let hasHashLineAnchor = false;
  const hashIdx = s.indexOf('#');
  if (hashIdx >= 0) {
    const before = s.slice(0, hashIdx);
    const rawFrag = s.slice(hashIdx + 1);
    const decodedFragSep = rawFrag.replace(/%2f/gi, '/').replace(/%5c/gi, '/');
    let decodedForAnchor = rawFrag;
    try { decodedForAnchor = decodeURIComponent(rawFrag); } catch { /* Keep raw fragment. */ }
    const lineAnchorExactRe = /^(?:L\d+(?:(?:C|:)\d+)?(?:-L?\d+(?:(?:C|:)\d+)?)?|\d+(?:-\d+)?)$/i;
    const isLineAnchor = lineAnchorExactRe.test(decodedFragSep) || lineAnchorExactRe.test(decodedForAnchor);
    const beforeWithoutColon = splitTrailingColonLineSuffix(before).uri;
    const isDocHeading = /\.(?:md|markdown|html?|rst|adoc|pdf)$/i.test(beforeWithoutColon) && /^[^/\\#?.]+$/.test(decodedFragSep);
    if (isLineAnchor) {
      hasHashLineAnchor = true;
      s = before;
    } else if (isDocHeading) {
      s = before;
    } else {
      const lineAnchorRe = /(?:#|%23)(?:L\d+(?:(?:C|:|%3a)\d+)?(?:-L?\d+(?:(?:C|:|%3a)\d+)?)?|\d+(?:-\d+)?)$/i;
      const docHeadingRe = /(\.(?:md|markdown|html?|rst|adoc|pdf)(?:(?::|%3a)\d+(?:(?::|%3a)\d+)?(?:-\d+(?:(?::|%3a)\d+)?)?)?)(?:#|%23)[^/\\#?.]+$/i;
      let tail = decodedFragSep;
      if (lineAnchorRe.test(tail)) {
        hasHashLineAnchor = true;
        tail = tail.replace(lineAnchorRe, '');
      } else if (docHeadingRe.test(tail)) {
        tail = tail.replace(docHeadingRe, '$1');
      }
      s = `${before}%23${tail.replaceAll('#', '%23')}`;
    }
  }
  return hasHashLineAnchor ? s : splitTrailingColonLineSuffix(s).uri;
}

export function resolveRemotePosixPath(uri) {
  if (typeof uri !== 'string' || !uri.trim()) throw new Error('文件路径无效');
  let parsed;
  try {
    parsed = new URL(normalizeRemoteFileUri(uri));
  } catch {
    throw new Error('文件路径格式无效');
  }
  if (parsed.protocol !== 'file:') throw new Error('仅支持文件链接');
  if (parsed.hostname && parsed.hostname.toLowerCase() !== 'localhost') throw new Error('仅支持当前主机文件路径');
  parsed.hash = '';
  parsed.search = '';
  let decoded;
  try {
    decoded = decodeURIComponent(parsed.pathname || '');
  } catch {
    throw new Error('文件路径编码无效');
  }
  if (!decoded.startsWith('/') || decoded.includes('\0')) throw new Error('远端文件路径无效');
  return decoded;
}

