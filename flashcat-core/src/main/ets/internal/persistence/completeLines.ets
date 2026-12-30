/**
 * Splits batch data into complete NDJSON lines, dropping a torn trailing
 * fragment. Sealed segments never hold one; a batch written by an earlier
 * version (appended without a commit marker) can, and shipping it would make
 * the intake reject the whole request and DROP up to 512 KB of good events.
 */
export function completeLines(data: string): string[] {
  const lines: string[] = data.split('\n').filter((l: string) => l.length > 0);
  if (lines.length === 0) {
    return lines;
  }
  if (!data.endsWith('\n')) {
    const last: string = lines[lines.length - 1];
    let torn: boolean = true;
    try {
      JSON.parse(last);
      torn = false;
    } catch (_e) {
      torn = true;
    }
    if (torn) {
      lines.pop();
    }
  }
  return lines;
}
