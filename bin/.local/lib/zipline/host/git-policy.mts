// GIT_ALLOW_PROTOCOL overrides protocol.*.allow. Intersect the effective
// caller policy with the transports supported by Zipline, never widen it.
export function transports(settings: string, explicit: string | undefined, fromUser: string) {
  const rules = new Map<string, string>();
  if (explicit === undefined && settings) {
    // --null separates records; a newline inside a config value must not
    // be mistaken for a second transport rule.
    if (!settings.endsWith('\0')) throw Error('truncated Git transport policy');
    for (const row of settings.slice(0, -1).split('\0')) {
      const match = /^(protocol\.(?:(?:file|ssh|https)\.)?allow)\n(always|never|user)$/.exec(row);
      if (!match) throw Error('cannot verify Git transport policy');
      rules.set(match[1], match[2]);
    }
  }
  return ['ssh', 'https', 'file'].filter(protocol => {
    if (explicit !== undefined) return explicit.split(':').includes(protocol);
    const policy = rules.get(`protocol.${protocol}.allow`) ?? rules.get('protocol.allow') ?? (protocol === 'file' ? 'user' : 'always');
    return policy === 'always' || (policy === 'user' && fromUser === '1');
  }).join(':');
}

// Only names are needed. A selected driver must fail rather than silently
// passing through its input. No unvalidated name becomes a Git argument.
export function filterOverrides(keys: string) {
  if (keys && !keys.endsWith('\0')) throw Error('truncated Git configuration');
  const drivers = new Set<string>();
  for (const key of keys.split('\0')) {
    if (!key.startsWith('filter.') || !/\.(?:clean|smudge|process|required)$/.test(key)) continue;
    const driver = key.slice(0, key.lastIndexOf('.'));
    if (!/^filter\.[a-zA-Z0-9_.-]+$/.test(driver)) throw Error('invalid Git filter driver');
    drivers.add(driver);
  }
  return [...drivers].flatMap(d => [`${d}.process=`, `${d}.clean=/usr/bin/false`, `${d}.smudge=/usr/bin/false`, `${d}.required=true`]);
}
