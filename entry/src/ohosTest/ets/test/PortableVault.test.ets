import { describe, it, expect } from '@ohos/hypium';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { fileIo } from '@kit.CoreFileKit';
import { ILogger } from '../../../main/ets/contracts/CoreContracts';
import { ProfileVaultPayload } from '../../../main/ets/contracts/ProfileContracts';
import { HuksVault, HUKS_PAYLOAD_PREFIX } from '../../../main/ets/core/security/HuksVault';
import { ProfileRepository } from '../../../main/ets/profiles/ProfileRepository';
import {
  PortableAccount, encodePortableAccounts, decodePortableAccounts
} from '../../../main/ets/core/backup/PortableAccounts';

class SilentLog implements ILogger {
  debug(_tag: string, _msg: string): void {}
  info(_tag: string, _msg: string): void {}
  warn(_tag: string, _msg: string): void {}
  error(_tag: string, _msg: string): void {}
}

function fixture(id: string): PortableAccount {
  return {
    id: id, service: 'chatgpt', name: '导入示例', accentColor: '#4488AA', isIncognito: false,
    session: {
      profileId: id, savedAt: 123, lastUrl: 'https://chatgpt.com/path?discard',
      cookies: [{ name: 'example', value: 'synthetic-only', domain: '.chatgpt.com', path: '/', expiresDate: '',
        isSessionCookie: true, isHttpOnly: true, isSecure: true, samesitePolicy: 1 }],
      storage: { origin: 'https://chatgpt.com', capturedAt: 123,
        localStorage: [{ key: 'example', value: '中文示例' }], sessionStorage: [] }
    }
  };
}

async function openFake(root: string): Promise<ProfileRepository> {
  const vault: HuksVault = new HuksVault();
  await vault.init();
  const repo: ProfileRepository = new ProfileRepository(vault, new SilentLog());
  await repo.init(root);
  return repo;
}

// The only filesystem scope is this invocation's newly created cache folder.
// Never reads the app profile directory, web engine, subscriptions or settings.
async function isolated(run: (repo: ProfileRepository, root: string) => Promise<void>): Promise<void> {
  const parent: string = abilityDelegatorRegistry.getAbilityDelegator().getAppContext().cacheDir;
  const root: string = parent + '/qa-profile-' + Date.now().toString(36) + '-' +
    Math.floor(Math.random() * 1679616).toString(36);
  if (!parent || !root.startsWith(parent + '/qa-profile-')) { throw new Error('No test cache'); }
  try {
    if (fileIo.accessSync(root)) { throw new Error('Fixture collision'); }
    fileIo.mkdirSync(root);
  } catch (_) { throw new Error('Cannot create isolated fixture'); }
  try {
    await run(await openFake(root), root);
  } finally {
    try { fileIo.rmdirSync(root); } catch (_) { throw new Error('Cannot release isolated fixture'); }
  }
}

function active(repo: ProfileRepository): string {
  return repo.getActiveProfile().id;
}

export default function portableVaultTest(): void {
  describe('ArkWebPortableVault', () => {
    it('roundTripDeviceVault', 0, async () => {
      await isolated(async (repo: ProfileRepository, root: string): Promise<void> => {
        const id: string = active(repo);
        const record: PortableAccount = fixture(id);
        if (!record.session) { throw new Error('Missing fixture'); }
        await repo.saveVault(id, record.session);
        let sealed: string;
        try { sealed = fileIo.readTextSync(root + '/profiles/' + id + '/vault.enc'); }
        catch (_) { throw new Error('Missing fixture file'); }
        expect(sealed.startsWith(HUKS_PAYLOAD_PREFIX)).assertTrue();
        expect(sealed.includes('synthetic-only')).assertFalse();
        const exported: string = await repo.exportPortableProfiles([id]);
        const checked: Array<PortableAccount> = decodePortableAccounts('chatgpt', 'omni', exported);
        expect(checked[0].session?.cookies[0].value === 'synthetic-only').assertTrue();
        expect(exported.includes('discard')).assertFalse();
      });
    });
    it('inactiveImportSurvivesReopen', 0, async () => {
      await isolated(async (repo: ProfileRepository, root: string): Promise<void> => {
        const selected: string = active(repo);
        const original: number = repo.listProfiles().length;
        const raw: string = encodePortableAccounts('chatgpt', [fixture('first'), fixture('second')]);
        expect(await repo.importPortableProfiles('chatgpt', raw)).assertEqual(2);
        const again: ProfileRepository = await openFake(root);
        expect(active(again)).assertEqual(selected);
        expect(await again.importPortableProfiles('chatgpt', raw)).assertEqual(0);
        expect(again.listProfiles().length).assertEqual(original + 2);
        let restored: number = 0;
        for (const profile of again.listProfiles()) {
          if (profile.name !== '导入示例') { continue; }
          const session: ProfileVaultPayload | null = await again.loadVaultStrict(profile.id);
          expect(session?.profileId === profile.id).assertTrue();
          expect(session?.storage.localStorage[0].value === '中文示例').assertTrue();
          expect(session?.cookies[0].value === 'synthetic-only').assertTrue();
          restored++;
        }
        expect(restored).assertEqual(2);
      });
    });
    it('invalidOwnerCannotCommit', 0, async () => {
      await isolated(async (repo: ProfileRepository, _root: string): Promise<void> => {
        const count: number = repo.listProfiles().length;
        const raw: string = encodePortableAccounts('chatgpt', [fixture('first')]);
        let rejected: boolean = false;
        try { await repo.importPortableProfiles('chatgpt', raw.replace('.chatgpt.com', '.outside.example')); }
        catch (_) { rejected = true; }
        expect(rejected).assertTrue();
        expect(repo.listProfiles().length).assertEqual(count);
      });
    });
    it('noImplicitSelection', 0, async () => {
      await isolated(async (repo: ProfileRepository, _root: string): Promise<void> => {
        let rejected: boolean = false;
        try { await repo.exportPortableProfiles([]); } catch (_) { rejected = true; }
        expect(rejected).assertTrue();
      });
    });
  });
}
