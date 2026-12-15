import { describe, it, expect } from '@ohos/hypium';
import { openPortableCapsule, sealPortableCapsule, PortableContents } from '../../../main/ets/core/backup/PortableCapsule';
import {
  PortableAccount, encodePortableAccounts, decodePortableAccounts
} from '../../../main/ets/core/backup/PortableAccounts';

function syntheticProfile(): PortableAccount {
  return {
    service: 'muse', id: 'synthetic', name: '示例账号', accentColor: '#4488AA', isIncognito: false,
    session: {
      profileId: 'synthetic', lastUrl: 'https://muse.ai/path?discard', savedAt: 123,
      cookies: [{ name: 'demo', value: 'test-only', domain: '.muse.ai', path: '/', expiresDate: '',
        isSessionCookie: true, isHttpOnly: true, isSecure: true, samesitePolicy: 1 }],
      storage: { origin: 'https://muse.ai', capturedAt: 123,
        localStorage: [{ key: 'example', value: '本地示例' }], sessionStorage: [] }
    }
  };
}

export default function portableProfilesTest(): void {
  describe('ArkWebPortableProfiles', () => {
    it('authorizedProfileRoundTrip', 0, async () => {
      const contents: string = encodePortableAccounts('muse', [syntheticProfile()]);
      const raw: string = await sealPortableCapsule('muse', 'fixture-password', 'sample-settings', contents);
      expect(raw.includes('test-only')).assertFalse();
      const opened: PortableContents = await openPortableCapsule(raw, 'fixture-password', 'omni');
      const items: Array<PortableAccount> = decodePortableAccounts(opened.source, 'omni', opened.accountsJson ?? '');
      expect(items.length).assertEqual(1);
      expect(items[0].session?.cookies[0].value === 'test-only').assertTrue();
      expect(items[0].session?.storage.localStorage[0].value === '本地示例').assertTrue();
      expect(items[0].session?.lastUrl === 'https://muse.ai').assertTrue();
    });
    it('incompatibleRecipientSkipsProfile', 0, () => {
      expect(decodePortableAccounts('muse', 'gemini', 'not parsed').length).assertEqual(0);
    });
    it('rejectsCrossServiceStorage', 0, () => {
      const raw: string = encodePortableAccounts('muse', [syntheticProfile()]);
      let rejected: boolean = false;
      try { decodePortableAccounts('muse', 'omni', raw.replace('https://muse.ai', 'https://chatgpt.com')); }
      catch (_) { rejected = true; }
      expect(rejected).assertTrue();
    });
    it('neverExportsPrivateMode', 0, () => {
      const selected: PortableAccount = syntheticProfile();
      selected.isIncognito = true;
      let rejected: boolean = false;
      try { encodePortableAccounts('muse', [selected]); } catch (_) { rejected = true; }
      expect(rejected).assertTrue();
    });
  });
}
