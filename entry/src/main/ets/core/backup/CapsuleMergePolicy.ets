import {
  CapsuleSetting, CapsuleSnapshot, CapsuleSubscription, CapsuleSubscriptionCopy, CapsuleValue,
  invalidCapsule, readCapsuleSnapshot
} from './CapsuleBackupCodec';
import { NetworkAutomationConfig, WifiSsidRule } from '../../contracts/NetworkAutomationContracts';
import { GroupSelectionEntry } from '../../proxy/core/ProxySettings';

/** Only counts go to the confirmation dialog. Never display URLs, rules or secrets there. */
export interface CapsuleMergePlan {
  snapshot: CapsuleSnapshot;
  added: number;
  subscriptionsInConflict: number;
  settingsInConflict: number;
  changed: boolean;
}

function detached(copy: CapsuleSubscriptionCopy): CapsuleSubscriptionCopy {
  // The YAML strings are immutable and can be large. Duplicate only the small
  // record that the receiving vault and active-selection pass will modify.
  const r: CapsuleSubscription = copy.record;
  const record: CapsuleSubscription = {
    id: r.id, name: r.name, url: r.url, urlEncrypted: '', updatedAt: r.updatedAt,
    nodeCount: r.nodeCount, updateIntervalHours: r.updateIntervalHours, active: r.active
  };
  if (r.enabled !== undefined) { record.enabled = r.enabled; }
  return { record: record, yaml: copy.yaml };
}

