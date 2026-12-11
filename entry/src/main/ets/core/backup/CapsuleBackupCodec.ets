import { FILTER_CONFIG_JSON, LAST_PROXY_MODE, LAST_PROXY_NETWORK_KEY } from '../constants/StorageKeys';
import {
  KEY_PROXY_MODE, KEY_PROXY_ENABLED, KEY_CHAIN_ADVANCED, KEY_NETWORK_AUTOMATION, KEY_GROUP_SELECTIONS,
  KEY_PENDING_PREFERRED_NODE, KEY_REFRESH_AFTER_SWITCH, KEY_AUTO_SELECT_ON_START, KEY_MIXED_PORT,
  KEY_CONTROLLER_PORT, KEY_AUTO_PROBE_INTERVAL_SEC, KEY_AUTO_SWITCH_COOLDOWN_SEC, KEY_AUTO_SWITCH_ENABLED
} from '../../proxy/core/ProxySettings';

export const CAPSULE_FORMAT: string = 'arkweb-capsule';
export const CAPSULE_VERSION: number = 3;
export const LEGACY_PLAINTEXT_CAPSULE_VERSION: number = 2;
export const ENCRYPTED_CAPSULE_VERSION: number = 1;
export const CAPSULE_EXTENSION: string = '.arkwebbackup';
export const MAX_CAPSULE_BYTES: number = 64 * 1024 * 1024;
export const CHAIN_SETTING: string = 'chain';
const SUBSCRIPTION_ID: RegExp = /^[A-Za-z0-9_-]{1,128}$/;

export type CapsuleValue = string | number | boolean | null;

export interface CapsuleSetting {
  id: string;
  value: CapsuleValue;
}

export interface CapsuleSubscription {
  id: string;
  name: string;
  url: string;
  urlEncrypted: string;
  updatedAt: number;
  nodeCount: number;
  updateIntervalHours: number;
  active: boolean;
  enabled?: boolean;
}

export interface CapsuleSubscriptionCopy {
  record: CapsuleSubscription;
  yaml: string | null;
}

export interface CapsuleSnapshot {
  settings: Array<CapsuleSetting>;
  subscriptions: Array<CapsuleSubscriptionCopy>;
  activeSubscription: string;
}

export interface CapsuleEnvelope {
  format: string;
  version: number;
  snapshot?: CapsuleSnapshot;
  salt?: string;
  iv?: string;
  contents?: string;
}

class CapsuleField {
  id: string;
  key: string;
  type: string;

  constructor(id: string, key: string, type: string) {
    this.id = id;
    this.key = key;
    this.type = type;
  }
}

// IDs are the portable format. Each app supplies its own namespaced storage keys.
export const CAPSULE_FIELDS: Array<CapsuleField> = [
  new CapsuleField('nodeFilter', FILTER_CONFIG_JSON, 'string'),
  new CapsuleField('mode', KEY_PROXY_MODE, 'string'),
  new CapsuleField('enabled', KEY_PROXY_ENABLED, 'boolean'),
  new CapsuleField('lastMode', LAST_PROXY_MODE, 'string'),
  new CapsuleField('lastNetwork', LAST_PROXY_NETWORK_KEY, 'string'),
  new CapsuleField(CHAIN_SETTING, KEY_CHAIN_ADVANCED, 'string'),
  new CapsuleField('networkAutomation', KEY_NETWORK_AUTOMATION, 'string'),
  new CapsuleField('groupSelections', KEY_GROUP_SELECTIONS, 'string'),
  new CapsuleField('preferredNode', KEY_PENDING_PREFERRED_NODE, 'string'),
  new CapsuleField('refreshAfterSwitch', KEY_REFRESH_AFTER_SWITCH, 'boolean'),
  new CapsuleField('autoSelect', KEY_AUTO_SELECT_ON_START, 'boolean'),
  new CapsuleField('mixedPort', KEY_MIXED_PORT, 'number'),
  new CapsuleField('controllerPort', KEY_CONTROLLER_PORT, 'number'),
  new CapsuleField('probeInterval', KEY_AUTO_PROBE_INTERVAL_SEC, 'number'),
  new CapsuleField('switchCooldown', KEY_AUTO_SWITCH_COOLDOWN_SEC, 'number'),
  new CapsuleField('autoSwitch', KEY_AUTO_SWITCH_ENABLED, 'boolean')
];

export function isCapsuleSubscriptionId(value: string): boolean {
  return typeof value === 'string' && SUBSCRIPTION_ID.test(value);
}

export function invalidCapsule(): Error {
  return new Error('备份格式无效或版本暂不支持');
}

export function readCapsuleSnapshot(snapshot: CapsuleSnapshot | undefined, legacy: boolean): CapsuleSnapshot {
  if (!snapshot || typeof snapshot !== 'object' || !Array.isArray(snapshot.settings) ||
    !Array.isArray(snapshot.subscriptions) || typeof snapshot.activeSubscription !== 'string') {
    throw invalidCapsule();
  }
  const settings: Array<CapsuleSetting> = [];
  const settingIds: Set<string> = new Set<string>();
  for (const setting of snapshot.settings) {
    if (!setting || typeof setting.id !== 'string') {
      throw invalidCapsule();
    }
    const field: CapsuleField | undefined = CAPSULE_FIELDS.find((entry: CapsuleField): boolean =>
      entry.id === setting.id);
    if (!field && legacy) {
      continue;
    }
    if (!field || settingIds.has(setting.id) || (setting.value !== null && typeof setting.value !== field.type) ||
      (typeof setting.value === 'number' && !Number.isFinite(setting.value))) {
      throw invalidCapsule();
    }
    settingIds.add(setting.id);
    settings.push({ id: setting.id, value: setting.value });
  }
  if (settings.length !== CAPSULE_FIELDS.length) {
    throw invalidCapsule();
  }
  const subscriptionIds: Set<string> = new Set<string>();
  for (const copy of snapshot.subscriptions) {
    if (!copy || !copy.record || !isCapsuleSubscriptionId(copy.record.id) || subscriptionIds.has(copy.record.id) ||
      typeof copy.record.name !== 'string' || typeof copy.record.url !== 'string' ||
      typeof copy.record.urlEncrypted !== 'string' || typeof copy.record.active !== 'boolean' ||
      (copy.record.enabled !== undefined && typeof copy.record.enabled !== 'boolean') ||
      !Number.isFinite(copy.record.updatedAt) || !Number.isFinite(copy.record.nodeCount) ||
      !Number.isFinite(copy.record.updateIntervalHours) || (copy.yaml !== null && typeof copy.yaml !== 'string')) {
      throw invalidCapsule();
    }
    subscriptionIds.add(copy.record.id);
  }
  if (snapshot.activeSubscription.length > 0 && !subscriptionIds.has(snapshot.activeSubscription)) {
    throw invalidCapsule();
  }
  return { settings: settings, subscriptions: snapshot.subscriptions, activeSubscription: snapshot.activeSubscription };
}
