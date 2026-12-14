import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { ISecureVault } from '../../contracts/CoreContracts';
import { appLogger } from '../logging/SafeLogger';
import { redactUrlSecrets } from '../../proxy/subscription/Subscriptions';

interface LegacySubscription {
  id: string;
  name: string;
  url: string;
  lastFetchAt: number;
  nodeCount: number;
  updateIntervalHours: number;
}

interface MigratedSubscription {
  id: string;
  name: string;
  url: string;
  urlEncrypted: string;
  updatedAt: number;
  nodeCount: number;
  updateIntervalHours: number;
  active: boolean;
  enabled: boolean;
}

/** Copy the old registry without downloading, deleting caches or exposing URLs. */
export async function migrateLegacySubscriptions(context: common.Context,
  vault: ISecureVault): Promise<number> {
  try {
    const target: preferences.Preferences = preferences.getPreferencesSync(context, { name: 'arkweb_chatgpt_prefs' });
    const existing = target.getSync('chatgpt.subs.registry', '[]');
    if (typeof existing !== 'string') { return 0; }
    const current: Array<MigratedSubscription> = JSON.parse(existing);
    if (!Array.isArray(current) || current.length > 0) { return 0; }
    if (target.getSync('chatgpt.subs.legacy_migrated_v1', false) === true) { return 0; }
    const source: preferences.Preferences = preferences.getPreferencesSync(context, { name: 'proxy_subs_v2' });
    const raw = source.getSync('subscriptions', '[]');
    const active = source.getSync('active_sub_id', '');
    if (typeof raw !== 'string' || typeof active !== 'string') { return 0; }
    const records: Array<LegacySubscription> = JSON.parse(raw);
    if (!Array.isArray(records) || records.length === 0) { return 0; }
    const migrated: Array<MigratedSubscription> = [];
    const ids: Set<string> = new Set<string>();
    for (const record of records) {
      if (record === null || typeof record.id !== 'string' ||
        !/^[A-Za-z0-9_-]+$/.test(record.id) || ids.has(record.id) ||
        typeof record.url !== 'string' || !/^https?:\/\//i.test(record.url)) { continue; }
      // Encryption failure aborts before writing anything. A retry keeps the old registry intact.
      const encrypted: string = await vault.encryptString(record.url);
      const entry: MigratedSubscription = {
        id: record.id, name: typeof record.name === 'string' ? record.name : '订阅',
        url: redactUrlSecrets(record.url), urlEncrypted: encrypted,
        updatedAt: typeof record.lastFetchAt === 'number' ? record.lastFetchAt : 0,
        nodeCount: typeof record.nodeCount === 'number' ? record.nodeCount : 0,
        updateIntervalHours: typeof record.updateIntervalHours === 'number' ? record.updateIntervalHours : 0,
        active: record.id === active, enabled: true
      };
      migrated.push(entry);
      ids.add(record.id);
    }
    if (migrated.length === 0) { return 0; }
    const activeId: string = ids.has(active) ? active : migrated[0].id;
    const encoded: string = JSON.stringify(migrated);
    target.putSync('chatgpt.subs.registry', encoded);
    target.putSync('chatgpt.subs.active_id', activeId);
    await target.flush();
    if (target.getSync('chatgpt.subs.registry', '') !== encoded ||
      target.getSync('chatgpt.subs.active_id', '') !== activeId) {
      throw new Error('subscription migration readback failed');
    }
    target.putSync('chatgpt.subs.legacy_migrated_v1', true);
    await target.flush();
    appLogger.info('LegacySubscriptions', 'migrated records=' + migrated.length.toString());
    return migrated.length;
  } catch (err) {
    appLogger.warn('LegacySubscriptions', 'migration deferred; original registry retained');
    return 0;
  }
}
