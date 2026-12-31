// Host-only adapter. Python has already checked the Lab allowlist, ancestry,
// file policy and lease. Use the same final Git grant as the HTTPS proxy, but
// only with the App token on stdin. Never fall back to the workstation login.
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { allowsUpdate, gitAuthorization, githubGrant } from '../shared/github.mts';

const [repo, ref, expected, head] = process.argv.slice(2);
const grant = githubGrant(repo, 'dev');
if (!allowsUpdate(grant, ref, expected || '0'.repeat(40), head)) process.exit(1);
const authorization = gitAuthorization(readFileSync(0, 'utf8'));
const result = spawnSync('/usr/bin/git', [
  '--config-env=http.https://github.com/.extraHeader=ZIPLINE_GIT_AUTH',
  '-c', 'http.followRedirects=false', '-c', 'core.hooksPath=/dev/null',
  'push', '--no-verify', '--no-follow-tags', `--force-with-lease=${grant.ref}:${expected}`,
  grant.url, `${head}:${grant.ref}`,
], {
  stdio: 'ignore', timeout: 80_000, killSignal: 'SIGKILL',
  env: { ...process.env, ZIPLINE_GIT_AUTH: `Authorization: ${authorization}` },
});
process.exitCode = result.status ?? 1;
