export function shouldUsePhotoViewPicker(hasImage: boolean, hasVideo: boolean, hasOther: boolean): boolean {
  return !hasOther && (hasImage || hasVideo);
}

export function isBlankPopupTarget(targetUrl: string): boolean {
  return targetUrl === '' || targetUrl === 'about:blank';
}
