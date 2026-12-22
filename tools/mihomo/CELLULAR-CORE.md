当前 ARM64 内核以公开的 Mihomo `v1.19.34` 源码、仓库中的 C ABI 包装和 HarmonyOS Go 工具链构建。控制器 `/version` 返回 `v1.19.34-muse-cellular`。

原二进制记录的 revision 为 `008b1c2907b2c25d816ad48e2646fbc58baf295f`，带有本地修改。该 revision 无法从公开上游取回，因此本次使用可复现的公开版本重新构建。此项涉及内核版本变更。

网页入站转发原本通过 `C.DefaultTCPTimeout` 限制整个拨号过程，该值为五秒。控制器 `/delay` 使用请求自身的超时，可以继续等待。本机两跳链路的完整耗时超过五秒时，这两个入口会产生不同结果。

`patch_forward_timeout.py` 仅把 `tunnel/tunnel.go` 中真实 TCP 转发的上下文延长为十二秒，保留 UDP 和各协议原有的超时设置。脚本对上游结构进行校验，支持重复运行。上游源码发生变化时需要重新审查匹配位置。

`build-ohos.ps1` 将 `MIHOMO_SOURCE_DIR` 复制到按架构隔离的工作目录后依次应用 `patch_forward_timeout.py`、`patch_chain_timing.py`、`patch_listener_cleanup.py`、`patch_embed_config_update.py`、`patch_route_lifecycle.py`，并把 `route_stop.go` 复制为 `hub/route/stop_embed.go`。设置 `MIHOMO_SOURCE_DIR` 指向公开 `v1.19.34` 源码，`OHOS_GO_HOME` 指向实际含 `bin/go.exe` 的 HarmonyOS Go 工具链根目录，`DEVECO_SDK_HOME` 指向 SDK 根目录。脚本核对 Go 支持对应的 `openharmony` 目标，保持 CGO 和 `-ftls-model=global-dynamic`。原始源码目录不参与写入，也不得与构建目录相同或相互包含。

`-Architecture` 接受以下两个值，默认 `arm64-v8a`，控制器版本字符串保持 `v1.19.34-muse-cellular`：

| Architecture | GOARCH / clang target | 构建目录 | 默认发布目录 |
| --- | --- | --- | --- |
| `arm64-v8a` | `arm64` / `aarch64-linux-ohos` | `.local-build/mihomo-arm64-v8a` | `entry/libs/arm64-v8a` |
| `x86_64` | `amd64` / `x86_64-linux-ohos` | `.local-build/mihomo-x86_64` | `entry/libs/x86_64` |

临时目录为 `.local-build/gotmp-<Architecture>`。构建使用 `-mod=readonly -buildvcs=false`，避免复制后的源码继承外层应用仓库的版本信息。脚本设置 `GOENV=off`、`GOTELEMETRY=off`、`GOPROXY=off`、`GONOPROXY=none`、`GONOSUMDB=none`，清空 `GOPRIVATE`，保持 `GOSUMDB=off` 和 `GOTOOLCHAIN=local`，禁用 Go 持久配置、遥测、模块网络请求和工具链自动下载。源码和所需依赖必须已在本机准备好，可通过既有 `GOMODCACHE`、`GOCACHE` 环境变量复用离线缓存。

```powershell
# 使用默认 ARM64 目标，验证后发布到 entry/libs/arm64-v8a
.\tools\mihomo\build-ohos.ps1

# 模拟器 x86_64 构建，仅保留本地生成物
.\tools\mihomo\build-ohos.ps1 -Architecture x86_64 -SkipPublish
```

脚本在复制前删除工作目录中的旧生成物，复制时排除源目录的 `libmihomo_core.so` 和 `libmihomo_core.h`。只有 Go 返回零、存在新产物且 ELF64 共享库的机器架构与所选目标一致时才发布；`-SkipPublish` 完全跳过 `entry/libs` 写入。x86_64 用于模拟器验证，编译和静态检查成功不代表加载、严格代理出口或网络压力测试通过，这些结论仍需对应模拟器或设备的运行证据。

工作目录采用覆盖复制，不会自动清理旧源码。切换 Mihomo 源码版本时需先单独处理旧工作目录，避免新版本已删除的文件残留。

