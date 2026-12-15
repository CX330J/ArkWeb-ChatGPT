import listenerPortsTest from './ListenerPorts.test';
import abilityTest from './Ability.test';
import proxyStartupTest from './ProxyStartup.test';

export default function testsuite() {
  listenerPortsTest();
  abilityTest();
  proxyStartupTest();
}
