import { readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { progressSnapshot } from './progress-core.mjs';
export * from './progress-core.mjs';

export function readProgress(appDataDir, conversationId, turns, steps, now = Date.now(), database = null, execution = null) {
  let task = null;
  try {
    const path = join(appDataDir, 'brain', conversationId, 'task.md');
    task = { markdown: readFileSync(path, 'utf8'), updatedAtMs: statSync(path).mtimeMs };
  } catch (error) { if (error.code !== 'ENOENT') throw error; }
  return progressSnapshot(task, conversationId, turns, steps, now, database, execution);
}
