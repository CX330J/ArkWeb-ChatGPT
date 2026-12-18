/** Context-menu state kept outside ArkUI state; only popup visibility/offsets are reactive. */
export enum WebContextMenuType {
  IMAGE = 'IMAGE',
  LINK = 'LINK',
  EDITABLE = 'EDITABLE',
  SELECTION = 'SELECTION'
}

/** Data used by menu builders and action handlers. */
export class WebContextMenuState {
  currentType: WebContextMenuType = WebContextMenuType.IMAGE;
  menuHeight: number = 0;
  linkUrl: string = '';
  imageUrl: string = '';
}

/** Classification result including the popup height required for positioning. */
export class WebContextMenuClassification {
  type: WebContextMenuType;
  height: number;

  constructor(type: WebContextMenuType, height: number) {
    this.type = type;
    this.height = height;
  }
}

/** Inputs used to decide whether a native image download may leave the app. */
export interface ImageProxyInput {
  proxyRequired: boolean;
  proxyPort: number;
  gateOpen: boolean;
  gateWaiting: boolean;
  proxyGateReady: boolean;
}

/** Fail-closed egress policy for image downloads outside the Web component. */
export interface ImageProxyDecision {
  allow: boolean;
  useLocalProxy: boolean;
  proxyPort: number;
}

export function resolveImageDownloadProxy(input: ImageProxyInput): ImageProxyDecision {
  const gateAllowed: boolean = input.gateOpen && !input.gateWaiting && input.proxyGateReady;
  if (!gateAllowed) {
    return { allow: false, useLocalProxy: false, proxyPort: 0 };
  }
  if (input.proxyRequired &&
    (!Number.isInteger(input.proxyPort) || input.proxyPort <= 0 || input.proxyPort > 65535)) {
    return { allow: false, useLocalProxy: false, proxyPort: 0 };
  }
  if (input.proxyRequired) {
    return { allow: true, useLocalProxy: true, proxyPort: input.proxyPort };
  }
  return { allow: true, useLocalProxy: false, proxyPort: 0 };
}

/** Stop at the first match so empty selections do not trigger extra work. */
export function classifyWebContextMenu(isEditable: boolean, mediaType: number,
  selectionText: string, unfilteredLinkUrl: string): WebContextMenuClassification | null {
  if (isEditable) {
    return new WebContextMenuClassification(WebContextMenuType.EDITABLE, 200);
  }
  if (mediaType === 1) {
    return new WebContextMenuClassification(WebContextMenuType.IMAGE, 100);
  }
  if (selectionText.length > 0) {
    return new WebContextMenuClassification(WebContextMenuType.SELECTION, 50);
  }
  if (unfilteredLinkUrl.length > 0) {
    return new WebContextMenuClassification(WebContextMenuType.LINK, 100);
  }
  return null;
}
