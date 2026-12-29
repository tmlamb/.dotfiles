// Substitute the endpoint in the disposable controller only, never the host broker.
import { dirname } from 'node:path';
import { piProfile as hostProfile } from './real-pi.mjs';
export { installPi } from './real-pi.mjs';
export const brokerSocket = `${dirname(import.meta.dirname)}/fake.sock`;
export function piProfile(home) {
  const profile = hostProfile(home);
  profile.defaults = { defaultProvider: 'openai-codex', defaultModel: 'fixture', tuiMode: 'regular' };
  return profile;
}
