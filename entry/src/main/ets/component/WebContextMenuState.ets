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
