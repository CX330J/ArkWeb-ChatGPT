import portableVaultTest from './PortableVault.test';
import portableProfilesTest from './PortableProfiles.test';
import portableCapsuleTest from './PortableCapsule.test';
import listenerPortsTest from './ListenerPorts.test';
import abilityTest from './Ability.test';
import proxyStartupTest from './ProxyStartup.test';

export default function testsuite() {
  listenerPortsTest();
  portableCapsuleTest();
  portableProfilesTest();
  portableVaultTest();
  abilityTest();
  proxyStartupTest();
}
