当前 ARM64 内核以公开的 Mihomo `v1.19.34` 源码、仓库中的 C ABI 包装和 HarmonyOS Go 工具链构建。控制器 `/version` 返回 `v1.19.34-muse-cellular`。

原二进制记录的 revision 为 `008b1c2907b2c25d816ad48e2646fbc58baf295f`，带有本地修改。该 revision 无法从公开上游取回，因此本次使用可复现的公开版本重新构建。此项涉及内核版本变更。

网页入站转发原本通过 `C.DefaultTCPTimeout` 限制整个拨号过程，该值为五秒。控制器 `/delay` 使用请求自身的超时，可以继续等待。本机两跳链路的完整耗时超过五秒时，这两个入口会产生不同结果。

`patch_forward_timeout.py` 仅把 `tunnel/tunnel.go` 中真实 TCP 转发的上下文延长为十二秒，保留 UDP 和各协议原有的超时设置。脚本对上游结构进行校验，支持重复运行。上游源码发生变化时需要重新审查匹配位置。

`build-ohos.ps1` 将 `MIHOMO_SOURCE_DIR` 复制到工作目录后应用补丁。设置 `MIHOMO_SOURCE_DIR` 指向公开 `v1.19.34` 源码，设置 `OHOS_GO_HOME` 和 `DEVECO_SDK_HOME` 后执行该脚本。原始源码目录不参与写入。

`patch_chain_timing.py` 增加分段计时。`MuseChainTiming` 中的 `transitMs` 覆盖前置拨号，`totalMs` 还包含落地代理的 CONNECT 握手。`MuseProbeTiming` 分别记录拨号、第一次 HEAD、完整墙钟和最终上报延迟。每个进程最多输出十六条链式计时和二十四条探针计时，字段仅包含序号、毫秒和成功标记。通过已认证的控制器日志接口收取这些事件。补丁保持拨号参数、证书校验和网络超时策略。

该补丁同时将控制器 `/delay` 的探测上下文关联到 HTTP 请求。客户端取消已放弃的比较后，内核随即取消对应拨号和 HEAD 请求。每个探针原有超时上限继续有效。

延长时限用于避免健康慢链路被截断。两秒内进入网站仍需真实连接和页面呈现的设备证据，不能由时限或探测地址成功推导。
