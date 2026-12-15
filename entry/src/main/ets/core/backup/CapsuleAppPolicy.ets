/** Shared backup ownership rules. No platform services or profile data. */
export type CapsuleApp = 'chatgpt' | 'muse' | 'gemini' | 'omni';

export function capsuleApp(bundle: string): CapsuleApp {
  if (bundle === 'com.bowen.chatgpt') { return 'chatgpt'; }
  if (bundle === 'com.muse.arkweb') { return 'muse'; }
  if (bundle === 'com.arkweb.gemini') { return 'gemini'; }
  if (bundle === 'com.arkweb.omni') { return 'omni'; }
  throw new Error('不支持的应用');
}

export function supported(value: string): boolean {
  return value === 'chatgpt' || value === 'muse' || value === 'gemini' || value === 'omni';
}

export function canImportAccounts(source: CapsuleApp, destination: CapsuleApp): boolean {
  return supported(source) && supported(destination) && (destination === 'omni' || source === destination);
}
