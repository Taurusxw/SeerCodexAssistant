/* Vendored renderer repair from codex-hotpatch/attachment-repair 1.0.0.
MIT License

Copyright (c) 2026 Taurusxw

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
*/

export function repairAttachmentCachesInRenderer(mode = 'apply') {
  const marker = '__seerOfficeCacheFix20261030v1';
  const retentionMs = 60_000;
  const existing = window[marker];
  const recordsOf = fix => fix.records ?? new Map([[fix.cache, fix]]);
  if (mode === 'undo') {
    if (!existing) return { state: 'inactive', restoredQueries: 0 };
    let restoredQueries = 0;
    for (const record of recordsOf(existing).values()) {
      record.stop();
      for (const [query, previous] of record.saved) {
        if (query.gcTime === existing.retentionMs && query.options.gcTime === 0) {
          query.gcTime = previous;
          query.scheduleGc();
          restoredQueries++;
        }
      }
    }
    delete window[marker];
    return { state: 'inactive', restoredQueries };
  }
  if (existing) {
    return {
      state: 'active', retentionMs: existing.retentionMs,
      cacheCount: recordsOf(existing).size,
      retainedQueries: [...recordsOf(existing).values()].reduce((n, r) => n + r.saved.size, 0),
    };
  }
  if (mode === 'status') return { state: 'inactive' };
  if (mode !== 'apply') throw new Error('未知操作。');

  const root = window.__codexRoot?._internalRoot?.current;
  if (!root) throw new Error('未识别到当前版本的 Codex 界面。');
  const caches = new Set();
  const seen = new Set();
  const stack = [root];
  while (stack.length) {
    const fiber = stack.pop();
    if (!fiber || seen.has(fiber)) continue;
    seen.add(fiber);
    if (seen.size > 100_000) throw new Error('界面结构超出本次适配范围。');
    let hook = fiber.memoizedState;
    for (let i = 0; hook && i < 200; i++, hook = hook.next) {
      const scope = hook.memoizedState?.current;
      if (!scope?.query || typeof scope.get !== 'function' || typeof scope.watch !== 'function') continue;
      const cache = scope.queryClient?.getQueryCache?.();
      if (cache && typeof cache.subscribe === 'function' && typeof cache.getAll === 'function') caches.add(cache);
    }
    stack.push(fiber.sibling, fiber.child);
  }
  if (!caches.size) throw new Error('未找到附件准备使用的查询缓存，本次未应用修复。');

  const records = new Map();
  try {
    for (const cache of caches) {
      const saved = new Map();
      const retain = query => {
        if (query?.queryKey?.[0] !== 'pages' || query.queryKey?.[1] !== 'creation-capabilities' ||
            query.options?.gcTime !== 0 || query.gcTime >= retentionMs) return;
        if (typeof query.updateGcTime !== 'function' || typeof query.scheduleGc !== 'function') {
          throw new Error('当前版本的缓存接口已变化。');
        }
        if (!saved.has(query)) saved.set(query, query.gcTime);
        query.updateGcTime(retentionMs);
        query.scheduleGc();
      };
      const stop = cache.subscribe(event => {
        if (event.type === 'removed') saved.delete(event.query);
        else retain(event.query);
      });
      records.set(cache, { cache, saved, stop });
      cache.getAll().forEach(retain);
    }
  } catch (error) {
    for (const record of records.values()) {
      record.stop();
      for (const [query, previous] of record.saved) {
        query.gcTime = previous;
        query.scheduleGc();
      }
    }
    throw error;
  }
  window[marker] = { version: 1, retentionMs, records };
  return {
    state: 'active', retentionMs, cacheCount: records.size,
    retainedQueries: [...records.values()].reduce((n, r) => n + r.saved.size, 0),
  };
}