`patch_chain_timing.py` 增加分段计时。`MuseChainTiming` 中的 `transitMs` 覆盖前置拨号，`totalMs` 还包含落地代理的 CONNECT 握手。`MuseProbeTiming` 分别记录拨号、第一次 HEAD、完整墙钟和最终上报延迟。每个进程最多输出十六条链式计时和二十四条探针计时，字段仅包含序号、毫秒和成功标记。通过已认证的控制器日志接口收取这些事件。补丁保持拨号参数、证书校验和网络超时策略。

该补丁同时将控制器 `/delay` 的探测上下文关联到 HTTP 请求。客户端取消已放弃的比较后，内核随即取消对应拨号和 HEAD 请求。每个探针原有超时上限继续有效。

延长时限用于避免健康慢链路被截断。两秒内进入网站仍需真实连接和页面呈现的设备证据，不能由时限或探测地址成功推导。

`test-ohos-lifecycle.c` 是独立的 OHOS 原生诊断源码，接受核心库绝对路径和已存在的隔离测试目录。它独占创建 `lifecycle-state`，在 `dlopen` 前隔离 `HOME`、`XDG_CONFIG_HOME`、工作目录及允许路径，并关闭合成配置的 profile 持久化和 geodata 自动更新。测试创建纯合成的 `MATCH,REJECT` 配置及无效 YAML，检查动态加载、八个 C ABI 导出、配置拒绝、启动、停止、重启和带认证的控制器版本接口。测试仅连接 `127.0.0.1:19780/19781`，不使用真实订阅或代理节点，不证明应用 Web 出口门控或真实互联网代理链路通过。重跑时使用新目录，避免覆盖已有夹具或状态。

运行身份必须具有网络权限。当前 API26 模拟器上直接通过 `hdc shell` 执行时，库加载及配置初始化通过，但两个回环监听均被系统拒绝绑定，诊断正确返回失败。这种执行方式不能验收停止和重启，应在具备 `ohos.permission.INTERNET` 的应用测试环境继续验证，保留系统权限检查。

应用订阅生成 YAML 的解析错误应作为配置问题单独定位；库已成功 `dlopen` 时，不能据此判定跨架构库加载失败。原生生命周期诊断与应用配置、Web 转发、网络压力测试分别保留运行证据。

## 停止与重启生命周期

`MihomoStop` 在 `lifecycleMu` 下先调用 `route.StopEmbedServer()`，再执行 `executor.Shutdown()`。`StopEmbedServer` 使控制器代数失效，同步关闭已发布的 `http.Server` 及其原始监听套接字，并等待仍在 `Listen` 中的启动协程发布后被关闭或自行关闭过期套接字，等待上限三秒。函数返回时旧控制器端口已释放，紧接着的 `MihomoStart` 不会因端口占用失败。`patch_listener_cleanup.py` 让 `listener.Cleanup()` 关闭 mixed、socks、http 等全部本地入站，原上游实现只关闭 TUN。

`MihomoStart` 通过 `route.StartEmbedServer` 重建控制器，并等待 TCP 控制器绑定结果，上限两秒。绑定失败时回滚全部监听，返回 `-1`，`MihomoLastError` 给出 `start controller failed: ...`。宿主不再把“内核在线但控制器失效”当作正常启动。

## embed 模式下的 PUT /configs

`patch_embed_config_update.py` 在 embed 模式保留已认证的 `PUT /configs`，PATCH 和 geo 更新仍被禁用。`updateConfigs` 不再直接调用 `executor.ApplyConfig`，而是经 `applyControllerConfig` 交给 `cshared_main.go` 注册的处理函数。该函数持有 `lifecycleMu`，只在内核运行且接收请求的控制器代数仍有效时应用配置。`MihomoStop` 执行时或之后到达的请求返回 503，不会在已停止或新一代内核上重建监听。未注册处理函数时 embed 模式直接拒绝。补丁要求路由和 `updateConfigs` 两处上游结构同时匹配，否则失败且不修改文件。

`route_stop_test.go` 是宿主侧回归测试，覆盖同端口快速停止与重启、绑定失败上报、停止后拒绝 PUT 和 embed 路由范围。OHOS 构建不编译该文件。验证时把它复制到已打补丁的构建副本 `hub/route/stop_embed_test.go`，再用宿主 Go 执行 `go test ./hub/route -run Embed`。
