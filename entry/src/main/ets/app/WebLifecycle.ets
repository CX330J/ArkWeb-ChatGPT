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
  + 'if(!trustedHost()){bridge.onWebTimerActivity(true);return;}'
  + 'if(window.__ohosWebTimerActivityMonitor){'
  + 'if(typeof window.__ohosWebTimerActivityInspect==="function"){window.__ohosWebTimerActivityInspect(true);}else{bridge.onWebTimerActivity(true);}return;}'
  + 'var active=false,lastBusy=null,inspectionTimer=null,inspectionAt=0,interactionUntil=0,pendingRequest=false,pendingUpload=false,'
  + 'workGeneration=0,pendingRequestGeneration=0,pendingUploadGeneration=0,streamGeneration=0,stream=null;'
  + 'var sendSelector="[data-testid*=send-button],main button[type=submit]";'
  + 'var stopSelector=":is(button,[role=button]):is("+["stop","cancel","停止","取消","中断"].map(function(word){'
  + 'return "[aria-label*="+word+" i],[data-testid*="+word+" i]";}).join(",")+")";'
  + 'function report(busy){if(lastBusy===busy)return;try{window.ohosBridge.onWebTimerActivity(busy);lastBusy=busy;}catch(error){lastBusy=null;}}'
  + 'function trustedHost(){var host=(location.hostname||"").toLowerCase();'
  + 'if(location.protocol!=="https:"||location.port&&location.port!=="443")return false;'
  + 'return host==="chatgpt.com"||host.endsWith(".chatgpt.com")||host==="chat.openai.com";}'
  + 'function busyMarker(){'
  + 'var marker=document.querySelector("[aria-busy=\\\"true\\\"],[data-status=\\\"streaming\\\"],[data-message-status=\\\"streaming\\\"],[role=\\\"progressbar\\\"],progress,[data-testid*=\\\"uploading\\\"],[data-testid*=\\\"upload-progress\\\"]");'
  + 'if(marker)return marker;var controls=document.querySelectorAll(stopSelector);'
  + 'for(var index=0;index<controls.length;index++)if(controls[index].getClientRects().length)return controls[index];return null;}'
  + 'function cancel(){if(inspectionTimer!==null)clearTimeout(inspectionTimer);inspectionTimer=null;}'
  + 'function inspect(force){if(!active)return;cancel();if(force)lastBusy=null;try{'
  + 'if(!trustedHost()||!document.documentElement||!document.body){report(true);return;}'
  + 'var remaining=interactionUntil-Date.now();'
  + 'if(remaining>0&&!pendingRequest&&!pendingUpload&&!stream){report(true);scheduleInspect(remaining);return;}'
  + 'var marker=busyMarker();if(marker){if(stream!==marker){stream=marker;streamGeneration=workGeneration;}report(true);return;}'
  + 'if(stream){var completedGeneration=streamGeneration;stream=null;'
  + 'if(pendingRequestGeneration===completedGeneration){pendingRequest=false;pendingRequestGeneration=0;}'
  + 'if(pendingUploadGeneration===completedGeneration){pendingUpload=false;pendingUploadGeneration=0;}}'
  + 'var main=document.querySelector("main");'
  + 'var composer=document.querySelector("textarea,[contenteditable=\\\"true\\\"]");'
  + 'var sendControl=document.querySelector(sendSelector);'
  + 'if(!main||!composer||!sendControl){report(true);return;}'
  + 'if(pendingRequest||pendingUpload){report(true);return;}'
  + 'if(remaining>0){report(true);scheduleInspect(remaining);return;}'
  + 'report(false);}catch(error){report(true);}}'
  + 'function scheduleInspect(delay){if(!active)return;delay=delay||120;var due=Date.now()+delay;'
  + 'if(inspectionTimer!==null&&inspectionAt<=due)return;cancel();inspectionAt=due;inspectionTimer=setTimeout(inspect,delay);}'
  + 'function onRequest(event){var target=event.target;'
  + 'if(target&&target.closest&&target.closest(event.type==="submit"?"main":sendSelector)){'
  + 'workGeneration++;pendingRequest=true;pendingRequestGeneration=workGeneration;report(true);scheduleInspect();}}'
  + 'function onInput(event){var target=event.target;'
  + 'if(target&&target.closest&&target.closest("main textarea,main [contenteditable=\\\"true\\\"]")){'
  + 'interactionUntil=Date.now()+400;report(true);scheduleInspect(400);}}'
  + 'function onChange(event){var target=event.target;'
  + 'if(target&&target.matches&&target.matches("input[type=\\\"file\\\"]")){'
  + 'workGeneration++;pendingUpload=true;pendingUploadGeneration=workGeneration;report(true);scheduleInspect();}}'
  + 'function elements(nodes){for(var index=0;index<nodes.length;index++)if(nodes[index].nodeType===1)return true;return false;}'
  + 'var observer=new MutationObserver(function(records){if(!active||inspectionTimer!==null)return;'
  + 'var connected=stream&&stream.isConnected;for(var record of records){'
  + 'if(connected){if(record.type!=="attributes"||record.target!==stream&&record.attributeName!=="hidden")continue;}'
  + 'else if(record.type!=="attributes"&&!elements(record.removedNodes)&&!elements(record.addedNodes))continue;'
  + 'scheduleInspect();break;}});'
  + 'function listen(enable){var method=enable?"addEventListener":"removeEventListener";'
  + 'document[method]("submit",onRequest,true);document[method]("click",onRequest,true);'
  + 'document[method]("input",onInput,true);document[method]("change",onChange,true);}'
  + 'function pause(){if(!active)return;active=false;cancel();observer.disconnect();listen(false);if(stream)stream=true;}'
  + 'function start(){if(active)return;observer.observe(document,{subtree:true,childList:true,attributes:true,'
  + 'attributeFilter:["aria-busy","aria-label","data-status","data-message-status","data-testid","hidden","role","type","contenteditable"]});'
  + 'listen(true);active=true;}'
  + 'start();window.__ohosWebTimerActivityMonitor=true;'
  + 'window.__ohosWebTimerActivityInspect=inspect;window.addEventListener("pagehide",pause);'
  + 'window.addEventListener("pageshow",function(event){if(event.persisted&&!active){start();inspect(true);}});'
  + 'report(true);inspect();'
  + '}catch(error){try{if(window.ohosBridge&&typeof window.ohosBridge.onWebTimerActivity==="function"){'
  + 'window.ohosBridge.onWebTimerActivity(true);}}catch(ignored){}}})();';
