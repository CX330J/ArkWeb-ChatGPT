/**
 * ChatGPT 真网页的附件 popover 与移动侧栏先消费系统返回，避免直接退出应用。
 * 只上报浮层显隐变化；不将此标志放进 ArkUI @State，也不轮询长会话 DOM。
 */
export const WEB_OVERLAY_NAVIGATION_JS: string = '(function(){'
  + 'if(window.top!==window||window.__ohosOverlayNavigation)return;window.__ohosOverlayNavigation=1;'
  + 'var d=document,buttons=[],last=null,frame=0,active=null;'
  // 真网页同时有移动侧栏 backdrop 和桌面侧栏按钮，必须过滤隐藏的候选。
  + 'var selector=' + JSON.stringify('button[aria-label="关闭边栏"],button[aria-label="Close sidebar"],button[aria-label="Close Sidebar"]') + ';'
  + 'function visible(n){if(!n||!n.isConnected||n.closest("[hidden],[aria-hidden=true]"))return false;'
  + 'var r=n.getBoundingClientRect(),s=getComputedStyle(n);'
  + 'return r.width>0&&r.height>0&&r.right>0&&r.bottom>0&&r.left<innerWidth&&r.top<innerHeight'
  + '&&s.visibility!=="hidden"&&s.display!=="none"&&s.pointerEvents!=="none";}'
  + 'function popover(){try{var a=d.querySelectorAll(":popover-open:not([id^=oai-tooltip-]):not([role=tooltip])");return a.length?a[a.length-1]:null;}catch(e){return null;}}'
  + 'function sidebar(){for(var i=0;i<buttons.length;i++)if(visible(buttons[i]))return buttons[i];return null;}'
  + 'function report(){frame=0;active=popover()||sidebar();var open=!!active;'
  + 'if(last===open)return;try{if(window.ohosBridge&&window.ohosBridge.onWebOverlayState){'
  + 'window.ohosBridge.onWebOverlayState(open);last=open;}}catch(e){}}'
  + 'function schedule(){if(!frame)frame=requestAnimationFrame(report);}'
  + 'var attrs=new MutationObserver(schedule);'
  + 'function watch(){attrs.disconnect();buttons=buttons.filter(function(n){return n.isConnected;});'
  + 'var seen=[];for(var i=0;i<buttons.length;i++){for(var n=buttons[i];n;n=n.parentElement){'
  + 'if(seen.indexOf(n)>=0)break;seen.push(n);'
  + 'attrs.observe(n,{attributes:true,attributeFilter:["class","style","hidden","aria-hidden"]});}}}'
  + 'function add(root){if(!root||root.nodeType!==1)return false;var found=[];'
  + 'if(root.matches(selector))found.push(root);var nested=root.querySelectorAll(selector);'
  + 'for(var i=0;i<nested.length;i++)found.push(nested[i]);var changed=false;'
  + 'for(var j=0;j<found.length;j++)if(buttons.indexOf(found[j])<0){buttons.push(found[j]);changed=true;}return changed;}'
  + 'function boot(){add(d.documentElement);watch();report();'
  + 'new MutationObserver(function(records){var changed=false;'
  + 'for(var i=0;i<records.length;i++){for(var j=0;j<records[i].addedNodes.length;j++)'
  + 'if(add(records[i].addedNodes[j]))changed=true;}'
  + 'for(var k=0;k<buttons.length;k++)if(!buttons[k].isConnected){changed=true;break;}'
  + 'if(changed){watch();schedule();}else if(active&&!active.isConnected)schedule();'
  + '}).observe(d.documentElement,{childList:true,subtree:true});}'
  // toggle 不冒泡，使用 capture 接收 HTML Popover API 的显隐事件。
  + 'd.addEventListener("toggle",schedule,true);'
  + 'd.addEventListener("click",schedule,true);'
  + 'd.addEventListener("keydown",function(e){if(e.key==="Escape")schedule();},true);'
  + 'd.addEventListener("transitionend",function(e){if(buttons.indexOf(e.target)>=0)schedule();},true);'
  + 'window.addEventListener("pageshow",schedule);window.addEventListener("resize",schedule);'
  + 'window.__ohosDismissWebOverlay=function(){var p=popover();'
  + 'if(p&&typeof p.hidePopover==="function"){p.hidePopover();report();return true;}'
  + 'var b=sidebar();if(b){b.click();report();schedule();return true;}report();return false;};'
  + 'if(d.readyState==="loading")d.addEventListener("DOMContentLoaded",boot,{once:true});else boot();'
  + '})();';

export const DISMISS_WEB_OVERLAY_JS: string =
  'Boolean(window.__ohosDismissWebOverlay&&window.__ohosDismissWebOverlay())';