function sameSubscription(a: CapsuleSubscriptionCopy, b: CapsuleSubscriptionCopy): boolean {
  return a.record.url === b.record.url && a.record.name === b.record.name &&
    a.record.updateIntervalHours === b.record.updateIntervalHours &&
    (a.record.enabled !== false) === (b.record.enabled !== false) && (a.yaml === b.yaml ||
      (b.yaml === null && /^https?:\/\//i.test(b.record.url)));
}

function mergeSubscriptions(plan: CapsuleMergePlan, incoming: CapsuleSnapshot, replace: boolean): void {
  const rows: Array<CapsuleSubscriptionCopy> = plan.snapshot.subscriptions;
  const byId: Map<string, number> = new Map<string, number>();
  const byUrl: Map<string, number> = new Map<string, number>();
  const used: Set<number> = new Set<number>();
  for (let i = 0; i < rows.length; i++) {
    const row: CapsuleSubscription = rows[i].record;
    byId.set(row.id, i);
    if (/^https?:\/\//i.test(row.url) && !byUrl.has(row.url)) { byUrl.set(row.url, i); }
  }
  let requested: string = '';
  for (const copy of incoming.subscriptions) {
    const r: CapsuleSubscription = copy.record;
    // A portable archive must not supply a pre-sealed value from another device.
    if (r.urlEncrypted.length > 0 || (copy.yaml === null && !/^https?:\/\//i.test(r.url))) {
      throw invalidCapsule();
    }
    const idIndex: number | undefined = byId.get(r.id);
    const urlIndex: number | undefined = byUrl.get(r.url);
    // An ID and a URL pointing at two different local records must never
    // silently replace either of them or move their active selection.
    if (idIndex !== undefined && urlIndex !== undefined && idIndex !== urlIndex &&
      rows[idIndex].record.url !== r.url) { throw invalidCapsule(); }
    const index: number | undefined = idIndex ?? urlIndex;
    let selectedId: string = r.id;
    if (index === undefined) {
      rows.push(detached(copy));
      plan.added++;
      plan.changed = true;
    } else {
      if (used.has(index)) { throw invalidCapsule(); }
      used.add(index);
      const existing: CapsuleSubscriptionCopy = rows[index];
      selectedId = existing.record.id;
      if (!sameSubscription(existing, copy)) {
        plan.subscriptionsInConflict++;
        if (replace) {
          const next: CapsuleSubscriptionCopy = detached(copy);
          next.record.id = selectedId;
          if (next.yaml === null && next.record.url === existing.record.url) {
            next.yaml = existing.yaml;
            next.record.nodeCount = existing.record.nodeCount;
            next.record.updatedAt = existing.record.updatedAt;
          }
          rows[index] = next;
          plan.changed = true;
        }
      }
    }
    if (r.id === incoming.activeSubscription) { requested = selectedId; }
  }
  if (rows.length > 1024) { throw invalidCapsule(); }
  const active: string = plan.snapshot.activeSubscription;
  if (requested && requested !== active) {
    if (active) { plan.settingsInConflict++; }
    if (!active || replace) {
      plan.snapshot.activeSubscription = requested;
      plan.changed = true;
    }
  }
  for (const row of rows) { row.record.active = row.record.id === plan.snapshot.activeSubscription; }
}

function mergeGroups(plan: CapsuleMergePlan, local: string, incoming: string, replace: boolean): string {
  const groups: Array<GroupSelectionEntry> = JSON.parse(local);
  const additions: Array<GroupSelectionEntry> = JSON.parse(incoming);
  if (!Array.isArray(groups) || !Array.isArray(additions)) { throw invalidCapsule(); }
  const positions: Map<string, number> = new Map<string, number>();
  for (let i = 0; i < groups.length; i++) {
    if (!groups[i] || typeof groups[i].group !== 'string' || typeof groups[i].node !== 'string') {
      throw invalidCapsule();
    }
    positions.set(groups[i].group, i);
  }
  let changed: boolean = false;
  for (const group of additions) {
    if (!group || typeof group.group !== 'string' || !group.group || typeof group.node !== 'string') {
      throw invalidCapsule();
    }
    const index: number | undefined = positions.get(group.group);
    if (index === undefined) {
      positions.set(group.group, groups.length);
      groups.push(group);
      changed = true;
    } else if (groups[index].node !== group.node) {
      plan.settingsInConflict++;
      if (replace) { groups[index] = group; changed = true; }
    }
  }
  return changed ? JSON.stringify(groups) : local;
}

function ruleKey(rule: WifiSsidRule): string {
  if (!rule || typeof rule.id !== 'string' || !rule.id || typeof rule.pattern !== 'string' ||
    !rule.pattern.trim() || typeof rule.enabled !== 'boolean' ||
    !/^(exact|prefix|contains|wildcard)$/.test(rule.matchMode) ||
    !/^(keep|disable_proxy|enable_standard|enable_chained)$/.test(rule.action)) { throw invalidCapsule(); }
  return rule.matchMode + '/' + rule.pattern.trim().toLowerCase();
}

function mergeAutomation(plan: CapsuleMergePlan, local: string, incoming: string, replace: boolean): string {
  const current: NetworkAutomationConfig = JSON.parse(local);
  const backup: NetworkAutomationConfig = JSON.parse(incoming);
  if (!current || !backup || !Array.isArray(current.ssidRules) || !Array.isArray(backup.ssidRules)) {
    throw invalidCapsule();
  }
  const rules: Array<WifiSsidRule> = current.ssidRules;
  const added: Array<WifiSsidRule> = backup.ssidRules;
  const positions: Map<string, number> = new Map<string, number>();
  const ids: Map<string, number> = new Map<string, number>();
  for (let i = 0; i < rules.length; i++) {
    positions.set(ruleKey(rules[i]), i);
    ids.set(rules[i].id, i);
  }
  current.ssidRules = [];
  backup.ssidRules = [];
  const different: boolean = JSON.stringify(current) !== JSON.stringify(backup);
  if (different) { plan.settingsInConflict++; }
  let changed: boolean = different && replace;
  for (const rule of added) {
    const key: string = ruleKey(rule);
    const idIndex: number | undefined = ids.get(rule.id);
    const keyIndex: number | undefined = positions.get(key);
    if (idIndex !== undefined && keyIndex !== undefined && idIndex !== keyIndex) { throw invalidCapsule(); }
    const index: number | undefined = idIndex ?? keyIndex;
    if (index === undefined) {
      ids.set(rule.id, rules.length);
      positions.set(key, rules.length);
      rules.push(rule);
      changed = true;
    } else {
      const previous: WifiSsidRule = rules[index];
      if (key !== ruleKey(previous) || previous.action !== rule.action ||
        previous.enabled !== rule.enabled || previous.note !== rule.note) {
        plan.settingsInConflict++;
        if (replace) {
          positions.delete(ruleKey(previous));
          positions.set(key, index);
          rule.id = previous.id;
          rules[index] = rule;
          changed = true;
        }
      }
    }
  }
  if (!changed) { return local; }
  const result: NetworkAutomationConfig = replace ? backup : current;
  result.ssidRules = rules;
  return JSON.stringify(result);
}

function mergeValue(plan: CapsuleMergePlan, id: string, local: CapsuleValue, incoming: CapsuleValue,
  replace: boolean): CapsuleValue {
  // Port ownership and the last network approval belong to this installation.
  if (id === 'mixedPort' || id === 'controllerPort' || id === 'lastNetwork' ||
    incoming === null || incoming === '' || incoming === local) { return local; }
  if (local === null || local === '') {
    // Validate structured data before a fresh installation can adopt it.
    if (typeof incoming === 'string' && id === 'groupSelections') {
      return mergeGroups(plan, '[]', incoming, false);
    }
    if (typeof incoming === 'string' && id === 'networkAutomation') {
      const rules: NetworkAutomationConfig = JSON.parse(incoming);
      if (!rules || !Array.isArray(rules.ssidRules)) { throw invalidCapsule(); }
      for (const rule of rules.ssidRules) { ruleKey(rule); }
    }
    return incoming;
  }
  if (typeof local === 'string' && typeof incoming === 'string') {
    if (id === 'groupSelections') { return mergeGroups(plan, local, incoming, replace); }
    if (id === 'networkAutomation') { return mergeAutomation(plan, local, incoming, replace); }
  }
  plan.settingsInConflict++;
  return replace ? incoming : local;
}

/** Build the complete union before writing either registry. Neither input is mutated. */
export function planCapsuleMerge(local: CapsuleSnapshot, backup: CapsuleSnapshot, replace: boolean): CapsuleMergePlan {
  const snapshot: CapsuleSnapshot = readCapsuleSnapshot(local, false);
  const incoming: CapsuleSnapshot = readCapsuleSnapshot(backup, false);
  snapshot.subscriptions = snapshot.subscriptions.map((copy: CapsuleSubscriptionCopy): CapsuleSubscriptionCopy =>
    detached(copy));
  const plan: CapsuleMergePlan = {
    snapshot: snapshot, added: 0, subscriptionsInConflict: 0, settingsInConflict: 0, changed: false
  };
  mergeSubscriptions(plan, incoming, replace);
  for (const field of snapshot.settings) {
    const imported: CapsuleSetting | undefined = incoming.settings.find((entry: CapsuleSetting): boolean =>
      entry.id === field.id);
    if (imported === undefined) { throw invalidCapsule(); }
    const value: CapsuleValue = mergeValue(plan, field.id, field.value, imported.value, replace);
    if (value !== field.value) { field.value = value; plan.changed = true; }
  }
  const storedSchedule: boolean = local.settings.some((setting: CapsuleSetting): boolean =>
    setting.id === 'probeInterval' && typeof setting.value === 'number');
  const importedSchedule: boolean = incoming.settings.some((setting: CapsuleSetting): boolean =>
    setting.id === 'probeInterval' && typeof setting.value === 'number');
  const threshold: number | undefined = importedSchedule ? incoming.minGainMs : undefined;
  if (threshold !== undefined && threshold !== snapshot.minGainMs) {
    if (storedSchedule && snapshot.minGainMs !== undefined) { plan.settingsInConflict++; }
    if (!storedSchedule || snapshot.minGainMs === undefined || replace) {
      snapshot.minGainMs = threshold;
      plan.changed = true;
    }
  }
  return plan;
}
