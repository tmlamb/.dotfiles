// Private, argv-only entry point for the remaining shell adapters. Not part
// of the public CLI. Call domain functions directly from TypeScript.
import { readFileSync } from 'node:fs';
import { report } from './shared/process.mts';
import { matchingContexts, parseManifest, parseScope, workspaceKey } from './shared/workspace.mts';

const input = () => readFileSync(0, 'utf8');
const json = (value: unknown) => console.log(JSON.stringify(value));
function rows(lines: string[]) { for (const line of lines) console.log(line); }

async function dispatch([action, ...args]: string[]) {
  const [path, arg, ...rest] = args;
  switch (action) {
    case 'task-branches': return (await import('./task-github.mts')).cleanupBranches(input(), path === 'remove');
    case 'task-check': return json(await (await import('./task-github.mts')).checkPulls(path, arg));
    case 'git': return (await import('./host/git.mts')).gitTask(args);
    case 'windows': return (await import('./host/windows.mts')).launch(args);
    case 'editor': return console.log((await import('./shared/config.mts')).sessionEditor(args));
    case 'session': return (await import('./host/tmux.mts')).checkSession(args);
    case 'close': return (await import('./host/tmux.mts')).closeSession(path, arg);
    case 'describe': return json((await import('./host/sessions.mts')).describe(path, arg, rest[0], rest[1], rest[2], rest[3]));
    case 'validate': {
      const policy = (await import('./host/paths.mts')).validate(path, path === 'directory' ? [arg] : [arg, ...rest], rest[0]);
      if (policy) json(policy);
      return;
    }
    case 'workspaces': return rows((await import('./host/picker.mts')).workspaceRows(args));
    case 'network-menu': {
      const result = (await import('./host/network-menu.mts')).editNetwork(path, arg, rest[0] === 'context');
      if (result) console.log(result);
      return;
    }
    case 'repos': return rows((await import('./host/picker.mts')).repoRows(input()));
    case 'manifest': return json(parseManifest(input()));
    case 'contexts': case 'membership': return rows(matchingContexts(path, arg, action === 'membership'));
    case 'snapshot': return json((await import('./host/paths.mts')).snapshot(path, arg, rest[0] === 'stdin' ? input() : undefined));
    case 'stage-context': return (await import('./host/context.mts')).stageContext(path, arg, rest[0], input());
    case 'context-action': return console.log((await import('./host/context.mts')).chooseContextAction(path, arg === 'restore'));
    case 'remove-member': return json((await import('./host/context.mts')).removeMember(parseManifest(input())));
    case 'key': return console.log(workspaceKey(JSON.parse(input())));
    case 'preflight': return console.log(workspaceKey(parseScope(input())));
    case 'launch-plan': {
      const { state, sources } = (await import('./host/preflight.mts')).launchPlan(path, input());
      return console.log(`${state}\t${JSON.stringify(sources)}`);
    }
    case 'resolve-disk': return console.log((await import('./storage/state.mts')).resolveDisk(path, arg, rest[0] === 'backup'));
    case 'label': return console.log((await import('./storage/inventory.mts')).inspect(path)?.label ?? 'unknown');
    case 'profile': return console.log((await import('./storage/disks.mts')).toggleProfile(path, arg));
    case 'backup': return (await import('./storage/disks.mts')).backup(path);
    case 'reset': return (await import('./storage/disks.mts')).reset(path, arg, rest[0]);
    case 'restore': return (await import('./storage/disks.mts')).restore(path, arg, rest[0]);
    case 'list': case 'backups': return (await import('./storage/inventory.mts')).list(path, action === 'backups');
    case 'review': case 'summary': return (await import('./storage/inventory.mts')).review(path, action === 'summary');
    case 'related': {
      const scope = JSON.parse(input());
      const paths = new Set([scope.selected, scope.context, ...(scope.worktrees ?? [])].filter(Boolean));
      for (const row of (await import('./storage/inventory.mts')).inventory(path)) {
        if (row.name !== arg && row.paths.some(p => typeof p === 'string' && paths.has(p)))
          console.log(`Zipline: related disk ${row.id}: ${row.label}`);
      }
      return;
    }
    default: throw Error('unknown Zipline adapter command');
  }
}
await report(() => dispatch(process.argv.slice(2)));
