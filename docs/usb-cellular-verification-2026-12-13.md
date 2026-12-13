# USB 真机蜂窝网络回归（2026-12-13）

## 本轮范围

承接用户反馈的节点池恢复、代理稳定性、深色图标、胶囊拖动及命名问题。最新要求为仅使用 USB 真机、全程蜂窝网络、不启动模拟器。用户随后要求暂不连接 GitHub，仅保存本地 Git 记录；本轮新增提交不再推送或查询远端。

## 深色 SVG 图标

源码提交：`30b46810e30e2b8ac26ab78383586594b28e973e`。

外部 sprite 的内联替代副本此前只复制路径和 viewBox，遗漏 symbol 和 use 上的 fill、stroke、color、style 等呈现属性，导致原有图标颜色继承丢失。修复保留 use 外层与 symbol 内层的继承优先级，并保留 currentColor，使浅色和深色切换不固定为某一颜色。

- 修复前的本地浏览器回归为 79 项中 33 项失败。
- 修复后的 `node tools/test-svg-theme.cjs` 为 93 项全部通过，覆盖颜色、描边、显式多色、symbol 优先级、主题往返和 use 属性变更。
- `node tools/test-svg-mutation-filter.cjs` 通过。2,000 段流式文本没有新增全页图标扫描。
- debug HAP 构建成功，保留数据覆盖安装到原有 `com.bowen.chatgpt`，versionCode 为 `8000046`。
- USB 原生点击打开实际已登录页面的侧栏；截图核对首页及侧栏的原有图标可见。尚未对每个网页按钮及浅色真机画面逐项验收。
- 未发现 WebView DevTools socket。采样时 wlan0 没有 IPv4，蜂窝接口有 IPv4。

本地已安装 HAP SHA256：

`154BE8BBF62E4C1231DA8C2DD77BFA8F9DC4BBD861ACCBB3CE93A557AE6D8F42`

构建指纹来自本地签名包，未从设备反向逐字节核验。截图及原始数据保存在 Muse 仓库忽略目录 `.codex-work/phone_20261213`，不提交账号页面、日志、安装包或签名资料。

## 尚未完成

代理长期稳定性、全部按钮逐项延迟、长对话滚动、闪屏及通知链路仍需继续。图标修复及以上有限轮次不代表全应用流畅度通过。
