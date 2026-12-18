import { taskpool, util } from '@kit.ArkTS';
import { appLogger } from '../../core/logging/SafeLogger';
import {
  ParsedSubscriptionData, SubscriptionParseResult, parseSubscriptionTextFallback, parseSubscriptionYaml
} from './SubscriptionLoader';
import {
  PooledSubscriptionInput, mergeSubscriptionPools, serializeParsedSubscriptionCache,
  tryDeserializeParsedSubscriptionCache
} from './Subscriptions';

const CACHE_OFFLOAD_BYTES: number = 48 * 1024;

// Workers only call imported pure functions. Never send a registry, loader or UI model.
@Concurrent
export function parseYamlConcurrent(yaml: string): ParsedSubscriptionData {
  return parseSubscriptionYaml(yaml);
}

@Concurrent
export function parseFallbackConcurrent(text: string): SubscriptionParseResult {
  return parseSubscriptionTextFallback(text);
}

@Concurrent
export function mergePoolsConcurrent(inputs: Array<PooledSubscriptionInput>): ParsedSubscriptionData {
  return mergeSubscriptionPools(inputs);
}

@Concurrent
export function deserializeParsedCacheConcurrent(json: string, yaml: string): ParsedSubscriptionData | null {
  return tryDeserializeParsedSubscriptionCache(json, yaml);
}

@Concurrent
export function serializeParsedCacheConcurrent(yaml: string, data: ParsedSubscriptionData): string {
  return serializeParsedSubscriptionCache(yaml, data);
}

// The Node regression harness supplies the ArkTS kit without a TaskPool runtime.
function hasTaskPool(): boolean {
  try {
    return typeof taskpool.execute === 'function';
  } catch (_) {
    return false;
  }
}

export async function parseLargeYaml(yaml: string): Promise<ParsedSubscriptionData> {
  if (!hasTaskPool()) { return parseSubscriptionYaml(yaml); }
  try {
    const task = new taskpool.GenericsTask<[string], ParsedSubscriptionData>(parseYamlConcurrent, yaml);
    return await taskpool.execute<[string], ParsedSubscriptionData>(task, taskpool.Priority.HIGH);
  } catch (_) {
    appLogger.warn('ProxyParserTask', 'YAML worker failed; parsing inline');
    return parseSubscriptionYaml(yaml);
  }
}

export async function parseLargeFallback(text: string): Promise<SubscriptionParseResult> {
  if (!hasTaskPool()) { return parseSubscriptionTextFallback(text); }
  try {
    const task = new taskpool.GenericsTask<[string], SubscriptionParseResult>(parseFallbackConcurrent, text);
    return await taskpool.execute<[string], SubscriptionParseResult>(task, taskpool.Priority.HIGH);
  } catch (_) {
    appLogger.warn('ProxyParserTask', 'Fallback worker failed; parsing inline');
    return parseSubscriptionTextFallback(text);
  }
}

export async function mergeLargePool(inputs: Array<PooledSubscriptionInput>): Promise<ParsedSubscriptionData> {
  if (!hasTaskPool()) { return mergeSubscriptionPools(inputs); }
  try {
    const task = new taskpool.GenericsTask<[Array<PooledSubscriptionInput>], ParsedSubscriptionData>(
      mergePoolsConcurrent, inputs);
    return await taskpool.execute<[Array<PooledSubscriptionInput>], ParsedSubscriptionData>(task, taskpool.Priority.HIGH);
  } catch (_) {
    appLogger.warn('ProxyParserTask', 'Pool worker failed; merging inline');
    return mergeSubscriptionPools(inputs);
  }
}

export async function deserializeCache(json: string, yaml: string): Promise<ParsedSubscriptionData | null> {
  if (!hasTaskPool() || (json.length + yaml.length < CACHE_OFFLOAD_BYTES &&
    new util.TextEncoder().encodeInto(json + yaml).byteLength < CACHE_OFFLOAD_BYTES)) {
    return tryDeserializeParsedSubscriptionCache(json, yaml);
  }
  try {
    const task = new taskpool.GenericsTask<[string, string], ParsedSubscriptionData | null>(
      deserializeParsedCacheConcurrent, json, yaml);
    return await taskpool.execute<[string, string], ParsedSubscriptionData | null>(task, taskpool.Priority.HIGH);
  } catch (_) {
    appLogger.warn('ProxyParserTask', 'Cache read worker failed; decoding inline');
    return tryDeserializeParsedSubscriptionCache(json, yaml);
  }
}

export async function serializeCache(yaml: string, data: ParsedSubscriptionData): Promise<string> {
  if (!hasTaskPool() || (yaml.length < CACHE_OFFLOAD_BYTES &&
    new util.TextEncoder().encodeInto(yaml).byteLength < CACHE_OFFLOAD_BYTES)) {
    return serializeParsedSubscriptionCache(yaml, data);
  }
  try {
    const task = new taskpool.GenericsTask<[string, ParsedSubscriptionData], string>(
      serializeParsedCacheConcurrent, yaml, data);
    return await taskpool.execute<[string, ParsedSubscriptionData], string>(task, taskpool.Priority.HIGH);
  } catch (_) {
    appLogger.warn('ProxyParserTask', 'Cache write worker failed; encoding inline');
    return serializeParsedSubscriptionCache(yaml, data);
  }
}
