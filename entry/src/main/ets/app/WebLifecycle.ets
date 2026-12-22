export type WebTimerActivityState = 'unknown' | 'busy' | 'idle';

export interface WebTimerBackgroundGate {
  appIsBackground: boolean;
  busySignal: boolean | undefined;
  activityState: WebTimerActivityState;
  pickerActive: boolean | undefined;
  transferActive: boolean | undefined;
  backgroundRetention: boolean | undefined;
  transientWork: boolean | undefined;
}

export const WEB_TIMER_BACKGROUND_BUSY_KEY: string = 'chatgpt.web.timerBackgroundBusy';
export const WEB_TIMER_ACTIVITY_STATE_KEY: string = 'chatgpt.web.timerActivityState';
export const WEB_TIMER_PICKER_ACTIVE_KEY: string = 'chatgpt.web.timerPickerActive';

export function shouldPauseWebTimers(gate: WebTimerBackgroundGate): boolean {
  return gate.appIsBackground && gate.busySignal === false && gate.activityState === 'idle' &&
    gate.pickerActive === false && gate.transferActive === false &&
    gate.backgroundRetention === false && gate.transientWork === false;
}

export const WEB_TIMER_ACTIVITY_MONITOR_JS: string = '(function(){'
  + 'try{'
  + 'var bridge=window.ohosBridge;'
  + 'if(!bridge||typeof bridge.onWebTimerActivity!=="function")return;'
  + 'if(window.__ohosWebTimerActivityMonitor){'
  + 'if(typeof window.__ohosWebTimerActivityInspect==="function"){window.__ohosWebTimerActivityInspect();}else{bridge.onWebTimerActivity(true);}return;}'
  + 'window.__ohosWebTimerActivityMonitor=true;'
  + 'var lastBusy=null,inspectionTimer=0,interactionUntil=0,pendingRequest=false,pendingUpload=false,streamObserved=false;'
  + 'function report(busy){if(lastBusy===busy)return;lastBusy=busy;try{bridge.onWebTimerActivity(busy);}catch(error){lastBusy=true;}}'
  + 'function trustedHost(){var host=(location.hostname||"").toLowerCase();'
  + 'return host==="chatgpt.com"||host.endsWith(".chatgpt.com")||host==="chat.openai.com";}'
  + 'function hasBusyMarker(){'
  + 'if(document.querySelector("[aria-busy=\\\"true\\\"],[data-status=\\\"streaming\\\"],[data-message-status=\\\"streaming\\\"],[role=\\\"progressbar\\\"],progress,[data-testid*=\\\"uploading\\\"],[data-testid*=\\\"upload-progress\\\"]"))return true;'
  + 'var controls=document.querySelectorAll("button,[role=\\\"button\\\"]");'
  + 'for(var index=0;index<controls.length;index++){var control=controls[index];'
  + 'var label=(control.getAttribute("aria-label")||"")+" "+(control.getAttribute("data-testid")||"");'
  + 'if(/stop|cancel|停止|取消|中断/i.test(label)&&control.getClientRects().length>0)return true;}'
  + 'return false;}'
  + 'function inspect(){inspectionTimer=0;'
  + 'if(!trustedHost()||!document.documentElement||!document.body){report(true);return;}'
  + 'var main=document.querySelector("main");'
  + 'var composer=document.querySelector("textarea,[contenteditable=\\\"true\\\"]");'
  + 'var sendControl=document.querySelector("[data-testid*=\\\"send-button\\\"],main button[type=\\\"submit\\\"]");'
  + 'if(!main||!composer||!sendControl){report(true);return;}'
  + 'if(hasBusyMarker()){streamObserved=true;report(true);return;}'
  + 'if(streamObserved){streamObserved=false;pendingRequest=false;pendingUpload=false;}'
  + 'if(pendingRequest||pendingUpload||Date.now()<interactionUntil){report(true);return;}'
  + 'report(false);}'
  + 'function scheduleInspect(){if(inspectionTimer!==0)return;inspectionTimer=setTimeout(inspect,120);}'
  + 'function onSubmit(event){var target=event.target;'
  + 'if(target&&target.closest&&target.closest("main")){pendingRequest=true;report(true);scheduleInspect();}}'
  + 'function onClick(event){var target=event.target;'
  + 'if(!target||!target.closest)return;'
  + 'if(target.closest("[data-testid*=\\\"send-button\\\"],main button[type=\\\"submit\\\"]")){pendingRequest=true;report(true);scheduleInspect();}}'
  + 'function onInput(event){var target=event.target;'
  + 'if(target&&target.closest&&target.closest("main textarea,main [contenteditable=\\\"true\\\"]")){'
  + 'interactionUntil=Date.now()+400;report(true);scheduleInspect();}}'
  + 'function onChange(event){var target=event.target;'
  + 'if(target&&target.matches&&target.matches("input[type=\\\"file\\\"]")){pendingUpload=true;report(true);scheduleInspect();}}'
  + 'var observer=new MutationObserver(function(records){var inspectNeeded=false;'
  + 'for(var recordIndex=0;recordIndex<records.length;recordIndex++){var record=records[recordIndex];'
  + 'if(record.type==="attributes"||!streamObserved||record.removedNodes.length>0){inspectNeeded=true;break;}}'
  + 'if(inspectNeeded)scheduleInspect();});'
  + 'observer.observe(document.documentElement,{subtree:true,childList:true,attributes:true,'
  + 'attributeFilter:["aria-busy","aria-label","data-status","data-message-status","data-testid","disabled","hidden"]});'
  + 'document.addEventListener("submit",onSubmit,true);document.addEventListener("click",onClick,true);'
  + 'document.addEventListener("input",onInput,true);document.addEventListener("change",onChange,true);'
  + 'window.__ohosWebTimerActivityInspect=inspect;report(true);inspect();'
  + '}catch(error){try{if(window.ohosBridge&&typeof window.ohosBridge.onWebTimerActivity==="function"){'
  + 'window.ohosBridge.onWebTimerActivity(true);}}catch(ignored){}}})();';
