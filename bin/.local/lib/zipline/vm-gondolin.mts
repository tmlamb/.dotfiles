import { createRequire } from 'node:module';
import type { Readable } from 'node:stream';
import type { Server as Listener } from 'node:net';
import type { IncomingHttpHeaders } from 'node:http';
import type { NetworkPolicy } from './vm-network.mts';

// The pinned SDK lives outside the checkout. Only depend on the surface used
// by the controller; native capabilities must also be checked at runtime.
interface NativePolicy {
  allow_websockets: boolean;
  rules: { block_internal_ranges: boolean; allowed_hosts: string[] };
}
interface Server {
  openIngressStream?: unknown;
  transport?: { request(method: 'policy_update', body: { policy: NativePolicy }): Promise<unknown> };
  nativeNetwork?: { net?: { config?: { policy?: NativePolicy } } };
}
interface GuestProcess extends Promise<{ ok: boolean; exitCode: number; stdout: string }> {
  stdout: Readable;
}
export interface Guest {
  server: Server;
  id: string;
  exec(args: string[], options?: {
    stdin?: Buffer | Readable; stdout?: 'inherit' | 'pipe'; stderr?: 'inherit' | 'ignore'; signal?: AbortSignal;
  }): GuestProcess;
  close(): Promise<void>;
}

export async function loadGondolin(runtime: string) {
  const resolve = createRequire(`${runtime}/package.json`).resolve;
  const { VM, createHttpHooks, IngressGateway } = await import(resolve('@earendil-works/gondolin'));
  return { create: (options: object): Promise<Guest> => VM.create(options), createHttpHooks, IngressGateway };
}

interface GatewayOptions {
  listenHost: string; listenPort: number; allowWebSockets: boolean; upstreamHeaderTimeoutMs: number;
  hooks: { isAllowed(request: { headers: IncomingHttpHeaders; clientIp: string }): boolean };
}
export type Gateway = new (server: Server, routes: { getRoutes(): { prefix: string; port: number; stripPrefix: boolean }[] }) => {
  listen(options: GatewayOptions): Promise<{ close(): Promise<void> }>;
  server?: Listener;
};

// VM.enableIngress caches closed gateways and consults guest-writable routes.
// Use one gateway per host-owned route and require access to upgraded sockets.
export async function listenIngress(vm: Guest, Gateway: Gateway, options: GatewayOptions) {
  if (typeof vm.server?.openIngressStream !== 'function') throw new Error('Unsupported Gondolin ingress API');
  const route = { prefix: '/', port: options.listenPort, stripPrefix: false };
  const gateway = new Gateway(vm.server, { getRoutes: () => [route] });
  const access = await gateway.listen(options);
  if (!gateway.server?.on) {
    await access.close();
    throw new Error('Gondolin ingress listener unavailable');
  }
  return { server: gateway.server, close: () => access.close() };
}

// Gondolin 0.15 exposes policy_update to its SDK for secret changes, but not
// yet for live host lists. Require the native rules and an acknowledged update.
// Never keep a VM running with an uncertain (possibly stale) DNS permission.
export function liveNetwork(vm: Guest, policy: NetworkPolicy, fatal: () => void) {
  const { transport, nativeNetwork } = vm.server;
  const base = nativeNetwork?.net?.config?.policy;
  if (!base?.rules?.block_internal_ranges || base.allow_websockets !== false ||
      JSON.stringify(base.rules.allowed_hosts) !== JSON.stringify(policy.hosts()) || !transport?.request) {
    throw new Error('Gondolin native DNS policy unavailable');
  }
  const channel = transport;
  let pending = false;
  return { list: policy.list, async change(key: string, action: string) {
    if (pending) throw new Error('Network update in progress');
    const { hosts, commit } = policy.propose(key, action);
    if (JSON.stringify(policy.hosts()) === JSON.stringify(hosts)) return commit();
    pending = true;
    let expired = false;
    const timer = setTimeout(() => { expired = true; fatal(); }, 5000);
    try {
      // Deny before narrowing native DNS; never persist broader access before acknowledgement.
      if (action === 'revoke') commit();
      await channel.request('policy_update', { policy: {
        ...base, rules: { ...base.rules, allowed_hosts: hosts },
      } });
      if (expired) throw new Error('Network update timed out');
      if (action !== 'revoke') commit();
      pending = false;
    } catch (error) {
      if (!expired) fatal();
      throw error;
    } finally {
      clearTimeout(timer);
    }
  } };
}
