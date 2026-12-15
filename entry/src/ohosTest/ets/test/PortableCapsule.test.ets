import { describe, it, expect } from '@ohos/hypium';
import {
  openPortableCapsule, sealPortableCapsule, PortableContents
} from '../../../main/ets/core/backup/PortableCapsule';

// Synthetic sections only. No cookie manager, account repository or file picker.
export default function portableCapsuleTest(): void {
  describe('ArkWebPortableCapsule', () => {
    it('roundTripAcrossBlocks', 0, async () => {
      const proxy: string = 'x'.repeat(65535) + '🌐' + '节点'.repeat(2500);
      const accounts: string = 'synthetic-local-profile';
      const raw: string = await sealPortableCapsule('muse', 'example-2026', proxy, accounts);
      expect(raw.includes(accounts)).assertFalse();
      const opened: PortableContents = await openPortableCapsule(raw, 'example-2026', 'omni');
      expect(opened.proxyJson === proxy).assertTrue();
      expect(opened.accountsJson === accounts).assertTrue();
      expect(opened.skippedAccounts).assertFalse();
    });
    it('otherServiceReadsProxyOnly', 0, async () => {
      const raw: string = await sealPortableCapsule('gemini', 'example-2026', 'sample-proxy', 'unused-sample');
      const opened: PortableContents = await openPortableCapsule(raw, 'example-2026', 'chatgpt');
      expect(opened.proxyJson === 'sample-proxy').assertTrue();
      expect(opened.accountsJson === undefined).assertTrue();
      expect(opened.skippedAccounts).assertTrue();
    });
    it('rejectsWrongPassword', 0, async () => {
      const raw: string = await sealPortableCapsule('chatgpt', 'original-123', 'sample-proxy');
      let rejected: boolean = false;
      try { await openPortableCapsule(raw, 'different-123', 'omni'); } catch (_) { rejected = true; }
      expect(rejected).assertTrue();
    });
    it('authenticatesSource', 0, async () => {
      const raw: string = await sealPortableCapsule('chatgpt', 'original-123', 'sample-proxy', 'test-session');
      let rejected: boolean = false;
      try {
        await openPortableCapsule(raw.replace('"chatgpt"', '"muse"'), 'original-123', 'omni');
      } catch (_) { rejected = true; }
      expect(rejected).assertTrue();
    });
  });
}
